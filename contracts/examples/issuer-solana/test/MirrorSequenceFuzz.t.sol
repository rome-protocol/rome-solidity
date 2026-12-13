// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EthereumController} from "../EthereumController.sol";
import {ControlledERC20} from "../ControlledERC20.sol";
import {SolanaIssuanceGateway} from "../SolanaIssuanceGateway.sol";
import {MockRome, MockMirrorBridge} from "./MirrorMocks.sol";
import {
    helper_program_address as HELPER_PROGRAM,
    cpi_program_address as CPI_PROGRAM,
    system_program_address as SYSTEM_PROGRAM_PRECOMPILE
} from "../../../interface.sol";
import {Vm} from "forge-std/Vm.sol";

address constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));

/// Supply-invariant sequence fuzz across BOTH contracts: the real Gateway and the real Controller, with a Rome mock that keeps token balances (a transfer moves them and fails on a short source).
/// Random sequences of: issue (op 5 and 6), delivery of the Gateway's messages to the Controller in ANY order, return (the burn), claim of a return on Rome (paid, owed, or reverting and waiting), withdrawOwed, escrow freeze and thaw, issuer-account freeze and thaw,
/// wallet-account freeze and thaw, mint pause and resume (Token-2022 Pausable on Rome), Controller control messages (freeze, thaw, recover, pause, resume), and the born-frozen create (Default Account State = Frozen: the escrow and every new wallet account are born frozen).
/// After EVERY step: escrow >= ERC-20 supply / SCALE + the sum owed; the sum paid into wallet accounts <= the total locked; the escrow is exactly locked minus paid; the three Rome accounts conserve the issuer's funds; and every revert has a named cause (the claim, the withdrawal, the issue and the return each
/// succeed or revert exactly as the frozen, paused and balance state says they must). Not in the sequence: reissue (it locks nothing new and is bounded only by the issuer's care; the bound it needs is the supply bound itself, which these steps keep).
contract MirrorSequenceFuzz {
    Vm internal constant vm = Vm(VM_ADDRESS);

    bytes32 internal constant OWNER_KEY = keccak256("seq issuer key");
    bytes32 internal constant MINT = keccak256("seq mint");
    bytes32 internal constant T22 = 0x06ddf6e1ee758fde18425dbce46ccddab61afc4d83b90d27febdf928d8a18bfc;
    uint32 internal constant ETH = 0; // the Gateway's ethNetwork
    uint32 internal constant ROME = 74; // the Controller's romeNetwork
    uint256 internal constant FUND = 1e12; // the issuer's whole holding, in mint units

    MockRome internal helper = MockRome(HELPER_PROGRAM);
    MockRome internal cpi = MockRome(CPI_PROGRAM);
    MockMirrorBridge internal gBridge; // the Gateway's bridge: records what Rome sends; its address delivers the returns
    MockMirrorBridge internal cBridge; // the Controller's bridge: records the returns; its address delivers the Gateway's messages
    SolanaIssuanceGateway internal g;
    EthereumController internal c;
    ControlledERC20 internal t;
    address internal owner;
    uint256 internal scale;
    bool internal defaultFrozen;

    bool[] internal delivered; // per Gateway message index
    struct Ret { bytes32 wallet; uint64 amount; uint64 nonce; bool done; }
    Ret[] internal rets;
    uint256 internal locked; // mint units the issuer locked
    // coverage counters (read by the scripted test and by the coverage run)
    uint256 internal nPaid; uint256 internal nOwed; uint256 internal nWaited; uint256 internal nWithdrawn; uint256 internal nWithdrawRefused;

    function _build(bool scaled, bool born, bool thawEscrow, bool thawIssuer) internal {
        address code = address(new MockRome());
        vm.etch(HELPER_PROGRAM, code.code);
        vm.etch(CPI_PROGRAM, code.code);
        vm.etch(SYSTEM_PROGRAM_PRECOMPILE, code.code);
        gBridge = new MockMirrorBridge();
        cBridge = new MockMirrorBridge();
        helper.setMint(T22, 6, 0, 0, 0x4001040);
        defaultFrozen = born;
        helper.setDefaultFrozen(born);
        g = new SolanaIssuanceGateway(address(gBridge), ETH, OWNER_KEY);
        owner = g.OWNER();
        vm.prank(owner);
        g.useMint(MINT);
        c = new EthereumController(address(cBridge), ROME, address(g), g.signer(), g.escrow(), 6, "t", "t", scaled ? 18 : 6, false);
        t = c.TOKEN();
        scale = c.SCALE();
        vm.startPrank(owner);
        g.setReceiver(address(c));
        for (uint256 i = 0; i < 3; i++) g.setApproved(_holder(i), true);
        vm.stopPrank();
        cpi.fund(g.issuerAta(), FUND);
        cpi.setState(g.issuerAta(), born ? 2 : 1); // the issuer's own account: born frozen on a default-frozen mint, like the escrow
        // the one-time setup thaws by the freeze authority, each on its own; a thaw not done here is left for the sequence to find
        if (thawEscrow) cpi.setState(g.escrow(), 1);
        if (thawIssuer) cpi.setState(g.issuerAta(), 1);
    }

    function _holder(uint256 i) internal pure returns (address) {
        return address(uint160(0xA1 + (i % 3)));
    }

    function _wallet(uint256 i) internal pure returns (bytes32) {
        return keccak256(abi.encode("seq wallet", i % 3));
    }

    // ---- the steps ----

    function _issue(uint256 hi, uint64 amount, bool thaw) internal {
        bytes32 issuerAta = g.issuerAta();
        bool explained = cpi.acctState(g.escrow()) == 2 || cpi.acctState(issuerAta) == 2 || helper.paused() || cpi.bal(issuerAta) < amount;
        uint64 sentBefore = g.sent();
        vm.prank(owner);
        (bool ok,) = address(g).call(abi.encodeCall(g.issue, (_holder(hi), amount, bytes(""), thaw)));
        require(ok == !explained, "an issue succeeded or failed against the frozen, paused and balance state");
        if (ok) { locked += amount; require(g.sent() == sentBefore + 1, "an issue sends one message"); } else require(g.sent() == sentBefore, "a failed issue used a nonce");
    }

    function _deliverFrom(uint256 x) internal {
        uint256 n = gBridge.sends();
        for (uint256 k = 0; k < n; k++) {
            uint256 i = (x + k) % n;
            if (delivered.length <= i) continue;
            if (!delivered[i]) { _deliver(i); return; }
        }
    }

    function _deliver(uint256 i) internal {
        delivered[i] = true;
        bytes memory data = gBridge.datas(i); // read first: a prank covers only the next call
        vm.prank(address(cBridge));
        (bool ok,) = address(c).call(abi.encodeCall(c.onMessageReceived, (address(g), ROME, data)));
        require(ok, "a Gateway message reverted on the Controller");
    }

    function _syncDelivered() internal {
        while (delivered.length < gBridge.sends()) delivered.push(false);
    }

    function _return(uint256 hi, uint256 wi, uint64 amount) internal {
        address h = _holder(hi);
        uint256 have = t.balanceOf(h) / scale;
        if (amount == 0 || amount > have) return; // the caller picks an amount the holder has
        bool explained = t.paused() || !t.canMove(h);
        vm.prank(h);
        (bool ok,) = address(c).call(abi.encodeCall(c.returnToSolana, (_wallet(wi), amount)));
        require(ok == !explained, "a return succeeded or failed against the pause and holder state");
        if (ok) rets.push(Ret({wallet: _wallet(wi), amount: amount, nonce: c.returned(), done: false}));
    }

    /// @dev What the Gateway must do with a return of `wallet`: owed when the wallet's account is (or is born) frozen, else paid; it reverts only when it must pay and the escrow is frozen or the mint is paused.
    function _claim(uint256 ri) internal {
        uint256 n = rets.length;
        for (uint256 k = 0; k < n; k++) {
            uint256 i = (ri + k) % n;
            if (rets[i].done) continue;
            _claimIdx(i);
            return;
        }
    }

    function _claimIdx(uint256 i) internal {
        Ret memory r = rets[i];
        bytes32 acct = g.ata(r.wallet);
        bool destFrozen = cpi.created(acct) ? cpi.acctState(acct) == 2 : defaultFrozen;
        bool mustWait = !destFrozen && (cpi.acctState(g.escrow()) == 2 || helper.paused());
        uint256 balBefore = cpi.bal(acct);
        uint64 owedBefore = g.owed(r.wallet);
        vm.prank(address(gBridge));
        (bool ok,) = address(g).call(abi.encodeCall(g.onMessageReceived, (address(c), ETH, abi.encode(r.wallet, r.amount, r.nonce))));
        require(ok == !mustWait, "a claim succeeded or reverted against the frozen, paused and escrow state");
        if (ok) {
            rets[i].done = true;
            require(g.processed(r.nonce), "a claimed return is recorded");
            if (destFrozen) { require(g.owed(r.wallet) == owedBefore + r.amount && cpi.bal(acct) == balBefore, "a frozen destination is recorded owed, nothing paid"); nOwed++; }
            else { require(g.owed(r.wallet) == owedBefore && cpi.bal(acct) == balBefore + r.amount, "an open destination is paid"); nPaid++; }
        } else {
            require(!g.processed(r.nonce), "a reverted claim used the nonce");
            nWaited++;
        }
    }

    function _withdraw(uint256 wi) internal {
        bytes32 w = _wallet(wi);
        bytes32 acct = g.ata(w);
        uint64 owedBefore = g.owed(w);
        uint256 balBefore = cpi.bal(acct);
        bool blocked = cpi.acctState(acct) == 2 || cpi.acctState(g.escrow()) == 2 || helper.paused();
        (bool ok,) = address(g).call(abi.encodeCall(g.withdrawOwed, (w)));
        require(ok == (owedBefore != 0 && !blocked), "a withdrawal succeeded or failed against the owed, frozen and pause state");
        if (ok) { require(g.owed(w) == 0 && cpi.bal(acct) == balBefore + owedBefore, "withdrawOwed pays the debt into the wallet account and zeroes it"); nWithdrawn++; }
        else { require(g.owed(w) == owedBefore, "a failed withdrawal kept the debt"); nWithdrawRefused++; }
    }

    /// @dev The wallet's account is thawed by the freeze authority (when it exists), then anyone calls withdrawOwed for it: it pays unless the escrow is frozen or the mint is paused.
    function _thawAndWithdraw(uint256 x) internal {
        bytes32 a = g.ata(_wallet(x));
        if (cpi.created(a)) cpi.setState(a, 1);
        _withdraw(x);
    }

    function _flip(bytes32 acct) internal {
        cpi.setState(acct, cpi.acctState(acct) == 2 ? 1 : 2);
    }

    function _control(uint256 x) internal {
        uint8[5] memory ops = [uint8(7), 8, 11, 9, 10];
        uint8 op = ops[x % 5];
        vm.prank(owner);
        g.control(op, _holder(x >> 8), uint64(x >> 16) % 500_000);
    }

    function _step(uint256 r) internal {
        uint256 k = r % 20;
        uint256 x = r >> 8;
        if (k < 3) _issue(x, uint64(x >> 16) % 400_000 + 1, k != 0);
        else if (k < 6) _deliverFrom(x);
        else if (k < 8) { uint256 have = t.balanceOf(_holder(x)) / scale; if (have != 0) _return(x, x >> 8, uint64(1 + (uint256(uint64(x >> 24)) % have))); }
        else if (k < 11) _claim(x);
        else if (k == 11 || k == 12) _withdraw(x);
        else if (k == 13) _flip(g.escrow());
        else if (k == 14) _flip(g.issuerAta());
        else if (k == 15) { bytes32 a = g.ata(_wallet(x)); if (cpi.created(a)) _flip(a); }
        else if (k == 16) helper.setPaused(!helper.paused());
        else if (k == 17) _thawAndWithdraw(x);
        else _control(x);
        _syncDelivered();
        _check();
    }

    /// @dev The bound the whole design rests on, and the accounting behind it.
    function _check() internal view {
        uint256 esc = cpi.bal(g.escrow());
        uint256 supply = t.totalSupply();
        require(supply % scale == 0, "supply is a multiple of SCALE");
        uint256 owedSum;
        uint256 paidSum;
        for (uint256 i = 0; i < 3; i++) {
            owedSum += g.owed(_wallet(i));
            paidSum += cpi.bal(g.ata(_wallet(i)));
        }
        require(esc >= supply / scale + owedSum, "escrow >= supply / SCALE + sum owed");
        require(paidSum <= locked, "total paid <= total locked");
        require(esc == locked - paidSum, "the escrow is exactly what was locked minus what was paid out");
        require(cpi.bal(g.issuerAta()) + esc + paidSum == FUND, "the issuer's funds are conserved across the three account kinds");
    }

    function testFuzz_SupplyBoundHoldsAcrossIssueReturnClaimOwedWithdrawFreezePause(uint256 seed, uint8 n, bool scaled, bool born, bool thawEscrow, bool thawIssuer) public {
        _build(scaled, born, thawEscrow || seed % 2 == 0, thawIssuer || seed % 2 == 0); // at least half the runs start with both thawed
        uint256 steps = 8 + (n % 56);
        for (uint256 i = 0; i < steps; i++) _step(uint256(keccak256(abi.encode(seed, i))));
        // drain: deliver what is pending, thaw everything, resume, then claim and withdraw everything: nothing is stuck and the bound still holds at the end
        _drain();
    }

    function _drain() internal {
        helper.setPaused(false);
        cpi.setState(g.escrow(), 1);
        for (uint256 i = 0; i < gBridge.sends(); i++) if (!delivered[i]) _deliver(i);
        _check();
        // the Ethereum side may be paused or a holder frozen: those hold their own returns, not the claims on Rome, which all run now
        for (uint256 i = 0; i < rets.length; i++) if (!rets[i].done) { _claimIdx(i); require(rets[i].done, "after the thaw and resume every claim passes"); _check(); }
        for (uint256 i = 0; i < 3; i++) {
            bytes32 a = g.ata(_wallet(i));
            if (cpi.created(a)) cpi.setState(a, 1);
            if (g.owed(_wallet(i)) != 0) { _withdraw(i); require(g.owed(_wallet(i)) == 0, "after the thaw every debt is paid"); _check(); }
        }
        uint256 owedSum;
        for (uint256 i = 0; i < 3; i++) owedSum += g.owed(_wallet(i));
        require(owedSum == 0, "nothing stays owed");
    }

    /// A fixed walk that passes through every case: paid, owed (frozen account), owed (born frozen), withdrawOwed refused then paid, a claim that waits on a frozen escrow and on a paused mint, then passes; the bound is checked at each step.
    function test_Scripted_EveryCaseAndTheBoundAtEveryStep() public {
        _build(true, true, false, false);
        // the escrow and the issuer's account are born frozen: an issue is refused until each is thawed
        _issue(0, 1_000_000, true); _syncDelivered(); _check();
        require(g.sent() == 0 && locked == 0, "the born-frozen escrow refuses the lock");
        cpi.setState(g.escrow(), 1);
        _issue(0, 1_000_000, true); _syncDelivered(); _check();
        require(g.sent() == 0 && locked == 0, "the born-frozen issuer account still refuses the lock");
        cpi.setState(g.issuerAta(), 1);
        _issue(0, 1_000_000, true); _issue(1, 500_000, true); _issue(2, 1_000, false); _syncDelivered();
        _deliver(0); _deliver(1); _deliver(2); _check();
        require(t.totalSupply() == 1_501_000 * scale, "both issues minted");
        // H1 returns to W1 (a new wallet: born frozen with the mint's default state): owed, not paid
        _return(0, 0, 200_000); _claim(0); _check();
        require(nOwed == 1 && g.owed(_wallet(0)) == 200_000, "a release to a born-frozen account is owed");
        // withdrawOwed refuses while that account is frozen; the debt stays
        _withdraw(0); _check();
        require(nWithdrawRefused == 1 && g.owed(_wallet(0)) == 200_000, "the debt stays while the account is frozen");
        // the freeze authority thaws the wallet account: the withdrawal pays
        cpi.setState(g.ata(_wallet(0)), 1);
        _withdraw(0); _check();
        require(nWithdrawn == 1 && cpi.bal(g.ata(_wallet(0))) == 200_000, "the debt is paid after the thaw");
        // a second return to the now-thawed account is paid at once
        _return(0, 0, 100_000); _claim(0); _check();
        require(nPaid == 1 && cpi.bal(g.ata(_wallet(0))) == 300_000, "an open account is paid");
        // the escrow freezes: a paying claim waits (and the nonce is unused); thaw: it passes
        _return(1, 0, 50_000);
        cpi.setState(g.escrow(), 2); _claim(0); _check();
        require(nWaited == 1 && !g.processed(rets[2].nonce), "a frozen escrow makes the claim wait");
        cpi.setState(g.escrow(), 1); _claim(0); _check();
        require(rets[2].done && cpi.bal(g.ata(_wallet(0))) == 350_000, "the claim passes after the thaw");
        // the mint is paused: a paying claim waits; resume: it passes
        _return(1, 0, 25_000);
        helper.setPaused(true); _claim(0); _check();
        require(nWaited == 2, "a paused mint makes the claim wait");
        helper.setPaused(false); _claim(0); _check();
        require(cpi.bal(g.ata(_wallet(0))) == 375_000, "the claim passes after the resume");
        // a recovery burns, the supply bound holds with the escrow unchanged
        vm.prank(owner);
        g.control(11, _holder(1), 300_000);
        _syncDelivered(); _deliver(3); _check();
        _drain();
    }

    // ---- the mock's own balances ----

    function test_TheMockKeepsBalancesAndFailsOnAShortSource() public {
        _build(false, false, false, false);
        bytes32 e = g.escrow();
        vm.prank(owner);
        (bool ok,) = address(g).call(abi.encodeCall(g.issue, (_holder(0), uint64(FUND + 1), bytes(""), true)));
        require(!ok && cpi.bal(g.issuerAta()) == FUND && cpi.bal(e) == 0 && g.sent() == 0, "an issue above the issuer's balance fails and moves nothing");
        vm.prank(owner);
        g.issue(_holder(0), 700, "", true);
        require(cpi.bal(g.issuerAta()) == FUND - 700 && cpi.bal(e) == 700, "a lock moves the balance from the issuer's account to the escrow");
    }
}

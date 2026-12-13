// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SolanaIssuanceGateway} from "../SolanaIssuanceGateway.sol";
import {MockRome, MockMirrorBridge} from "./MirrorMocks.sol";
import {
    helper_program_address as HELPER_PROGRAM,
    cpi_program_address as CPI_PROGRAM,
    system_program_address as SYSTEM_PROGRAM_PRECOMPILE
} from "../../../interface.sol";
import {Vm} from "forge-std/Vm.sol";

address constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));

contract SolanaIssuanceGatewayTest {
    Vm internal constant vm = Vm(VM_ADDRESS);

    bytes32 internal constant OWNER_KEY = keccak256("issuer solana key");
    bytes32 internal constant MINT = keccak256("mint");
    bytes32 internal constant WALLET = keccak256("holder wallet");
    bytes32 internal constant CLASSIC = 0x06ddf6e1d765a193d9cbe146ceeb79ac1cb485ed5f5b37913a8cf5857eff00a9;
    bytes32 internal constant T22 = 0x06ddf6e1ee758fde18425dbce46ccddab61afc4d83b90d27febdf928d8a18bfc;
    address internal constant CTRL = address(0xC0DE);
    address internal constant H1 = address(0xA1);
    address internal constant H2 = address(0xA2);
    uint32 internal constant ETH = 0;
    bytes32 internal constant W2 = keccak256("holder wallet 2");
    bytes32 internal constant SINK = keccak256("delegate sink");

    MockRome internal helper = MockRome(HELPER_PROGRAM);
    MockRome internal cpi = MockRome(CPI_PROGRAM);
    MockMirrorBridge internal bridge;
    SolanaIssuanceGateway internal g;
    address internal owner;

    function setUp() public {
        address code = address(new MockRome());
        vm.etch(HELPER_PROGRAM, code.code);
        vm.etch(CPI_PROGRAM, code.code);
        vm.etch(SYSTEM_PROGRAM_PRECOMPILE, code.code);
        bridge = new MockMirrorBridge();
        g = new SolanaIssuanceGateway(address(bridge), ETH, OWNER_KEY);
        owner = g.OWNER();
    }

    function _assert(bool ok, string memory why) internal pure {
        require(ok, why);
    }

    /// @dev Receiver set, mint set (classic SPL, 6 decimals, no extension), H1 approved.
    function _ready() internal {
        helper.setMint(CLASSIC, 6, 0, 0, 0);
        vm.prank(owner);
        g.setReceiver(CTRL);
        vm.prank(owner);
        g.useMint(MINT);
        vm.prank(owner);
        g.setApproved(H1, true);
        _fundBoth();
    }

    /// @dev The issuer's account and the escrow each hold plenty, so the unit tests' locks and releases never meet a short source (the balance tests set their own).
    function _fundBoth() internal {
        cpi.fund(g.issuerAta(), 10 ** 15);
        cpi.fund(g.escrow(), 10 ** 15);
    }

    function _ret(bytes32 wallet, uint64 amount, uint64 nonce) internal returns (bool ok, bytes memory ret) {
        vm.prank(address(bridge));
        (ok, ret) = address(g).call(abi.encodeCall(g.onMessageReceived, (CTRL, ETH, abi.encode(wallet, amount, nonce))));
    }

    function _sel(bytes memory ret) internal pure returns (bytes4) {
        return ret.length >= 4 ? bytes4(ret) : bytes4(0);
    }

    function _useMintRefused(bytes32 program, bytes32 hook, uint16 fee, uint32 ext, bytes memory err) internal {
        helper.setMint(program, 9, hook, fee, ext);
        vm.prank(owner);
        vm.expectRevert(err);
        g.useMint(MINT);
    }

    // ---- owner and setup ----

    function test_OwnerIsTheRomeAddressOfTheKeyAndTheDeployerHoldsNothingWhenDeployedThroughTheRomeCreate2Deployer() public view {
        _assert(owner == address(uint160(uint256(keccak256(abi.encodePacked(OWNER_KEY))))), "owner = keccak(key)[12..32]");
        _assert(owner != address(this), "deployer is not owner (the test deploys with CREATE; the no-power claim holds for the Rome CREATE2 deployer, see the Gateway NatSpec)");
        _assert(g.OWNER_KEY() == OWNER_KEY, "key stored");
    }

    function test_EveryOwnerCallRefusesAnyoneElseIncludingTheDeployer() public {
        _ready();
        bytes4 n = SolanaIssuanceGateway.NotOwner.selector;
        vm.expectRevert(n);
        g.setReceiver(CTRL);
        vm.expectRevert(n);
        g.useMint(MINT);
        vm.expectRevert(n);
        g.setApproved(H2, true);
        vm.expectRevert(n);
        g.issue(H1, 1, "", true);
        vm.expectRevert(n);
        g.reissue(H1, 1, "", true);
        vm.expectRevert(n);
        g.control(7, H1, 0);
        vm.prank(address(0xBAD));
        vm.expectRevert(n);
        g.issue(H1, 1, "", true);
        _assert(bridge.sends() == 0 && helper.transfers() == 0, "nothing sent, nothing locked");
    }

    function test_ReceiverIsSetOnce() public {
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.NoReceiver.selector);
        g.setReceiver(address(0)); // zero would leave it settable again: refused
        vm.prank(owner);
        g.setReceiver(CTRL);
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.ReceiverAlreadySet.selector);
        g.setReceiver(address(1));
    }

    // ---- useMint ----

    function test_UseMintCreatesTheEscrowAndStoresTheDerivedAccounts() public {
        _ready();
        _assert(g.mint() == MINT && g.splProgram() == CLASSIC && g.decimals() == 6, "mint facts");
        _assert(helper.creates() == 1 && helper.createUser(0) == bytes32(uint256(uint160(address(g)))) && helper.createMint(0) == MINT, "escrow created for the Gateway");
        bytes32 escrow = helper.ata(address(g), MINT);
        _assert(g.escrow() == escrow, "escrow = Helper.ata(gateway, mint)");
        _assert(g.issuerAta() == g.ata(OWNER_KEY) && g.issuerAta() != bytes32(0), "issuer account derived and stored");
    }

    function test_UseMintAcceptsToken2022WithAllowedExtensionsAndTheBitsAreTheListedOnes() public {
        helper.setMint(T22, 9, 0, 0, uint32(1 << 18)); // a metadata pointer
        vm.prank(owner);
        g.useMint(MINT);
        _assert(g.splProgram() == T22 && g.decimals() == 9, "Token-2022 set");
        uint32[15] memory ok = [uint32(1), 3, 4, 6, 12, 14, 16, 18, 19, 20, 21, 22, 23, 26, 28];
        uint32 mask;
        for (uint256 i = 0; i < ok.length; i++) mask |= uint32(1) << ok[i];
        _assert(g.ALLOWED_EXTENSIONS() == mask && mask == 0x14FD505A, "the allow-list is exactly the documented bits");
        _assert(mask & (uint32(1) << 24) == 0, "bit 24 (confidential mint and burn) is not on the list");
    }

    /// The shape of an institutional mint (Default Account State, permanent delegate, Pausable; bits 6, 12, 26) is accepted.
    function test_UseMintAcceptsTheInstitutionalShapeDefaultAccountStatePermanentDelegatePausable() public {
        helper.setMint(T22, 6, 0, 0, 0x4001040);
        vm.prank(owner);
        g.useMint(MINT);
        _assert(g.mint() == MINT && g.splProgram() == T22 && g.decimals() == 6 && g.escrow() != bytes32(0), "mint set, escrow created");
    }

    function test_UseMintRefusesConfidentialMintAndBurnBecauseNoPublicBalanceCanExist() public {
        _useMintRefused(T22, 0, 0, uint32(1) << 24, abi.encodeWithSelector(SolanaIssuanceGateway.ExtensionRefused.selector, uint32(1) << 24));
        _useMintRefused(T22, 0, 0, 0x4001040 | (uint32(1) << 24), abi.encodeWithSelector(SolanaIssuanceGateway.ExtensionRefused.selector, uint32(1) << 24));
        _assert(g.mint() == bytes32(0) && helper.creates() == 0, "nothing set, no escrow");
    }

    function test_UseMintFailsClosedOnAnyBitNotListed() public {
        uint32[5] memory unlisted = [uint32(0), 2, 5, 7, 29]; // account-only types, and a type added later
        for (uint256 i = 0; i < unlisted.length; i++) {
            _useMintRefused(T22, 0, 0, uint32(1) << unlisted[i], abi.encodeWithSelector(SolanaIssuanceGateway.ExtensionRefused.selector, uint32(1) << unlisted[i]));
        }
    }

    function test_UseMintRefusesNonTransferableInterestBearingAndScaledUiAmountByName() public {
        uint32[3] memory refused = [uint32(9), 10, 25]; // non-transferable, interest-bearing, scaled UI amount
        for (uint256 i = 0; i < refused.length; i++) {
            _useMintRefused(T22, 0, 0, uint32(1) << refused[i], abi.encodeWithSelector(SolanaIssuanceGateway.ExtensionRefused.selector, uint32(1) << refused[i]));
        }
        _assert(g.mint() == bytes32(0) && helper.creates() == 0, "nothing set, no escrow");
    }

    function test_UseMintRefusesAnArmedHookAndAnArmedFee() public {
        _useMintRefused(T22, bytes32(uint256(1)), 0, 0, abi.encodeWithSelector(SolanaIssuanceGateway.HookArmed.selector));
        _useMintRefused(T22, 0, 25, uint32(1 << 1), abi.encodeWithSelector(SolanaIssuanceGateway.FeeArmed.selector));
        _assert(g.mint() == bytes32(0) && helper.creates() == 0, "nothing set, no escrow");
    }

    function test_UnarmedFeeAndHookExtensionsAreAccepted() public {
        helper.setMint(T22, 6, 0, 0, uint32((1 << 1) | (1 << 14) | (1 << 12) | (1 << 26)));
        vm.prank(owner);
        g.useMint(MINT);
    }

    function test_MintIsSetOnce() public {
        _ready();
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.MintAlreadySet.selector);
        g.useMint(MINT);
    }

    // ---- issue: order and refusals ----

    function test_IssueLocksThenSendsAndTheMessageIsBuiltAsPublished() public {
        _ready();
        vm.prank(owner);
        g.issue(H1, 1_000_000, "invoice-1", true);
        _assert(helper.transfers() == 1, "one lock");
        _assert(helper.tSrc(0) == g.issuerAta() && helper.tTo(0) == g.escrow() && helper.tAmount(0) == 1_000_000 && helper.tMint(0) == MINT, "delegate transfer issuer account to escrow");
        _assert(helper.seq(helper.seqLen() - 1) == 0x766b362a, "the delegate form");
        _assert(bridge.sends() == 1 && bridge.transfersSeen(0) == 1, "the lock came before the message");
        _assert(bridge.networks(0) == ETH && bridge.tos(0) == CTRL && !bridge.forces(0), "to the Controller on Ethereum, no forced root update");
        _assert(keccak256(bridge.datas(0)) == keccak256(abi.encode(uint8(6), uint64(1_000_000), H1, bytes("invoice-1"), uint64(1))), "op 6, amount, holder, ref, nonce 1");
    }

    function test_IssueWithoutThawSendsOp5AndNoncesCount() public {
        _ready();
        vm.prank(owner);
        g.issue(H1, 5, "", false);
        vm.prank(owner);
        g.issue(H1, 6, "", true);
        vm.prank(owner);
        g.reissue(H1, 7, "", false);
        (uint8 op, uint64 amount,, , uint64 nonce) = abi.decode(bridge.datas(0), (uint8, uint64, address, bytes, uint64));
        _assert(op == 5 && amount == 5 && nonce == 1, "op 5, nonce 1");
        (op,,,, nonce) = abi.decode(bridge.datas(2), (uint8, uint64, address, bytes, uint64));
        _assert(op == 5 && nonce == 3 && g.sent() == 3, "nonce 3");
    }

    function test_IssueRefusesZeroHolderUnapprovedHolderLongReferenceNoMintNoReceiver() public {
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.NoMint.selector);
        g.issue(H1, 1, "", true);
        _ready();
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.ZeroHolder.selector);
        g.issue(address(0), 1, "", true);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SolanaIssuanceGateway.NotApproved.selector, H2));
        g.issue(H2, 1, "", true);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SolanaIssuanceGateway.ReferenceTooLong.selector, 33));
        g.issue(H1, 1, new bytes(33), true);
        vm.prank(owner);
        g.issue(H1, 1, new bytes(32), true); // 32 bytes is the cap and passes
        _assert(helper.transfers() == 1 && bridge.sends() == 1, "only the valid one locked and sent");
    }

    function test_WithoutAReceiverIssueReissueAndControlRefuseBeforeAnySolanaWrite() public {
        helper.setMint(CLASSIC, 6, 0, 0, 0);
        vm.prank(owner);
        g.useMint(MINT);
        vm.prank(owner);
        g.setApproved(H1, true);
        uint256 writes = helper.seqLen(); // the escrow's create_ata
        helper.setFail(true); // a lock that ran first would revert "allowance", not NoReceiver
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.NoReceiver.selector);
        g.issue(H1, 1, "", true);
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.NoReceiver.selector);
        g.reissue(H1, 1, "", true);
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.NoReceiver.selector);
        g.control(9, address(0), 0);
        _assert(helper.seqLen() == writes && helper.transfers() == 0 && g.sent() == 0, "the check is before the lock: no Solana write, no nonce");
    }

    function test_ARefusedLockRevertsTheWholeIssueAndNoNonceIsUsed() public {
        _ready();
        helper.setFail(true); // the delegate allowance is used up
        vm.prank(owner);
        vm.expectRevert("allowance");
        g.issue(H1, 1, "", true);
        _assert(g.sent() == 0 && bridge.sends() == 0, "no message, no nonce");
    }

    // ---- reissue and control ----

    function test_ReissueLocksNothingAndRefusesAnUnapprovedHolder() public {
        _ready();
        vm.prank(owner);
        g.reissue(H1, 400_000, "recovery", true);
        _assert(helper.transfers() == 0 && bridge.sends() == 1, "a message and no lock");
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SolanaIssuanceGateway.NotApproved.selector, H2));
        g.reissue(H2, 1, "", true);
    }

    function test_ControlSendsOps7To11AndRefusesOthers() public {
        _ready();
        for (uint8 op = 7; op <= 11; op++) {
            vm.prank(owner);
            g.control(op, H1, 400_000);
        }
        for (uint256 i = 0; i < 5; i++) {
            (uint8 op, uint64 amount, address h, bytes memory ref, uint64 nonce) = abi.decode(bridge.datas(i), (uint8, uint64, address, bytes, uint64));
            _assert(op == 7 + i && amount == 400_000 && h == H1 && ref.length == 0 && nonce == i + 1, "each op in order");
        }
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SolanaIssuanceGateway.UnknownControl.selector, 6));
        g.control(6, H1, 0);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SolanaIssuanceGateway.UnknownControl.selector, 12));
        g.control(12, H1, 0);
    }

    function test_ControlRefusesAZeroHolderForOps7_8_11ButNotForPauseAndResume() public {
        _ready();
        uint8[3] memory ops = [7, 8, 11];
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(owner);
            vm.expectRevert(SolanaIssuanceGateway.ZeroHolder.selector);
            g.control(ops[i], address(0), 0);
        }
        vm.prank(owner);
        g.control(9, address(0), 0);
        vm.prank(owner);
        g.control(10, address(0), 0);
        _assert(bridge.sends() == 2, "pause and resume sent");
    }

    function test_SetApprovedRefusesZero() public {
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.ZeroHolder.selector);
        g.setApproved(address(0), true);
    }

    // ---- the return: origin, exactly once, create then pay ----

    function test_ReturnAcceptsOnlyTheBridgeTheEthereumNetworkAndTheController() public {
        _ready();
        (bool ok, bytes memory ret) = address(g).call(abi.encodeCall(g.onMessageReceived, (CTRL, ETH, abi.encode(WALLET, uint64(1), uint64(1)))));
        _assert(!ok && _sel(ret) == SolanaIssuanceGateway.NotBridge.selector, "not the bridge");
        vm.prank(address(bridge));
        (ok, ret) = address(g).call(abi.encodeCall(g.onMessageReceived, (CTRL, 1, abi.encode(WALLET, uint64(1), uint64(1)))));
        _assert(!ok && _sel(ret) == SolanaIssuanceGateway.WrongOrigin.selector, "wrong network");
        vm.prank(address(bridge));
        (ok, ret) = address(g).call(abi.encodeCall(g.onMessageReceived, (address(0xBAD), ETH, abi.encode(WALLET, uint64(1), uint64(1)))));
        _assert(!ok && _sel(ret) == SolanaIssuanceGateway.WrongOrigin.selector, "wrong origin");
        _assert(helper.transfers() == 0, "nothing paid");
    }

    function test_ReturnBeforeTheReceiverIsSetIsRefused() public {
        vm.prank(address(bridge));
        (bool ok, bytes memory ret) = address(g).call(abi.encodeCall(g.onMessageReceived, (address(0), ETH, abi.encode(WALLET, uint64(1), uint64(1)))));
        _assert(!ok && _sel(ret) == SolanaIssuanceGateway.WrongOrigin.selector, "no receiver, no return");
    }

    function test_ReturnCreatesTheWalletsAccountThenPaysFromTheEscrow() public {
        _ready();
        (bool ok,) = _ret(WALLET, 250_000, 1);
        _assert(ok, "release");
        _assert(helper.seqLen() == 3, "create escrow, create wallet account, pay");
        _assert(helper.seq(1) == helper.create_ata_for_key.selector && helper.seq(2) == 0xb6977879, "the account is created before it is paid");
        _assert(helper.createUser(1) == WALLET && helper.createMint(1) == MINT, "wallet account of the mint");
        _assert(helper.tTo(0) == g.ata(WALLET) && helper.tAmount(0) == 250_000 && helper.tMint(0) == MINT && helper.tSrc(0) == bytes32(0), "paid from the escrow into the wallet's token account");
    }

    function test_ReturnIsOncePerNonceAndTheBitmapSurvivesAcrossWords() public {
        _ready();
        (bool ok,) = _ret(WALLET, 1, 1);
        _assert(ok && g.processed(1), "first release");
        bytes memory ret;
        (ok, ret) = _ret(WALLET, 1, 1);
        _assert(!ok && _sel(ret) == SolanaIssuanceGateway.AlreadyProcessed.selector, "a replay is refused");
        (ok,) = _ret(WALLET, 1, 300);
        _assert(ok && g.processed(300) && !g.processed(299), "another word of the bitmap");
        _assert(helper.transfers() == 2, "two payments only");
    }

    /// Rule 6 (read after create): on chain `account_data_at` of an account that was never created fails OutOfRange. The mock reverts the same way, so
    /// the return succeeds only when create_ata_for_key runs before the state read, and the read before the payment.
    function test_ReturnToANewWalletSucceedsOnlyBecauseTheCreateComesBeforeTheReadAndThePayment() public {
        _ready();
        _assert(!cpi.created(g.ata(WALLET)), "the wallet has no token account yet");
        (bool ok,) = _ret(WALLET, 250_000, 1);
        _assert(ok && cpi.created(g.ata(WALLET)), "released into the account the call itself created");
        _assert(helper.seq(1) == helper.create_ata_for_key.selector && helper.seq(2) == 0xb6977879, "create, then pay");
        helper.setSkipCreate(true); // a create that leaves no account behind: the read fails as on chain, the claim reverts, nothing is consumed
        bytes32 other = keccak256("another wallet");
        bytes memory ret;
        (ok, ret) = _ret(other, 5, 2);
        _assert(!ok && !g.processed(2) && helper.transfers() == 1, "no account, no read, no payment");
        _assert(keccak256(ret) == keccak256(abi.encodeWithSignature("Error(string)", "OutOfRange")), "the read of a missing account fails OutOfRange");
    }

    function test_ReturnToAnExistingUnfrozenAccountPaysAndAFrozenOneIsOwedBecauseTheReadSeesTheState() public {
        _ready();
        cpi.setState(g.ata(WALLET), 1); // an existing, initialized account
        (bool ok,) = _ret(WALLET, 7, 1);
        _assert(ok && g.owed(WALLET) == 0 && helper.transfers() == 1, "paid");
        cpi.setState(g.ata(WALLET), 2);
        (ok,) = _ret(WALLET, 7, 2);
        _assert(ok && g.owed(WALLET) == 7 && helper.transfers() == 1, "frozen: owed");
    }

    function test_WithdrawOwedCreatesTheAccountBeforePaying() public {
        _ready();
        cpi.setState(g.ata(WALLET), 2);
        _ret(WALLET, 250_000, 1);
        cpi.close(g.ata(WALLET)); // the account is gone (closed after a thaw)
        helper.setSkipCreate(true);
        vm.expectRevert("destination account missing");
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 250_000, "the failed pay keeps the debt");
        helper.setSkipCreate(false);
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 0 && helper.transfers() == 1 && cpi.created(g.ata(WALLET)), "created, then paid");
        _assert(helper.seq(helper.seqLen() - 2) == helper.create_ata_for_key.selector && helper.seq(helper.seqLen() - 1) == 0xb6977879, "create comes right before the payment");
    }

    function test_AFrozenAccountIsRecordedAsOwedAndNotPaid() public {
        _ready();
        cpi.setState(g.ata(WALLET), 2);
        (bool ok,) = _ret(WALLET, 250_000, 1);
        _assert(ok, "the claim does not revert");
        _assert(g.owed(WALLET) == 250_000 && helper.transfers() == 0, "owed, not paid");
        (ok,) = _ret(WALLET, 5, 2);
        _assert(ok && g.owed(WALLET) == 250_005, "owed adds up");
    }

    function test_WithdrawOwedPaysOnlyIntoTheWalletsOwnAccountForAnyCallerAndStaysOwedWhileFrozen() public {
        _ready();
        cpi.setState(g.ata(WALLET), 2);
        _ret(WALLET, 250_000, 1);
        vm.prank(address(0xBAD));
        vm.expectRevert("frozen");
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 250_000, "the revert keeps the debt");
        cpi.setState(g.ata(WALLET), 1); // the issuer unfroze the account
        vm.prank(address(0xBAD));
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 0 && helper.transfers() == 1, "paid once");
        _assert(helper.tTo(0) == g.ata(WALLET) && helper.tAmount(0) == 250_000, "into the wallet's own account, whoever called");
        _assert(helper.seq(helper.seqLen() - 2) == helper.create_ata_for_key.selector, "the account is created first");
        vm.expectRevert(SolanaIssuanceGateway.NothingOwed.selector);
        g.withdrawOwed(WALLET);
    }

    function test_ViewsSignerAndAta() public {
        _ready();
        _assert(g.signer() == helper.pda(address(g)), "signer is the Helper PDA");
        _assert(g.ata(WALLET) != g.ata(OWNER_KEY), "different owners, different accounts");
    }

    // ---- institutional mints (Default Account State = Frozen, freeze authority, permanent delegate, Pausable) ----

    /// @dev A Token-2022 mint whose new accounts are born frozen. The escrow is born frozen at useMint; the issuer's own account is frozen until its freeze authority thaws it.
    function _ready_E() internal {
        helper.setMint(T22, 6, 0, 0, 0x4001040);
        helper.setDefaultFrozen(true);
        vm.prank(owner);
        g.setReceiver(CTRL);
        vm.prank(owner);
        g.useMint(MINT);
        vm.prank(owner);
        g.setApproved(H1, true);
        _fundBoth();
    }

    function test_DefaultFrozen_TheEscrowIsBornFrozenAndItsStateByteReadsTwo() public {
        _ready_E();
        _assert(cpi.created(g.escrow()) && cpi.acctState(g.escrow()) == 2, "the escrow was created by useMint and is frozen (state byte 2)");
    }

    function test_DefaultFrozen_ABornFrozenEscrowRefusesTheLockAndNoNonceIsUsedThenTheIssuePassesAfterTheThaw() public {
        _ready_E();
        cpi.setState(g.issuerAta(), 1); // the issuer's freeze authority thawed the issuer's own account
        vm.prank(owner);
        vm.expectRevert("frozen");
        g.issue(H1, 1, "", true);
        _assert(g.sent() == 0 && bridge.sends() == 0 && helper.transfers() == 0, "no lock, no message, no nonce");
        cpi.setState(g.escrow(), 1); // the one-time setup thaw of the escrow
        vm.prank(owner);
        g.issue(H1, 1, "", true);
        _assert(g.sent() == 1 && bridge.sends() == 1 && helper.transfers() == 1, "locked and sent after the thaw");
    }

    function test_DefaultFrozen_AFrozenIssuerAccountRefusesTheLockFirst() public {
        _ready_E();
        cpi.setState(g.issuerAta(), 2);
        cpi.setState(g.escrow(), 1);
        vm.prank(owner);
        vm.expectRevert("source frozen");
        g.issue(H1, 1, "", true);
        _assert(g.sent() == 0 && bridge.sends() == 0 && helper.transfers() == 0, "no lock, no message, no nonce");
    }

    function test_DefaultFrozen_APausedMintRefusesTheLock() public {
        _ready_E();
        cpi.setState(g.issuerAta(), 1);
        cpi.setState(g.escrow(), 1);
        helper.setPaused(true);
        vm.prank(owner);
        vm.expectRevert("paused");
        g.issue(H1, 1, "", true);
        _assert(g.sent() == 0 && bridge.sends() == 0, "no message, no nonce");
    }

    function test_DefaultFrozen_AReleaseToANewHoldersAccountBornFrozenIsOwedAndWithdrawOwedRevertsUntilTheThaw() public {
        _ready_E();
        cpi.setState(g.escrow(), 1);
        (bool ok,) = _ret(WALLET, 250_000, 1);
        _assert(ok, "the claim does not revert");
        _assert(cpi.created(g.ata(WALLET)) && cpi.acctState(g.ata(WALLET)) == 2, "the account was created by the claim and is born frozen");
        _assert(g.owed(WALLET) == 250_000 && helper.transfers() == 0, "owed, not paid");
        vm.expectRevert("frozen");
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 250_000 && helper.transfers() == 0, "the revert keeps the debt");
        cpi.setState(g.ata(WALLET), 1); // the issuer approves the holder: thaw
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 0 && helper.transfers() == 1 && helper.tAmount(0) == 250_000, "paid after the thaw");
    }

    /// @dev What this tests is the Gateway's use of the create: an existing, thawed account is paid. That the real create never resets an existing account to frozen is a Rome and Token-2022 fact the mock only models (birth is idempotent); a live run is the way to see it.
    function test_DefaultFrozen_AnExistingThawedAccountIsPaidTheMockModelsTheIdempotentCreate() public {
        _ready_E();
        cpi.setState(g.escrow(), 1);
        cpi.setState(g.ata(WALLET), 1); // an approved holder: the account exists and is thawed
        (bool ok,) = _ret(WALLET, 7, 1);
        _assert(ok && g.owed(WALLET) == 0 && helper.transfers() == 1 && cpi.acctState(g.ata(WALLET)) == 1, "the idempotent create left the thawed account alone: paid");
    }

    function test_DefaultFrozen_AFrozenEscrowMakesTheReleaseRevertAndTheNonceIsUnused() public {
        _ready_E();
        // the escrow stays frozen (never thawed, or the freeze authority froze it again); the holder's account exists and is thawed
        cpi.setState(g.ata(WALLET), 1);
        bytes memory ret;
        bool ok;
        (ok, ret) = _ret(WALLET, 5, 1);
        _assert(!ok && !g.processed(1), "the claim reverts and the nonce is not used: it stays claimable");
        _assert(keccak256(ret) == keccak256(abi.encodeWithSignature("Error(string)", "source frozen")), "the source is the frozen escrow");
        _assert(g.owed(WALLET) == 0 && helper.transfers() == 0, "nothing owed, nothing paid");
        cpi.setState(g.escrow(), 1);
        (ok,) = _ret(WALLET, 5, 1);
        _assert(ok && g.processed(1) && helper.transfers() == 1, "claimable again after the thaw");
    }

    function test_DefaultFrozen_APausedMintRevertsTheReleaseToAThawedAccountAndItStaysClaimable() public {
        _ready_E();
        cpi.setState(g.escrow(), 1);
        cpi.setState(g.ata(WALLET), 1);
        helper.setPaused(true);
        (bool ok, bytes memory ret) = _ret(WALLET, 5, 1);
        _assert(!ok && !g.processed(1) && keccak256(ret) == keccak256(abi.encodeWithSignature("Error(string)", "paused")), "revert, nonce unused");
        helper.setPaused(false);
        (ok,) = _ret(WALLET, 5, 1);
        _assert(ok && g.processed(1) && helper.transfers() == 1, "paid after the resume");
    }

    function test_DefaultFrozen_AReleaseToAFrozenAccountIsStillRecordedOwedDuringAPause() public {
        _ready_E();
        cpi.setState(g.escrow(), 1);
        cpi.setState(g.ata(WALLET), 2);
        helper.setPaused(true);
        (bool ok,) = _ret(WALLET, 9, 1);
        _assert(ok && g.owed(WALLET) == 9 && helper.transfers() == 0, "owed: the frozen account is read first and no transfer is tried");
    }

    function test_DefaultFrozen_WithdrawOwedRevertsDuringAPauseAndTheDebtStays() public {
        _ready_E();
        cpi.setState(g.escrow(), 1);
        (bool ok,) = _ret(WALLET, 250_000, 1); // new account born frozen: owed
        _assert(ok && g.owed(WALLET) == 250_000, "owed");
        cpi.setState(g.ata(WALLET), 1); // thawed
        helper.setPaused(true);
        vm.expectRevert("paused");
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 250_000 && helper.transfers() == 0, "the revert keeps the debt");
        helper.setPaused(false);
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 0 && helper.transfers() == 1, "paid after the resume");
    }

    // ---- fail-closed and failure paths ----

    function test_AFailingBridgeSendAfterTheLockRevertsTheWholeIssue() public {
        _ready();
        bridge.setFailSend(true);
        vm.prank(owner);
        vm.expectRevert("bridge send failed");
        g.issue(H1, 1, "", true);
        _assert(g.sent() == 0 && helper.transfers() == 0, "the lock is rolled back with the failed send: no nonce used");
    }

    /// The mint facts are saved at useMint and never read again; a mint closed and made again with other facts is not re-checked. A property to know, stated in the how-to.
    function test_MintFactsAreSavedOnceAndNotReReadWhenTheMintLaterChanges() public {
        _ready();
        helper.setMint(T22, 9, 0, 0, uint32(1) << 24); // the mint at this address is now another one
        _assert(g.decimals() == 6 && g.splProgram() == CLASSIC, "the saved facts stay");
        vm.prank(owner);
        vm.expectRevert(SolanaIssuanceGateway.MintAlreadySet.selector);
        g.useMint(MINT);
    }

    function test_TheNonceBitmapHoldsAtTheWordEdges() public {
        _ready();
        uint64[8] memory ns = [uint64(255), 256, 511, 512, 1, 2, 1023, 1024];
        for (uint256 i = 0; i < ns.length; i++) {
            (bool ok,) = _ret(WALLET, 1, ns[i]);
            _assert(ok && g.processed(ns[i]), "released and marked");
        }
        for (uint256 i = 0; i < ns.length; i++) {
            (bool ok, bytes memory ret) = _ret(WALLET, 1, ns[i]);
            _assert(!ok && _sel(ret) == SolanaIssuanceGateway.AlreadyProcessed.selector, "a replay is refused");
        }
        _assert(!g.processed(254) && !g.processed(257) && !g.processed(510) && !g.processed(513), "the neighbours stay unused");
    }

    // ---- constructor identities ----

    function test_ConstructorRefusesAZeroBridgeAndAZeroOwnerKey() public {
        address b = address(bridge);
        vm.expectRevert(SolanaIssuanceGateway.ZeroAddress.selector);
        new SolanaIssuanceGateway(address(0), ETH, OWNER_KEY);
        vm.expectRevert(SolanaIssuanceGateway.ZeroKey.selector);
        new SolanaIssuanceGateway(b, ETH, bytes32(0));
        new SolanaIssuanceGateway(address(bridge), 0, OWNER_KEY); // network 0 is Ethereum and stays valid
    }

    /// @dev A default-frozen mint with nothing funded: the escrow is born frozen and stays frozen until a test thaws it.
    function _readyDefaultFrozenUnfunded() internal {
        helper.setMint(T22, 6, 0, 0, 0x4001040);
        helper.setDefaultFrozen(true);
        vm.prank(owner);
        g.setReceiver(CTRL);
        vm.prank(owner);
        g.useMint(MINT);
        vm.prank(owner);
        g.setApproved(H1, true);
    }

    /// A release to a frozen or born-frozen account is recorded owed while the escrow is frozen; withdrawOwed reverts on the frozen escrow after the wallet is thawed.
    function test_DefaultFrozen_OwedIsRecordedWithAFrozenEscrowAndWithdrawOwedWaitsForTheEscrowThaw() public {
        _readyDefaultFrozenUnfunded(); // the escrow is born frozen and stays frozen
        cpi.fund(g.escrow(), 1_000);
        (bool ok,) = _ret(WALLET, 300, 1); // born-frozen wallet account
        _assert(ok && g.owed(WALLET) == 300 && g.processed(1) && helper.transfers() == 0, "owed with a frozen escrow (born-frozen wallet)");
        cpi.setState(g.ata(W2), 2); // an existing frozen wallet account
        (ok,) = _ret(W2, 200, 2);
        _assert(ok && g.owed(W2) == 200 && g.processed(2) && helper.transfers() == 0, "owed with a frozen escrow (frozen wallet)");
        cpi.setState(g.ata(WALLET), 1); // the wallet is thawed, the escrow is not
        (bool w, bytes memory ret) = address(g).call(abi.encodeCall(g.withdrawOwed, (WALLET)));
        _assert(!w && keccak256(ret) == keccak256(abi.encodeWithSignature("Error(string)", "source frozen")), "withdrawOwed reverts on the frozen escrow");
        _assert(g.owed(WALLET) == 300 && helper.transfers() == 0, "the debt stays");
        cpi.setState(g.escrow(), 1);
        g.withdrawOwed(WALLET);
        _assert(g.owed(WALLET) == 0 && cpi.bal(g.ata(WALLET)) == 300 && cpi.bal(g.escrow()) == 700, "paid after the escrow thaw");
    }

    /// The token's permanent delegate takes from the escrow: a paying release and withdrawOwed revert for funds and wait; owed is still recorded; after a refill both pass.
    function test_DefaultFrozen_AShortEscrowAfterADelegateTake() public {
        _readyDefaultFrozenUnfunded();
        cpi.setState(g.escrow(), 1);
        cpi.fund(g.escrow(), 500);
        (bool ok,) = _ret(WALLET, 300, 1); // born frozen: owed 300
        _assert(ok && g.owed(WALLET) == 300, "owed");
        cpi.debit(g.escrow(), SINK, 450); // the delegate takes 450: the escrow holds 50
        bytes32 w3 = keccak256("holder wallet 3");
        cpi.setState(g.ata(w3), 2);
        (ok,) = _ret(w3, 100, 4); // a frozen destination needs no funds: recorded owed, whatever the escrow holds
        _assert(ok && g.processed(4) && g.owed(w3) == 100 && cpi.bal(g.escrow()) == 50, "a frozen-destination claim is recorded owed with a short escrow");
        cpi.setState(g.ata(W2), 1);
        bytes memory ret;
        (ok, ret) = _ret(W2, 100, 2); // must pay 100 from 50
        _assert(!ok && !g.processed(2) && keccak256(ret) == keccak256(abi.encodeWithSignature("Error(string)", "short source")), "a paying release reverts for funds, nonce unused");
        (ok,) = _ret(W2, 50, 3); // first come, first served: this one drains what the owed wallet is waiting for
        _assert(ok && cpi.bal(g.ata(W2)) == 50 && cpi.bal(g.escrow()) == 0, "a later, smaller release is paid out of the escrow the owed wallet waits on");
        cpi.setState(g.ata(WALLET), 1);
        (ok, ret) = address(g).call(abi.encodeCall(g.withdrawOwed, (WALLET)));
        _assert(!ok && keccak256(ret) == keccak256(abi.encodeWithSignature("Error(string)", "short source")) && g.owed(WALLET) == 300, "withdrawOwed reverts for funds and the debt stays");
        cpi.fund(g.escrow(), 400); // refill
        g.withdrawOwed(WALLET);
        (ok,) = _ret(W2, 100, 2);
        _assert(ok && g.owed(WALLET) == 0 && cpi.bal(g.ata(WALLET)) == 300 && cpi.bal(g.ata(W2)) == 150 && cpi.bal(g.escrow()) == 0, "all pass after the refill");
    }

    /// Reissue locks nothing and is not capped: with the escrow born frozen and never thawed, and nothing ever locked, a reissue still sends a mint message.
    function test_ReissueSendsWithABornFrozenEmptyEscrow() public {
        g = new SolanaIssuanceGateway(address(bridge), 7, OWNER_KEY); // a network that is not the default value
        _readyDefaultFrozenUnfunded();
        vm.prank(owner);
        g.reissue(H1, 1_000_000, "", true);
        _assert(g.sent() == 1 && bridge.sends() == 1 && cpi.bal(g.escrow()) == 0 && cpi.acctState(g.escrow()) == 2, "a mint message went out with an empty frozen escrow");
        _assert(bridge.networks(0) == 7 && bridge.tos(0) == CTRL, "sent to the Controller on the Gateway's Ethereum network");
        (uint8 op, uint64 amount, address holder, bytes memory ref, uint64 nonce) = abi.decode(bridge.datas(0), (uint8, uint64, address, bytes, uint64));
        _assert(op == 6 && holder == H1 && amount == 1_000_000 && ref.length == 0 && nonce == 1, "the message is a thaw-and-mint of the amount to the holder, number 1");
    }
}

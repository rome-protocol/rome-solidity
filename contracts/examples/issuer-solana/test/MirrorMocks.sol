// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ISystemProgram as ISystemProgramPrecompile, cpi_program_address as CPI_PROGRAM} from "../../../interface.sol";
import {ATA_PROGRAM} from "../MirrorInterfaces.sol";

/// One mock for the three Rome precompiles the Gateway calls (Helper, CPI reads, System): the same code is etched at each address. Config and the account states live in the CPI instance.
/// Accounts exist only once created, as on Solana: a read (`account_data_at`) or a credit (`transfer_spl`) of an account that was never created reverts, so a contract that reads before it creates fails here as it does on chain.
contract MockRome {
    bytes32 public program;
    uint8 public dec;
    bytes32 public hook;
    uint16 public fee;
    uint32 public ext;
    bool public failTransfer;
    mapping(bytes32 => uint8) public acctState; // 0 reads as 1 (initialized); 2 frozen
    mapping(bytes32 => bool) public created; // the accounts that exist
    bool public skipCreate; // create_ata and create_ata_for_key do nothing (a failed create)
    bool public defaultFrozen; // the mint's Default Account State is Frozen: a NEW account is born frozen (state 2); an existing one is never reset (the creates are idempotent)
    bool public paused; // the mint is paused (Pausable): every transfer fails
    mapping(bytes32 => uint256) public bal; // token balances per token account (set with fund); a transfer moves them and fails on a short source, as the token program does
    bytes4[] public seq; // every legacy write, in order
    bytes32[] public createUser; // create_ata user (as bytes32) or create_ata_for_key wallet
    bytes32[] public createMint;
    bytes32[] public tSrc; // the delegate transfer's source (0 for the own-account form)
    bytes32[] public tTo;
    uint64[] public tAmount;
    bytes32[] public tMint;

    function setMint(bytes32 p, uint8 d, bytes32 h, uint16 f, uint32 e) external {
        (program, dec, hook, fee, ext) = (p, d, h, f, e);
    }

    /// @dev Presets an existing account (a frozen one with 2).
    function setState(bytes32 acct, uint8 s) external {
        acctState[acct] = s;
        created[acct] = true;
    }

    /// @dev Credits an account with tokens (the test's stand-in for the issuer's holding: a mint to its account).
    function fund(bytes32 acct, uint256 amount) external {
        bal[acct] += amount;
    }

    function markCreated(bytes32 acct) external {
        created[acct] = true;
    }

    /// @dev Creates an account in `st` only when it does not exist yet (0 reads as initialized); an existing account keeps its state.
    function birth(bytes32 acct, uint8 st) external {
        if (created[acct]) return;
        created[acct] = true;
        acctState[acct] = st;
    }

    /// @dev Removes an account, as if it had never been created.
    function close(bytes32 acct) external {
        created[acct] = false;
        acctState[acct] = 0;
    }

    function setSkipCreate(bool f) external {
        skipCreate = f;
    }

    function setFail(bool f) external {
        failTransfer = f;
    }

    function setDefaultFrozen(bool f) external {
        defaultFrozen = f;
    }

    function setPaused(bool f) external {
        paused = f;
    }

    function transfers() external view returns (uint256) {
        return tTo.length;
    }

    function creates() external view returns (uint256) {
        return createUser.length;
    }

    function seqLen() external view returns (uint256) {
        return seq.length;
    }

    function pda(address a) external pure returns (bytes32) {
        return keccak256(abi.encodePacked("pda", a));
    }

    function ata(address u, bytes32 m) external pure returns (bytes32) {
        return keccak256(abi.encodePacked("ata", u, m));
    }

    function mint_info(bytes32) external view returns (bytes32, uint8, bytes32, uint16, uint32) {
        return (program, dec, hook, fee, ext);
    }

    function create_ata(address u, bytes32 m) external {
        seq.push(this.create_ata.selector);
        if (!skipCreate) MockRome(CPI_PROGRAM).birth(keccak256(abi.encodePacked("ata", u, m)), defaultFrozen ? 2 : 0);
        createUser.push(bytes32(uint256(uint160(u))));
        createMint.push(m);
    }

    function create_ata_for_key(bytes32 w, bytes32 m) external {
        seq.push(this.create_ata_for_key.selector);
        if (!skipCreate) MockRome(CPI_PROGRAM).birth(keccak256(abi.encodePacked(ATA_PROGRAM, w, program, m)), defaultFrozen ? 2 : 0); // the derivation find_program_address gives for (wallet, token program, mint)
        createUser.push(w);
        createMint.push(m);
    }

    /// The delegate form. The mock checks the destination exists, the source frozen, the mint paused, the allowance and the destination frozen, and the balance last; Token-2022 checks the balance right after the source state.
    function transfer_spl(bytes32 src, bytes32 to, uint64 amount, bytes32 m) external {
        require(MockRome(CPI_PROGRAM).created(to), "destination account missing");
        require(MockRome(CPI_PROGRAM).acctState(src) != 2, "source frozen");
        require(!paused, "paused");
        require(!failTransfer, "allowance");
        require(MockRome(CPI_PROGRAM).acctState(to) != 2, "frozen");
        _move(src, to, amount);
        seq.push(0x766b362a);
        _record(src, to, amount, m);
    }

    /// The own-account form: the caller's own account is the source (the Gateway's escrow, `ata(caller, mint)`).
    function transfer_spl(bytes32 to, uint64 amount, bytes32 m) external {
        require(MockRome(CPI_PROGRAM).created(to), "destination account missing");
        require(MockRome(CPI_PROGRAM).acctState(keccak256(abi.encodePacked("ata", msg.sender, m))) != 2, "source frozen");
        require(!paused, "paused");
        require(MockRome(CPI_PROGRAM).acctState(to) != 2, "frozen");
        _move(keccak256(abi.encodePacked("ata", msg.sender, m)), to, amount);
        seq.push(0xb6977879);
        _record(bytes32(0), to, amount, m);
    }

    function _move(bytes32 src, bytes32 to, uint64 amount) private {
        MockRome cpi = MockRome(CPI_PROGRAM); // the balances live in the CPI instance, like the account states
        require(cpi.bal(src) >= amount, "short source");
        cpi.debit(src, to, amount);
    }

    /// @dev Called by the Helper instance on the CPI instance, where the balances live.
    function debit(bytes32 src, bytes32 to, uint64 amount) external {
        bal[src] -= amount;
        bal[to] += amount;
    }

    function _record(bytes32 src, bytes32 to, uint64 amount, bytes32 m) private {
        tSrc.push(src);
        tTo.push(to);
        tAmount.push(amount);
        tMint.push(m);
    }

    function account_data_at(bytes32 a, uint16 off, uint16 len) external view returns (bytes memory b) {
        require(created[a], "OutOfRange"); // a missing account has no data to read
        require(off == 108 && len == 1, "range");
        b = new bytes(1);
        b[0] = bytes1(acctState[a] == 0 ? 1 : acctState[a]);
    }

    function find_program_address(bytes32 p, ISystemProgramPrecompile.Seed[] memory seeds) external pure returns (bytes32, uint8) {
        bytes memory acc = abi.encodePacked(p);
        for (uint256 i = 0; i < seeds.length; i++) {
            acc = abi.encodePacked(acc, seeds[i].item);
        }
        return (keccak256(acc), 255);
    }
}

/// The bridge as the contracts see it: every message, and the Helper's transfer count at the moment of each one.
contract MockMirrorBridge {
    uint32[] public networks;
    address[] public tos;
    bool[] public forces;
    bytes[] public datas;
    uint256[] public transfersSeen;
    bool public failSend; // the bridge refuses the message (a failing send after a lock or a burn)

    function setFailSend(bool f) external {
        failSend = f;
    }

    function bridgeMessage(uint32 n, address to, bool force, bytes calldata data) external payable {
        require(!failSend, "bridge send failed");
        networks.push(n);
        tos.push(to);
        forces.push(force);
        datas.push(data);
        address helper = 0xff00000000000000000000000000000000000009;
        transfersSeen.push(helper.code.length == 0 ? 0 : MockRome(helper).transfers());
    }

    function sends() external view returns (uint256) {
        return datas.length;
    }
}

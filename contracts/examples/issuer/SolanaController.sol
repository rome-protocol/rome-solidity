// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IBridge} from "./IBridge.sol";
import {
    ICrossProgramInvocation as ICpi,
    IHelperProgram,
    ISystemProgram,
    cpi_program_address as CPI_PROGRAM,
    helper_program_address as HELPER_PROGRAM,
    system_program_address as SYSTEM_PROGRAM_PRECOMPILE
} from "../../interface.sol";

/// @title SolanaController
/// @notice An issuer's controller on Rome. It holds every Solana authority of one Token-2022 mint (mint, freeze, pause, permanent delegate) as its PDA
/// (`HelperProgram.pda(address(this))`) and obeys exactly one origin: the issuer's Issuance Gateway on the source chain, through the bridge. The message `data` is
/// `abi.encode(uint8 op, uint64 amount, bytes32 other, bytes ref, uint64 nonce)`; `other` is the holder's Solana owner key, `ref` is at most 32 bytes, `nonce` is the gateway's own per-message number:
///   5  `OP_MINT_TO`:      create the holder's associated token account (idempotent), then `MintTo` `amount` (the account must already be thawed).
///   6  `OP_THAW_MINT_TO`: as 5, with `ThawAccount` between the creation and the mint (the mint's default account state is Frozen, so a new account is born frozen).
///   7  `OP_FREEZE`:       `FreezeAccount` on the holder's account.
///   8  `OP_THAW`:         `ThawAccount` on the holder's account.
///   9  `OP_PAUSE`:        Token-2022 Pausable `Pause` on the mint, signed by the PDA as pause authority.
///   10 `OP_RESUME`:       Token-2022 Pausable `Resume`.
///   11 `OP_RECOVER`:      `ThawAccount`, `Burn` `amount` by the PDA as permanent delegate, `FreezeAccount`, all in one claim (the account is frozen when the op starts: Token-2022 refuses to thaw one that is not).
/// Exactly once: each nonce is recorded in a bitmap (one word per 256 nonces) and a repeat reverts.
/// In order: ops 6, 7, 8, 11 keep the last nonce applied per holder and ops 9, 10 one for the token; a message with an older nonce than the last applied for its target reverts `StaleMessage`.
/// A message the issuer sent earlier, claimed later, can therefore never undo a newer freeze, thaw, pause or recovery. Op 5 adds supply only and is not ordered.
/// The newest message for a target wins: claiming it first voids the older unclaimed ones (a thaw claimed first voids a pending recover; a voided thaw + mint leaves its lock as surplus the issuer must reissue).
/// To cancel a stuck thaw + mint to a NEW holder: the holder's token account is created (anyone can create it; it is born frozen, so a freeze could not void anything), then an op 8 thaw with a newer nonce voids the stuck message,
/// then reissue with `thaw = false` (after the thaw the account is no longer frozen, so a thaw reissue would fail). The issuer checks `processed(n) == false && lastApplied[holder] > n` first;
/// until then the holder could empty and close its account and claim the stuck op 6 on a new (frozen) account. Op 5 is never voided: check `processed(n)` before any reissue and never route around a pending op 5 or op 6.
/// The mint is set once by `useMint`, which reads it from Solana and refuses unless it is owned by the token program, initialized, at this contract's decimals, at supply 0, with this PDA as mint authority and as freeze authority.
/// The extensions are not parsed here: the mint requirements the code cannot see (no foreign MintCloseAuthority, among others) are listed in the issuer how-to, and the issuer checks them before `useMint`.
/// `returnToEthereum` is the holder's way back: the caller is the Rome account of the holder's Solana wallet (`keccak256(key)[12..32]`), the controller burns from the holder's own token account as the
/// permanent delegate (no Approve, no second transaction) and sends a zero-value message to the gateway. It refuses a zero recipient and the gateway itself. Pause blocks every transfer, mint and burn, so a pause also blocks the recovery burn and the return.
/// The PDA pays account rent from lamports the owner credits with `fund`. Rent and sizes are read by the caller from Solana, never set here.
/// Deploy it through the Rome CREATE2 deployer: the owner is a constructor argument, so the address depends on the init code only and the constructor reads nothing else.
/// Unaudited example: adapt it to your token and review it before any real use.
contract SolanaController {
    /// @dev The associated token account program and the system program: public Solana program ids.
    bytes32 internal constant ATA_PROGRAM = 0x8c97258f4e2489f1bb3d1029148e0d830b5a1399daff1084048e7bd8dbe9f859;
    bytes32 internal constant SYSTEM_PROGRAM = bytes32(0);

    uint8 public constant OP_MINT_TO = 5;
    uint8 public constant OP_THAW_MINT_TO = 6;
    uint8 public constant OP_FREEZE = 7;
    uint8 public constant OP_THAW = 8;
    uint8 public constant OP_PAUSE = 9;
    uint8 public constant OP_RESUME = 10;
    uint8 public constant OP_RECOVER = 11;
    uint256 public constant MAX_REFERENCE = 32;

    address public immutable BRIDGE;
    uint32 public immutable ORIGIN_NETWORK;
    address public immutable ORIGIN_ADDRESS;
    address public immutable OWNER;
    /// @dev The token program of the mint: Token-2022.
    bytes32 public immutable TOKEN_PROGRAM;
    /// @dev The decimals the mint must have (the gateway scales the ERC-20 to them).
    uint8 public immutable MINT_DECIMALS;

    bytes32 public mint;
    /// @dev The number of the last return message sent to the origin (the nonce of the next one is this plus one).
    uint64 public returned;
    mapping(uint256 => uint256) private _used;
    /// @dev The last nonce applied per holder, for ops 6, 7, 8, 11.
    mapping(bytes32 => uint64) public lastApplied;
    /// @dev The last nonce applied for the token, for ops 9, 10.
    uint64 public lastPauseApplied;

    event MessageReceived(uint64 indexed nonce, uint8 op, uint64 amount);
    event Reference(uint64 indexed nonce, bytes ref);
    event Returned(uint64 indexed nonce, bytes32 indexed holder, address recipient, uint64 amount);
    event MintSet(bytes32 mint);

    error NotBridge();
    error NotOwner();
    error NotHolder();
    error ZeroOwner();
    error WrongOrigin();
    error UnknownOp(uint8 op);
    error NoMint();
    error ZeroAmount();
    error ZeroRecipient();
    error ReferenceTooLong(uint256 length);
    error AlreadyProcessed(uint64 nonce);
    error StaleMessage(uint64 nonce, uint64 lastApplied);
    error MintAlreadySet();
    error MintNotOwnedByTokenProgram();
    error MintNotInitialized();
    error MintDecimalsDiffer(uint8 got);
    error MintSupplyNotZero();
    error MintAuthorityNotPda();
    error MintFreezeAuthorityNotPda();
    error BadRecipient();
    error CpiUnavailable();
    error CpiFailed(bytes reason);

    constructor(address bridge, uint32 originNetwork, address originAddress, bytes32 tokenProgram, uint8 mintDecimals, address owner) {
        if (owner == address(0)) revert ZeroOwner();
        BRIDGE = bridge;
        ORIGIN_NETWORK = originNetwork;
        ORIGIN_ADDRESS = originAddress;
        OWNER = owner;
        TOKEN_PROGRAM = tokenProgram;
        MINT_DECIMALS = mintDecimals;
    }

    function onMessageReceived(address originAddress, uint32 originNetwork, bytes calldata data) external {
        if (msg.sender != BRIDGE) revert NotBridge();
        if (originNetwork != ORIGIN_NETWORK || originAddress != ORIGIN_ADDRESS) revert WrongOrigin();
        (uint8 op, uint64 amount, bytes32 other, bytes memory ref, uint64 nonce) =
            abi.decode(data, (uint8, uint64, bytes32, bytes, uint64));
        if (ref.length > MAX_REFERENCE) revert ReferenceTooLong(ref.length);
        _consume(nonce);
        _order(op, other, nonce);
        emit MessageReceived(nonce, op, amount);
        if (ref.length != 0) emit Reference(nonce, ref);
        if (op == OP_MINT_TO) {
            bytes32 self = signer();
            bytes32 dest = ata(other);
            _ata(other, dest, self);
            _mintTo(dest, amount, self);
        } else if (op == OP_THAW_MINT_TO) {
            bytes32 self = signer();
            bytes32 dest = ata(other);
            _ata(other, dest, self);
            _setFrozen(dest, false, self);
            _mintTo(dest, amount, self);
        } else if (op == OP_FREEZE) {
            _setFrozen(ata(other), true, signer());
        } else if (op == OP_THAW) {
            _setFrozen(ata(other), false, signer());
        } else if (op == OP_PAUSE) {
            _setPaused(true, signer());
        } else if (op == OP_RESUME) {
            _setPaused(false, signer());
        } else if (op == OP_RECOVER) {
            bytes32 self = signer();
            bytes32 account = ata(other);
            _setFrozen(account, false, self);
            _burn(account, amount, self);
            _setFrozen(account, true, self);
        } else {
            revert UnknownOp(op);
        }
    }

    /// @notice The holder's return: burns `amount` from the token account of the Solana wallet `holder`, then sends `(recipient, amount, nonce)` to the origin contract. The caller must be that wallet's Rome account.
    function returnToEthereum(bytes32 holder, uint64 amount, address recipient) external {
        if (msg.sender != address(uint160(uint256(keccak256(abi.encodePacked(holder)))))) revert NotHolder();
        if (amount == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroRecipient();
        if (recipient == ORIGIN_ADDRESS) revert BadRecipient();
        _burn(ata(holder), amount, signer());
        uint64 nonce = ++returned;
        emit Returned(nonce, holder, recipient, amount);
        IBridge(BRIDGE).bridgeMessage(ORIGIN_NETWORK, ORIGIN_ADDRESS, false, abi.encode(recipient, amount, nonce));
    }

    // ---- owner setup ----

    /// @notice Credits this contract's PDA with `lamports` (paid by the sender's gas), so it can pay the rent of the token accounts.
    function fund(uint64 lamports) external {
        if (msg.sender != OWNER) revert NotOwner();
        IHelperProgram(HELPER_PROGRAM).swap_gas_to_lamports(lamports);
    }

    /// @notice Sets the mint, once: a Token-2022 mint made elsewhere, read from Solana (see the contract note for what is checked).
    function useMint(bytes32 existing) external {
        if (msg.sender != OWNER) revert NotOwner();
        if (mint != bytes32(0)) revert MintAlreadySet();
        (, bytes32 program,,,, bytes memory d) = ICpi(CPI_PROGRAM).account_info(existing);
        if (program != TOKEN_PROGRAM) revert MintNotOwnedByTokenProgram();
        // SPL mint layout: authority option (tag u32 at 0, key at 4), supply u64 at 36, decimals at 44, initialized at 45, freeze option (tag u32 at 46, key at 50).
        if (d.length < 82 || d[45] != 0x01) revert MintNotInitialized();
        if (uint8(d[44]) != MINT_DECIMALS) revert MintDecimalsDiffer(uint8(d[44]));
        if (_u64(d, 36) != 0) revert MintSupplyNotZero();
        bytes32 self = signer();
        if (!_holds(d, 0, self)) revert MintAuthorityNotPda();
        if (!_holds(d, 46, self)) revert MintFreezeAuthorityNotPda();
        mint = existing;
        emit MintSet(existing);
    }

    // ---- views ----

    /// @notice This contract's Solana signer, the PDA every CPI is signed with.
    function signer() public view returns (bytes32) {
        return IHelperProgram(HELPER_PROGRAM).pda(address(this));
    }

    /// @notice The associated token account of the Solana owner `owner` for this contract's mint and token program.
    function ata(bytes32 owner) public view returns (bytes32 account) {
        if (mint == bytes32(0)) revert NoMint();
        ISystemProgram.Seed[] memory seeds = new ISystemProgram.Seed[](3);
        seeds[0] = ISystemProgram.Seed({item: abi.encodePacked(owner)});
        seeds[1] = ISystemProgram.Seed({item: abi.encodePacked(TOKEN_PROGRAM)});
        seeds[2] = ISystemProgram.Seed({item: abi.encodePacked(mint)});
        (account,) = ISystemProgram(SYSTEM_PROGRAM_PRECOMPILE).find_program_address(ATA_PROGRAM, seeds);
    }

    /// @notice True when the message with this nonce has run.
    function processed(uint64 nonce) external view returns (bool) {
        return _used[nonce >> 8] & (uint256(1) << (nonce & 255)) != 0;
    }

    // ---- the CPIs ----

    /// @dev Refuses a message older than the last applied for its target, and records this one (ops 5 and unknown ops are not ordered).
    function _order(uint8 op, bytes32 holder, uint64 nonce) private {
        if (op < OP_THAW_MINT_TO || op > OP_RECOVER) return;
        bool token = op == OP_PAUSE || op == OP_RESUME;
        uint64 last = token ? lastPauseApplied : lastApplied[holder];
        if (nonce <= last) revert StaleMessage(nonce, last);
        if (token) lastPauseApplied = nonce;
        else lastApplied[holder] = nonce;
    }

    function _consume(uint64 nonce) private {
        uint256 word = _used[nonce >> 8];
        uint256 bit = uint256(1) << (nonce & 255);
        if (word & bit != 0) revert AlreadyProcessed(nonce);
        _used[nonce >> 8] = word | bit;
    }

    /// @dev CreateIdempotent of the associated token account program: payer (the PDA `self`, signer, writable), the account, its owner, the mint, the system program, the token program.
    function _ata(bytes32 owner, bytes32 account, bytes32 self) private {
        ICpi.AccountMeta[] memory a = new ICpi.AccountMeta[](6);
        a[0] = ICpi.AccountMeta({pubkey: self, is_signer: true, is_writable: true});
        a[1] = ICpi.AccountMeta({pubkey: account, is_signer: false, is_writable: true});
        a[2] = ICpi.AccountMeta({pubkey: owner, is_signer: false, is_writable: false});
        a[3] = ICpi.AccountMeta({pubkey: mint, is_signer: false, is_writable: false});
        a[4] = ICpi.AccountMeta({pubkey: SYSTEM_PROGRAM, is_signer: false, is_writable: false});
        a[5] = ICpi.AccountMeta({pubkey: TOKEN_PROGRAM, is_signer: false, is_writable: false});
        _invoke(ATA_PROGRAM, a, hex"01");
    }

    /// @dev Token program MintTo (tag 7): the mint, the destination account, the mint authority (the PDA, signer).
    function _mintTo(bytes32 destination, uint64 amount, bytes32 self) private {
        ICpi.AccountMeta[] memory a = new ICpi.AccountMeta[](3);
        a[0] = ICpi.AccountMeta({pubkey: mint, is_signer: false, is_writable: true});
        a[1] = ICpi.AccountMeta({pubkey: destination, is_signer: false, is_writable: true});
        a[2] = ICpi.AccountMeta({pubkey: self, is_signer: true, is_writable: false});
        _invoke(TOKEN_PROGRAM, a, abi.encodePacked(uint8(7), _le(amount)));
    }

    /// @dev Token program Burn (tag 8): the token account, the mint, the authority (the PDA as the mint's permanent delegate, signer).
    function _burn(bytes32 account, uint64 amount, bytes32 self) private {
        ICpi.AccountMeta[] memory a = new ICpi.AccountMeta[](3);
        a[0] = ICpi.AccountMeta({pubkey: account, is_signer: false, is_writable: true});
        a[1] = ICpi.AccountMeta({pubkey: mint, is_signer: false, is_writable: true});
        a[2] = ICpi.AccountMeta({pubkey: self, is_signer: true, is_writable: false});
        _invoke(TOKEN_PROGRAM, a, abi.encodePacked(uint8(8), _le(amount)));
    }

    /// @dev Token program FreezeAccount (tag 10) or ThawAccount (tag 11): the token account, the mint, the freeze authority (the PDA, signer).
    function _setFrozen(bytes32 account, bool frozen, bytes32 self) private {
        ICpi.AccountMeta[] memory a = new ICpi.AccountMeta[](3);
        a[0] = ICpi.AccountMeta({pubkey: account, is_signer: false, is_writable: true});
        a[1] = ICpi.AccountMeta({pubkey: mint, is_signer: false, is_writable: false});
        a[2] = ICpi.AccountMeta({pubkey: self, is_signer: true, is_writable: false});
        _invoke(TOKEN_PROGRAM, a, abi.encodePacked(frozen ? uint8(10) : uint8(11)));
    }

    /// @dev Token-2022 PausableExtension (tag 44), Pause (1) or Resume (2): the mint (writable) and the pause authority (the PDA, signer).
    function _setPaused(bool paused, bytes32 self) private {
        if (mint == bytes32(0)) revert NoMint();
        ICpi.AccountMeta[] memory a = new ICpi.AccountMeta[](2);
        a[0] = ICpi.AccountMeta({pubkey: mint, is_signer: false, is_writable: true});
        a[1] = ICpi.AccountMeta({pubkey: self, is_signer: true, is_writable: false});
        _invoke(TOKEN_PROGRAM, a, abi.encodePacked(uint8(44), paused ? uint8(1) : uint8(2)));
    }

    function _invoke(bytes32 program, ICpi.AccountMeta[] memory accounts, bytes memory data) private {
        if (CPI_PROGRAM.code.length == 0) revert CpiUnavailable();
        (bool ok, bytes memory ret) = CPI_PROGRAM.call(abi.encodeCall(ICpi.invoke, (program, accounts, data)));
        if (!ok) revert CpiFailed(ret);
    }

    /// @dev True when the SPL COption at `at` (tag u32 = 1, then the key) holds `who`. No assembly: a block that is not memory-safe makes the whole contract costlier to run.
    function _holds(bytes memory b, uint256 at, bytes32 who) private pure returns (bool) {
        if (b[at] != 0x01 || b[at + 1] != 0 || b[at + 2] != 0 || b[at + 3] != 0) return false;
        bytes32 key;
        for (uint256 i = 0; i < 32; i++) {
            key = (key << 8) | bytes32(uint256(uint8(b[at + 4 + i])));
        }
        return key == who;
    }

    function _u64(bytes memory b, uint256 at) private pure returns (uint64 v) {
        for (uint256 i = 8; i > 0; i--) {
            v = (v << 8) | uint8(b[at + i - 1]);
        }
    }

    /// @dev `v` as 8 little-endian bytes by a byte swap (a loop costs more).
    function _le(uint64 v) private pure returns (bytes memory) {
        uint256 x = v;
        x = ((x & 0x00ff00ff00ff00ff) << 8) | ((x >> 8) & 0x00ff00ff00ff00ff);
        x = ((x & 0x0000ffff0000ffff) << 16) | ((x >> 16) & 0x0000ffff0000ffff);
        x = (x << 32) | (x >> 32);
        return abi.encodePacked(uint64(x));
    }
}

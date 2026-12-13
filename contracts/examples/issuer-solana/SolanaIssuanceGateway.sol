// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    helper_program_address as HELPER_PROGRAM,
    cpi_program_address as CPI_PROGRAM,
    system_program_address as SYSTEM_PROGRAM_PRECOMPILE,
    ISystemProgram as ISystemProgramPrecompile
} from "../../interface.sol";
import {ATA_PROGRAM, ISenderBridge, IMirrorHelper, IMirrorCpiRead} from "./MirrorInterfaces.sol";

/// @title SolanaIssuanceGateway
/// @notice The Solana issuer's contract on Rome (Rubicon, Hadrian). The issuer's Solana wallet operates it, one Solana-lane transaction per call, and it controls the issuer's Solana token on Ethereum: `issue` locks the token in this contract's own
/// escrow (its PDA's associated token account) and sends a message; the Ethereum Controller obeys no other origin. A return from Ethereum releases the token from the escrow to the holder's Solana wallet.
/// Constructor: (bridge, ethNetwork, ownerKey). The owner is `ownerKey`'s Rome address, `keccak256(ownerKey)[12..32]`, the address Rome runs a Solana wallet's lane call as; when deployed through the Rome CREATE2 deployer, the account that sent the deployment holds no power.
/// Interface (owner only): setReceiver(controller) once; useMint(mint) once; setApproved(holder, ok); issue(holder, amount, ref, thaw); reissue(holder, amount, ref, thaw); control(op, holder, amount).
/// Open to anyone: onMessageReceived (the bridge only), withdrawOwed(wallet). Views: signer(), ata(owner), processed(nonce).
/// A message is `abi.encode(uint8 op, uint64 amount, address holder, bytes ref, uint64 nonce)` with this contract's own nonce 1, 2, 3; amounts are in the mint's smallest unit (`uint64`).
/// Rules:
///  1 Only the owner sets the receiver, sets the mint, approves holders, issues, reissues and controls.
///  2 `useMint` reads the mint from Solana (`mint_info`, which itself refuses a mint whose owner is not SPL Token or Token-2022) once and refuses: an armed transfer hook; an armed transfer fee; any Token-2022 extension bit not in ALLOWED (so an extension nobody checked fails closed,
///    and Non-transferable, Interest-bearing, Scaled UI amount and Confidential mint and burn are refused by name below). A mint with Default Account State = Frozen is accepted: a new token account of it, the escrow included, is born frozen (rule 6; the escrow needs one thaw by the token's freeze authority
///    before the first `issue`, and the issuer's own token account needs one before it holds the token). It creates the escrow, and stores it and the issuer's own token account.
///  3 `issue` pulls `amount` from the issuer's token account into the escrow with Rome's delegate transfer (the issuer approved this contract's PDA once, a plain SPL approve), then sends op 5 mint, or op 6 (unfreeze, then mint) when `thaw`.
///  4 `issue` and `reissue` refuse a zero holder, a holder not approved, a reference over 32 bytes. `reissue` locks nothing new (a recovery burned the tokens, the escrow still holds them). Nothing here caps what is reissued.
///  5 `control` sends op 7 freeze, 8 unfreeze, 9 pause, 10 resume, 11 recover (amount = most to burn); ops 7, 8 and 11 refuse a zero holder; 9 and 10 ignore the holder. Do not send any later message about a holder (thaw, issue or reissue with thaw, freeze, recover) while a recovery
///    of that holder is in flight: a recovery that then arrives older than a later message about the same holder is Stale on Ethereum and burns nothing and does not freeze.
///  6 The return: only the bridge, only network `ethNetwork` and the Controller as origin; once per nonce (bitmap, because the bridge's exit-root remover can unset a claim). It creates the wallet's token account, then pays from the escrow. An account that is
///    frozen refuses every credit, so the release is recorded as owed instead; `withdrawOwed(wallet)` (anyone) pays only into the wallet's own token account, and reverts, keeping the debt, while that account is still frozen, while the escrow is frozen or while the mint is paused. A new token account of a mint whose
///    Default Account State is Frozen is born frozen, so the release to a wallet with no account yet is owed until the token's freeze authority thaws that account. A release that must PAY (the wallet's account is not frozen) reverts when the escrow is frozen or the mint is paused (the nonce stays unused: the claim waits); a release to a frozen or born-frozen account is still recorded owed in those states, since it moves no token.
///    The token's freeze authority must stay set while returns are possible, and its pause authority must never be removed while the mint is paused; otherwise releases wait for good.
///  7 Only Rome's Helper and read primitives (never the cached ones), no loops, no assembly: every call and claim stays inside one Solana transaction.
/// Keep the escrow at least the ERC-20 supply divided by the scale, plus anything owed; nothing in the code enforces it (the issuer reissues only what a recovery burned).
/// Besides the owner's reissue, the token's own authorities reach the escrow: its permanent delegate can move or burn from it, its freeze and pause authorities can stop it; while it is short, a release that fits is paid and one that does not waits (there is no queue).
/// Unaudited example: adapt it to your token and review it before any real use.
contract SolanaIssuanceGateway {
    uint8 public constant OP_MINT_TO = 5;
    uint8 public constant OP_THAW_MINT_TO = 6;
    uint8 public constant OP_FREEZE = 7;
    uint8 public constant OP_THAW = 8;
    uint8 public constant OP_PAUSE = 9;
    uint8 public constant OP_RESUME = 10;
    uint8 public constant OP_RECOVER = 11;
    uint256 public constant MAX_REFERENCE = 32;
    /// @dev Token-2022 extension bits (type numbers) a mint may carry: 1 transfer fee config (unarmed), 3 mint close authority, 4 and 16 confidential transfer and its fee config, 6 default account state, 12 permanent delegate, 14 transfer hook (unarmed),
    /// 18..23 metadata, group and member pointers and data, 26 pausable, 28 permissioned burn. Refused: 9 non-transferable, 10 interest-bearing, 24 confidential mint and burn (no public balance can exist, so no issue could ever lock), 25 scaled UI amount, and every other bit.
    uint32 public constant ALLOWED_EXTENSIONS = 0x14FD505A;
    /// @dev A token account's state byte is at offset 108; 2 is frozen.
    uint16 private constant STATE_AT = 108;

    address public immutable BRIDGE;
    uint32 public immutable ETH_NETWORK;
    bytes32 public immutable OWNER_KEY;
    address public immutable OWNER;

    address public receiver;
    uint64 public sent;
    uint8 public decimals;
    bytes32 public mint;
    bytes32 public splProgram;
    bytes32 public escrow;
    bytes32 public issuerAta;
    mapping(address => bool) public approved;
    mapping(uint256 => uint256) private _used;
    /// @dev Mint units a release could not pay, per wallet.
    mapping(bytes32 => uint64) public owed;

    event ReceiverSet(address receiver);
    event MintSet(bytes32 mint, bytes32 splProgram, uint8 decimals, bytes32 escrow);
    event Approved(address indexed holder, bool ok);
    event Sent(uint64 indexed nonce, uint8 op, address indexed holder, uint64 amount);
    event Released(uint64 indexed nonce, bytes32 indexed wallet, uint64 amount);
    event Owed(uint64 indexed nonce, bytes32 indexed wallet, uint64 amount);
    event OwedPaid(bytes32 indexed wallet, uint64 amount);

    error NotBridge();
    error NotOwner();
    error WrongOrigin();
    error ReceiverAlreadySet();
    error NoReceiver();
    error MintAlreadySet();
    error NoMint();
    error HookArmed();
    error FeeArmed();
    error ExtensionRefused(uint32 bits);
    error ZeroHolder();
    error NotApproved(address holder);
    error UnknownControl(uint8 op);
    error ReferenceTooLong(uint256 length);
    error AlreadyProcessed(uint64 nonce);
    error NothingOwed();
    error ZeroAddress();
    error ZeroKey();

    constructor(address bridge, uint32 ethNetwork, bytes32 ownerKey) {
        if (bridge == address(0)) revert ZeroAddress();
        if (ownerKey == bytes32(0)) revert ZeroKey();
        BRIDGE = bridge;
        ETH_NETWORK = ethNetwork;
        OWNER_KEY = ownerKey;
        OWNER = address(uint160(uint256(keccak256(abi.encodePacked(ownerKey)))));
    }

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert NotOwner();
        _;
    }

    /// @notice Sets the Ethereum Controller, once (it is deployed after this contract: its constructor names this contract and its Solana address).
    function setReceiver(address controller) external onlyOwner {
        if (controller == address(0)) revert NoReceiver();
        if (receiver != address(0)) revert ReceiverAlreadySet();
        receiver = controller;
        emit ReceiverSet(controller);
    }

    /// @notice Sets the token, once, after reading it from Solana (rule 2), and creates the escrow.
    function useMint(bytes32 existing) external onlyOwner {
        if (mint != bytes32(0)) revert MintAlreadySet();
        (bytes32 program, uint8 d, bytes32 hook, uint16 fee, uint32 ext) = IMirrorHelper(HELPER_PROGRAM).mint_info(existing);
        if (hook != bytes32(0)) revert HookArmed();
        if (fee != 0) revert FeeArmed();
        if (ext & ~ALLOWED_EXTENSIONS != 0) revert ExtensionRefused(ext & ~ALLOWED_EXTENSIONS);
        mint = existing;
        splProgram = program;
        decimals = d;
        IMirrorHelper(HELPER_PROGRAM).create_ata(address(this), existing);
        escrow = IMirrorHelper(HELPER_PROGRAM).ata(address(this), existing);
        issuerAta = ata(OWNER_KEY);
        emit MintSet(existing, program, d, escrow);
    }

    function setApproved(address holder, bool ok) external onlyOwner {
        if (holder == address(0)) revert ZeroHolder();
        approved[holder] = ok;
        emit Approved(holder, ok);
    }

    /// @notice Locks `amount` of the token (a delegate transfer from the issuer's token account into the escrow) and sends the mint message: op 6 (unfreeze, then mint) when `thaw`, else op 5.
    function issue(address holder, uint64 amount, bytes calldata ref, bool thaw) external onlyOwner {
        _checkIssue(holder, ref);
        IMirrorHelper(HELPER_PROGRAM).transfer_spl(issuerAta, escrow, amount, mint);
        _send(thaw ? OP_THAW_MINT_TO : OP_MINT_TO, amount, holder, ref);
    }

    /// @notice Sends the mint message with no new lock: for tokens a recovery burned, which the escrow still holds. How much to send is the owner's care (read the recovery event first).
    function reissue(address holder, uint64 amount, bytes calldata ref, bool thaw) external onlyOwner {
        _checkIssue(holder, ref);
        _send(thaw ? OP_THAW_MINT_TO : OP_MINT_TO, amount, holder, ref);
    }

    /// @notice Sends a control message: 7 freeze, 8 unfreeze, 9 pause, 10 resume, 11 recover.
    function control(uint8 op, address holder, uint64 amount) external onlyOwner {
        if (op < OP_FREEZE || op > OP_RECOVER) revert UnknownControl(op);
        if (receiver == address(0)) revert NoReceiver();
        if (op != OP_PAUSE && op != OP_RESUME && holder == address(0)) revert ZeroHolder();
        _send(op, amount, holder, "");
    }

    /// @notice The return: the bridge delivers `(wallet, amount, nonce)` from the Controller; the token is released from the escrow once per nonce, or recorded as owed when the wallet's token account is frozen.
    function onMessageReceived(address originAddress, uint32 originNetwork, bytes calldata data) external {
        if (msg.sender != BRIDGE) revert NotBridge();
        if (originNetwork != ETH_NETWORK || receiver == address(0) || originAddress != receiver) revert WrongOrigin();
        (bytes32 wallet, uint64 amount, uint64 nonce) = abi.decode(data, (bytes32, uint64, uint64));
        _consume(nonce);
        bytes32 dest = ata(wallet);
        IMirrorHelper(HELPER_PROGRAM).create_ata_for_key(wallet, mint);
        bytes memory st = IMirrorCpiRead(CPI_PROGRAM).account_data_at(dest, STATE_AT, 1);
        if (st[0] == 0x02) {
            owed[wallet] += amount;
            emit Owed(nonce, wallet, amount);
        } else {
            IMirrorHelper(HELPER_PROGRAM).transfer_spl(dest, amount, mint);
            emit Released(nonce, wallet, amount);
        }
    }

    /// @notice Pays what a release could not pay, into the wallet's own token account, whoever calls. A token account that is still frozen refuses the transfer, the call reverts and the debt stays.
    function withdrawOwed(bytes32 wallet) external {
        uint64 amount = owed[wallet];
        if (amount == 0) revert NothingOwed();
        owed[wallet] = 0;
        bytes32 dest = ata(wallet);
        IMirrorHelper(HELPER_PROGRAM).create_ata_for_key(wallet, mint);
        IMirrorHelper(HELPER_PROGRAM).transfer_spl(dest, amount, mint);
        emit OwedPaid(wallet, amount);
    }

    /// @notice This contract's Solana address, the PDA that owns the escrow and signs the lock.
    function signer() external view returns (bytes32) {
        return IMirrorHelper(HELPER_PROGRAM).pda(address(this));
    }

    /// @notice The associated token account of the Solana owner `owner` for the mint.
    function ata(bytes32 owner) public view returns (bytes32 account) {
        if (mint == bytes32(0)) revert NoMint();
        ISystemProgramPrecompile.Seed[] memory seeds = new ISystemProgramPrecompile.Seed[](3);
        seeds[0] = ISystemProgramPrecompile.Seed({item: abi.encodePacked(owner)});
        seeds[1] = ISystemProgramPrecompile.Seed({item: abi.encodePacked(splProgram)});
        seeds[2] = ISystemProgramPrecompile.Seed({item: abi.encodePacked(mint)});
        (account,) = ISystemProgramPrecompile(SYSTEM_PROGRAM_PRECOMPILE).find_program_address(ATA_PROGRAM, seeds);
    }

    function processed(uint64 nonce) external view returns (bool) {
        return _used[nonce >> 8] & (uint256(1) << (nonce & 255)) != 0;
    }

    function _checkIssue(address holder, bytes calldata ref) private view {
        if (mint == bytes32(0)) revert NoMint();
        if (receiver == address(0)) revert NoReceiver();
        if (holder == address(0)) revert ZeroHolder();
        if (!approved[holder]) revert NotApproved(holder);
        if (ref.length > MAX_REFERENCE) revert ReferenceTooLong(ref.length);
    }

    function _send(uint8 op, uint64 amount, address holder, bytes memory ref) private {
        uint64 nonce = ++sent;
        emit Sent(nonce, op, holder, amount);
        ISenderBridge(BRIDGE).bridgeMessage(ETH_NETWORK, receiver, false, abi.encode(op, amount, holder, ref, nonce));
    }

    function _consume(uint64 nonce) private {
        uint256 word = _used[nonce >> 8];
        uint256 bit = uint256(1) << (nonce & 255);
        if (word & bit != 0) revert AlreadyProcessed(nonce);
        _used[nonce >> 8] = word | bit;
    }
}

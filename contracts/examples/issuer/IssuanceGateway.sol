// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IBridge} from "./IBridge.sol";

interface IToken {
    function decimals() external view returns (uint8);
    function balanceOf(address who) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title IssuanceGateway
/// @notice An issuer's contract on the source chain (Ethereum). Only its owner can make it send, and the Solana Controller on Rome obeys no other origin.
/// `issue` locks the issuer's ERC-20 here and sends the mint message; `reissue` sends a mint with no new lock (the recovered tokens are still locked); `control` sends freeze, thaw, pause, resume or recover.
/// `setApproved` keeps the issuer's approved holders (Solana owner keys); `issue` and `reissue` refuse any other. A message is `abi.encode(uint8 op, uint64 amount, bytes32 holder, bytes ref, uint64 nonce)`
/// with this contract's own nonce (1, 2, 3, ...). Amounts are in the Solana mint's units; the ERC-20 moves `amount * SCALE`, `SCALE = 10 ** (token decimals - mint decimals)`, fixed at construction.
/// `issue` locks by balance delta and refuses any token that delivers a different amount (fee on transfer). Token calls accept an empty return value and refuse `false`.
/// `onMessageReceived` is the return: the bridge delivers the controller's burn message, pinned to the Rome network and the controller, and the tokens are released once per nonce. A release the token refuses
/// (blocklist, pause, identity check) is recorded as owed to the recipient, who pulls it with `withdrawOwed()`; the return never reverts for the token's refusal.
/// The lock keeps this contract's balance at least (Solana supply + owed) * SCALE, only while the issuer sends `reissue` for no more than was burned; the code does not enforce that.
/// `withdrawOwed()` pays only the owed party, so the token's own checks apply to that address: a lifted block, an unpaused token or a verified identity resolves it as the issuer intends. A recipient that cannot call it (the token contract, a forwarder) leaves its owed amount stuck for good.
/// Unaudited example: adapt it to your token and review it before any real use.
contract IssuanceGateway {
    uint8 public constant OP_MINT_TO = 5;
    uint8 public constant OP_THAW_MINT_TO = 6;
    uint8 public constant OP_FREEZE = 7;
    uint8 public constant OP_THAW = 8;
    uint8 public constant OP_PAUSE = 9;
    uint8 public constant OP_RESUME = 10;
    uint8 public constant OP_RECOVER = 11;
    uint256 public constant MAX_REFERENCE = 32;

    address public immutable BRIDGE;
    /// @dev The Rome chain's network id on this chain's bridge.
    uint32 public immutable ROME_NETWORK;
    address public immutable TOKEN;
    address public immutable OWNER;
    /// @dev The Solana mint's decimals, and the ERC-20 units per mint unit.
    uint8 public immutable MINT_DECIMALS;
    uint256 public immutable SCALE;

    /// @dev The Solana Controller on Rome; set once.
    address public receiver;
    uint64 public sent;
    mapping(bytes32 => bool) public approved;
    mapping(uint64 => bool) public released;
    /// @dev Mint units a release could not pay, per recipient (paid as `owed * SCALE` ERC-20 units).
    mapping(address => uint256) public owed;

    event ReceiverSet(address receiver);
    event Approved(bytes32 indexed holder, bool ok);
    event Sent(uint64 indexed nonce, uint8 op, bytes32 indexed holder, uint64 amount);
    event Released(uint64 indexed nonce, address indexed recipient, uint64 amount);
    event Owed(uint64 indexed nonce, address indexed recipient, uint64 amount);
    event OwedPaid(address indexed recipient, uint256 amount);

    error NotBridge();
    error NotOwner();
    error WrongOrigin();
    error ReceiverAlreadySet();
    error NoReceiver();
    error NotApproved(bytes32 holder);
    error UnknownControl(uint8 op);
    error ReferenceTooLong(uint256 length);
    error AlreadyReleased(uint64 nonce);
    error TransferFailed();
    error LockMismatch(uint256 expected, uint256 got);
    error DecimalsBelowMint(uint8 token, uint8 mint);
    error NothingOwed();

    constructor(address bridge, uint32 romeNetwork, address token, uint8 mintDecimals) {
        BRIDGE = bridge;
        ROME_NETWORK = romeNetwork;
        TOKEN = token;
        OWNER = msg.sender;
        uint8 d = IToken(token).decimals();
        if (d < mintDecimals) revert DecimalsBelowMint(d, mintDecimals);
        MINT_DECIMALS = mintDecimals;
        SCALE = 10 ** (d - mintDecimals);
    }

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert NotOwner();
        _;
    }

    /// @notice Sets the Rome Solana Controller, once (the controller is deployed after this contract because its constructor names this contract).
    function setReceiver(address rome) external onlyOwner {
        if (receiver != address(0)) revert ReceiverAlreadySet();
        receiver = rome;
        emit ReceiverSet(rome);
    }

    function setApproved(bytes32 holder, bool ok) external onlyOwner {
        approved[holder] = ok;
        emit Approved(holder, ok);
    }

    /// @notice Locks `amount * SCALE` of the token (pulled from the owner, who must have approved it) and sends the mint message: op 6 (thaw, then mint) when `thaw`, else op 5.
    function issue(bytes32 holder, uint64 amount, bytes calldata ref, bool thaw) external onlyOwner {
        _checkIssue(holder, ref);
        uint256 units = uint256(amount) * SCALE;
        uint256 before = IToken(TOKEN).balanceOf(address(this));
        if (!_call(abi.encodeCall(IToken.transferFrom, (msg.sender, address(this), units)))) revert TransferFailed();
        uint256 got = IToken(TOKEN).balanceOf(address(this)) - before;
        if (got != units) revert LockMismatch(units, got);
        _send(thaw ? OP_THAW_MINT_TO : OP_MINT_TO, amount, holder, ref);
    }

    /// @notice Sends the mint message with no new lock: for tokens burned by `recover`, which are still locked here. How much to send is the owner's care (read the burn back first).
    function reissue(bytes32 holder, uint64 amount, bytes calldata ref, bool thaw) external onlyOwner {
        _checkIssue(holder, ref);
        _send(thaw ? OP_THAW_MINT_TO : OP_MINT_TO, amount, holder, ref);
    }

    /// @notice Sends a control message: 7 freeze, 8 thaw, 9 pause, 10 resume, 11 recover (`amount` is the amount burned; `holder` is 0 for pause and resume).
    function control(uint8 op, bytes32 holder, uint64 amount) external onlyOwner {
        if (op < OP_FREEZE || op > OP_RECOVER) revert UnknownControl(op);
        _send(op, amount, holder, "");
    }

    /// @notice The return: the bridge delivers `(recipient, amount, nonce)` from the controller; the tokens are released once per nonce, or recorded as owed when the token refuses the recipient.
    function onMessageReceived(address originAddress, uint32 originNetwork, bytes calldata data) external {
        if (msg.sender != BRIDGE) revert NotBridge();
        if (originNetwork != ROME_NETWORK || receiver == address(0) || originAddress != receiver) revert WrongOrigin();
        (address recipient, uint64 amount, uint64 nonce) = abi.decode(data, (address, uint64, uint64));
        if (released[nonce]) revert AlreadyReleased(nonce);
        released[nonce] = true;
        uint256 units = uint256(amount) * SCALE;
        if (_call(abi.encodeCall(IToken.transfer, (recipient, units)))) {
            emit Released(nonce, recipient, amount);
        } else {
            owed[recipient] += amount;
            emit Owed(nonce, recipient, amount);
        }
    }

    /// @notice Pays the caller what a release could not pay, to the caller: the token's own checks apply to the owed address, and a refusal reverts and keeps the debt.
    function withdrawOwed() external {
        uint256 amount = owed[msg.sender];
        if (amount == 0) revert NothingOwed();
        owed[msg.sender] = 0;
        if (!_call(abi.encodeCall(IToken.transfer, (msg.sender, amount * SCALE)))) revert TransferFailed();
        emit OwedPaid(msg.sender, amount);
    }

    /// @dev What an issue or reissue can refuse about its holder and reference, checked before the tokens are pulled.
    function _checkIssue(bytes32 holder, bytes calldata ref) private view {
        if (!approved[holder]) revert NotApproved(holder);
        if (ref.length > MAX_REFERENCE) revert ReferenceTooLong(ref.length);
    }

    /// @dev A token call that succeeded: no revert, and either an empty return from a contract or a `true` (a word other than 1 counts as a refusal, so the release is recorded as owed).
    function _call(bytes memory data) private returns (bool) {
        (bool ok, bytes memory ret) = TOKEN.call(data);
        if (!ok) return false;
        return ret.length == 0 ? TOKEN.code.length != 0 : (ret.length >= 32 && abi.decode(ret, (uint256)) == 1);
    }

    function _send(uint8 op, uint64 amount, bytes32 holder, bytes memory ref) private {
        if (receiver == address(0)) revert NoReceiver();
        uint64 nonce = ++sent;
        emit Sent(nonce, op, holder, amount);
        IBridge(BRIDGE).bridgeMessage(ROME_NETWORK, receiver, true, abi.encode(op, amount, holder, ref, nonce));
    }
}

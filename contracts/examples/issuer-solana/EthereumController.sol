// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ControlledERC20} from "./ControlledERC20.sol";
import {ISenderBridge} from "./MirrorInterfaces.sol";

/// @title EthereumController
/// @notice The Solana issuer's contract on Ethereum (Sepolia on Hadrian). It creates "your ERC-20" at construction and is its only minter, burner, freezer and pauser; it obeys the Solana Issuance Gateway on Rome only. It has no owner.
/// Constructor: (bridge, romeNetwork, gateway, gatewayKey, escrowKey, mintDecimals, name, symbol, tokenDecimals, open). `gatewayKey` is the Gateway's Solana address (`signer()` on Rome); `escrowKey` is the Gateway's escrow token account (`escrow()` on Rome, the associated token
/// account of `gatewayKey` for the mint); the return refuses both as a wallet, before the burn. Neither constructor can check the other side (read both back after deploy). Zero bridge, gateway or keys are refused; `romeNetwork` is not checked: read it back (31 on Rubicon) before the first issue.
/// `mintDecimals` must equal the Solana mint's decimals (the Gateway reads them live; the two contracts cannot check each other, so compare them before the first issue). SCALE = 10 ** (tokenDecimals - mintDecimals); tokenDecimals < mintDecimals is refused, and so is a difference above 18 (so `amount * SCALE` cannot overflow).
/// A message is `abi.encode(uint8 op, uint64 amount, address holder, bytes ref, uint64 nonce)` from the Gateway (the holder word is a left-padded address), amounts in mint units; the ERC-20 moves `amount * SCALE`.
/// Rules:
///  1 Only the bridge calls `onMessageReceived`, and only for network == romeNetwork and origin == gateway.
///  2 Exactly once: a nonce bitmap; a repeat reverts `AlreadyProcessed`.
///  3 Ops: 5 mint; 6 set the holder unfrozen, then mint; 7 freeze; 8 unfreeze; 9 pause; 10 resume; 11 recover.
///  4 Order: the last nonce applied is kept per holder (ops 6, 7, 8, 11) and per token (ops 9, 10). An older 7, 8, 9, 10 or 11 is used up with no effect (event `Stale`); an older 6 mints with no state change; op 5 is not ordered.
///  5 Recover burns what the holder has, up to `amount`, in whole mint units: burned = min(amount, balance / SCALE), then an applied recovery ALWAYS leaves the holder frozen, so no claim order lets a holder slip a freeze. The event shows `burned`.
///    A recovery that arrives older than any later message about the same holder (a thaw, an issue or reissue with thaw, a freeze, another recovery) is Stale: it neither burns nor freezes (in nonce order it would have burned). The supply bound still holds, but the tokens are not taken back (the Gateway's rule 5 says what an issuer does about it).
///  6 No instruction reverts for a holder's state, balance or order of arrival: it applies, or it is used up with no effect.
///  7 The return `returnToSolana(wallet, amount)`: refuses a zero wallet, the Gateway's own Solana address, the Gateway's escrow token account, a zero amount, a paused token and a caller who cannot move; burns `amount * SCALE` from the caller; numbers it 1, 2, 3; sends `(wallet, amount, nonce)` to the Gateway with a forced exit-root update.
/// No issue is ever voided: an issue that has not landed mints when anyone claims it. The mint cap and delay are the issuer's care; every mint here rests on Rome's outbound certificate.
/// Unaudited example: adapt it to your token and review it before any real use.
contract EthereumController {
    uint8 public constant OP_MINT_TO = 5;
    uint8 public constant OP_THAW_MINT_TO = 6;
    uint8 public constant OP_FREEZE = 7;
    uint8 public constant OP_THAW = 8;
    uint8 public constant OP_PAUSE = 9;
    uint8 public constant OP_RESUME = 10;
    uint8 public constant OP_RECOVER = 11;

    address public immutable BRIDGE;
    uint32 public immutable ROME_NETWORK;
    address public immutable GATEWAY;
    bytes32 public immutable GATEWAY_KEY;
    bytes32 public immutable ESCROW_KEY;
    uint8 public immutable MINT_DECIMALS;
    uint256 public immutable SCALE;
    ControlledERC20 public immutable TOKEN;

    uint64 public returned;
    uint64 public lastPauseApplied;
    mapping(address => uint64) public lastApplied;
    mapping(uint256 => uint256) private _used;

    event Received(uint64 indexed nonce, uint8 op, address indexed holder, uint64 amount);
    event Stale(uint64 indexed nonce, uint8 op, address indexed holder);
    event Reference(uint64 indexed nonce, bytes ref);
    event Recovered(uint64 indexed nonce, address indexed holder, uint64 burned);
    event Returned(uint64 indexed nonce, address indexed from, bytes32 wallet, uint64 amount);

    error NotBridge();
    error WrongOrigin();
    error AlreadyProcessed(uint64 nonce);
    error UnknownOp(uint8 op);
    error DecimalsBelowMint(uint8 token, uint8 mint);
    error DecimalsGapTooLarge(uint8 token, uint8 mint);
    error BadWallet();
    error ZeroAmount();
    error TokenPaused();
    error CannotMove(address account);
    error ZeroAddress();
    error ZeroKey();
    error SameKey();

    constructor(
        address bridge,
        uint32 romeNetwork,
        address gateway,
        bytes32 gatewayKey,
        bytes32 escrowKey,
        uint8 mintDecimals,
        string memory name,
        string memory symbol,
        uint8 tokenDecimals,
        bool open
    ) {
        if (bridge == address(0) || gateway == address(0)) revert ZeroAddress();
        if (gatewayKey == bytes32(0) || escrowKey == bytes32(0)) revert ZeroKey();
        if (gatewayKey == escrowKey) revert SameKey();
        if (tokenDecimals < mintDecimals) revert DecimalsBelowMint(tokenDecimals, mintDecimals);
        if (tokenDecimals - mintDecimals > 18) revert DecimalsGapTooLarge(tokenDecimals, mintDecimals);
        BRIDGE = bridge;
        ROME_NETWORK = romeNetwork;
        GATEWAY = gateway;
        GATEWAY_KEY = gatewayKey;
        ESCROW_KEY = escrowKey;
        MINT_DECIMALS = mintDecimals;
        SCALE = 10 ** (tokenDecimals - mintDecimals);
        TOKEN = new ControlledERC20(name, symbol, tokenDecimals, open);
    }

    function onMessageReceived(address originAddress, uint32 originNetwork, bytes calldata data) external {
        if (msg.sender != BRIDGE) revert NotBridge();
        if (originNetwork != ROME_NETWORK || originAddress != GATEWAY) revert WrongOrigin();
        (uint8 op, uint64 amount, address holder, bytes memory ref, uint64 nonce) =
            abi.decode(data, (uint8, uint64, address, bytes, uint64));
        _consume(nonce);
        emit Received(nonce, op, holder, amount);
        if (ref.length != 0) emit Reference(nonce, ref);
        if (op == OP_MINT_TO) {
            TOKEN.mint(holder, uint256(amount) * SCALE);
        } else if (op == OP_THAW_MINT_TO) {
            if (_newer(holder, nonce)) TOKEN.setState(holder, 1);
            else emit Stale(nonce, op, holder);
            TOKEN.mint(holder, uint256(amount) * SCALE);
        } else if (op == OP_PAUSE || op == OP_RESUME) {
            if (nonce > lastPauseApplied) {
                lastPauseApplied = nonce;
                TOKEN.setPaused(op == OP_PAUSE);
            } else {
                emit Stale(nonce, op, holder);
            }
        } else if (op == OP_FREEZE || op == OP_THAW || op == OP_RECOVER) {
            if (!_newer(holder, nonce)) {
                emit Stale(nonce, op, holder);
            } else if (op == OP_RECOVER) {
                uint256 have = TOKEN.balanceOf(holder) / SCALE;
                uint64 burned = have < amount ? uint64(have) : amount;
                if (burned != 0) TOKEN.burn(holder, uint256(burned) * SCALE);
                TOKEN.setState(holder, 2);
                emit Recovered(nonce, holder, burned);
            } else {
                TOKEN.setState(holder, op == OP_FREEZE ? 2 : 1);
            }
        } else {
            revert UnknownOp(op);
        }
    }

    /// @notice The holder's way back: burns `amount` mint units (times SCALE) from the caller and sends the release to the Gateway.
    function returnToSolana(bytes32 wallet, uint64 amount) external {
        if (wallet == bytes32(0) || wallet == GATEWAY_KEY || wallet == ESCROW_KEY) revert BadWallet();
        if (amount == 0) revert ZeroAmount();
        if (TOKEN.paused()) revert TokenPaused();
        if (!TOKEN.canMove(msg.sender)) revert CannotMove(msg.sender);
        TOKEN.burn(msg.sender, uint256(amount) * SCALE);
        uint64 nonce = ++returned;
        emit Returned(nonce, msg.sender, wallet, amount);
        ISenderBridge(BRIDGE).bridgeMessage(ROME_NETWORK, GATEWAY, true, abi.encode(wallet, amount, nonce));
    }

    function processed(uint64 nonce) external view returns (bool) {
        return _used[nonce >> 8] & (uint256(1) << (nonce & 255)) != 0;
    }

    /// @dev True and recorded when `nonce` is newer than the last applied for the holder.
    function _newer(address holder, uint64 nonce) private returns (bool) {
        if (nonce <= lastApplied[holder]) return false;
        lastApplied[holder] = nonce;
        return true;
    }

    function _consume(uint64 nonce) private {
        uint256 word = _used[nonce >> 8];
        uint256 bit = uint256(1) << (nonce & 255);
        if (word & bit != 0) revert AlreadyProcessed(nonce);
        _used[nonce >> 8] = word | bit;
    }
}

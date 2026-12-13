// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title ControlledERC20
/// @notice "Your ERC-20": the token the Ethereum Controller creates, OpenZeppelin `ERC20` with one `_update` rule. The Controller (the deployer, immutable) is its only minter, burner, freezer and pauser. No public burn.
/// Holder state: 0 default, 1 unfrozen, 2 frozen. Mode (immutable): open, where state 0 can send and receive (the meme-coin case); approved-only, where state 0 cannot, like Token-2022's default account state Frozen.
/// A transfer (both ends nonzero) needs: not paused, the sender can move and the receiver can move. A mint or a burn by the Controller passes in any state and during a pause.
/// Unaudited example: adapt it to your token and review it before any real use.
contract ControlledERC20 is ERC20 {
    uint8 private immutable _decimals;
    address public immutable controller;
    bool public immutable open;
    bool public paused;
    mapping(address => uint8) public state;

    error NotController();
    error TokenPaused();
    error CannotMove(address account);

    constructor(string memory name_, string memory symbol_, uint8 decimals_, bool open_) ERC20(name_, symbol_) {
        _decimals = decimals_;
        open = open_;
        controller = msg.sender;
    }

    modifier onlyController() {
        if (msg.sender != controller) revert NotController();
        _;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function canMove(address account) public view returns (bool) {
        uint8 s = state[account];
        return open ? s != 2 : s == 1;
    }

    function mint(address to, uint256 value) external onlyController {
        _mint(to, value);
    }

    function burn(address from, uint256 value) external onlyController {
        _burn(from, value);
    }

    function setState(address account, uint8 s) external onlyController {
        state[account] = s;
    }

    function setPaused(bool p) external onlyController {
        paused = p;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            if (paused) revert TokenPaused();
            if (!canMove(from)) revert CannotMove(from);
            if (!canMove(to)) revert CannotMove(to);
        }
        super._update(from, to, value);
    }
}

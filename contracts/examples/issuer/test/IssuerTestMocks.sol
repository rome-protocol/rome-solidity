// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

interface IMessageReceiver {
    function onMessageReceived(address originAddress, uint32 originNetwork, bytes calldata data) external;
}

/// @notice Test ERC-20 with settable decimals and a per-recipient block (a refused transfer reverts).
contract MockIssuerToken is ERC20 {
    uint8 private immutable _decimals;
    mapping(address => bool) public blocked;

    constructor(uint8 decimals_) ERC20("Mock", "MOCK") {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address who, bool on) external {
        blocked[who] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blocked[to], "blocked");
        super._update(from, to, value);
    }
}

/// @notice Test bridge: records outgoing messages and delivers incoming ones as itself.
contract MockIssuerBridge {
    struct Sent {
        uint32 network;
        address destination;
        bytes data;
    }

    Sent[] private _sent;

    function bridgeMessage(uint32 network, address destination, bool, bytes calldata data) external payable {
        _sent.push(Sent(network, destination, data));
    }

    function sentCount() external view returns (uint256) {
        return _sent.length;
    }

    function sentAt(uint256 i) external view returns (uint32, address, bytes memory) {
        return (_sent[i].network, _sent[i].destination, _sent[i].data);
    }

    function deliver(address target, address origin, uint32 network, bytes calldata data) external {
        IMessageReceiver(target).onMessageReceived(origin, network, data);
    }
}

/// @notice Test stand-in for the Helper, CPI and System precompiles, installed at their addresses with `hardhat_setCode`.
contract IssuerPrecompileMock {
    struct Meta {
        bytes32 pubkey;
        bool is_signer;
        bool is_writable;
    }

    struct Seed {
        bytes item;
    }

    struct Call {
        bytes32 program;
        bytes data;
    }

    Call[] private _calls;
    uint64 public swapped;
    mapping(bytes32 => bytes32) private _owner;
    mapping(bytes32 => bytes) private _data;

    function pda(address user) external pure returns (bytes32) {
        return bytes32(uint256(uint160(user)));
    }

    function swap_gas_to_lamports(uint64 lamports) external {
        swapped += lamports;
    }

    function find_program_address(bytes32 program, Seed[] calldata seeds) external pure returns (bytes32, uint8) {
        bytes memory all = abi.encodePacked(program);
        for (uint256 i = 0; i < seeds.length; i++) {
            all = abi.encodePacked(all, seeds[i].item);
        }
        return (keccak256(all), 255);
    }

    function setAccount(bytes32 key, bytes32 owner_, bytes calldata data) external {
        _owner[key] = owner_;
        _data[key] = data;
    }

    function account_info(bytes32 key) external view returns (uint64, bytes32, bool, bool, bool, bytes memory) {
        return (0, _owner[key], false, false, false, _data[key]);
    }

    function invoke(bytes32 program, Meta[] calldata, bytes calldata data) external {
        _calls.push(Call(program, data));
    }

    function callCount() external view returns (uint256) {
        return _calls.length;
    }

    function callAt(uint256 i) external view returns (bytes32, bytes memory) {
        return (_calls[i].program, _calls[i].data);
    }

    function reset() external {
        delete _calls;
        swapped = 0;
    }
}

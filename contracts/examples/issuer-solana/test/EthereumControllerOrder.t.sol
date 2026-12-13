// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EthereumController} from "../EthereumController.sol";
import {ControlledERC20} from "../ControlledERC20.sol";
import {MockMirrorBridge} from "./MirrorMocks.sol";
import {Vm} from "forge-std/Vm.sol";

address constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));

/// Order fuzz: any set of Gateway-valid messages, claimed in any order, never reverts, and the end state per holder
/// and for the pause is the one the highest-nonce state message implies; supply stays a multiple of SCALE and equals mints minus burns.
contract OrderFuzz {
    Vm internal constant vm = Vm(VM_ADDRESS);
    address internal constant GW = address(0x6A7E);
    uint32 internal constant ROME = 31;

    struct M { uint8 op; uint64 amount; address holder; uint64 nonce; }

    function _holder(uint256 r) internal pure returns (address) {
        return address(uint160(0xA1 + (r % 3)));
    }

    function testFuzz_AnyOrderNeverRevertsAndNewestWins(uint256 seed, uint8 n, bool bigScale) public {
        MockMirrorBridge bridge = new MockMirrorBridge();
        EthereumController c = bigScale
            ? new EthereumController(address(bridge), ROME, GW, bytes32(uint256(1)), bytes32(uint256(2)), 0, "t", "t", 18, true)
            : new EthereumController(address(bridge), ROME, GW, bytes32(uint256(1)), bytes32(uint256(2)), 6, "t", "t", 6, false);
        ControlledERC20 t = c.TOKEN();
        uint256 count = 1 + (n % 24);
        M[] memory ms = new M[](count);
        for (uint256 i = 0; i < count; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            ms[i] = M({op: uint8(5 + (r % 7)), amount: uint64(r >> 8) % (bigScale ? type(uint64).max : 1_000_000), holder: _holder(r >> 80), nonce: uint64(i + 1)});
        }
        // a random claim order (Fisher-Yates)
        for (uint256 i = count - 1; i > 0; i--) {
            uint256 j = uint256(keccak256(abi.encode(seed, "perm", i))) % (i + 1);
            (ms[i], ms[j]) = (ms[j], ms[i]);
        }
        for (uint256 i = 0; i < count; i++) {
            M memory m = ms[i];
            uint256 before = t.totalSupply();
            uint256 expectBurn;
            if (m.op == 11 && m.nonce > c.lastApplied(m.holder)) { uint256 have = t.balanceOf(m.holder) / c.SCALE(); expectBurn = (have < m.amount ? have : uint256(m.amount)) * c.SCALE(); }
            vm.prank(address(bridge));
            (bool ok,) = address(c).call(abi.encodeCall(c.onMessageReceived, (GW, ROME, abi.encode(m.op, m.amount, m.holder, bytes(""), m.nonce))));
            require(ok, "a Gateway-valid message reverted");
            uint256 afterS = t.totalSupply();
            if (m.op == 5 || m.op == 6) require(afterS == before + uint256(m.amount) * c.SCALE(), "mint amount");
            else if (m.op == 11) require(afterS == before - expectBurn, "a recovery burns exactly the model's figure (zero when Stale)");
            else require(afterS == before, "no supply change");
            require(afterS % c.SCALE() == 0, "supply multiple of SCALE");
            // a replay is refused
            vm.prank(address(bridge));
            (ok,) = address(c).call(abi.encodeCall(c.onMessageReceived, (GW, ROME, abi.encode(m.op, m.amount, m.holder, bytes(""), m.nonce))));
            require(!ok, "replay accepted");
        }
        // newest wins, per holder and for the pause
        for (uint256 h = 0; h < 3; h++) {
            address holder = _holder(h);
            uint64 top; uint8 topOp;
            for (uint256 i = 0; i < count; i++) {
                M memory m = ms[i];
                if (m.holder == holder && (m.op == 6 || m.op == 7 || m.op == 8 || m.op == 11) && m.nonce > top) { top = m.nonce; topOp = m.op; }
            }
            require(c.lastApplied(holder) == top, "lastApplied is the highest state nonce");
            uint8 want = top == 0 ? 0 : ((topOp == 6 || topOp == 8) ? 1 : 2);
            require(t.state(holder) == want, "state is the newest message's");
        }
        uint64 ptop; uint8 pop;
        for (uint256 i = 0; i < count; i++) {
            if ((ms[i].op == 9 || ms[i].op == 10) && ms[i].nonce > ptop) { ptop = ms[i].nonce; pop = ms[i].op; }
        }
        require(c.lastPauseApplied() == ptop && t.paused() == (ptop != 0 && pop == 9), "pause is the newest message's");
    }
}

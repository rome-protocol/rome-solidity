// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EthereumController} from "../EthereumController.sol";
import {ControlledERC20} from "../ControlledERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {SolanaIssuanceGateway} from "../SolanaIssuanceGateway.sol";
import {MockRome, MockMirrorBridge} from "./MirrorMocks.sol";
import {
    helper_program_address as HELPER_PROGRAM,
    cpi_program_address as CPI_PROGRAM,
    system_program_address as SYSTEM_PROGRAM_PRECOMPILE
} from "../../../interface.sol";
import {Vm} from "forge-std/Vm.sol";

address constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));

contract EthereumControllerTest {
    Vm internal constant vm = Vm(VM_ADDRESS);

    address internal constant GW = address(0x6A7E);
    bytes32 internal constant GW_KEY = keccak256("gateway solana address");
    bytes32 internal constant ESCROW_KEY = keccak256("gateway escrow token account");
    bytes32 internal constant WALLET = keccak256("holder wallet");
    address internal constant H = address(0xA1);
    address internal constant H2 = address(0xA2);
    uint32 internal constant ROME = 74;

    MockMirrorBridge internal bridge;
    EthereumController internal c; // approved-only, scale 1
    ControlledERC20 internal t;

    function setUp() public {
        bridge = new MockMirrorBridge();
        c = new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 6, "Your Token", "YT", 6, false);
        t = c.TOKEN();
    }

    function _assert(bool ok, string memory why) internal pure {
        require(ok, why);
    }

    function _msgTo(EthereumController k, uint8 op, uint64 amount, address holder, bytes memory ref, uint64 nonce) internal returns (bool ok, bytes memory ret) {
        vm.prank(address(bridge));
        (ok, ret) = address(k).call(abi.encodeCall(k.onMessageReceived, (GW, ROME, abi.encode(op, amount, holder, ref, nonce))));
    }

    function _msg(uint8 op, uint64 amount, address holder, uint64 nonce) internal {
        (bool ok, bytes memory ret) = _msgTo(c, op, amount, holder, "", nonce);
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
    }

    function _sel(bytes memory ret) internal pure returns (bytes4) {
        return ret.length >= 4 ? bytes4(ret) : bytes4(0);
    }

    // ---- construction ----

    function test_ConstructorCreatesTheErc20ThatOnlyTheControllerControlsAndRefusesFewerDecimals() public {
        _assert(address(t) != address(0) && t.controller() == address(c) && !t.open(), "the Controller is the token's controller");
        _assert(c.SCALE() == 1 && c.MINT_DECIMALS() == 6 && t.decimals() == 6, "scale 1");
        vm.expectRevert(abi.encodeWithSelector(EthereumController.DecimalsBelowMint.selector, 5, 6));
        new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 6, "x", "x", 5, true);
        EthereumController k = new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 9, "Meme", "MEME", 18, true);
        _assert(k.SCALE() == 1e9 && k.TOKEN().open() && k.TOKEN().decimals() == 18, "scale 10^9, open mode");
    }

    function test_ConstructorBoundsTheDecimalsGapSoTheScaleNeverOverflowsAMint() public {
        EthereumController k = new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 0, "Max", "MAX", 18, true);
        _assert(k.SCALE() == 1e18, "a gap of 18 is the most");
        vm.expectRevert(abi.encodeWithSelector(EthereumController.DecimalsGapTooLarge.selector, 19, 0));
        new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 0, "x", "x", 19, true);
        vm.expectRevert(abi.encodeWithSelector(EthereumController.DecimalsGapTooLarge.selector, 77, 0));
        new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 0, "x", "x", 77, true);
        (bool ok,) = _msgTo(k, 5, type(uint64).max, H, "", 1); // the largest amount times the largest scale fits in 256 bits
        _assert(ok && k.TOKEN().balanceOf(H) == uint256(type(uint64).max) * 1e18, "the largest mint does not overflow");
    }

    function test_NoOneButTheControllerMintsBurnsFreezesOrPauses() public {
        vm.expectRevert(ControlledERC20.NotController.selector);
        t.mint(H, 1);
        vm.expectRevert(ControlledERC20.NotController.selector);
        t.burn(H, 1);
        vm.expectRevert(ControlledERC20.NotController.selector);
        t.setState(H, 1);
        vm.expectRevert(ControlledERC20.NotController.selector);
        t.setPaused(true);
    }

    // ---- origin and exactly once ----

    function test_OnlyTheBridgeTheRomeNetworkAndTheGatewayMayCallIn() public {
        (bool ok, bytes memory ret) = address(c).call(abi.encodeCall(c.onMessageReceived, (GW, ROME, abi.encode(uint8(5), uint64(1), H, bytes(""), uint64(1)))));
        _assert(!ok && _sel(ret) == EthereumController.NotBridge.selector, "not the bridge");
        vm.prank(address(bridge));
        (ok, ret) = address(c).call(abi.encodeCall(c.onMessageReceived, (GW, 31, abi.encode(uint8(5), uint64(1), H, bytes(""), uint64(1)))));
        _assert(!ok && _sel(ret) == EthereumController.WrongOrigin.selector, "wrong network");
        vm.prank(address(bridge));
        (ok, ret) = address(c).call(abi.encodeCall(c.onMessageReceived, (address(0xBAD), ROME, abi.encode(uint8(5), uint64(1), H, bytes(""), uint64(1)))));
        _assert(!ok && _sel(ret) == EthereumController.WrongOrigin.selector, "wrong origin");
        _assert(t.totalSupply() == 0, "nothing minted");
    }

    function test_AReplayIsRefusedAndTheBitmapCrossesWords() public {
        _msg(5, 10, H, 1);
        (bool ok, bytes memory ret) = _msgTo(c, 5, 10, H, "", 1);
        _assert(!ok && _sel(ret) == EthereumController.AlreadyProcessed.selector, "AlreadyProcessed");
        _msg(5, 10, H, 300);
        _assert(c.processed(300) && !c.processed(299) && t.balanceOf(H) == 20, "a second word");
    }

    function test_AnUnknownOpReverts() public {
        (bool ok, bytes memory ret) = _msgTo(c, 4, 1, H, "", 1);
        _assert(!ok && _sel(ret) == EthereumController.UnknownOp.selector, "op 4");
        (ok, ret) = _msgTo(c, 12, 1, H, "", 1);
        _assert(!ok && _sel(ret) == EthereumController.UnknownOp.selector, "op 12");
        _assert(!c.processed(1), "the revert did not use the nonce");
    }

    // ---- ops ----

    function test_Op5MintsAmountTimesScaleAndEmitsNothingElse() public {
        EthereumController k = new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 9, "Meme", "MEME", 18, true);
        vm.recordLogs();
        (bool ok,) = _msgTo(k, 5, 3, H, "", 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _assert(ok && k.TOKEN().balanceOf(H) == 3e9 && k.TOKEN().totalSupply() == 3e9, "3 mint units = 3 * 10^9 ERC-20 units");
        _assert(logs.length == 2, "exactly two events: the Controller's Received and the ERC-20's Transfer");
        _assert(logs[0].emitter == address(k) && logs[0].topics[0] == EthereumController.Received.selector, "Received first: no Stale, no Reference, no Recovered");
        _assert(logs[1].emitter == address(k.TOKEN()) && logs[1].topics[0] == IERC20.Transfer.selector, "then the mint's Transfer");
    }

    function test_Op6UnfreezesThenMintsAndAnApprovedOnlyHolderCanThenHold() public {
        _assert(!t.canMove(H), "state 0 cannot move in approved-only mode");
        _msg(6, 1_000_000, H, 1);
        _assert(t.state(H) == 1 && t.balanceOf(H) == 1_000_000 && t.canMove(H), "unfrozen and minted");
    }

    function test_Op5MintsToAFrozenHolderAndDuringAPauseAndIsNotOrdered() public {
        _msg(7, 0, H, 5); // freeze at nonce 5
        _msg(9, 0, address(0), 6); // pause at nonce 6
        _msg(5, 7, H, 2); // an older op 5 still mints
        _assert(t.balanceOf(H) == 7 && t.state(H) == 2 && t.paused(), "minted under freeze and pause, no state change");
    }

    function test_FreezeThawPauseResumeApplyInOrder() public {
        _msg(6, 100, H, 1);
        _msg(7, 0, H, 2);
        _assert(t.state(H) == 2 && !t.canMove(H), "frozen");
        _msg(8, 0, H, 3);
        _assert(t.state(H) == 1 && t.canMove(H), "unfrozen");
        _msg(9, 0, address(0), 4);
        _assert(t.paused(), "paused");
        _msg(10, 0, address(0), 5);
        _assert(!t.paused(), "resumed");
    }

    function test_AnOlderControlIsUsedUpWithNoEffectAndNoRevert() public {
        _msg(6, 100, H, 1);
        _msg(8, 0, H, 9); // thaw at 9 applied first
        _msg(7, 0, H, 8); // the older freeze arrives later
        _assert(t.state(H) == 1 && c.lastApplied(H) == 9, "the older freeze has no effect");
        _assert(c.processed(8), "and it is used up");
        _msg(9, 0, address(0), 20); // pause 20, then an older resume 15 arrives
        _msg(10, 0, address(0), 15);
        _assert(t.paused() && c.lastPauseApplied() == 20, "the older resume has no effect");
    }

    function test_AnOlderOp6MintsWithoutChangingTheState() public {
        _msg(6, 100, H, 1);
        _msg(7, 0, H, 5); // frozen at 5
        _msg(6, 50, H, 3); // an older issue still mints, and does not thaw
        _assert(t.balanceOf(H) == 150 && t.state(H) == 2, "minted, still frozen");
        _msg(6, 25, H, 6); // a newer one thaws
        _assert(t.state(H) == 1 && t.balanceOf(H) == 175, "a newer op 6 unfreezes");
    }

    // ---- recover ----

    function test_RecoverBurnsWhatTheHolderHasUpToTheAmountAndLeavesTheHolderFrozen() public {
        _msg(6, 1_000_000, H, 1);
        _msg(11, 400_000, H, 2);
        _assert(t.balanceOf(H) == 600_000 && t.totalSupply() == 600_000 && t.state(H) == 2, "400,000 burned, frozen");
        _msg(11, 900_000, H, 3);
        _assert(t.balanceOf(H) == 0 && t.state(H) == 2, "a recovery for more burns what is there");
    }

    function test_RecoverEventShowsBurnedInMintUnits() public {
        _msg(6, 100, H, 1);
        vm.recordLogs();
        _msg(11, 250, H, 2);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == EthereumController.Recovered.selector) {
                found = true;
                _assert(abi.decode(logs[i].data, (uint64)) == 100, "burned 100, not 250");
            }
        }
        _assert(found, "Recovered event");
    }

    function test_RecoverWithScaleBurnsWholeMintUnitsAndTheRemainderStaysWithTheHolder() public {
        EthereumController k = new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 9, "Meme", "MEME", 18, true);
        (bool ok,) = _msgTo(k, 5, 1, H, "", 1);
        _assert(ok, "mint to H");
        (ok,) = _msgTo(k, 5, 1, H2, "", 2);
        _assert(ok, "mint to H2");
        ControlledERC20 m = k.TOKEN();
        vm.prank(H2);
        m.transfer(H, 5e8); // H holds 1.5e9 units
        (ok,) = _msgTo(k, 11, 5, H, "", 3);
        _assert(ok && m.balanceOf(H) == 5e8 && m.state(H) == 2, "one whole unit burned, 5e8 remain, frozen");
    }

    function test_RecoverOfAnEmptyHolderOrAnAlreadyFrozenOneDoesNotRevert() public {
        _msg(11, 5, H, 1);
        _assert(t.state(H) == 2 && t.balanceOf(H) == 0, "burned 0, frozen");
        _msg(6, 10, H2, 2);
        _msg(7, 0, H2, 3);
        _msg(11, 10, H2, 4);
        _assert(t.balanceOf(H2) == 0, "a frozen holder is burned from too");
    }

    function test_ARecoveryClaimedBeforeItsFreezeStillEndsFrozen() public {
        _msg(6, 100, H, 1);
        _msg(11, 40, H, 3); // recover (nonce 3) claimed first
        _msg(7, 0, H, 2); // the freeze (nonce 2) arrives as older
        _assert(t.state(H) == 2 && t.balanceOf(H) == 60, "frozen, 40 burned");
        _assert(c.lastApplied(H) == 3, "the freeze did not roll the record back");
    }

    function test_AnOlderRecoverAfterANewerThawOrOp6NeitherBurnsNorFreezes() public {
        _msg(6, 100, H, 1);
        _msg(8, 0, H, 9); // thaw at 9
        (bool ok, bytes memory ret) = _msgTo(c, 11, 40, H, "", 5); // the recover (5) arrives after the newer thaw
        _assert(ok && ret.length == 0, "it does not revert");
        _assert(t.balanceOf(H) == 100 && t.state(H) == 1 && c.lastApplied(H) == 9 && c.processed(5), "nothing burned, not frozen, used up");
        _msg(6, 10, H, 12); // a newer op 6 (thaw, then mint) at 12
        (ok,) = _msgTo(c, 11, 50, H, "", 11); // an older recover
        _assert(ok && t.balanceOf(H) == 110 && t.state(H) == 1 && c.lastApplied(H) == 12, "after a newer op 6 too");
        vm.recordLogs();
        _msgTo(c, 11, 50, H, "", 7);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool stale;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == EthereumController.Recovered.selector) revert("an older recover must not emit Recovered");
            if (logs[i].topics[0] == EthereumController.Stale.selector) stale = true;
        }
        _assert(stale, "it emits Stale");
    }

    function test_BurnAndMintPassUnderAPause() public {
        _msg(6, 100, H, 1);
        _msg(9, 0, address(0), 2);
        _msg(11, 30, H, 3);
        _msg(5, 5, H2, 4);
        _assert(t.balanceOf(H) == 70 && t.balanceOf(H2) == 5, "recover and mint under a pause");
    }

    function test_AFreezeOnAHolderNeverSeenAndAThawOnTheSameDoNotRevert() public {
        _msg(7, 0, H, 1);
        _msg(8, 0, H, 2);
        _assert(t.state(H) == 1, "state set");
    }

    // ---- the ERC-20's rules, through the Controller ----

    function test_ApprovedOnlyModeBlocksStateZeroInAndOutOfTransfers() public {
        _msg(6, 100, H, 1);
        vm.prank(H);
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H2));
        t.transfer(H2, 10); // H2 is not approved
        _msg(6, 0, H2, 2);
        vm.prank(H);
        t.transfer(H2, 10);
        _assert(t.balanceOf(H2) == 10, "approved to approved passes");
    }

    function test_TheErc20IsOpenZeppelinsAndNothingMovesToOrFromTheZeroAddressExceptTheControllersMintAndBurn() public {
        _msg(6, 100, H, 1);
        _assert(t.decimals() == 6 && keccak256(bytes(t.symbol())) == keccak256("YT"), "OpenZeppelin metadata");
        vm.prank(H);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0)));
        t.transfer(address(0), 1);
        vm.prank(address(c));
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0)));
        t.mint(address(0), 1);
        vm.prank(address(c));
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, H, 100, 101));
        t.burn(H, 101);
    }

    function test_OpenModeLetsStateZeroMoveButNotAFrozenHolder() public {
        EthereumController k = new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 6, "Meme", "MEME", 6, true);
        ControlledERC20 m = k.TOKEN();
        (bool ok,) = _msgTo(k, 5, 100, H, "", 1);
        vm.prank(H);
        m.transfer(H2, 10); // neither holder is on any list
        _assert(ok && m.balanceOf(H2) == 10, "open mode: state 0 moves");
        (ok,) = _msgTo(k, 7, 0, H2, "", 2);
        vm.prank(H);
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H2));
        m.transfer(H2, 1);
        vm.prank(H2);
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H2));
        m.transfer(H, 1);
    }

    function test_FreezeThenThawAndPauseThenResumeGateTransfers() public {
        _msg(6, 100, H, 1);
        _msg(6, 0, H2, 2);
        _msg(7, 0, H, 3);
        vm.prank(H);
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H));
        t.transfer(H2, 1);
        _msg(8, 0, H, 4);
        vm.prank(H);
        t.transfer(H2, 1);
        _msg(9, 0, address(0), 5);
        vm.prank(H);
        vm.expectRevert(ControlledERC20.TokenPaused.selector);
        t.transfer(H2, 1);
        _msg(10, 0, address(0), 6);
        vm.prank(H);
        t.transfer(H2, 1);
        _assert(t.balanceOf(H2) == 2, "two transfers passed");
    }

    function test_ApproveAndTransferFromFollowTheSameRulesAsTransfer() public {
        _msg(6, 100, H, 1);
        _msg(6, 0, H2, 2);
        vm.prank(H);
        t.approve(address(this), 30);
        _assert(t.allowance(H, address(this)) == 30, "approved");
        t.transferFrom(H, H2, 10);
        _assert(t.balanceOf(H2) == 10 && t.allowance(H, address(this)) == 20, "moved, allowance used");
        _msg(7, 0, H, 3); // frozen sender
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H));
        t.transferFrom(H, H2, 1);
        _msg(8, 0, H, 4);
        _msg(7, 0, H2, 5); // frozen receiver
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H2));
        t.transferFrom(H, H2, 1);
        _msg(8, 0, H2, 6);
        _msg(9, 0, address(0), 7); // paused
        vm.expectRevert(ControlledERC20.TokenPaused.selector);
        t.transferFrom(H, H2, 1);
        _msg(10, 0, address(0), 8);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(this), 20, 21)); // more than the allowance left (20)
        t.transferFrom(H, H2, 21);
        t.transferFrom(H, H2, 20);
        _assert(t.balanceOf(H2) == 30 && t.allowance(H, address(this)) == 0, "the rest of the allowance moved");
    }

    function test_TransferFromRefusesAStateZeroPartyInApprovedOnlyMode() public {
        _msg(6, 100, H, 1); // H approved; H2 is state 0
        vm.prank(H);
        t.approve(address(this), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H2));
        t.transferFrom(H, H2, 1);
        _msg(6, 0, H2, 2);
        t.transferFrom(H, H2, 1);
        _assert(t.balanceOf(H2) == 1 && t.allowance(H, address(this)) == type(uint256).max, "an unlimited allowance is not used up");
        vm.prank(H2);
        t.approve(address(this), 1);
        _msg(7, 0, H2, 3);
        vm.expectRevert(abi.encodeWithSelector(ControlledERC20.CannotMove.selector, H2));
        t.transferFrom(H2, H, 1); // a frozen owner cannot be moved by its spender
    }

    // ---- the return ----

    function test_ReturnBurnsFromTheCallerAndSendsTheReleaseWithAForcedRootUpdate() public {
        _msg(6, 1_000_000, H, 1);
        vm.prank(H);
        c.returnToSolana(WALLET, 250_000);
        _assert(t.balanceOf(H) == 750_000 && t.totalSupply() == 750_000, "burned");
        _assert(bridge.sends() == 1 && bridge.networks(0) == ROME && bridge.tos(0) == GW && bridge.forces(0), "to the Gateway on Rome, forced update");
        _assert(keccak256(bridge.datas(0)) == keccak256(abi.encode(WALLET, uint64(250_000), uint64(1))), "wallet, amount, nonce 1");
        vm.prank(H);
        c.returnToSolana(WALLET, 1);
        vm.prank(H);
        c.returnToSolana(WALLET, 1);
        _assert(c.returned() == 3, "numbered 1, 2, 3");
    }

    function test_ReturnRefusesZeroWalletTheGatewayKeyZeroAmountPausedAndACallerWhoCannotMove() public {
        _msg(6, 100, H, 1);
        vm.startPrank(H);
        vm.expectRevert(EthereumController.BadWallet.selector);
        c.returnToSolana(bytes32(0), 1);
        vm.expectRevert(EthereumController.BadWallet.selector);
        c.returnToSolana(GW_KEY, 1);
        vm.expectRevert(EthereumController.ZeroAmount.selector);
        c.returnToSolana(WALLET, 0);
        vm.stopPrank();
        vm.prank(H2);
        vm.expectRevert(abi.encodeWithSelector(EthereumController.CannotMove.selector, H2));
        c.returnToSolana(WALLET, 1); // state 0 in approved-only mode
        _msg(7, 0, H, 2);
        vm.prank(H);
        vm.expectRevert(abi.encodeWithSelector(EthereumController.CannotMove.selector, H));
        c.returnToSolana(WALLET, 1); // frozen
        _msg(8, 0, H, 3);
        _msg(9, 0, address(0), 4);
        vm.prank(H);
        vm.expectRevert(EthereumController.TokenPaused.selector);
        c.returnToSolana(WALLET, 1);
        _assert(bridge.sends() == 0 && t.balanceOf(H) == 100, "nothing sent, nothing burned");
    }

    function test_ReturnTakesMintUnitsSoItNeverLeavesDustAndRefusesMoreThanTheBalance() public {
        EthereumController k = new EthereumController(address(bridge), ROME, GW, GW_KEY, ESCROW_KEY, 9, "Meme", "MEME", 18, true);
        (bool ok,) = _msgTo(k, 5, 2, H, "", 1);
        vm.prank(H);
        k.returnToSolana(WALLET, 1);
        _assert(ok && k.TOKEN().balanceOf(H) == 1e9, "1 mint unit = 10^9 units burned");
        vm.prank(H);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, H, 1e9, 2e9)); // 2 units asked, 1 held
        k.returnToSolana(WALLET, 2);
    }

    function test_AReferenceIsEmittedWhenPresent() public {
        vm.recordLogs();
        (bool ok,) = _msgTo(c, 6, 1, H, "invoice-1", 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == EthereumController.Reference.selector) found = keccak256(abi.decode(logs[i].data, (bytes))) == keccak256("invoice-1");
        }
        _assert(ok && found, "Reference event carries the reference");
    }

    // ---- the escrow's token account is not a return wallet ----

    function test_ReturnRefusesTheGatewaysEscrowTokenAccountBeforeTheBurn() public {
        _msg(6, 100, H, 1);
        vm.prank(H);
        vm.expectRevert(EthereumController.BadWallet.selector);
        c.returnToSolana(ESCROW_KEY, 1);
        _assert(bridge.sends() == 0 && t.balanceOf(H) == 100 && c.returned() == 0, "nothing burned, nothing sent");
        _assert(c.ESCROW_KEY() == ESCROW_KEY, "pinned at construction");
    }

    function test_ConstructorRefusesZeroIdentitiesAndTheEscrowEqualToTheGatewayKey() public {
        address b = address(bridge);
        vm.expectRevert(EthereumController.ZeroAddress.selector);
        new EthereumController(address(0), ROME, GW, GW_KEY, ESCROW_KEY, 6, "x", "x", 6, true);
        vm.expectRevert(EthereumController.ZeroAddress.selector);
        new EthereumController(b, ROME, address(0), GW_KEY, ESCROW_KEY, 6, "x", "x", 6, true);
        vm.expectRevert(EthereumController.ZeroKey.selector);
        new EthereumController(b, ROME, GW, bytes32(0), ESCROW_KEY, 6, "x", "x", 6, true);
        vm.expectRevert(EthereumController.ZeroKey.selector);
        new EthereumController(b, ROME, GW, GW_KEY, bytes32(0), 6, "x", "x", 6, true);
        vm.expectRevert(EthereumController.SameKey.selector);
        new EthereumController(b, ROME, GW, GW_KEY, GW_KEY, 6, "x", "x", 6, true); // the escrow is not the Gateway's own address
        new EthereumController(b, 0, GW, GW_KEY, ESCROW_KEY, 6, "x", "x", 6, true); // `romeNetwork` is not checked here: the deployer reads it back
    }

    // ---- a later freeze or a later recovery for the same holder cancels a pending recovery ----

    function test_AnOlderRecoverAfterANewerFreezeNeitherBurnsNorChangesTheState() public {
        _msg(6, 100, H, 1);
        _msg(7, 0, H, 11); // freeze at 11, claimed first
        (bool ok,) = _msgTo(c, 11, 40, H, "", 10); // the recover (10) arrives older
        _assert(ok && t.balanceOf(H) == 100 && t.state(H) == 2 && c.lastApplied(H) == 11 && c.processed(10), "nothing burned, stays frozen, used up");
    }

    function test_AnOlderRecoverAfterANewerRecoverBurnsNothing() public {
        _msg(6, 100, H, 1);
        _msg(11, 30, H, 11); // the newer recover (11) is claimed first
        (bool ok,) = _msgTo(c, 11, 40, H, "", 10); // the older one (10) is Stale: only nonce 11's burn applies
        _assert(ok && t.balanceOf(H) == 70 && t.state(H) == 2 && c.lastApplied(H) == 11, "only the newer burn applied");
    }

    // ---- failing send and the bitmap edges ----

    function test_AFailingBridgeSendAfterTheBurnRevertsTheWholeReturn() public {
        _msg(6, 100, H, 1);
        bridge.setFailSend(true);
        vm.prank(H);
        vm.expectRevert("bridge send failed");
        c.returnToSolana(WALLET, 10);
        _assert(t.balanceOf(H) == 100 && t.totalSupply() == 100 && c.returned() == 0, "the burn is rolled back, no return number used");
    }

    function test_TheNonceBitmapHoldsAtTheWordEdges() public {
        uint64[8] memory ns = [uint64(255), 256, 511, 512, 1, 2, 1023, 1024];
        for (uint256 i = 0; i < ns.length; i++) {
            (bool ok,) = _msgTo(c, 5, 1, H, "", ns[i]);
            _assert(ok && c.processed(ns[i]), "applied and marked");
        }
        for (uint256 i = 0; i < ns.length; i++) {
            (bool ok, bytes memory ret) = _msgTo(c, 5, 1, H, "", ns[i]);
            _assert(!ok && _sel(ret) == EthereumController.AlreadyProcessed.selector, "a replay is refused");
        }
        _assert(!c.processed(254) && !c.processed(257) && !c.processed(510) && !c.processed(513) && t.balanceOf(H) == 8, "the neighbours stay unused");
    }
}

/// The Gateway's message, fed to the Controller: the two contracts agree on the wire format.
contract MirrorFlowTest {
    Vm internal constant vm = Vm(VM_ADDRESS);

    function test_TheGatewaysMessagesApplyOnTheController() public {
        address code = address(new MockRome());
        vm.etch(HELPER_PROGRAM, code.code);
        vm.etch(CPI_PROGRAM, code.code);
        vm.etch(SYSTEM_PROGRAM_PRECOMPILE, code.code);
        MockMirrorBridge bridge = new MockMirrorBridge();
        bytes32 key = keccak256("issuer key");
        SolanaIssuanceGateway g = new SolanaIssuanceGateway(address(bridge), 0, key);
        address o = g.OWNER();
        MockRome(HELPER_PROGRAM).setMint(0x06ddf6e1d765a193d9cbe146ceeb79ac1cb485ed5f5b37913a8cf5857eff00a9, 6, 0, 0, 0);
        vm.prank(o);
        g.useMint(keccak256("mint")); // the Controller pins the escrow's address, so the escrow is known before it is built
        EthereumController c = new EthereumController(address(bridge), 74, address(g), g.signer(), g.escrow(), 6, "Your Token", "YT", 6, false);
        MockRome(CPI_PROGRAM).fund(g.issuerAta(), 1_000_000); // the lock moves real balances now
        vm.startPrank(o);
        g.setReceiver(address(c));
        g.setApproved(address(0xA1), true);
        g.issue(address(0xA1), 1_000_000, "ref", true);
        g.control(11, address(0xA1), 400_000);
        vm.stopPrank();
        for (uint256 i = 0; i < 2; i++) {
            bytes memory data = bridge.datas(i);
            vm.prank(address(bridge));
            c.onMessageReceived(address(g), 74, data);
        }
        require(c.ESCROW_KEY() == g.escrow(), "the Controller pins the Gateway's escrow");
        _assertEq(c.TOKEN().balanceOf(address(0xA1)), 600_000);
        _assertEq(c.TOKEN().state(address(0xA1)), 2);
    }

    function _assertEq(uint256 a, uint256 b) internal pure {
        require(a == b, "unequal");
    }
}

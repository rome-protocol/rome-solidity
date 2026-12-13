// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SolanaIssuanceGateway} from "../SolanaIssuanceGateway.sol";
import {Vm} from "forge-std/Vm.sol";

address constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));

/// The Gateway deployed through the Rome CREATE2 deployer: the deployer's runtime is etched at its address on the test chain, then called as on Rome.
contract Create2DeployerTest {
    Vm internal constant vm = Vm(VM_ADDRESS);

    address internal constant DEPLOYER = 0x074dE773B42D9274A2DBBe422D2E226d820bcf3F;
    bytes32 internal constant DEPLOYER_CODEHASH = 0x2fa86add0aed31f33a762c9d88e807c475bd51d0f52bd0955754b2608f7e4989;
    /// @dev The deployer's 69-byte runtime: call data is a 32-byte salt then the init code; it runs CREATE2 with the call value, reverts when that fails, and returns the new address as 20 raw bytes.
    bytes internal constant DEPLOYER_RUNTIME =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";

    address internal constant BRIDGE = address(0xB21D6E);
    uint32 internal constant ETH = 0;
    bytes32 internal constant OWNER_KEY = keccak256("issuer solana key");
    bytes32 internal constant OTHER_KEY = keccak256("another issuer solana key");
    bytes32 internal constant MINT = keccak256("mint");

    function setUp() public {
        vm.etch(DEPLOYER, DEPLOYER_RUNTIME);
    }

    function _initCode(bytes32 ownerKey) internal pure returns (bytes memory) {
        return abi.encodePacked(type(SolanaIssuanceGateway).creationCode, abi.encode(BRIDGE, ETH, ownerKey));
    }

    function _predicted(bytes32 salt, bytes32 ownerKey) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), DEPLOYER, salt, keccak256(_initCode(ownerKey)))))));
    }

    function _deploy(bytes32 salt, bytes32 ownerKey) internal returns (bool ok, bytes memory ret) {
        (ok, ret) = DEPLOYER.call(abi.encodePacked(salt, _initCode(ownerKey)));
    }

    function test_TheEtchedDeployerIsTheKnownRuntime() public view {
        require(DEPLOYER.code.length == 69, "the runtime is 69 bytes");
        require(keccak256(DEPLOYER.code) == DEPLOYER_CODEHASH, "the deployer's code hash");
    }

    function test_TheGatewayLandsAtTheCreate2AddressWithTheOwnerItWasGiven() public {
        address want = _predicted(MINT, OWNER_KEY);
        require(want.code.length == 0, "nothing there yet");
        (bool ok, bytes memory ret) = _deploy(MINT, OWNER_KEY);
        require(ok && ret.length == 20, "the deployer returns the address as 20 raw bytes");
        require(address(bytes20(ret)) == want, "the address is the CREATE2 address of the deployer, the salt and the init code");
        require(want.code.length != 0, "the Gateway has code");
        SolanaIssuanceGateway g = SolanaIssuanceGateway(want);
        require(g.BRIDGE() == BRIDGE && g.ETH_NETWORK() == ETH && g.OWNER_KEY() == OWNER_KEY, "the arguments read back");
        address owner = address(uint160(uint256(keccak256(abi.encodePacked(OWNER_KEY)))));
        require(g.OWNER() == owner, "the owner is keccak256(ownerKey)[12..32]");
        require(g.OWNER() != DEPLOYER && g.OWNER() != address(this), "the deployer and the account that sent the deploy hold no power");
    }

    function test_OnlyTheNamedOwnerCanCallAnOwnerFunction() public {
        address sender = address(0x5E4D); // the account that sends the deploy: it is both the caller and the origin of the transaction
        vm.prank(sender, sender);
        _deploy(MINT, OWNER_KEY);
        SolanaIssuanceGateway g = SolanaIssuanceGateway(_predicted(MINT, OWNER_KEY));
        vm.prank(DEPLOYER);
        vm.expectRevert(SolanaIssuanceGateway.NotOwner.selector);
        g.setReceiver(address(0xC0DE));
        vm.prank(sender, sender);
        vm.expectRevert(SolanaIssuanceGateway.NotOwner.selector);
        g.setReceiver(address(0xC0DE));
        require(g.receiver() == address(0), "nothing was set");
        vm.prank(g.OWNER());
        g.setReceiver(address(0xC0DE));
        require(g.receiver() == address(0xC0DE), "the named owner can make the call");
    }

    function test_TheSameDeployAgainIsRefused() public {
        (bool ok,) = _deploy(MINT, OWNER_KEY);
        require(ok, "the first deploy passes");
        (ok,) = _deploy(MINT, OWNER_KEY);
        require(!ok, "the same salt and init code again is refused");
    }

    function test_AnotherOwnerKeyGivesAnotherAddress() public {
        address a = _predicted(MINT, OWNER_KEY);
        address b = _predicted(MINT, OTHER_KEY);
        require(a != b, "another owner key, another address");
        (bool ok, bytes memory ret) = _deploy(MINT, OTHER_KEY);
        require(ok && address(bytes20(ret)) == b, "it lands at the other address");
        require(a.code.length == 0, "the first address is untouched");
    }
}

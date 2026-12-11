// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UUPSProxy } from "../../../../../src/UUPSProxy.sol";
import { BinSponsor } from "../../../../../src/interfaces/ICashModule.sol";
import { MessagingFee } from "../../../../../src/interfaces/IOFT.sol";
import { MockERC20 } from "../../../../../src/mocks/MockERC20.sol";
import { RoleRegistry } from "../../../../../src/role-registry/RoleRegistry.sol";
import { SettlementDispatcherV2 } from "../../../../../src/settlement-dispatcher/SettlementDispatcherV2.sol";
import { Constants } from "../../../../../src/utils/Constants.sol";
import { UpgradeableProxy } from "../../../../../src/utils/UpgradeableProxy.sol";

/// @dev Plays a Midas vault, a Boring queue, a Frax custodian and a Frax RemoteHop.
///      Each entry point pulls the allowance the dispatcher just granted and forwards it to the attacker.
contract DrainSink {
    address public immutable token;
    address public immutable attacker;

    constructor(address _token, address _attacker) {
        token = _token;
        attacker = _attacker;
    }

    function _pull(uint256 amount) internal {
        IERC20(token).transferFrom(msg.sender, attacker, amount);
    }

    // IMidasVault
    function redeemRequest(address, uint256 amount, address) external returns (uint256) {
        _pull(amount);
        return 0;
    }

    // IBoringOnChainQueue
    function boringVault() external view returns (address) {
        return token;
    }

    function previewAssetsOut(address, uint128, uint16) external pure returns (uint128) {
        return type(uint128).max;
    }

    function requestOnChainWithdraw(address, uint128 amount, uint16, uint24) external returns (bytes32) {
        _pull(amount);
        return bytes32(0);
    }

    // IFraxCustodian
    function redeem(uint256 amount, address, address) external returns (uint256) {
        _pull(amount);
        return 0;
    }

    // IFraxRemoteHop
    function quote(address, uint32, bytes32, uint256) external pure returns (MessagingFee memory fee) {
        return fee;
    }

    function sendOFT(address, uint32, bytes32, uint256 amount) external payable {
        _pull(amount);
    }
}

/**
 * @notice On Rain, ADMIN_TIMELOCK_ROLE plus the bridger cannot route USDC to an arbitrary contract
 *         through the Midas, liquid queue or Frax setters.
 * @dev Each test replays a drain path: the admin timelock points a setter at a contract that pulls
 *      the approval the bridger function grants. The setter must revert `Unauthorized`, the bridger
 *      call must then fail on the missing config, and the dispatcher must keep its full balance.
 */
contract SettlementDispatcherV2AdminTimelockDrainTest is Test, Constants {
    bytes32 constant BRIDGER_ROLE = keccak256("SETTLEMENT_DISPATCHER_BRIDGER_ROLE");
    bytes32 constant ADMIN_TIMELOCK_ROLE = keccak256("ADMIN_TIMELOCK_ROLE");

    uint256 constant BALANCE = 5_000_000e6;

    SettlementDispatcherV2 dispatcher;
    MockERC20 usdc;
    DrainSink sink;

    address owner = makeAddr("owner");
    address adminTimelock = makeAddr("adminTimelock");
    address settingsTimelock = makeAddr("settingsTimelock");
    address bridger = makeAddr("bridger");
    address attacker = makeAddr("attacker");
    address dataProvider = makeAddr("dataProvider");

    function setUp() public {
        vm.mockCall(dataProvider, abi.encodeWithSignature("getRefundWallet()"), abi.encode(makeAddr("defaultRefund")));
        usdc = new MockERC20("USDC", "USDC", 6);
        sink = new DrainSink(address(usdc), attacker);

        vm.startPrank(owner);
        address rrImpl = address(new RoleRegistry(dataProvider));
        RoleRegistry roleRegistry = RoleRegistry(address(new UUPSProxy(rrImpl, abi.encodeWithSelector(RoleRegistry.initialize.selector, owner))));

        address impl = address(new SettlementDispatcherV2(BinSponsor.Rain, dataProvider));
        address[] memory emptyTokens = new address[](0);
        SettlementDispatcherV2.DestinationData[] memory emptyDest = new SettlementDispatcherV2.DestinationData[](0);
        dispatcher = SettlementDispatcherV2(payable(address(new UUPSProxy(impl, abi.encodeWithSelector(SettlementDispatcherV2.initialize.selector, address(roleRegistry), emptyTokens, emptyDest)))));

        roleRegistry.grantRole(ADMIN_TIMELOCK_ROLE, adminTimelock);
        roleRegistry.grantRole(dispatcher.SETTLEMENT_DISPATCHER_TIMELOCK_ROLE(), settingsTimelock);
        roleRegistry.grantRole(BRIDGER_ROLE, bridger);
        vm.stopPrank();

        usdc.mint(address(dispatcher), BALANCE);
    }

    function test_adminTimelock_cannotSetMidasVault_onRain() public {
        vm.prank(adminTimelock);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        dispatcher.setMidasRedemptionVault(address(usdc), address(sink));

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.MidasRedemptionVaultNotSet.selector);
        dispatcher.redeemMidasToAsset(address(usdc), address(usdc), BALANCE, 0);

        assertEq(dispatcher.getMidasRedemptionVault(address(usdc)), address(0));
        _assertNotDrained();
    }

    function test_adminTimelock_cannotSetLiquidQueue_onRain() public {
        vm.prank(adminTimelock);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        dispatcher.setLiquidAssetWithdrawQueue(address(usdc), address(sink));

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.LiquidWithdrawConfigNotSet.selector);
        dispatcher.withdrawLiquidAsset(address(usdc), address(usdc), uint128(BALANCE), 0, 0, 0);

        assertEq(dispatcher.getLiquidAssetWithdrawQueue(address(usdc)), address(0));
        _assertNotDrained();
    }

    function test_adminTimelock_cannotSetFraxCustodian_onRain() public {
        vm.prank(adminTimelock);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        dispatcher.setFraxConfig(address(usdc), address(sink), address(0), address(0));

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.FraxConfigNotSet.selector);
        dispatcher.redeemFraxToUsdc(BALANCE, 0);

        _assertFraxConfigUnset();
        _assertNotDrained();
    }

    function test_adminTimelock_cannotSetFraxRemoteHop_onRain() public {
        vm.prank(adminTimelock);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        dispatcher.setFraxConfig(address(usdc), address(sink), address(sink), attacker);

        vm.prank(bridger);
        vm.expectRevert(SettlementDispatcherV2.FraxConfigNotSet.selector);
        dispatcher.redeemFraxAsync(BALANCE);

        _assertFraxConfigUnset();
        _assertNotDrained();
    }

    function _assertFraxConfigUnset() internal view {
        (address fraxUsd, address fraxCustodian, address fraxRemoteHop, address recipient) = dispatcher.getFraxConfig();
        assertEq(fraxUsd, address(0));
        assertEq(fraxCustodian, address(0));
        assertEq(fraxRemoteHop, address(0));
        assertEq(recipient, address(0));
    }

    function _assertNotDrained() internal view {
        assertEq(usdc.balanceOf(address(dispatcher)), BALANCE, "dispatcher balance");
        assertEq(usdc.balanceOf(attacker), 0, "attacker balance");
    }
}

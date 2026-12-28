// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import { UUPSProxy } from "../../../src/UUPSProxy.sol";
import { MidasModule } from "../../../src/modules/midas/MidasModule.sol";
import { SafeAssetRecoveryModule } from "../../../src/modules/recovery/SafeAssetRecoveryModule.sol";
import { RoleRegistry } from "../../../src/role-registry/RoleRegistry.sol";
import { SafeTestSetup } from "../SafeTestSetup.t.sol";

/// @notice Modules that used to be deployed as plain contracts now sit behind UUPS proxies
contract ModuleProxiesTest is SafeTestSetup {
    MidasModule internal midasImpl;
    MidasModule internal midas;

    address internal midasToken = makeAddr("midasToken");
    address internal depositVault = makeAddr("depositVault");
    address internal redemptionVault = makeAddr("redemptionVault");

    function setUp() public override {
        super.setUp();

        midasImpl = new MidasModule(address(dataProvider));
        midas = MidasModule(address(new UUPSProxy(address(midasImpl), abi.encodeCall(MidasModule.initialize, (address(roleRegistry), _one(midasToken), _one(depositVault), _one(redemptionVault))))));
    }

    function test_initialize_setsRoleRegistryAndConfig() public view {
        assertEq(address(midas.roleRegistry()), address(roleRegistry));
        (address deposit, address redemption) = midas.vaults(midasToken);
        assertEq(deposit, depositVault);
        assertEq(redemption, redemptionVault);
    }

    function test_initialize_cannotRunTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        midas.initialize(address(roleRegistry), _one(midasToken), _one(depositVault), _one(redemptionVault));
    }

    function test_initialize_disabledOnImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        midasImpl.initialize(address(roleRegistry), _one(midasToken), _one(depositVault), _one(redemptionVault));

        (address deposit,) = midasImpl.vaults(midasToken);
        assertEq(deposit, address(0));
    }

    function test_upgrade_onlyRoleRegistryOwner() public {
        address newImpl = address(new MidasModule(address(dataProvider)));

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(RoleRegistry.OnlyUpgrader.selector);
        midas.upgradeToAndCall(newImpl, "");
    }

    function test_upgrade_keepsAddressAndState() public {
        address newImpl = address(new MidasModule(address(dataProvider)));

        vm.prank(owner);
        midas.upgradeToAndCall(newImpl, "");

        assertEq(address(uint160(uint256(vm.load(address(midas), bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1))))), newImpl);
        (address deposit, address redemption) = midas.vaults(midasToken);
        assertEq(deposit, depositVault);
        assertEq(redemption, redemptionVault);
        assertTrue(midas.everConfigured(midasToken));
    }

    function test_pauseRoles_applyToConvertedModule() public {
        SafeAssetRecoveryModule recovery = SafeAssetRecoveryModule(address(new UUPSProxy(address(new SafeAssetRecoveryModule(address(dataProvider))), abi.encodeCall(SafeAssetRecoveryModule.initialize, (address(roleRegistry))))));

        vm.prank(pauser);
        vm.expectRevert(RoleRegistry.OnlyPauseAdmin.selector);
        recovery.pause();

        vm.prank(pauser);
        recovery.pauseUntil(4 hours);
        assertTrue(recovery.paused());

        vm.warp(block.timestamp + 4 hours);
        assertFalse(recovery.paused());

        vm.prank(unpauser);
        recovery.pause();
        vm.prank(pauser);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        recovery.pauseUntil(4 hours);
    }

    function _one(address a) internal pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = a;
    }
}

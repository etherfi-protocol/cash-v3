// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { stdJson } from "forge-std/StdJson.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import { ICashModule } from "../../../../src/interfaces/ICashModule.sol";
import { CashModuleCore } from "../../../../src/modules/cash/CashModuleCore.sol";
import { CashModuleSetters } from "../../../../src/modules/cash/CashModuleSetters.sol";
import { CashEventEmitter } from "../../../../src/modules/cash/CashEventEmitter.sol";
import { CashLendLib } from "../../../../src/modules/cash/CashLendLib.sol";
import { RoleRegistry } from "../../../../src/role-registry/RoleRegistry.sol";
import { BinSponsor } from "../../../../scripts/utils/BinSponsor.sol";

/**
 * @title SettlementDispatcherMigrationForkTest
 * @notice Replays the upgrade transaction on live Optimism: upgrade CashModuleCore, CashModuleSetters and
 *         CashEventEmitter, then move the four named settlement dispatchers into `settlementDispatchers`
 *         with setSettlementDispatcher. Every bin sponsor must resolve to the same dispatcher as before.
 * @dev Run: TEST_CHAIN=10 OPTIMISM_RPC=<rpc> forge test --match-contract SettlementDispatcherMigrationForkTest
 */
contract SettlementDispatcherMigrationForkTest is Test {
    using stdJson for string;

    ICashModule internal cashModule;
    address internal cashEventEmitter;
    address internal dataProvider;
    address internal timelock;

    function setUp() public {
        vm.createSelectFork(vm.envOr("OPTIMISM_RPC", string("https://mainnet.optimism.io")));

        string memory deployments = vm.readFile(string.concat(vm.projectRoot(), "/deployments/mainnet/10/deployments.json"));
        cashModule = ICashModule(deployments.readAddress(".addresses.CashModule"));
        cashEventEmitter = deployments.readAddress(".addresses.CashEventEmitter");
        dataProvider = deployments.readAddress(".addresses.EtherFiDataProvider");
        timelock = RoleRegistry(deployments.readAddress(".addresses.RoleRegistry")).owner();
    }

    function test_upgradeThenMove_keepsEveryBinSponsorOnItsDispatcher() public {
        address[4] memory before;
        for (uint8 i = 0; i < 4; i++) {
            before[i] = cashModule.getSettlementDispatcher(i);
            assertTrue(before[i] != address(0));
        }

        vm.startPrank(timelock);
        _upgrade();
        for (uint8 i = 0; i < 4; i++) cashModule.setSettlementDispatcher(i, before[i]);
        vm.stopPrank();

        for (uint8 i = 0; i < 4; i++) {
            assertEq(cashModule.getSettlementDispatcher(i), before[i], "bin sponsor moved to a different dispatcher");
            assertTrue(cashModule.isAllowedLendRecipient(before[i], false), "dispatcher no longer an allowed lend recipient");
        }

        vm.expectRevert(CashLendLib.SettlementDispatcherNotSetForBinSponsor.selector);
        cashModule.getSettlementDispatcher(BinSponsor.Corporate);
    }

    /// The upgrade alone leaves the mapping empty, so the dispatcher moves must run in the same transaction.
    function test_upgradeWithoutMove_breaksExistingBinSponsors() public {
        vm.startPrank(timelock);
        _upgrade();
        vm.stopPrank();

        for (uint8 i = 0; i < 4; i++) {
            vm.expectRevert(CashLendLib.SettlementDispatcherNotSetForBinSponsor.selector);
            cashModule.getSettlementDispatcher(i);
        }
    }

    function _upgrade() internal {
        UUPSUpgradeable(address(cashModule)).upgradeToAndCall(address(new CashModuleCore(dataProvider)), "");
        cashModule.setCashModuleSettersAddress(address(new CashModuleSetters(dataProvider)));
        UUPSUpgradeable(cashEventEmitter).upgradeToAndCall(address(new CashEventEmitter(address(cashModule))), "");
    }
}

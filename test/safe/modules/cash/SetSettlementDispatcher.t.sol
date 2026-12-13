// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";

import { ICashModule, Mode, Cashback } from "../../../../src/interfaces/ICashModule.sol";
import { BinSponsor } from "../../../../scripts/utils/BinSponsor.sol";
import { CashEventEmitter, CashModuleTestSetup } from "./CashModuleTestSetup.t.sol";
import { RoleRegistry } from "../../../../src/role-registry/RoleRegistry.sol";
import { UpgradeableProxy } from "../../../../src/utils/UpgradeableProxy.sol";
import { CashLendLib } from "../../../../src/modules/cash/CashLendLib.sol";
import { CashModuleStorageContract } from "../../../../src/modules/cash/CashModuleStorageContract.sol";

contract CashModuleSetSettlementDispatcherTest is CashModuleTestSetup {
    function setUp() public override {
        super.setUp();
    }

    function test_setSettlementDispatcher_Rain() public {
        address newDispatcher = makeAddr("newRainDispatcher");
        
        // Store current settlement dispatcher to verify the event
        address oldDispatcher = cashModule.getSettlementDispatcher(BinSponsor.Rain);
        
        // Verify event emission
        vm.expectEmit(true, true, true, true);
        emit CashEventEmitter.SettlementDispatcheUpdated(BinSponsor.Rain, oldDispatcher, newDispatcher);
        
        // Set new settlement dispatcher
        vm.prank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Rain, newDispatcher);
        
        // Verify the settlement dispatcher has been updated
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Rain), newDispatcher);
    }
    
    function test_setSettlementDispatcher_Reap() public {
        address newDispatcher = makeAddr("newReapDispatcher");
        
        // Store current settlement dispatcher to verify the event
        address oldDispatcher = cashModule.getSettlementDispatcher(BinSponsor.Reap);
        
        // Verify event emission
        vm.expectEmit(true, true, true, true);
        emit CashEventEmitter.SettlementDispatcheUpdated(BinSponsor.Reap, oldDispatcher, newDispatcher);
        
        // Set new settlement dispatcher
        vm.prank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Reap, newDispatcher);
        
        // Verify the settlement dispatcher has been updated
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Reap), newDispatcher);
    }
    
    function test_setSettlementDispatcher_failsForNonController() public {
        address newDispatcher = makeAddr("newDispatcher");
        address nonController = makeAddr("nonController");
        
        // Attempt to set new settlement dispatcher with non-controller account
        vm.prank(nonController);
        vm.expectRevert(UpgradeableProxy.OnlyRoleRegistryOwner.selector);
        cashModule.setSettlementDispatcher(BinSponsor.Rain, newDispatcher);
    }
    
    function test_setSettlementDispatcher_failsForZeroAddress() public {
        // Attempt to set zero address as settlement dispatcher
        vm.prank(owner);
        vm.expectRevert(ICashModule.InvalidInput.selector);
        cashModule.setSettlementDispatcher(BinSponsor.Rain, address(0));
    }
    
    function test_setSettlementDispatcher_multipleUpdates() public {
        address firstDispatcher = makeAddr("firstDispatcher");
        address secondDispatcher = makeAddr("secondDispatcher");
        
        // First update for Rain
        vm.startPrank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Rain, firstDispatcher);
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Rain), firstDispatcher);
        
        // Second update for Rain
        cashModule.setSettlementDispatcher(BinSponsor.Rain, secondDispatcher);
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Rain), secondDispatcher);
        
        // First update for Reap
        cashModule.setSettlementDispatcher(BinSponsor.Reap, firstDispatcher);
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Reap), firstDispatcher);
        
        // Second update for Reap (secondDispatcher serves Rain, so Reap takes a third address)
        address thirdDispatcher = makeAddr("thirdDispatcher");
        cashModule.setSettlementDispatcher(BinSponsor.Reap, thirdDispatcher);
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Reap), thirdDispatcher);
        vm.stopPrank();
    }
    
    function test_setSettlementDispatcher_spendWithNewDispatcher() public {
        // Configure a new settlement dispatcher for Reap
        address newDispatcher = makeAddr("newReapDispatcher");
        vm.prank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Reap, newDispatcher);
        
        // Verify the settlement dispatcher has been updated
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Reap), newDispatcher);
        
        // Setup a spend transaction
        uint256 spendAmountInUsd = 50e6; // $50 in USDC
        uint256 tokenAmount = debtManager.convertUsdToCollateralToken(address(usdc), spendAmountInUsd);
        
        // Fund the safe
        deal(address(usdc), address(safe), tokenAmount);
        
        // Prepare spend parameters
        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = spendAmountInUsd;
        
        // Track initial balance of the new dispatcher
        uint256 dispatcherBalanceBefore = usdc.balanceOf(newDispatcher);

        Cashback[] memory cashbacks;
        
        // Execute spend to verify tokens go to the new dispatcher
        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), txId, BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);
        
        // Verify tokens were transferred to the new settlement dispatcher
        assertEq(usdc.balanceOf(address(safe)), 0);
        assertEq(usdc.balanceOf(newDispatcher), dispatcherBalanceBefore + tokenAmount);
        
        // Original settlement dispatcher should not have received tokens
        assertEq(usdc.balanceOf(address(settlementDispatcherReap)), 0);
    }
    
    function test_setSettlementDispatcher_differentDispatchersForDifferentBinSponsors() public {
        address rainDispatcher = makeAddr("rainDispatcher");
        address reapDispatcher = makeAddr("reapDispatcher");
        
        // Set different dispatchers for each bin sponsor
        vm.startPrank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Rain, rainDispatcher);
        cashModule.setSettlementDispatcher(BinSponsor.Reap, reapDispatcher);
        vm.stopPrank();
        
        // Verify dispatchers were set correctly
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Rain), rainDispatcher);
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Reap), reapDispatcher);
        
        // Setup a spend transaction
        uint256 spendAmountInUsd = 50e6; // $50 in USDC
        uint256 tokenAmount = debtManager.convertUsdToCollateralToken(address(usdc), spendAmountInUsd);
        
        // Fund the safe
        deal(address(usdc), address(safe), tokenAmount * 2); // Fund enough for two transactions
        
        // Prepare spend parameters
        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = spendAmountInUsd;
        
        // Track initial balances
        uint256 rainDispatcherBalanceBefore = usdc.balanceOf(rainDispatcher);
        uint256 reapDispatcherBalanceBefore = usdc.balanceOf(reapDispatcher);

        Cashback[] memory cashbacks;
        
        // Execute spend with Rain bin sponsor
        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), txId, BinSponsor.Rain, spendTokens, spendAmounts, cashbacks);
        
        // Verify tokens went to Rain dispatcher
        assertEq(usdc.balanceOf(rainDispatcher), rainDispatcherBalanceBefore + tokenAmount);
        assertEq(usdc.balanceOf(reapDispatcher), reapDispatcherBalanceBefore); // No change
        
        // Execute another spend with Reap bin sponsor
        bytes32 txId2 = keccak256("txId2");
        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), txId2, BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);
        
        // Verify tokens went to Reap dispatcher
        assertEq(usdc.balanceOf(rainDispatcher), rainDispatcherBalanceBefore + tokenAmount); // No change
        assertEq(usdc.balanceOf(reapDispatcher), reapDispatcherBalanceBefore + tokenAmount);
    }

    function test_getSettlementDispatcher_revertsForUnsetBinSponsor() public {
        vm.expectRevert(CashLendLib.SettlementDispatcherNotSetForBinSponsor.selector);
        cashModule.getSettlementDispatcher(BinSponsor.Corporate);

        vm.expectRevert(CashLendLib.SettlementDispatcherNotSetForBinSponsor.selector);
        cashModule.getSettlementDispatcher(type(uint8).max);
    }

    function test_setSettlementDispatcher_Corporate() public {
        address corporateDispatcher = makeAddr("corporateDispatcher");

        vm.expectEmit(true, true, true, true);
        emit CashEventEmitter.SettlementDispatcheUpdated(BinSponsor.Corporate, address(0), corporateDispatcher);

        vm.prank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, corporateDispatcher);

        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Corporate), corporateDispatcher);
    }

    function test_setSettlementDispatcher_newBinSponsorDoesNotTouchExistingOnes() public {
        address reap = cashModule.getSettlementDispatcher(BinSponsor.Reap);
        address rain = cashModule.getSettlementDispatcher(BinSponsor.Rain);
        address newDispatcher = makeAddr("newDispatcher");

        vm.prank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, newDispatcher);

        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Reap), reap);
        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Rain), rain);
    }

    function testFuzz_setSettlementDispatcher_anyNewBinSponsor(uint8 binSponsor, address dispatcher) public {
        binSponsor = uint8(bound(binSponsor, BinSponsor.Corporate, type(uint8).max));
        vm.assume(dispatcher != address(0));
        vm.assume(!cashModule.isAllowedLendRecipient(dispatcher, false)); // not already some bin sponsor's dispatcher

        vm.prank(owner);
        cashModule.setSettlementDispatcher(binSponsor, dispatcher);

        assertEq(cashModule.getSettlementDispatcher(binSponsor), dispatcher);
    }

    function test_setSettlementDispatcher_spendWithCorporateDispatcher() public {
        address corporateDispatcher = makeAddr("corporateDispatcher");
        vm.prank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, corporateDispatcher);

        uint256 spendAmountInUsd = 50e6;
        uint256 tokenAmount = debtManager.convertUsdToCollateralToken(address(usdc), spendAmountInUsd);
        deal(address(usdc), address(safe), tokenAmount);

        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = spendAmountInUsd;
        Cashback[] memory cashbacks;

        vm.prank(etherFiWallet);
        cashModule.spend(address(safe), txId, BinSponsor.Corporate, spendTokens, spendAmounts, cashbacks);

        assertEq(usdc.balanceOf(address(safe)), 0);
        assertEq(usdc.balanceOf(corporateDispatcher), tokenAmount);
    }

    function test_spend_revertsForUnsetBinSponsor() public {
        uint256 spendAmountInUsd = 50e6;
        deal(address(usdc), address(safe), debtManager.convertUsdToCollateralToken(address(usdc), spendAmountInUsd));

        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = spendAmountInUsd;
        Cashback[] memory cashbacks;

        vm.prank(etherFiWallet);
        vm.expectRevert(CashLendLib.SettlementDispatcherNotSetForBinSponsor.selector);
        cashModule.spend(address(safe), txId, BinSponsor.Corporate, spendTokens, spendAmounts, cashbacks);
    }

    function test_isAllowedLendRecipient_tracksMappedDispatchers() public {
        address first = makeAddr("firstCorporate");
        address second = makeAddr("secondCorporate");
        assertFalse(cashModule.isAllowedLendRecipient(first, false));

        vm.startPrank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, first);
        assertTrue(cashModule.isAllowedLendRecipient(first, false));
        assertTrue(cashModule.isAllowedLendRecipient(first, true));

        // Replacing it revokes the old address
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, second);
        vm.stopPrank();
        assertFalse(cashModule.isAllowedLendRecipient(first, false));
        assertTrue(cashModule.isAllowedLendRecipient(second, false));
    }

    function test_setSettlementDispatcher_revertsWhenDispatcherServesAnotherBinSponsor() public {
        address corporate = makeAddr("corporateDispatcher");

        vm.startPrank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, corporate);

        vm.expectRevert(CashModuleStorageContract.SettlementDispatcherAlreadyInUse.selector);
        cashModule.setSettlementDispatcher(5, corporate);

        // An existing bin sponsor's dispatcher cannot be reused either
        address rain = cashModule.getSettlementDispatcher(BinSponsor.Rain);
        vm.expectRevert(CashModuleStorageContract.SettlementDispatcherAlreadyInUse.selector);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, rain);
        vm.stopPrank();

        assertEq(cashModule.getSettlementDispatcher(BinSponsor.Corporate), corporate);
    }

    function test_setSettlementDispatcher_releasedDispatcherCanServeAnotherBinSponsor() public {
        address dispatcher = makeAddr("movingDispatcher");

        vm.startPrank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, dispatcher);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, makeAddr("replacement"));
        cashModule.setSettlementDispatcher(5, dispatcher);
        vm.stopPrank();

        assertEq(cashModule.getSettlementDispatcher(5), dispatcher);
        assertTrue(cashModule.isAllowedLendRecipient(dispatcher, false));
    }

    function test_isAllowedLendRecipient_resettingSameDispatcherKeepsItAllowedOnce() public {
        address corporate = makeAddr("corporateDispatcher");
        address other = makeAddr("otherDispatcher");

        vm.startPrank(owner);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, corporate);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, corporate);
        cashModule.setSettlementDispatcher(BinSponsor.Corporate, other);
        vm.stopPrank();

        assertFalse(cashModule.isAllowedLendRecipient(corporate, false), "re-setting the same address does not leak a reference");
    }
}

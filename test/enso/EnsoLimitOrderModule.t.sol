// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { UUPSProxy } from "../../src/UUPSProxy.sol";
import { EnsoLimitOrderModule } from "../../src/enso/EnsoLimitOrderModule.sol";
import { CashVerificationLib } from "../../src/libraries/CashVerificationLib.sol";
import { MockERC20 } from "../../src/mocks/MockERC20.sol";
import { ModuleBase } from "../../src/modules/ModuleBase.sol";
import { RoleRegistry } from "../../src/role-registry/RoleRegistry.sol";
import { UpgradeableProxy } from "../../src/utils/UpgradeableProxy.sol";
import { SafeTestSetup } from "../safe/SafeTestSetup.t.sol";

/// @dev Stands in for the Enso Router: pulls the input from the caller (the safe) and pays the output.
contract LimitOrderRouterStub {
    function swapTo(address srcToken, uint256 srcAmount, address dstToken, address recipient, uint256 dstAmount) external {
        IERC20(srcToken).transferFrom(msg.sender, address(this), srcAmount);
        IERC20(dstToken).transfer(recipient, dstAmount);
    }
}

contract EnsoLimitOrderModuleTest is SafeTestSetup {
    using MessageHashUtils for bytes32;

    EnsoLimitOrderModule internal module;
    LimitOrderRouterStub internal ensoRouter;
    MockERC20 internal dstToken;
    address internal keeper = makeAddr("keeper");
    address internal filler = makeAddr("filler");
    address internal moduleAdmin = makeAddr("moduleAdmin");

    uint256 internal constant SRC_AMOUNT = 1000e6;
    uint256 internal constant MIN_OUT = 5e18;
    uint64 internal constant FILL_WINDOW = 60;
    uint64 internal constant MAX_OPEN_ORDERS = 3;

    function setUp() public override {
        super.setUp();

        ensoRouter = new LimitOrderRouterStub();
        dstToken = new MockERC20("Output", "OUT", 18);
        dstToken.mint(address(ensoRouter), 1000e18);

        address moduleImpl = address(new EnsoLimitOrderModule(address(dataProvider)));
        module = EnsoLimitOrderModule(address(new UUPSProxy(moduleImpl, abi.encodeCall(EnsoLimitOrderModule.initialize, (address(roleRegistry), address(ensoRouter), FILL_WINDOW, MAX_OPEN_ORDERS)))));

        address[] memory mods = new address[](1);
        mods[0] = address(module);
        bool[] memory shouldWhitelist = new bool[](1);
        shouldWhitelist[0] = true;

        vm.startPrank(owner);
        dataProvider.configureModules(mods, shouldWhitelist);
        cashModule.configureModulesCanRequestWithdraw(mods, shouldWhitelist);
        roleRegistry.grantRole(keccak256("ADMIN_TIMELOCK_ROLE"), moduleAdmin);
        roleRegistry.grantRole(module.ENSO_LIMIT_ORDER_KEEPER_ROLE(), keeper);
        roleRegistry.grantRole(module.ENSO_LIMIT_ORDER_FILLER_ROLE(), filler);
        vm.stopPrank();

        bytes[] memory setupData = new bytes[](1);
        _configureModules(mods, shouldWhitelist, setupData);

        deal(address(usdc), address(safe), SRC_AMOUNT);
    }

    // ---- Config ----

    function test_initialize_revertsOnZeroConfig() public {
        address impl = address(new EnsoLimitOrderModule(address(dataProvider)));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeCall(EnsoLimitOrderModule.initialize, (address(roleRegistry), address(0), FILL_WINDOW, MAX_OPEN_ORDERS)));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeCall(EnsoLimitOrderModule.initialize, (address(roleRegistry), address(ensoRouter), 0, MAX_OPEN_ORDERS)));
        vm.expectRevert(ModuleBase.InvalidInput.selector);
        new UUPSProxy(impl, abi.encodeCall(EnsoLimitOrderModule.initialize, (address(roleRegistry), address(ensoRouter), FILL_WINDOW, 0)));
    }

    function test_setters_onlyAdminTimelock() public {
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.setEnsoRouter(address(1));
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.setFillWindow(1);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.setMaxOpenOrdersPerSafe(1);

        vm.startPrank(moduleAdmin);
        module.setEnsoRouter(address(1));
        module.setFillWindow(30);
        module.setMaxOpenOrdersPerSafe(7);
        vm.stopPrank();
        assertEq(module.getEnsoRouter(), address(1));
        assertEq(module.getFillWindow(), 30);
        assertEq(module.getMaxOpenOrdersPerSafe(), 7);
    }

    // ---- placeOrder ----

    function test_placeOrder_storesOrderWithoutMovingFundsOrPlacingHold() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        bytes32 expectedId = module.getOrderId(address(safe), order);
        (address[] memory signers, bytes[] memory sigs) = _signPlace(order);

        vm.expectEmit(true, true, false, true, address(module));
        emit EnsoLimitOrderModule.OrderPlaced(address(safe), expectedId, order);
        bytes32 orderId = module.placeOrder(address(safe), order, signers, sigs);

        assertEq(orderId, expectedId);
        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Open));
        assertEq(module.getOrder(orderId).safe, address(safe));
        assertEq(module.getOpenOrderCount(address(safe)), 1);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);
        assertTrue(module.canTrigger(address(safe), orderId));
    }

    function test_placeOrder_revertsOnInvalidTerms() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        order.dstToken = address(usdc);
        _expectPlaceRevert(order, ModuleBase.InvalidInput.selector);

        order = _baseOrder();
        order.dstToken = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
        _expectPlaceRevert(order, ModuleBase.InvalidInput.selector);

        order = _baseOrder();
        order.minOut = 0;
        _expectPlaceRevert(order, ModuleBase.InvalidInput.selector);

        order = _baseOrder();
        order.deadline = block.timestamp;
        _expectPlaceRevert(order, ModuleBase.InvalidInput.selector);

        order = _baseOrder();
        order.startTime = order.deadline;
        _expectPlaceRevert(order, ModuleBase.InvalidInput.selector);
    }

    function test_placeOrder_revertsOnBadSignature() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        (address[] memory signers, bytes[] memory sigs) = _signPlace(order);
        order.minOut = 1;
        vm.expectRevert(EnsoLimitOrderModule.InvalidSignatures.selector);
        module.placeOrder(address(safe), order, signers, sigs);
    }

    function test_placeOrder_revertsOnDuplicateAndAllowsNewSalt() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        _place(order);
        _expectPlaceRevert(order, EnsoLimitOrderModule.OrderAlreadyExists.selector);

        order.salt = bytes32(uint256(2));
        _place(order);
        assertEq(module.getOpenOrderCount(address(safe)), 2);
    }

    function test_placeOrder_revertsPastOpenOrderCap() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        for (uint256 i = 0; i < MAX_OPEN_ORDERS; i++) {
            order.salt = bytes32(i + 1);
            _place(order);
        }
        order.salt = bytes32(uint256(99));
        _expectPlaceRevert(order, EnsoLimitOrderModule.TooManyOpenOrders.selector);
    }

    function test_placeOrder_revertsWhenPaused() public {
        vm.prank(pauser);
        module.pause();
        _expectPlaceRevert(_baseOrder(), PausableUpgradeable.EnforcedPause.selector);
    }

    // ---- cancelOrder ----

    function test_cancelOrder_closesOrder() public {
        bytes32 orderId = _place(_baseOrder());
        (address[] memory signers, bytes[] memory sigs) = _signCancel(orderId);

        vm.expectEmit(true, true, false, false, address(module));
        emit EnsoLimitOrderModule.OrderCancelled(address(safe), orderId);
        module.cancelOrder(address(safe), orderId, signers, sigs);

        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Cancelled));
        assertEq(module.getOpenOrderCount(address(safe)), 0);
        assertFalse(module.canTrigger(address(safe), orderId));
    }

    function test_cancelOrder_signatureIsBoundToTheOrder() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        bytes32 orderA = _place(order);
        order.salt = bytes32(uint256(2));
        bytes32 orderB = _place(order);

        (address[] memory signers, bytes[] memory sigs) = _signCancel(orderA);
        vm.expectRevert(EnsoLimitOrderModule.InvalidSignatures.selector);
        module.cancelOrder(address(safe), orderB, signers, sigs);
    }

    function test_cancelOrder_worksWhilePausedAndReleasesHoldOfFillInFlight() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));

        vm.prank(pauser);
        module.pause();

        (address[] memory signers, bytes[] memory sigs) = _signCancel(orderId);
        module.cancelOrder(address(safe), orderId, signers, sigs);

        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Cancelled));
        assertEq(module.getFill(address(safe)).orderId, bytes32(0));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);
    }

    function test_cancelOrder_revertsForUnknownOrClosedOrder() public {
        bytes32 orderId = _place(_baseOrder());
        (address[] memory signers, bytes[] memory sigs) = _signCancel(orderId);
        vm.expectRevert(EnsoLimitOrderModule.OrderNotFound.selector);
        module.cancelOrder(address(safe), keccak256("unknown"), signers, sigs);

        module.cancelOrder(address(safe), orderId, signers, sigs);
        vm.expectRevert(EnsoLimitOrderModule.OrderNotOpen.selector);
        module.cancelOrder(address(safe), orderId, signers, sigs);
    }

    function test_disabledModule_cannotBeTriggeredButOrderCanStillBeCancelled() public {
        bytes32 orderId = _place(_baseOrder());
        (address[] memory signers, bytes[] memory sigs) = _signCancel(orderId);
        _setModuleEnabled(false);
        assertFalse(module.canTrigger(address(safe), orderId));

        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.ModuleNotEnabled.selector);
        module.triggerFill(address(safe), orderId);

        module.cancelOrder(address(safe), orderId, signers, sigs);
        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Cancelled));
    }

    function test_fill_ignoresOutputSentStraightToTheSafe() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);
        _warpPastDelay();

        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.InsufficientOutputAmount.selector);
        module.fill(address(safe), orderId, abi.encodeCall(LimitOrderRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(dstToken), address(safe), MIN_OUT)));
    }

    function test_fill_revertsWhileCashModuleDoesNotListTheModule() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        order.srcToken = address(dstToken);
        order.dstToken = address(usdc);
        dstToken.mint(address(safe), order.srcAmount);
        bytes32 orderId = _place(order);
        _trigger(orderId);

        address[] memory mods = new address[](1);
        mods[0] = address(module);
        vm.prank(owner);
        cashModule.configureModulesCanRequestWithdraw(mods, new bool[](1));

        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.ModuleNotEnabled.selector);
        module.fill(address(safe), orderId, hex"01");
    }

    function test_triggerFill_revertsWhileCashModuleDoesNotListTheModule() public {
        bytes32 orderId = _place(_baseOrder());
        address[] memory mods = new address[](1);
        mods[0] = address(module);
        vm.prank(owner);
        cashModule.configureModulesCanRequestWithdraw(mods, new bool[](1));

        assertFalse(module.canTrigger(address(safe), orderId));
        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.ModuleNotEnabled.selector);
        module.triggerFill(address(safe), orderId);
    }

    function test_releaseHold_cancelsAHoldLeftByAClearWhileDelisted() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);

        address[] memory mods = new address[](1);
        mods[0] = address(module);
        bool[] memory flags = new bool[](1);
        vm.prank(owner);
        cashModule.configureModulesCanRequestWithdraw(mods, flags);

        vm.warp(module.getFill(address(safe)).expiresAt + 1);
        module.clearExpiredFill(address(safe));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));

        flags[0] = true;
        vm.prank(owner);
        cashModule.configureModulesCanRequestWithdraw(mods, flags);
        module.releaseHold(address(safe));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);

        vm.expectRevert(EnsoLimitOrderModule.WithdrawalHoldMissing.selector);
        module.releaseHold(address(safe));
    }

    function test_recoverToSafe_onlyAdminTimelock() public {
        dstToken.mint(address(module), 1e18);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        module.recoverToSafe(address(safe), address(dstToken), 1e18);

        uint256 balanceBefore = dstToken.balanceOf(address(safe));
        vm.prank(moduleAdmin);
        module.recoverToSafe(address(safe), address(dstToken), 1e18);
        assertEq(dstToken.balanceOf(address(safe)) - balanceBefore, 1e18);
        assertEq(dstToken.balanceOf(address(module)), 0);
    }

    // ---- triggerFill ----

    function test_triggerFill_onlyKeeper() public {
        bytes32 orderId = _place(_baseOrder());
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        module.triggerFill(address(safe), orderId);
        vm.prank(filler);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        module.triggerFill(address(safe), orderId);
    }

    function test_triggerFill_placesHoldAndRecordsFill() public {
        bytes32 orderId = _place(_baseOrder());
        uint256 executableAt = block.timestamp + _delay();

        vm.expectEmit(true, true, false, true, address(module));
        emit EnsoLimitOrderModule.FillTriggered(address(safe), orderId, executableAt, executableAt + FILL_WINDOW);
        _trigger(orderId);

        EnsoLimitOrderModule.Fill memory current = module.getFill(address(safe));
        assertEq(current.orderId, orderId);
        assertEq(current.executableAt, executableAt);
        assertEq(current.expiresAt, executableAt + FILL_WINDOW);
        assertTrue(current.hasWithdrawalHold);
        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.FillTriggered));
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.recipient, address(module));
        assertEq(cashModule.getPendingWithdrawalAmount(address(safe), address(usdc)), SRC_AMOUNT);
        assertFalse(module.canTrigger(address(safe), orderId));
    }

    function test_triggerFill_revertsBeforeStartTime() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        order.startTime = block.timestamp + 1 hours;
        bytes32 orderId = _place(order);
        assertFalse(module.canTrigger(address(safe), orderId));

        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.OrderNotStarted.selector);
        module.triggerFill(address(safe), orderId);

        vm.warp(order.startTime);
        _trigger(orderId);
    }

    function test_triggerFill_revertsWhenHoldWouldMatureAfterDeadline() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        order.deadline = block.timestamp + _delay();
        bytes32 orderId = _place(order);
        vm.warp(block.timestamp + 1);

        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.OrderDeadlinePassed.selector);
        module.triggerFill(address(safe), orderId);
    }

    function test_triggerFill_oneFillInFlightPerSafe() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        bytes32 orderA = _place(order);
        order.salt = bytes32(uint256(2));
        bytes32 orderB = _place(order);
        _trigger(orderA);

        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.FillAlreadyInFlight.selector);
        module.triggerFill(address(safe), orderB);
        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.OrderNotOpen.selector);
        module.triggerFill(address(safe), orderA);
    }

    function test_triggerFill_doesNotDisplaceAUserWithdrawal() public {
        bytes32 orderId = _place(_baseOrder());
        _requestUserWithdrawal(SRC_AMOUNT / 2);
        assertFalse(module.canTrigger(address(safe), orderId));

        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.WithdrawalSlotBusy.selector);
        module.triggerFill(address(safe), orderId);

        assertEq(cashModule.getPendingWithdrawalAmount(address(safe), address(usdc)), SRC_AMOUNT / 2);
    }

    function test_triggerFill_revertsWhenWithdrawalDelayIsZero() public {
        bytes32 orderId = _place(_baseOrder());
        vm.prank(moduleAdmin);
        cashModule.configureModuleWithdrawalDelay(address(module), 0, true);

        vm.prank(keeper);
        vm.expectRevert(EnsoLimitOrderModule.ZeroWithdrawalDelay.selector);
        module.triggerFill(address(safe), orderId);
    }

    // ---- fill ----

    function test_fill_onlyFiller() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);
        _warpPastDelay();
        vm.prank(keeper);
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        module.fill(address(safe), orderId, _route(MIN_OUT));
    }

    function test_fill_swapsReleasesHoldAndClosesOrder() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);
        _warpPastDelay();

        vm.expectEmit(true, true, false, true, address(module));
        emit EnsoLimitOrderModule.OrderFilled(address(safe), orderId, MIN_OUT + 1);
        vm.prank(filler);
        module.fill(address(safe), orderId, _route(MIN_OUT + 1));

        assertEq(dstToken.balanceOf(address(safe)), MIN_OUT + 1);
        assertEq(usdc.balanceOf(address(safe)), 0);
        assertEq(usdc.allowance(address(safe), address(ensoRouter)), 0);
        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Filled));
        assertEq(module.getFill(address(safe)).orderId, bytes32(0));
        assertEq(module.getOpenOrderCount(address(safe)), 0);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);
    }

    function test_fill_revertsBeforeHoldMatures() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);
        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.FillNotExecutable.selector);
        module.fill(address(safe), orderId, _route(MIN_OUT));
    }

    function test_fill_belowMinOutRevertsAndCanBeRetried() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);
        _warpPastDelay();

        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.InsufficientOutputAmount.selector);
        module.fill(address(safe), orderId, _route(MIN_OUT - 1));

        assertEq(module.getFill(address(safe)).orderId, orderId);
        assertEq(usdc.balanceOf(address(safe)), SRC_AMOUNT);

        vm.prank(filler);
        module.fill(address(safe), orderId, _route(MIN_OUT));
        assertEq(dstToken.balanceOf(address(safe)), MIN_OUT);
    }

    function test_fill_revertsWhenRouteTakesMoreThanTheSignedInput() public {
        deal(address(usdc), address(safe), SRC_AMOUNT * 2);
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);
        _warpPastDelay();

        bytes memory route = abi.encodeCall(LimitOrderRouterStub.swapTo, (address(usdc), SRC_AMOUNT + 1, address(dstToken), address(module), MIN_OUT));
        vm.prank(filler);
        vm.expectRevert();
        module.fill(address(safe), orderId, route);
    }

    function test_fill_revertsForWrongOrderEmptyRouteOrPastWindow() public {
        bytes32 orderId = _place(_baseOrder());
        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.NoFillInFlight.selector);
        module.fill(address(safe), orderId, _route(MIN_OUT));

        _trigger(orderId);
        _warpPastDelay();
        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.NoFillInFlight.selector);
        module.fill(address(safe), keccak256("other"), _route(MIN_OUT));
        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.EmptySwapData.selector);
        module.fill(address(safe), orderId, "");

        vm.warp(module.getFill(address(safe)).expiresAt + 1);
        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.FillWindowPassed.selector);
        module.fill(address(safe), orderId, _route(MIN_OUT));
    }

    function test_fill_noHoldInputFillsRightAfterTrigger() public {
        MockERC20 srcToken = new MockERC20("Trade only", "TRD", 18);
        srcToken.mint(address(safe), 10e18);
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        order.srcToken = address(srcToken);
        order.srcAmount = 10e18;
        bytes32 orderId = _place(order);

        _trigger(orderId);
        assertFalse(module.getFill(address(safe)).hasWithdrawalHold);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);

        bytes memory route = abi.encodeCall(LimitOrderRouterStub.swapTo, (address(srcToken), 10e18, address(dstToken), address(module), MIN_OUT));
        vm.prank(filler);
        module.fill(address(safe), orderId, route);
        assertEq(dstToken.balanceOf(address(safe)), MIN_OUT);
        assertEq(srcToken.balanceOf(address(safe)), 0);
    }

    // ---- Clearing a fill ----

    function test_clearExpiredFill_reopensOrderAndReleasesHold() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);

        vm.expectRevert(EnsoLimitOrderModule.FillNotExpired.selector);
        module.clearExpiredFill(address(safe));

        vm.warp(module.getFill(address(safe)).expiresAt + 1);
        vm.expectEmit(true, true, false, false, address(module));
        emit EnsoLimitOrderModule.FillCleared(address(safe), orderId);
        module.clearExpiredFill(address(safe));

        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Open));
        assertEq(module.getFill(address(safe)).orderId, bytes32(0));
        assertEq(module.getOpenOrderCount(address(safe)), 1);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);

        _trigger(orderId);
        assertEq(module.getFill(address(safe)).orderId, orderId);
    }

    function test_clearExpiredFill_revertsWithNoFill() public {
        vm.expectRevert(EnsoLimitOrderModule.NoFillInFlight.selector);
        module.clearExpiredFill(address(safe));
    }

    function test_userWithdrawalDuringHoldClearsFillButKeepsOrder() public {
        bytes32 orderId = _place(_baseOrder());
        _trigger(orderId);

        vm.expectEmit(true, true, false, false, address(module));
        emit EnsoLimitOrderModule.FillCleared(address(safe), orderId);
        _requestUserWithdrawal(SRC_AMOUNT / 2);

        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Open));
        assertEq(module.getFill(address(safe)).orderId, bytes32(0));
        assertEq(module.getOpenOrderCount(address(safe)), 1);
        assertEq(cashModule.getPendingWithdrawalAmount(address(safe), address(usdc)), SRC_AMOUNT / 2);
    }

    function test_cancelBridgeByCashModule_onlyCashModule() public {
        vm.expectRevert(UpgradeableProxy.Unauthorized.selector);
        module.cancelBridgeByCashModule(address(safe));
    }

    // ---- Expiry ----

    function test_cancelExpiredOrder_closesOrderAndItsFill() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        bytes32 orderId = _place(order);

        vm.expectRevert(EnsoLimitOrderModule.OrderNotExpired.selector);
        module.cancelExpiredOrder(address(safe), orderId);

        vm.warp(order.deadline - _delay());
        _trigger(orderId);
        vm.warp(order.deadline + 1);

        vm.expectEmit(true, true, false, false, address(module));
        emit EnsoLimitOrderModule.OrderExpired(address(safe), orderId);
        module.cancelExpiredOrder(address(safe), orderId);

        assertEq(uint8(module.getStatus(orderId)), uint8(EnsoLimitOrderModule.Status.Expired));
        assertEq(module.getFill(address(safe)).orderId, bytes32(0));
        assertEq(module.getOpenOrderCount(address(safe)), 0);
        assertEq(cashModule.getData(address(safe)).pendingWithdrawalRequest.tokens.length, 0);
    }

    function test_fill_revertsAfterOrderDeadline() public {
        EnsoLimitOrderModule.Order memory order = _baseOrder();
        order.deadline = block.timestamp + _delay() + 5;
        bytes32 orderId = _place(order);
        _trigger(orderId);

        vm.warp(order.deadline + 1);
        vm.prank(filler);
        vm.expectRevert(EnsoLimitOrderModule.OrderDeadlinePassed.selector);
        module.fill(address(safe), orderId, _route(MIN_OUT));
    }

    // ---- Helpers ----

    function _baseOrder() internal view returns (EnsoLimitOrderModule.Order memory) {
        return EnsoLimitOrderModule.Order({ srcToken: address(usdc), srcAmount: SRC_AMOUNT, dstToken: address(dstToken), minOut: MIN_OUT, startTime: 0, deadline: block.timestamp + 30 days, salt: bytes32(uint256(1)) });
    }

    function _route(uint256 amountOut) internal view returns (bytes memory) {
        return abi.encodeCall(LimitOrderRouterStub.swapTo, (address(usdc), SRC_AMOUNT, address(dstToken), address(module), amountOut));
    }

    function _signPlace(EnsoLimitOrderModule.Order memory order) internal view returns (address[] memory, bytes[] memory) {
        return _twoSig(keccak256(abi.encodePacked(keccak256("EnsoLimitOrderModule.placeOrder"), block.chainid, address(module), safe.nonce(), address(safe), abi.encode(order))).toEthSignedMessageHash());
    }

    function _signCancel(bytes32 orderId) internal view returns (address[] memory, bytes[] memory) {
        return _twoSig(keccak256(abi.encodePacked(keccak256("EnsoLimitOrderModule.cancelOrder"), block.chainid, address(module), address(safe), orderId)).toEthSignedMessageHash());
    }

    function _twoSig(bytes32 digest) internal view returns (address[] memory, bytes[] memory) {
        address[] memory signers = new address[](2);
        signers[0] = owner1;
        signers[1] = owner2;
        bytes[] memory sigs = new bytes[](2);
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(owner1Pk, digest);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(owner2Pk, digest);
        sigs[0] = abi.encodePacked(r1, s1, v1);
        sigs[1] = abi.encodePacked(r2, s2, v2);
        return (signers, sigs);
    }

    function _place(EnsoLimitOrderModule.Order memory order) internal returns (bytes32) {
        (address[] memory signers, bytes[] memory sigs) = _signPlace(order);
        return module.placeOrder(address(safe), order, signers, sigs);
    }

    function _expectPlaceRevert(EnsoLimitOrderModule.Order memory order, bytes4 selector) internal {
        (address[] memory signers, bytes[] memory sigs) = _signPlace(order);
        vm.expectRevert(selector);
        module.placeOrder(address(safe), order, signers, sigs);
    }

    function _trigger(bytes32 orderId) internal {
        vm.prank(keeper);
        module.triggerFill(address(safe), orderId);
    }

    function _requestUserWithdrawal(uint256 amount) internal {
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        address withdrawRecipient = makeAddr("withdrawRecipient");
        (address[] memory signers, bytes[] memory sigs) = _twoSig(keccak256(abi.encodePacked(CashVerificationLib.REQUEST_WITHDRAWAL_METHOD, block.chainid, address(safe), safe.nonce(), abi.encode(tokens, amounts, withdrawRecipient))).toEthSignedMessageHash());
        cashModule.requestWithdrawal(address(safe), tokens, amounts, withdrawRecipient, signers, sigs);
    }

    function _setModuleEnabled(bool enabled) internal {
        address[] memory mods = new address[](1);
        mods[0] = address(module);
        bool[] memory flags = new bool[](1);
        flags[0] = enabled;
        _configureModules(mods, flags, new bytes[](1));
    }

    function _delay() internal view returns (uint64) {
        return cashModule.getWithdrawalDelayForModule(address(module));
    }

    function _warpPastDelay() internal {
        vm.warp(block.timestamp + _delay());
    }
}

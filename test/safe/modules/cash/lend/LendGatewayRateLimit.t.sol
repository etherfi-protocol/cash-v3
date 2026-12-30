// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { IPriceProvider } from "../../../../../src/interfaces/IPriceProvider.sol";
import { LendGateway } from "../../../../../src/modules/lend-gateway/LendGateway.sol";
import { LendRateLimitLib } from "../../../../../src/modules/lend-gateway/LendRateLimitLib.sol";
import { RoleRegistry } from "../../../../../src/role-registry/RoleRegistry.sol";
import { CashGatewayTestSetup } from "./CashGatewayTestSetup.t.sol";

/**
 * @title LendGatewayRateLimitTest
 * @notice The 30-minute USD borrow and supply limits on the LendGateway, against a real Aave v4 instance.
 * @dev Run with:
 *      source .env && FOUNDRY_PROFILE=lend TEST_CHAIN=10 TEST_RPC="$OPTIMISM_RPC" forge test --match-path "test/safe/modules/cash/lend/LendGatewayRateLimit.t.sol"
 */
contract LendGatewayRateLimitTest is CashGatewayTestSetup {
    bool internal constant BORROW = true;
    bool internal constant SUPPLY = false;
    address internal constant MARKET = address(0);
    uint256 internal constant WINDOW = 30 minutes;

    // ----------------------------------------------------------------- setting limits

    function test_setRateLimit_newLimitStartsFull() public {
        vm.expectEmit(true, true, true, true, address(gw));
        emit LendRateLimitLib.RateLimitSet(BORROW, MARKET, 1_000_000e6);
        vm.prank(owner);
        gw.setRateLimit(BORROW, MARKET, 1_000_000e6);

        (uint64 capacity, uint64 available, uint64 refillRate) = gw.rateLimit(BORROW, MARKET);
        assertEq(capacity, 1_000_000e6);
        assertEq(available, 1_000_000e6, "a new bucket starts full");
        assertEq(refillRate, uint64(1_000_000e6) / uint64(WINDOW), "refills to capacity over the window");

        (capacity,,) = gw.rateLimit(SUPPLY, MARKET);
        assertEq(capacity, 0, "borrow and supply limits are separate");
    }

    /// Only ADMIN_TIMELOCK_ROLE can set, raise or remove a limit. ADMIN_ROLE alone cannot.
    function test_setRateLimit_onlyAdminTimelockRaisesOrRemoves() public {
        address adminOnly = makeAddr("adminOnly");
        address timelockOnly = makeAddr("timelockOnly");
        vm.startPrank(owner);
        roleRegistry.grantRole(roleRegistry.ADMIN_ROLE(), adminOnly);
        roleRegistry.grantRole(roleRegistry.ADMIN_TIMELOCK_ROLE(), timelockOnly);
        vm.stopPrank();

        vm.prank(makeAddr("outsider"));
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        gw.setRateLimit(BORROW, MARKET, 100e6);

        vm.prank(adminOnly);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        gw.setRateLimit(BORROW, MARKET, 100e6);

        // The operator cannot create a limit
        vm.prank(pauser);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        gw.setRateLimit(BORROW, MARKET, 100e6);

        vm.prank(timelockOnly);
        gw.setRateLimit(BORROW, MARKET, 100e6);

        // The operator cannot raise it, keep it the same, or remove it
        vm.startPrank(pauser);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        gw.setRateLimit(BORROW, MARKET, 200e6);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        gw.setRateLimit(BORROW, MARKET, 100e6);
        vm.expectRevert(RoleRegistry.OnlyAdminTimelock.selector);
        gw.setRateLimit(BORROW, MARKET, 0);
        vm.stopPrank();

        vm.startPrank(timelockOnly);
        gw.setRateLimit(BORROW, MARKET, 200e6);
        (uint64 capacity,,) = gw.rateLimit(BORROW, MARKET);
        assertEq(capacity, 200e6, "timelock raised the limit");

        gw.setRateLimit(BORROW, MARKET, 0);
        (capacity,,) = gw.rateLimit(BORROW, MARKET);
        assertEq(capacity, 0, "timelock removed the limit");
        vm.stopPrank();
    }

    /// The operator role (TIMED_PAUSER) can lower a limit, and what is left in the bucket is capped to it.
    function test_setRateLimit_operatorLowers() public {
        vm.prank(owner);
        gw.setRateLimit(SUPPLY, address(weETH), 1000e6);

        vm.prank(pauser);
        gw.setRateLimit(SUPPLY, address(weETH), 400e6);

        (uint64 capacity, uint64 available, uint64 refillRate) = gw.rateLimit(SUPPLY, address(weETH));
        assertEq(capacity, 400e6);
        assertEq(available, 400e6, "what is left is capped at the new capacity");
        assertEq(refillRate, uint64(400e6) / uint64(WINDOW));
    }

    /// Raising a limit does not hand out the extra room at once; it arrives through the refill.
    function test_setRateLimit_raiseKeepsWhatIsLeft() public {
        _supplyToGateway(address(safe), address(weETH), 5 ether);
        vm.prank(owner);
        gw.setRateLimit(BORROW, MARKET, 1000e6);
        _borrowOnGateway(address(safe), address(usdc), 900e6, address(safe));
        (, uint64 leftBefore,) = gw.rateLimit(BORROW, MARKET);

        vm.prank(owner);
        gw.setRateLimit(BORROW, MARKET, 5000e6);
        (uint64 capacity, uint64 available,) = gw.rateLimit(BORROW, MARKET);
        assertEq(capacity, 5000e6);
        assertEq(available, leftBefore, "no extra room at the moment of the raise");
    }

    // ----------------------------------------------------------------- borrow limits

    /// A borrow that takes the market over its limit reverts, and one under it succeeds.
    function test_borrow_marketLimit() public {
        _supplyToGateway(address(safe), address(weETH), 5 ether);
        vm.prank(owner);
        gw.setRateLimit(BORROW, MARKET, 1000e6);

        _borrowOnGateway(address(safe), address(usdc), 600e6, address(safe));
        (, uint64 available,) = gw.rateLimit(BORROW, MARKET);
        assertEq(available, 1000e6 - _usdCeil(address(usdc), 600e6), "the borrow drew its USD value");

        bytes memory exceeded = abi.encodeWithSelector(LendRateLimitLib.RateLimitExceeded.selector, BORROW, MARKET, _usdCeil(address(usdc), 600e6), available);
        vm.prank(driver);
        vm.expectRevert(exceeded);
        gw.borrow(address(safe), address(usdc), 600e6, address(safe));

        _borrowOnGateway(address(safe), address(usdc), 300e6, address(safe));
        assertEq(usdc.balanceOf(address(safe)), 900e6, "the borrows under the limit landed");
    }

    /// The market-wide limit sums every borrowable asset; a per-asset limit binds on its own asset.
    function test_borrow_perAssetLimit() public {
        _supplyToGateway(address(safe), address(weETH), 5 ether);
        vm.startPrank(owner);
        gw.setRateLimit(BORROW, MARKET, 10_000e6);
        gw.setRateLimit(BORROW, address(usdc), 500e6);
        vm.stopPrank();

        bytes memory exceeded = abi.encodeWithSelector(LendRateLimitLib.RateLimitExceeded.selector, BORROW, address(usdc), _usdCeil(address(usdc), 600e6), 500e6);
        vm.prank(driver);
        vm.expectRevert(exceeded);
        gw.borrow(address(safe), address(usdc), 600e6, address(safe));

        _borrowOnGateway(address(safe), address(usdc), 400e6, address(safe));
        (, uint64 assetAvailable,) = gw.rateLimit(BORROW, address(usdc));
        (, uint64 marketAvailable,) = gw.rateLimit(BORROW, MARKET);
        assertEq(assetAvailable, 500e6 - _usdCeil(address(usdc), 400e6), "drew from the asset bucket");
        assertEq(marketAvailable, 10_000e6 - _usdCeil(address(usdc), 400e6), "drew from the market bucket");
    }

    /// An empty bucket refills to its capacity over 30 minutes.
    function test_borrow_limitRefillsOverTheWindow() public {
        _supplyToGateway(address(safe), address(weETH), 5 ether);
        uint64 capacity = uint64(_usdCeil(address(usdc), 900e6));
        vm.prank(owner);
        gw.setRateLimit(BORROW, MARKET, capacity);

        _borrowOnGateway(address(safe), address(usdc), 900e6, address(safe));
        (, uint64 available, uint64 refillRate) = gw.rateLimit(BORROW, MARKET);
        assertEq(available, 0, "bucket emptied");

        vm.prank(driver);
        vm.expectPartialRevert(LendRateLimitLib.RateLimitExceeded.selector);
        gw.borrow(address(safe), address(usdc), 100e6, address(safe));

        vm.warp(block.timestamp + WINDOW / 2);
        (, available,) = gw.rateLimit(BORROW, MARKET);
        assertEq(available, refillRate * uint64(WINDOW / 2), "half refilled at half the window");

        vm.warp(block.timestamp + WINDOW);
        (, available,) = gw.rateLimit(BORROW, MARKET);
        assertEq(available, capacity, "full again, and never above capacity");
    }

    /// Borrowing and repaying cannot be used to block other members: the repayment refills the buckets.
    function test_borrow_repayRefillsBothBuckets() public {
        _supplyToGateway(address(safe), address(weETH), 5 ether);
        vm.startPrank(owner);
        gw.setRateLimit(BORROW, MARKET, 1000e6);
        gw.setRateLimit(BORROW, address(usdc), 1000e6);
        vm.stopPrank();

        _borrowOnGateway(address(safe), address(usdc), 990e6, address(safe));
        vm.prank(driver);
        vm.expectPartialRevert(LendRateLimitLib.RateLimitExceeded.selector);
        gw.borrow(address(safe), address(usdc), 100e6, address(safe));

        deal(address(usdc), address(safe), 1000e6);
        vm.prank(driver);
        uint256 repaid = gw.repay(address(safe), address(usdc), type(uint256).max);

        (, uint64 assetAvailable,) = gw.rateLimit(BORROW, address(usdc));
        (, uint64 marketAvailable,) = gw.rateLimit(BORROW, MARKET);
        uint256 expected = 1000e6 - _usdCeil(address(usdc), 990e6) + _usdFloor(address(usdc), repaid);
        if (expected > 1000e6) expected = 1000e6;
        assertEq(assetAvailable, expected, "repayment refilled the asset bucket");
        assertEq(marketAvailable, expected, "repayment refilled the market bucket");

        _borrowOnGateway(address(safe), address(usdc), 900e6, address(safe));
    }

    /// Card settlement and the DebtManager migration borrow to other recipients and are never limited.
    function test_borrow_toDispatcherOrDebtManagerIsNotLimited() public {
        _supplyToGateway(address(safe), address(weETH), 5 ether);
        vm.startPrank(owner);
        gw.setRateLimit(BORROW, MARKET, 1);
        gw.setRateLimit(BORROW, address(usdc), 1);
        vm.stopPrank();

        _borrowOnGateway(address(safe), address(usdc), 500e6, recipient);
        _borrowOnGateway(address(safe), address(usdc), 500e6, address(cashModule.getDebtManager()));

        (, uint64 available,) = gw.rateLimit(BORROW, MARKET);
        assertEq(available, 1, "unmetered borrows leave the bucket alone");

        vm.prank(driver);
        vm.expectPartialRevert(LendRateLimitLib.RateLimitExceeded.selector);
        gw.borrow(address(safe), address(usdc), 500e6, address(safe));
    }

    // ----------------------------------------------------------------- supply limits

    /// A supply over the per-reserve limit reverts, and one under it succeeds.
    function test_supply_perReserveLimit() public {
        uint64 capacity = uint64(_usdCeil(address(weETH), 1.5 ether));
        vm.prank(owner);
        gw.setRateLimit(SUPPLY, address(weETH), capacity);
        deal(address(weETH), address(safe), 10 ether);

        vm.startPrank(driver);
        gw.supply(address(safe), address(weETH), 1 ether);

        vm.expectRevert(abi.encodeWithSelector(LendRateLimitLib.RateLimitExceeded.selector, SUPPLY, address(weETH), _usdCeil(address(weETH), 1 ether), capacity - _usdCeil(address(weETH), 1 ether)));
        gw.supply(address(safe), address(weETH), 1 ether);

        // Another reserve has its own bucket
        deal(address(usdc), address(safe), 1_000_000e6);
        gw.supply(address(safe), address(usdc), 1_000_000e6);
        vm.stopPrank();

        assertEq(gw.suppliedOf(address(safe), address(weETH)), 1 ether, "only the supply under the limit landed");
    }

    /// A supply over the market-wide limit reverts, whichever reserve it goes to.
    function test_supply_marketLimit() public {
        uint256 oneWeethUsd = _usdCeil(address(weETH), 1 ether);
        vm.prank(owner);
        gw.setRateLimit(SUPPLY, MARKET, uint64(oneWeethUsd + 100e6));
        deal(address(weETH), address(safe), 10 ether);
        deal(address(usdc), address(safe), 1000e6);

        vm.startPrank(driver);
        gw.supply(address(safe), address(weETH), 1 ether);

        vm.expectRevert(abi.encodeWithSelector(LendRateLimitLib.RateLimitExceeded.selector, SUPPLY, MARKET, _usdCeil(address(usdc), 500e6), uint256(100e6)));
        gw.supply(address(safe), address(usdc), 500e6);

        gw.supply(address(safe), address(usdc), 50e6);
        vm.stopPrank();
    }

    /// A withdrawal refills its own reserve's bucket, so supply-and-withdraw cannot block other members. It
    /// does not refill the market-wide bucket, so withdrawing one asset makes no room to supply another.
    function test_supply_withdrawRefillsOnlyTheAssetBucket() public {
        uint64 capacity = uint64(_usdCeil(address(weETH), 2 ether));
        vm.startPrank(owner);
        gw.setRateLimit(SUPPLY, address(weETH), capacity);
        gw.setRateLimit(SUPPLY, MARKET, capacity);
        vm.stopPrank();
        deal(address(weETH), address(safe), 10 ether);

        vm.startPrank(driver);
        gw.supply(address(safe), address(weETH), 2 ether);
        gw.withdraw(address(safe), address(weETH), 2 ether, address(safe));
        vm.stopPrank();

        (, uint64 assetAvailable,) = gw.rateLimit(SUPPLY, address(weETH));
        (, uint64 marketAvailable,) = gw.rateLimit(SUPPLY, MARKET);
        assertEq(assetAvailable, _usdFloor(address(weETH), 2 ether), "withdrawal refilled the reserve bucket");
        assertEq(marketAvailable, 0, "the market bucket only refills with time");
    }

    /// supplyUnmetered runs the same supply with the same gates, without drawing from the limits.
    function test_supplyUnmetered_skipsTheLimitsButKeepsTheGates() public {
        vm.startPrank(owner);
        gw.setRateLimit(SUPPLY, address(weETH), 1);
        gw.setRateLimit(SUPPLY, MARKET, 1);
        vm.stopPrank();
        deal(address(weETH), address(safe), 10 ether);

        vm.prank(makeAddr("notDriver"));
        vm.expectRevert(LendGateway.OnlyDriver.selector);
        gw.supplyUnmetered(address(safe), address(weETH), 1 ether);

        vm.prank(driver);
        vm.expectRevert(LendGateway.ZeroAmount.selector);
        gw.supplyUnmetered(address(safe), address(weETH), 0);

        vm.prank(driver);
        gw.supplyUnmetered(address(safe), address(weETH), 1 ether);
        assertEq(gw.suppliedOf(address(safe), address(weETH)), 1 ether);
        (, uint64 available,) = gw.rateLimit(SUPPLY, address(weETH));
        assertEq(available, 1, "bucket untouched");

        vm.prank(driver);
        vm.expectPartialRevert(LendRateLimitLib.RateLimitExceeded.selector);
        gw.supply(address(safe), address(weETH), 1 ether);
    }

    // ----------------------------------------------------------------- exits stay open

    /// Withdrawals and repayments succeed while every limit is exhausted, even with no price for the asset.
    function test_exhaustedLimits_doNotBlockWithdrawOrRepay() public {
        _buildGatewayPosition(address(safe), address(weETH), 5 ether, address(usdc), 1000e6);
        vm.startPrank(owner);
        gw.setRateLimit(BORROW, MARKET, 1);
        gw.setRateLimit(BORROW, address(usdc), 1);
        gw.setRateLimit(SUPPLY, MARKET, 1);
        gw.setRateLimit(SUPPLY, address(weETH), 1);
        vm.stopPrank();
        // Empty the buckets too
        vm.warp(block.timestamp + 1);
        deal(address(usdc), address(safe), 2000e6);

        vm.startPrank(driver);
        gw.repay(address(safe), address(usdc), 400e6);
        gw.withdraw(address(safe), address(weETH), 0.5 ether, address(safe));

        vm.mockCallRevert(address(priceProvider), abi.encodeWithSelector(IPriceProvider.price.selector), "no price");
        gw.repay(address(safe), address(usdc), 400e6);
        gw.withdraw(address(safe), address(weETH), 0.5 ether, address(safe));
        vm.stopPrank();

        assertApproxEqAbs(gw.debtOf(address(safe), address(usdc)), 200e6, 5, "both repayments landed");
        assertApproxEqAbs(gw.suppliedOf(address(safe), address(weETH)), 4 ether, 2, "both withdrawals landed");
    }

    /// With no limit set, nothing is priced or counted.
    function test_noLimitSet_noPriceNeeded() public {
        deal(address(weETH), address(safe), 10 ether);
        vm.mockCallRevert(address(priceProvider), abi.encodeWithSelector(IPriceProvider.price.selector), "no price");

        vm.startPrank(driver);
        gw.supply(address(safe), address(weETH), 5 ether);
        gw.borrow(address(safe), address(usdc), 1000e6, address(safe));
        vm.stopPrank();
    }

    // ----------------------------------------------------------------- helpers

    function _usdCeil(address asset, uint256 amount) internal view returns (uint256) {
        uint256 unit = 10 ** IERC20Metadata(asset).decimals();
        return (amount * priceProvider.price(asset) + unit - 1) / unit;
    }

    function _usdFloor(address asset, uint256 amount) internal view returns (uint256) {
        return (amount * priceProvider.price(asset)) / (10 ** IERC20Metadata(asset).decimals());
    }
}

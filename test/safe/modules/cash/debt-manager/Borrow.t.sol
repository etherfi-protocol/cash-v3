// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20Errors } from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { CashModuleTestSetup } from "../CashModuleTestSetup.t.sol";
import { Mode, Cashback } from "../../../../../src/interfaces/ICashModule.sol";
import { BinSponsor } from "../../../../../scripts/utils/BinSponsor.sol";
import { CashVerificationLib } from "../../../../../src/libraries/CashVerificationLib.sol";
import { PriceProvider, IAggregatorV3 } from "../../../../../src/oracle/PriceProvider.sol";
import { MockERC20 } from "../../../../../src/mocks/MockERC20.sol";
import { IDebtManager } from "../../../../../src/interfaces/IDebtManager.sol";
import { IEtherFiDataProvider } from "../../../../../src/interfaces/IEtherFiDataProvider.sol";
import { UpgradeableProxy } from "../../../../../src/utils/UpgradeableProxy.sol";
import { MockPriceProvider } from "../../../../../src/mocks/MockPriceProvider.sol";
import { RoleRegistry } from "../../../../../src/role-registry/RoleRegistry.sol";

contract DebtManagerBorrowTest is CashModuleTestSetup {
    using SafeERC20 for IERC20;
    using MessageHashUtils for bytes32;

    uint256 collateralAmount = 0.01 ether;
    uint256 collateralValueInUsdc;

    function setUp() public override {
        super.setUp();

        // This suite tests the legacy DebtManager engine (new safes default to the Aave gateway)
        _forceLegacyEngine(address(safe));

        collateralValueInUsdc = debtManager.convertCollateralTokenToUsd(address(weETH), collateralAmount);

        deal(address(weETH), address(safe), collateralAmount);
        deal(address(usdc), address(debtManager), 1 ether);

        uint256 nonce = cashModule.getNonce(address(safe));
        bytes32 msgHash = keccak256(
            abi.encodePacked(
                CashVerificationLib.SET_MODE_METHOD,
                block.chainid,
                address(safe),
                nonce,
                abi.encode(Mode.Credit)
            )
        );

        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            owner1Pk,
            msgHash.toEthSignedMessageHash()
        );

        bytes memory signature = abi.encodePacked(r, s, v);
        cashModule.setMode(address(safe), Mode.Credit, owner1, signature);
        vm.warp(cashModule.incomingModeStartTime(address(safe)) + 1);
    }

    // Borrow token support related tests
    /// Admin adds a new borrow token (with collateral config), then removes it, checking the borrow-token set.
    function test_supportBorrowToken_succeeds_whenTokenIsValid() public {
        address newBorrowToken = address(new MockERC20("abc", "ABC", 12));
        uint64 borrowApy = 1000;
        uint128 _minShares = 1e12;
        
        vm.startPrank(owner);
        address[] memory _tokens = new address[](1);
        _tokens[0] = address(newBorrowToken);
        
        PriceProvider.Config[] memory _configs = new PriceProvider.Config[](1); 
        _configs[0] = PriceProvider.Config({
            oracle: usdcUsdOracle,
            priceFunctionCalldata: hex"",
            isChainlinkType: true,
            oraclePriceDecimals: IAggregatorV3(usdcUsdOracle).decimals(),
            maxStaleness: 1 days,
            dataType: PriceProvider.ReturnType.Int256,
            isBaseTokenEth: false,
            isStableToken: true,
            isBaseTokenBtc: false
        });
        priceProvider.setTokenConfig(_tokens, _configs);
        
        IDebtManager.CollateralTokenConfig memory collateralTokenConfig;
        collateralTokenConfig.ltv = ltv;
        collateralTokenConfig.liquidationThreshold = liquidationThreshold;
        collateralTokenConfig.liquidationBonus = liquidationBonus;
        debtManager.supportCollateralToken(
            address(newBorrowToken),
            collateralTokenConfig
        );

        debtManager.supportBorrowToken(newBorrowToken, borrowApy, _minShares);

        assertEq(debtManager.borrowApyPerSecond(newBorrowToken), borrowApy);

        assertEq(debtManager.getBorrowTokens().length, 2);
        assertEq(debtManager.getBorrowTokens()[0], address(usdc));
        assertEq(debtManager.getBorrowTokens()[1], newBorrowToken);

        debtManager.unsupportBorrowToken(newBorrowToken);
        assertEq(debtManager.getBorrowTokens().length, 1);
        assertEq(debtManager.getBorrowTokens()[0], address(usdc));

        vm.stopPrank();
    }

    /// A borrow token still in use by the system cannot be unsupported.
    function test_unsupportBorrowToken_reverts_whenTokenStillInUse() public {
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.BorrowTokenStillInTheSystem.selector);
        debtManager.unsupportBorrowToken(address(usdc));
        
        vm.stopPrank();
    }

    /// Only the admin can support or unsupport a borrow token.
    function test_supportBorrowToken_reverts_whenCallerNotAdmin() public {
        address newBorrowToken = address(new MockERC20("abc", "ABC", 12));

        vm.startPrank(notOwner);
        vm.expectRevert(RoleRegistry.OnlyAdmin.selector);
        debtManager.supportBorrowToken(newBorrowToken, 1, 1);

        vm.expectRevert(RoleRegistry.OnlyAdmin.selector);
        debtManager.unsupportBorrowToken(address(weETH));
        vm.stopPrank();
    }

    /// Supporting an already-supported borrow token reverts.
    function test_supportBorrowToken_reverts_whenTokenAlreadySupported() public {
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.AlreadyBorrowToken.selector);
        debtManager.supportBorrowToken(address(usdc), 1, 1);
        vm.stopPrank();
    }

    /// Unsupporting a token that is not a borrow token reverts.
    function test_unsupportBorrowToken_reverts_whenTokenNotBorrowToken() public {
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.NotABorrowToken.selector);
        debtManager.unsupportBorrowToken(address(weETH));
        vm.stopPrank();
    }

    /// The last remaining borrow token cannot be removed.
    function test_unsupportBorrowToken_reverts_whenLastBorrowToken() public {
        deal(address(usdc), address(debtManager), 0);
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.NoBorrowTokenLeft.selector);
        debtManager.unsupportBorrowToken(address(usdc));
        vm.stopPrank();
    }

    // Borrow APY related tests
    /// Admin sets a new borrow APY and it is stored.
    function test_setBorrowApy_succeeds_whenValidValue() public {
        uint64 apy = 1;
        vm.startPrank(owner);
        vm.expectEmit(true, true, true, true);
        emit IDebtManager.BorrowApySet(address(usdc), borrowApyPerSecond, apy);
        debtManager.setBorrowApy(address(usdc), apy);

        IDebtManager.BorrowTokenConfig memory config = debtManager.borrowTokenConfig(address(usdc));
        assertEq(config.borrowApy, apy);
        vm.stopPrank();
    }

    /// Only the admin can set the borrow APY.
    function test_setBorrowApy_reverts_whenCallerNotAdmin() public {
        vm.startPrank(notOwner);
        vm.expectRevert(RoleRegistry.OnlyAdmin.selector);
        debtManager.setBorrowApy(address(usdc), 1);
        vm.stopPrank();
    }

    /// A zero borrow APY is rejected.
    function test_setBorrowApy_reverts_whenApyIsZero() public {
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.InvalidValue.selector);
        debtManager.setBorrowApy(address(usdc), 0);
        vm.stopPrank();
    }

    /// Setting the APY for an unsupported borrow token reverts.
    function test_setBorrowApy_reverts_whenTokenNotSupported() public {
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.UnsupportedBorrowToken.selector);
        debtManager.setBorrowApy(address(weETH), 1);
        vm.stopPrank();
    }

    // Min shares related tests
    /// Admin sets the minimum borrow-token shares and it is stored.
    function test_setMinBorrowTokenShares_succeeds_whenValidValue() public {
        uint128 shares = 100;
        vm.prank(owner);
        vm.expectEmit(true, true, true, true);
        emit IDebtManager.MinSharesOfBorrowTokenSet(address(usdc), minShares, shares);
        debtManager.setMinBorrowTokenShares(address(usdc), shares);

        IDebtManager.BorrowTokenConfig memory config = debtManager.borrowTokenConfig(address(usdc));
        assertEq(config.minShares, shares);
    }

    /// Only the admin can set the minimum borrow-token shares.
    function test_setMinBorrowTokenShares_reverts_whenCallerNotAdmin() public {
        vm.startPrank(notOwner);
        vm.expectRevert(RoleRegistry.OnlyAdmin.selector);
        debtManager.setMinBorrowTokenShares(address(usdc), 1);
        vm.stopPrank();
    }

    /// Zero minimum shares is rejected.
    function test_setMinBorrowTokenShares_reverts_whenSharesIsZero() public {
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.InvalidValue.selector);
        debtManager.setMinBorrowTokenShares(address(usdc), 0);
        vm.stopPrank();
    }

    /// Setting minimum shares for an unsupported borrow token reverts.
    function test_setMinBorrowTokenShares_reverts_whenTokenNotSupported() public {
        vm.startPrank(owner);
        vm.expectRevert(IDebtManager.UnsupportedBorrowToken.selector);
        debtManager.setMinBorrowTokenShares(address(weETH), 1);
        vm.stopPrank();
    }

    // Borrow functionality tests
    /// A non-migrated credit spend borrows from the DebtManager and updates the safe's and total borrowings.
    function test_borrow_succeeds_whenValidAmount() public {
        uint256 totalCanBorrow = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        uint256 borrowAmt = totalCanBorrow / 2;

        (, uint256 totalBorrowingAmountBefore) = debtManager.totalBorrowingAmounts();
        assertEq(totalBorrowingAmountBefore, 0);

        bool isUserLiquidatableBefore = debtManager.liquidatable(address(safe));
        assertEq(isUserLiquidatableBefore, false);

        (, uint256 borrowingOfUserBefore) = debtManager.borrowingOf(address(safe));
        assertEq(borrowingOfUserBefore, 0);

        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = borrowAmt;

        Cashback[] memory cashbacks;

        vm.startPrank(etherFiWallet);
        cashModule.spend(address(safe), txId, BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);

        uint256 borrowInUsdc = debtManager.borrowingOf(address(safe), address(usdc));
        assertApproxEqAbs(borrowInUsdc, borrowAmt, 1);

        (, uint256 totalBorrowingAmountAfter) = debtManager.totalBorrowingAmounts();
        assertApproxEqAbs(totalBorrowingAmountAfter, borrowAmt, 1);

        bool isUserLiquidatableAfter = debtManager.liquidatable(address(safe));
        assertEq(isUserLiquidatableAfter, false);

        (, uint256 borrowingOfUserAfter) = debtManager.borrowingOf(address(safe));
        assertApproxEqAbs(borrowingOfUserAfter, borrowAmt, 1);
    }

    /// DebtManager debt grows by the expected interest after some time passes.
    function test_borrow_accumulatesInterest_overTime() public {
        uint256 borrowAmt = debtManager.remainingBorrowingCapacityInUSD(
            address(safe)
        ) / 2;

        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = borrowAmt;

        Cashback[] memory cashbacks;

        vm.startPrank(etherFiWallet);
        cashModule.spend(address(safe), txId, BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);
        vm.stopPrank();

        assertApproxEqAbs(debtManager.borrowingOf(address(safe), address(usdc)), borrowAmt, 1);

        uint256 timeElapsed = 10;

        vm.warp(block.timestamp + timeElapsed);
        uint256 expectedInterest = (borrowAmt * borrowApyPerSecond * timeElapsed) / 1e20;

        assertApproxEqAbs(
            debtManager.borrowingOf(address(safe), address(usdc)),
            borrowAmt + expectedInterest,
            1
        );
    }

    /// Borrowing a token with non-6 decimals converts the USD amount to the token amount correctly.
    function test_borrow_succeeds_withNonStandardDecimals() public {
        MockERC20 newToken = new MockERC20("mockToken", "MTK", 12);
        deal(address(newToken), address(debtManager), 1 ether);
        uint64 borrowApy = 1000;

        vm.startPrank(owner);

        address[] memory _tokens = new address[](1);
        _tokens[0] = address(newToken);

        PriceProvider.Config[] memory _configs = new PriceProvider.Config[](1); 
        _configs[0] = PriceProvider.Config({
            oracle: usdcUsdOracle,
            priceFunctionCalldata: hex"",
            isChainlinkType: true,
            oraclePriceDecimals: IAggregatorV3(usdcUsdOracle).decimals(),
            maxStaleness: 1 days,
            dataType: PriceProvider.ReturnType.Int256,
            isBaseTokenEth: false,
            isStableToken: true,
            isBaseTokenBtc: false
        });
        priceProvider.setTokenConfig(_tokens, _configs);
        
        IDebtManager.CollateralTokenConfig memory collateralTokenConfig;
        collateralTokenConfig.ltv = ltv;
        collateralTokenConfig.liquidationThreshold = liquidationThreshold;
        collateralTokenConfig.liquidationBonus = liquidationBonus;
        debtManager.supportCollateralToken(
            address(newToken),
            collateralTokenConfig
        );
        debtManager.supportBorrowToken(address(newToken), borrowApy, 1);

        vm.stopPrank();

        uint256 remainingBorrowCapacityInUsdc = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        (, uint256 totalBorrowingsOfAliceSafe) = debtManager.borrowingOf(address(safe));
        assertEq(totalBorrowingsOfAliceSafe, 0);

        uint256 borrowInToken = (remainingBorrowCapacityInUsdc * 1e12) / 1e6;
        uint256 debtManagerBalBefore = newToken.balanceOf(address(debtManager));

        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(newToken);
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = remainingBorrowCapacityInUsdc;

        Cashback[] memory cashbacks;

        vm.prank(etherFiWallet);
        cashModule.spend(address(safe),  txId, BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);

        (, totalBorrowingsOfAliceSafe) = debtManager.borrowingOf(address(safe));
        assertEq(totalBorrowingsOfAliceSafe, remainingBorrowCapacityInUsdc);
        
        uint256 debtManagerBalAfter = newToken.balanceOf(address(debtManager));
        assertEq(debtManagerBalBefore - debtManagerBalAfter, borrowInToken);
    }

    /// A second borrow adds to the existing debt plus its accrued interest.
    function test_borrow_addsInterest_onSubsequentBorrows() public {
        uint256 borrowAmt = debtManager.remainingBorrowingCapacityInUSD(
            address(safe)
        ) / 4;

        address[] memory spendTokens = new address[](1);
        spendTokens[0] = address(usdc);
        uint256[] memory spendAmounts = new uint256[](1);
        spendAmounts[0] = borrowAmt;

        Cashback[] memory cashbacks;

        vm.startPrank(etherFiWallet);
        cashModule.spend(address(safe), txId, BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);

        assertApproxEqAbs(debtManager.borrowingOf(address(safe), address(usdc)), borrowAmt, 1);

        uint256 timeElapsed = 10;

        vm.warp(block.timestamp + timeElapsed);
        uint256 expectedInterest = (borrowAmt *
            borrowApyPerSecond *
            timeElapsed) / 1e20;

        uint256 expectedTotalBorrowWithInterest = borrowAmt + expectedInterest;

        assertApproxEqAbs(
            debtManager.borrowingOf(address(safe), address(usdc)),
            expectedTotalBorrowWithInterest,
            2
        );

        cashModule.spend(address(safe), keccak256("newTxId"), BinSponsor.Reap, spendTokens, spendAmounts, cashbacks);

        assertApproxEqAbs(
            debtManager.borrowingOf(address(safe), address(usdc)),
            expectedTotalBorrowWithInterest + borrowAmt,
            2
        );

        vm.stopPrank();
    }

    /// Borrowing an unsupported token reverts.
    function test_borrow_reverts_whenTokenNotSupported() public {
        vm.prank(address(safe));        
        vm.expectRevert(IDebtManager.UnsupportedBorrowToken.selector);
        debtManager.borrow(BinSponsor.Reap, address(weETH), 1);
    }

    /// Borrowing beyond the safe's capacity reverts as unhealthy.
    function test_borrow_reverts_whenDebtExceedsThreshold() public {
        uint256 totalCanBorrow = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        
        vm.startPrank(address(safe));
        debtManager.borrow(BinSponsor.Reap, address(usdc), totalCanBorrow);

        vm.expectRevert(IDebtManager.AccountUnhealthy.selector);
        debtManager.borrow(BinSponsor.Reap, address(usdc), totalCanBorrow);

        vm.stopPrank();
    }

    /// Borrowing more than the DebtManager holds reverts for insufficient liquidity.
    function test_borrow_reverts_whenInsufficientLiquidity() public {
        deal(address(usdc), address(debtManager), 0);
        vm.startPrank(address(safe));
        vm.expectRevert(IDebtManager.InsufficientLiquidity.selector);
        debtManager.borrow(BinSponsor.Reap, address(usdc), 10);
        vm.stopPrank();
    }

    /// Borrowing with no collateral reverts as unhealthy.
    function test_borrow_reverts_whenNoCollateral() public {
        deal(address(weETH), address(safe), 0);
        vm.startPrank(address(safe));
        vm.expectRevert(IDebtManager.AccountUnhealthy.selector);
        debtManager.borrow(BinSponsor.Reap, address(usdc), 10);
        vm.stopPrank();
    }

    /// Only an EtherFi safe can call borrow directly on the DebtManager.
    function test_borrow_reverts_whenCallerNotSafe() public {
        vm.expectRevert(IDebtManager.OnlyEtherFiSafe.selector);
        debtManager.borrow(BinSponsor.Reap, address(usdc), 1);
    }

    /// A zero borrow amount reverts.
    function test_borrow_reverts_whenAmountIsZero() public {
        vm.startPrank(address(safe));
        vm.expectRevert(IDebtManager.BorrowAmountZero.selector);
        debtManager.borrow(BinSponsor.Reap, address(usdc), 0);
        vm.stopPrank();
    }

    /// Borrowing exactly the max capacity leaves zero headroom and stays non-liquidatable.
    function test_borrow_succeeds_atExactMaxCapacity() public {
        uint256 maxBorrowCapacity = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        
        vm.startPrank(address(safe));
        debtManager.borrow(BinSponsor.Reap, address(usdc), maxBorrowCapacity);
        
        // Should be zero remaining capacity
        assertApproxEqAbs(debtManager.remainingBorrowingCapacityInUSD(address(safe)), 0, 1);
        
        // Should not be liquidatable yet
        assertFalse(debtManager.liquidatable(address(safe)));
        vm.stopPrank();
    }

    /// Debt grows by the expected interest over a one-year period.
    function test_borrow_accumulatesInterest_overLongPeriod() public {
        uint256 borrowAmt = debtManager.remainingBorrowingCapacityInUSD(address(safe)) / 2;

        vm.startPrank(address(safe));
        debtManager.borrow(BinSponsor.Reap, address(usdc), borrowAmt);
        vm.stopPrank();

        // Warp one year into the future
        uint256 oneYear = 365 days;
        vm.warp(block.timestamp + oneYear);
        
        // Calculate expected interest over a year
        uint256 expectedInterest = (borrowAmt * borrowApyPerSecond * oneYear) / 1e20;
        
        assertApproxEqAbs(
            debtManager.borrowingOf(address(safe), address(usdc)),
            borrowAmt + expectedInterest,
            10 // Allow for some rounding error
        );
    }

    /// Two safes borrow independently and both debts plus the total are tracked correctly.
    function test_borrow_multipleUsers_succeeds() public {
        // Setup a second safe
        address safe2 = address(0x456);
        vm.startPrank(owner);
        vm.mockCall(
            address(dataProvider),
            abi.encodeWithSelector(IEtherFiDataProvider.isEtherFiSafe.selector, safe2),
            abi.encode(true)
        );
        vm.stopPrank();
        
        // Give both safes collateral
        deal(address(weETH), address(safe), collateralAmount);
        deal(address(weETH), safe2, collateralAmount);
        
        uint256 maxBorrow1 = debtManager.remainingBorrowingCapacityInUSD(address(safe)) / 2;
        uint256 maxBorrow2 = debtManager.remainingBorrowingCapacityInUSD(safe2) / 2;
        
        // First safe borrows
        vm.prank(address(safe));
        debtManager.borrow(BinSponsor.Reap, address(usdc), maxBorrow1);
        
        // Second safe borrows
        vm.prank(safe2);
        debtManager.borrow(BinSponsor.Reap, address(usdc), maxBorrow2);
        
        // Verify both borrowings are tracked correctly
        assertApproxEqAbs(debtManager.borrowingOf(address(safe), address(usdc)), maxBorrow1, 1);
        assertApproxEqAbs(debtManager.borrowingOf(safe2, address(usdc)), maxBorrow2, 1);
        
        // Verify total borrow amount
        (, uint256 totalBorrowingAmount) = debtManager.totalBorrowingAmounts();
        assertApproxEqAbs(totalBorrowingAmount, maxBorrow1 + maxBorrow2, 2);
    }


    /// A collateral price drop reduces borrow capacity proportionally, and borrowing at the new capacity works.
    function test_borrow_whenCollateralPriceChanges() public {
        priceProvider = PriceProvider(address(new MockPriceProvider(3000e6, address(usdc))));
        
        vm.startPrank(owner);
        dataProvider.setPriceProvider(address(priceProvider));
        vm.stopPrank();

        uint256 initialPrice = priceProvider.price(address(weETH));
        uint256 initialBorrowCapacity = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        
        // Decrease collateral price by 20%
        uint256 newPrice = (initialPrice * 80) / 100;
        MockPriceProvider(address(priceProvider)).setPrice(newPrice);
        
        // Check new capacity is also reduced by approximately 20%
        uint256 expectedNewCapacity = (initialBorrowCapacity * 80) / 100;
        uint256 actualNewCapacity = debtManager.remainingBorrowingCapacityInUSD(address(safe));
        assertApproxEqRel(actualNewCapacity, expectedNewCapacity, 0.01e18); // 1% tolerance
        
        // Try borrowing at the new capacity
        vm.prank(address(safe));
        debtManager.borrow(BinSponsor.Reap, address(usdc), actualNewCapacity);
        
        // Verify the borrow succeeded
        assertApproxEqAbs(debtManager.borrowingOf(address(safe), address(usdc)), actualNewCapacity, 1);
        
        // Should have close to zero remaining capacity
        assertLe(debtManager.remainingBorrowingCapacityInUSD(address(safe)), 1);
    }
}

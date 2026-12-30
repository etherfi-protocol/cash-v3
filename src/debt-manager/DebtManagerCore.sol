// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20, SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { EnumerableSetLib } from "solady/utils/EnumerableSetLib.sol";

import { ICashLens } from "../interfaces/ICashLens.sol";
import { ICashModule } from "../interfaces/ICashModule.sol";
import { IDebtManager } from "../interfaces/IDebtManager.sol";
import { IEtherFiDataProvider } from "../interfaces/IEtherFiDataProvider.sol";
import { ILendGateway } from "../interfaces/ILendGateway.sol";
import { IPriceProvider } from "../interfaces/IPriceProvider.sol";
import { DebtManagerStorageContract } from "./DebtManagerStorageContract.sol";

/**
 * @title DebtManagerCore
 * @author ether.fi
 * @notice Core implementation of the Debt Manager system handling lending, borrowing, repayment, and liquidation operations
 * @dev Implements the main business logic for the lending and borrowing protocol
 */
contract DebtManagerCore is DebtManagerStorageContract {
    using Math for uint256;
    using EnumerableSetLib for EnumerableSetLib.AddressSet;
    using SafeERC20 for IERC20;

    /// @dev Buffer (BPS) added to the migration re-borrow value so Aave's draw share rounding, which mints
    ///      debt a hair above the exact asset amount, cannot let the LTV gate pass and then the borrow revert.
    ///      Mirrors CashLendLib's resupply buffer.
    uint256 private constant MIGRATION_REBORROW_BUFFER_BPS = 10;

    /// @dev Legacy debt at or below this USD amount (6 decimals, so $0.01) is written off at migration instead
    ///      of being re-borrowed on Aave. Re-borrowing a few wei needs collateral on Aave to back it (a Safe with
    ///      none reverts PositionExceedsLendGatewayLtv) and leaves an Aave debt that blocks a later lend opt-out,
    ///      while `repay` cannot clear it either (its normalized amount floors to zero). DebtManager absorbs the
    ///      shortfall, at most a cent per Safe.
    uint256 public constant MIGRATION_DUST_DEBT_USD = 1e4;

    /**
     * @dev Constructor that initializes the base DebtManagerStorageContract
     * @param dataProvider Address of the EtherFi data provider
     */
    constructor(address dataProvider) DebtManagerStorageContract(dataProvider) { }

    /**
     * @notice Returns the configuration for a specified borrow token
     * @dev Includes updated interest calculation for total borrowing amount
     * @param borrowToken Address of the borrow token
     * @return BorrowTokenConfig configuration for the specified token
     */
    function borrowTokenConfig(address borrowToken) public view returns (BorrowTokenConfig memory) {
        return _getDebtManagerStorage().borrowTokenConfig[borrowToken];
    }

    /**
     * @notice Returns the configuration for a specified collateral token
     * @param collateralToken Address of the collateral token
     * @return CollateralTokenConfig configuration for the specified token
     */
    function collateralTokenConfig(address collateralToken) external view returns (CollateralTokenConfig memory) {
        return _getDebtManagerStorage().collateralTokenConfig[collateralToken];
    }

    /**
     * @notice Returns the list of supported collateral tokens
     * @return Array of addresses representing supported collateral tokens
     */
    function getCollateralTokens() public view returns (address[] memory) {
        return _getDebtManagerStorage().supportedCollateralTokens.values();
    }

    /**
     * @notice Returns the list of supported borrow tokens
     * @return Array of addresses representing supported borrow tokens
     */
    function getBorrowTokens() public view returns (address[] memory) {
        return _getDebtManagerStorage().supportedBorrowTokens.values();
    }

    /**
     * @notice Gets a user's collateral amount for a specific token
     * @param safe Address of the user/safe
     * @param token Address of the collateral token
     * @return collateralTokenAmt Amount of collateral in token units
     * @return collateralAmtInUsd USD value of the collateral with 6 decimals
     */
    function getUserCollateralForToken(address safe, address token) external view returns (uint256, uint256) {
        if (!isCollateralToken(token)) revert UnsupportedCollateralToken();
        uint256 collateralTokenAmt = ICashLens(etherFiDataProvider.getCashLens()).getUserCollateralForToken(safe, token);
        uint256 collateralAmtInUsd = convertCollateralTokenToUsd(token, collateralTokenAmt);

        return (collateralTokenAmt, collateralAmtInUsd);
    }

    /**
     * @notice Returns the total borrowing amounts across all tokens
     * @return tokenData Array of token addresses and their borrowed amounts
     * @return totalBorrowingAmt Total borrowing amount in USD with 6 decimals
     */
    function totalBorrowingAmounts() public view returns (TokenData[] memory, uint256) {
        address[] memory supportedBorrowTokens = _getDebtManagerStorage().supportedBorrowTokens.values();
        uint256 len = supportedBorrowTokens.length;
        TokenData[] memory tokenData = new TokenData[](len);
        uint256 totalBorrowingAmt = 0;
        uint256 m = 0;

        for (uint256 i = 0; i < len;) {
            BorrowTokenConfig memory config = borrowTokenConfig(supportedBorrowTokens[i]);
            uint256 indexSnapshot = getCurrentIndex(supportedBorrowTokens[i]);
            uint256 totalBorrowInToken = _getActualBorrowAmount(config.totalNormalizedBorrowingAmount, indexSnapshot);

            if (totalBorrowInToken > 0) {
                tokenData[m] = TokenData({ token: supportedBorrowTokens[i], amount: totalBorrowInToken });
                totalBorrowingAmt += totalBorrowInToken;

                unchecked {
                    ++m;
                }
            }

            unchecked {
                ++i;
            }
        }

        assembly ("memory-safe") {
            mstore(tokenData, m)
        }

        return (tokenData, totalBorrowingAmt);
    }

    /**
     * @notice Checks if a user's position is liquidatable
     * @dev A position is liquidatable if total borrowing exceeds maximum allowed borrowing
     * @param user Address of the user to check
     * @return True if the position is liquidatable, false otherwise
     */
    function liquidatable(address user) public view returns (bool) {
        (, uint256 userBorrowing) = borrowingOf(user);
        // Total borrowing in USD > total max borrowing of the user
        return userBorrowing > getMaxBorrowAmount(user, false);
    }

    /**
     * @notice Calculates the maximum amount a user can borrow
     * @dev Computes based on either loan-to-value (LTV) or liquidation threshold
     * @param user Address of the user
     * @param forLtv If true, uses LTV for calculation; if false, uses liquidation threshold
     * @return Maximum borrowing amount in USD with 6 decimals
     */
    function getMaxBorrowAmount(address user, bool forLtv) public view returns (uint256) {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        uint256 totalMaxBorrow = 0;
        IDebtManager.TokenData[] memory collateralTokens = ICashLens(etherFiDataProvider.getCashLens()).getUserTotalCollateral(user);
        uint256 len = collateralTokens.length;

        for (uint256 i = 0; i < len;) {
            uint256 collateral = convertCollateralTokenToUsd(collateralTokens[i].token, collateralTokens[i].amount);
            if (forLtv) {
                // user collateral for token in USD * ltv  / 100
                totalMaxBorrow += collateral.mulDiv($.collateralTokenConfig[collateralTokens[i].token].ltv, HUNDRED_PERCENT, Math.Rounding.Floor);
            } else {
                // user collateral for token in USD * liquidation threshold / 100
                totalMaxBorrow += collateral.mulDiv($.collateralTokenConfig[collateralTokens[i].token].liquidationThreshold, HUNDRED_PERCENT, Math.Rounding.Floor);
            }

            unchecked {
                ++i;
            }
        }

        return totalMaxBorrow;
    }

    /**
     * @notice Returns the collateral tokens and their total value for a user
     * @param user Address of the user
     * @return collateralTokens Array of token addresses and their amounts
     * @return totalCollateralInUsd Total collateral value in USD with 6 decimals
     */
    function collateralOf(address user) public view returns (IDebtManager.TokenData[] memory, uint256) {
        IDebtManager.TokenData[] memory collateralTokens = ICashLens(etherFiDataProvider.getCashLens()).getUserTotalCollateral(user);
        uint256 len = collateralTokens.length;
        uint256 totalCollateralInUsd = 0;

        for (uint256 i = 0; i < len;) {
            totalCollateralInUsd += convertCollateralTokenToUsd(collateralTokens[i].token, collateralTokens[i].amount);
            unchecked {
                ++i;
            }
        }

        return (collateralTokens, totalCollateralInUsd);
    }

    /**
     * @notice Calculates borrowing power and total borrowing for a user with specified collateral
     * @param user Address of the user
     * @param tokenAmounts Array of token addresses and their amounts
     * @return totalMaxBorrow Maximum borrowing capacity in USD with 6 decimals
     * @return totalBorrowings Current total borrowings in USD with 6 decimals
     */
    function getBorrowingPowerAndTotalBorrowing(address user, TokenData[] memory tokenAmounts) external view returns (uint256, uint256) {
        DebtManagerStorage storage $ = _getDebtManagerStorage();
        uint256 len = tokenAmounts.length;
        uint256 totalMaxBorrow = 0;

        for (uint256 i = 0; i < len;) {
            uint256 collateral = convertCollateralTokenToUsd(tokenAmounts[i].token, tokenAmounts[i].amount);

            // user collateral for token in USD * 100 / ltv
            totalMaxBorrow += collateral.mulDiv($.collateralTokenConfig[tokenAmounts[i].token].ltv, HUNDRED_PERCENT, Math.Rounding.Floor);

            unchecked {
                ++i;
            }
        }

        (, uint256 totalBorrowings) = borrowingOf(user);
        return (totalMaxBorrow, totalBorrowings);
    }

    /**
     * @notice Verifies that a user's position is healthy (not liquidatable)
     * @dev Reverts if legacy borrowing exceeds max borrowing based on LTV. A no-op for gateway safes: they
     *      carry no DebtManager debt and Aave enforces their health, so the check is skipped. Calling it for a
     *      gateway safe would revert once getMaxBorrowAmount prices a supplied Aave asset that DebtManager does
     *      not list as collateral. This is the catch-all behind the per-call-site guards.
     * @param user Address of the user to check
     */
    function ensureHealth(address user) public view {
        if (ICashModule(etherFiDataProvider.getCashModule()).usesLendGateway(user)) return;
        (, uint256 totalBorrowings) = borrowingOf(user);
        if (totalBorrowings > getMaxBorrowAmount(user, true)) revert AccountUnhealthy();
    }

    /**
     * @notice Calculates the remaining borrowing capacity for a user
     * @param user Address of the user
     * @return Remaining borrowing capacity in USD with 6 decimals
     */
    function remainingBorrowingCapacityInUSD(address user) public view returns (uint256) {
        uint256 maxBorrowingAmount = getMaxBorrowAmount(user, true);
        (, uint256 currentBorrowingWithInterest) = borrowingOf(user);

        return maxBorrowingAmount > currentBorrowingWithInterest ? maxBorrowingAmount - currentBorrowingWithInterest : 0;
    }

    /**
     * @notice Returns the borrow APY per second for a token
     * @param borrowToken Address of the borrow token
     * @return Borrow APY per second as a uint64
     */
    function borrowApyPerSecond(address borrowToken) external view returns (uint64) {
        return _getDebtManagerStorage().borrowTokenConfig[borrowToken].borrowApy;
    }

    /**
     * @notice Returns the minimum shares required for a borrow token
     * @param borrowToken Address of the borrow token
     * @return Minimum shares as a uint128
     */
    function borrowTokenMinShares(address borrowToken) external view returns (uint128) {
        return _getDebtManagerStorage().borrowTokenConfig[borrowToken].minShares;
    }

    /**
     * @notice Gets the current state of the debt manager
     * @return borrowings Array of borrowed tokens and their amounts
     * @return totalBorrowingsInUsd Total borrowings in USD with 6 decimals
     * @return totalLiquidStableAmounts Array of liquid stable tokens and their amounts
     */
    function getCurrentState() public view returns (TokenData[] memory borrowings, uint256 totalBorrowingsInUsd, TokenData[] memory totalLiquidStableAmounts) {
        (borrowings, totalBorrowingsInUsd) = totalBorrowingAmounts();
        totalLiquidStableAmounts = _liquidStableAmounts();
    }

    /**
     * @notice Gets the current state for a specific user
     * @param user Address of the user
     * @return totalCollaterals Array of collateral tokens and their amounts
     * @return totalCollateralInUsd Total collateral value in USD with 6 decimals
     * @return borrowings Array of borrowed tokens and their amounts
     * @return totalBorrowings Total borrowings in USD with 6 decimals
     */
    function getUserCurrentState(address user) external view returns (IDebtManager.TokenData[] memory totalCollaterals, uint256 totalCollateralInUsd, TokenData[] memory borrowings, uint256 totalBorrowings) {
        (totalCollaterals, totalCollateralInUsd) = collateralOf(user);
        (borrowings, totalBorrowings) = borrowingOf(user);
    }

    /**
     * @notice Returns the balance of a supplier for a specific borrow token
     * @param supplier Address of the supplier
     * @param borrowToken Address of the borrow token
     * @return Balance of the supplier for the token
     */
    function supplierBalance(address supplier, address borrowToken) public view returns (uint256) {
        DebtManagerStorage storage $ = _getDebtManagerStorage();
        if ($.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens == 0) return 0;

        return $.sharesOfBorrowTokens[supplier][borrowToken].mulDiv(_getTotalBorrowTokenAmount(borrowToken), $.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens, Math.Rounding.Floor);
    }

    /**
     * @notice Returns all balances and total value for a supplier
     * @param supplier Address of the supplier
     * @return suppliesData Array of token addresses and their supplied amounts
     * @return amountInUsd Total supplied value in USD with 6 decimals
     */
    function supplierBalance(address supplier) public view returns (TokenData[] memory, uint256) {
        address[] memory supportedBorrowTokens = _getDebtManagerStorage().supportedBorrowTokens.values();
        uint256 len = supportedBorrowTokens.length;
        TokenData[] memory suppliesData = new TokenData[](len);
        uint256 amountInUsd = 0;
        uint256 m = 0;

        for (uint256 i = 0; i < len;) {
            address borrowToken = supportedBorrowTokens[i];
            uint256 amount = supplierBalance(supplier, borrowToken);

            if (amount > 0) {
                amountInUsd += convertCollateralTokenToUsd(borrowToken, amount);
                suppliesData[m] = TokenData({ token: borrowToken, amount: amount });

                unchecked {
                    ++m;
                }
            }
            unchecked {
                ++i;
            }
        }

        assembly ("memory-safe") {
            mstore(suppliesData, m)
        }

        return (suppliesData, amountInUsd);
    }

    /**
     * @notice Returns the total supply for a specific borrow token
     * @param borrowToken Address of the borrow token
     * @return Total supply for the token
     */
    function totalSupplies(address borrowToken) public view returns (uint256) {
        return _getTotalBorrowTokenAmount(borrowToken);
    }

    /**
     * @notice Returns the total supplies across all tokens
     * @return suppliesData Array of token addresses and their total supplies
     * @return amountInUsd Total supply value in USD with 6 decimals
     */
    function totalSupplies() external view returns (TokenData[] memory, uint256) {
        address[] memory supportedBorrowTokens = _getDebtManagerStorage().supportedBorrowTokens.values();
        uint256 len = supportedBorrowTokens.length;
        TokenData[] memory suppliesData = new TokenData[](len);
        uint256 amountInUsd = 0;
        uint256 m = 0;

        for (uint256 i = 0; i < len;) {
            address borrowToken = supportedBorrowTokens[i];
            uint256 totalSupplied = totalSupplies(borrowToken);
            if (totalSupplied > 0) {
                amountInUsd += convertCollateralTokenToUsd(borrowToken, totalSupplied);
                suppliesData[m] = TokenData({ token: borrowToken, amount: totalSupplied });
                unchecked {
                    ++m;
                }
            }
            unchecked {
                ++i;
            }
        }

        assembly ("memory-safe") {
            mstore(suppliesData, m)
        }

        return (suppliesData, amountInUsd);
    }

    /**
     * @notice Converts collateral token amount to USD value
     * @param collateralToken Address of the collateral token
     * @param collateralAmount Amount in collateral token units
     * @return USD value with 6 decimals
     */
    function convertCollateralTokenToUsd(address collateralToken, uint256 collateralAmount) public view returns (uint256) {
        if (!isCollateralToken(collateralToken)) revert UnsupportedCollateralToken();

        return (collateralAmount * IPriceProvider(etherFiDataProvider.getPriceProvider()).price(collateralToken)) / 10 ** _getDecimals(collateralToken);
    }

    /**
     * @notice Calculates the total collateral value in USD for a user
     * @param user Address of the user
     * @return Total collateral value in USD with 6 decimals
     */
    function getCollateralValueInUsd(address user) public view returns (uint256) {
        uint256 userCollateralInUsd = 0;
        IDebtManager.TokenData[] memory userCollateral = ICashLens(etherFiDataProvider.getCashLens()).getUserTotalCollateral(user);
        uint256 len = userCollateral.length;

        for (uint256 i = 0; i < len;) {
            userCollateralInUsd += convertCollateralTokenToUsd(userCollateral[i].token, userCollateral[i].amount);
            unchecked {
                ++i;
            }
        }

        return userCollateralInUsd;
    }

    /**
     * @notice Supplies tokens to the protocol
     * @dev Transfers tokens from the sender to the contract
     * @param user Address that will receive credit for the supplied tokens
     * @param borrowToken Address of the token being supplied
     * @param amount Amount of tokens to supply
     */
    function supply(address user, address borrowToken, uint256 amount) external whenNotPaused nonReentrant {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        if (!isBorrowToken(borrowToken)) revert UnsupportedBorrowToken();
        if (etherFiDataProvider.isEtherFiSafe(user)) revert EtherFiSafeCannotSupplyDebtTokens();

        uint256 shares = $.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens == 0 ? amount : amount.mulDiv($.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens, _getTotalBorrowTokenAmount(borrowToken), Math.Rounding.Floor);

        $.sharesOfBorrowTokens[user][borrowToken] += shares;
        $.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens += shares;

        if ($.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens < $.borrowTokenConfig[borrowToken].minShares) revert SharesCannotBeLessThanMinShares();

        IERC20(borrowToken).safeTransferFrom(msg.sender, address(this), amount);

        emit Supplied(msg.sender, user, borrowToken, amount);
    }

    /**
     * @notice Withdraws borrow tokens from the protocol
     * @dev Transfers tokens from the contract to the sender
     * @param borrowToken Address of the token to withdraw
     * @param amount Amount of tokens to withdraw
     */
    function withdrawBorrowToken(address borrowToken, uint256 amount) external whenNotPaused nonReentrant {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        uint256 totalBorrowTokenAmt = _getTotalBorrowTokenAmount(borrowToken);
        if (totalBorrowTokenAmt == 0) revert ZeroTotalBorrowTokens();

        uint256 shares = amount.mulDiv($.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens, totalBorrowTokenAmt, Math.Rounding.Ceil);

        if (shares == 0) revert SharesCannotBeZero();

        if ($.sharesOfBorrowTokens[msg.sender][borrowToken] < shares) revert InsufficientBorrowShares();

        uint256 userSharesLeft = $.sharesOfBorrowTokens[msg.sender][borrowToken] - shares;
        if (userSharesLeft != 0 && userSharesLeft < $.borrowTokenConfig[borrowToken].minShares) revert SharesCannotBeLessThanMinShares();

        $.sharesOfBorrowTokens[msg.sender][borrowToken] = userSharesLeft;
        $.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens = $.borrowTokenConfig[borrowToken].totalSharesOfBorrowTokens - shares;

        IERC20(borrowToken).safeTransfer(msg.sender, amount);
        emit WithdrawBorrowToken(msg.sender, borrowToken, amount);
    }

    /**
     * @notice Borrows tokens from the protocol
     * @dev Can only be called by an EtherFi Safe
     * @param  binSponsor Bin sponsor used to spend.
     * @param token Address of the token to borrow
     * @param amount Amount of tokens to borrow
     */
    function borrow(uint8 binSponsor, address token, uint256 amount) public whenNotPaused nonReentrant onlyEtherFiSafe onlyLegacySafe(msg.sender) {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        if (!isBorrowToken(token)) revert UnsupportedBorrowToken();
        uint256 newInterestIndex = _updateInterestIndex(token);

        // Convert amount to 6 decimals before adding to borrowings
        uint256 borrowAmt = convertCollateralTokenToUsd(token, amount);
        uint256 normalizedAmount = _getNormalizedAmount(borrowAmt, newInterestIndex, Math.Rounding.Ceil);
        if (normalizedAmount == 0) revert BorrowAmountZero();

        $.userNormalizedBorrowings[msg.sender][token] += normalizedAmount;
        $.borrowTokenConfig[token].totalNormalizedBorrowingAmount += normalizedAmount;

        ensureHealth(msg.sender);

        if (IERC20(token).balanceOf(address(this)) < amount) revert InsufficientLiquidity();
        address settlementDispatcher = ICashModule(etherFiDataProvider.getCashModule()).getSettlementDispatcher(binSponsor);
        IERC20(token).safeTransfer(settlementDispatcher, amount);

        emit Borrowed(msg.sender, token, amount);
    }

    /**
     * @notice Repays borrowed tokens
     * @dev Updates borrowing state and transfers tokens from sender to contract
     * @param user Address of the user whose debt is being repaid
     * @param token Address of the token being repaid
     * @param amount Amount of tokens to repay
     */
    function repay(address user, address token, uint256 amount) external whenNotPaused nonReentrant onlyLegacySafe(user) {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        _onlyEtherFiSafe(user);
        _updateInterestIndex(token);

        uint256 interestIndex = $.borrowTokenConfig[token].interestIndexSnapshot;

        uint256 repayDebtUsdAmt = convertCollateralTokenToUsd(token, amount);

        uint256 totalUserBorrowing = _getActualBorrowAmount($.userNormalizedBorrowings[user][token], interestIndex);
        if (totalUserBorrowing < repayDebtUsdAmt) {
            repayDebtUsdAmt = totalUserBorrowing;
            amount = convertUsdToCollateralToken(token, repayDebtUsdAmt);
        }

        uint256 normalizedAmount = _getNormalizedAmount(repayDebtUsdAmt, interestIndex, Math.Rounding.Floor);
        if (normalizedAmount == 0) revert RepaymentAmountIsZero();

        // if (!isBorrowToken(token)) revert UnsupportedRepayToken();
        _repayWithBorrowToken(token, user, amount, repayDebtUsdAmt, normalizedAmount);
    }

    /**
     * @notice Liquidates an unhealthy position
     * @dev Can liquidate up to 50% of the debt in first attempt, and remainder if still unhealthy
     * @param user Address of the user to liquidate
     * @param borrowToken Address of the borrow token to repay
     * @param collateralTokensPreference Order of preference for collateral tokens to liquidate
     */
    function liquidate(address user, address borrowToken, address[] memory collateralTokensPreference) external whenNotPaused nonReentrant onlyLegacySafe(user) {
        if (collateralTokensPreference.length == 0) revert CollateralPreferenceIsEmpty();
        _updateInterestIndex(borrowToken);
        uint256 interestIndex = _getDebtManagerStorage().borrowTokenConfig[borrowToken].interestIndexSnapshot;
        if (!isBorrowToken(borrowToken)) revert UnsupportedBorrowToken();
        if (!liquidatable(user)) revert CannotLiquidateYet();

        _liquidateUser(user, borrowToken, collateralTokensPreference, interestIndex);
    }

    /**
     * @dev Liquidates a user's position
     * @param user Address of the user to liquidate
     * @param borrowToken Address of the borrow token to repay
     * @param collateralTokensPreference Order of preference for collateral tokens to liquidate
     */
    function _liquidateUser(address user, address borrowToken, address[] memory collateralTokensPreference, uint256 interestIndex) internal {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        uint256 debtAmountToLiquidateInUsd = _getActualBorrowAmount($.userNormalizedBorrowings[user][borrowToken].ceilDiv(2), interestIndex);
        _liquidate(user, borrowToken, collateralTokensPreference, debtAmountToLiquidateInUsd, interestIndex);

        uint256 remainingNormalizedBorrowAmt = $.userNormalizedBorrowings[user][borrowToken];
        if (remainingNormalizedBorrowAmt > 0 && liquidatable(user)) {
            debtAmountToLiquidateInUsd = _getActualBorrowAmount(remainingNormalizedBorrowAmt, interestIndex);
            _liquidate(user, borrowToken, collateralTokensPreference, debtAmountToLiquidateInUsd, interestIndex);

            // If there's still 1 wei left due to rounding, force it to zero
            remainingNormalizedBorrowAmt = $.userNormalizedBorrowings[user][borrowToken];
            if (remainingNormalizedBorrowAmt == 1) {
                $.userNormalizedBorrowings[user][borrowToken] = 0;
                $.borrowTokenConfig[borrowToken].totalNormalizedBorrowingAmount -= 1;
            }
        }
    }

    /**
     * @dev Executes the liquidation process
     * @param user Address of the user to liquidate
     * @param borrowToken Address of the borrow token to repay
     * @param collateralTokensPreference Order of preference for collateral tokens to liquidate
     * @param debtAmountToLiquidateInUsd Amount of debt to liquidate in USD with 6 decimals
     */
    function _liquidate(address user, address borrowToken, address[] memory collateralTokensPreference, uint256 debtAmountToLiquidateInUsd, uint256 interestIndex) internal {
        DebtManagerStorage storage $ = _getDebtManagerStorage();
        ICashModule cashModule = ICashModule(etherFiDataProvider.getCashModule());

        cashModule.preLiquidate(user);
        if (debtAmountToLiquidateInUsd == 0) revert LiquidatableAmountIsZero();

        uint256 beforeDebtAmount = _getActualBorrowAmount($.userNormalizedBorrowings[user][borrowToken], interestIndex);

        (IDebtManager.LiquidationTokenData[] memory collateralTokensToSend, uint256 remainingDebt) = _getCollateralTokensForDebtAmount(user, debtAmountToLiquidateInUsd, collateralTokensPreference);

        cashModule.postLiquidate(user, msg.sender, collateralTokensToSend);

        uint256 liquidatedAmt = debtAmountToLiquidateInUsd - remainingDebt;
        uint256 normalizedLiquidatedAmount = _getNormalizedAmount(liquidatedAmt, interestIndex, Math.Rounding.Floor);
        $.userNormalizedBorrowings[user][borrowToken] -= normalizedLiquidatedAmount;
        $.borrowTokenConfig[borrowToken].totalNormalizedBorrowingAmount -= normalizedLiquidatedAmount;

        IERC20(borrowToken).safeTransferFrom(msg.sender, address(this), convertUsdToCollateralToken(borrowToken, liquidatedAmt));

        emit Liquidated(msg.sender, user, borrowToken, collateralTokensToSend, beforeDebtAmount, liquidatedAmt);
    }

    /**
     * @dev Processes repayment with borrow token
     * @param token Address of the token being repaid
     * @param user Address of the user whose debt is being repaid
     * @param amount Amount of tokens being repaid
     * @param repayDebtusdAmount USD amount in 6 decimals
     * @param normalizedAmount Normalized amount
     */
    function _repayWithBorrowToken(address token, address user, uint256 amount, uint256 repayDebtusdAmount, uint256 normalizedAmount) internal {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        $.userNormalizedBorrowings[user][token] -= normalizedAmount;
        $.borrowTokenConfig[token].totalNormalizedBorrowingAmount -= normalizedAmount;
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        emit Repaid(user, msg.sender, token, repayDebtusdAmount);
    }

    /**
     * @dev Calculates collateral tokens needed to cover a debt amount
     * @param user Address of the user being liquidated
     * @param repayDebtUsdAmt Debt amount to cover in USD with 6 decimals
     * @param collateralTokenPreference Order of preference for collateral tokens
     * @return Array of liquidation token data
     * @return Remaining debt that could not be covered
     */
    function _getCollateralTokensForDebtAmount(address user, uint256 repayDebtUsdAmt, address[] memory collateralTokenPreference) internal view returns (IDebtManager.LiquidationTokenData[] memory, uint256) {
        DebtManagerStorage storage $ = _getDebtManagerStorage();
        uint256 len = collateralTokenPreference.length;
        IDebtManager.LiquidationTokenData[] memory collateral = new IDebtManager.LiquidationTokenData[](len);

        for (uint256 i = 0; i < len;) {
            address collateralToken = collateralTokenPreference[i];
            if (!isCollateralToken(collateralToken)) revert NotACollateralToken();

            uint256 collateralAmountForDebt = convertUsdToCollateralToken(collateralToken, repayDebtUsdAmt);
            uint256 totalCollateral = IERC20(collateralToken).balanceOf(user);

            uint256 netCollateralRepayValue = (totalCollateral * HUNDRED_PERCENT) / (HUNDRED_PERCENT + $.collateralTokenConfig[collateralToken].liquidationBonus);
            uint256 maxBonus = totalCollateral - netCollateralRepayValue;

            if (totalCollateral - maxBonus < collateralAmountForDebt) {
                uint256 liquidationBonus = maxBonus;
                collateral[i] = IDebtManager.LiquidationTokenData({ token: collateralToken, amount: totalCollateral, liquidationBonus: liquidationBonus });

                uint256 usdValueOfCollateral = convertCollateralTokenToUsd(collateralToken, totalCollateral - liquidationBonus);

                repayDebtUsdAmt -= usdValueOfCollateral;
            } else {
                uint256 liquidationBonus = (collateralAmountForDebt * $.collateralTokenConfig[collateralToken].liquidationBonus) / HUNDRED_PERCENT;

                collateral[i] = IDebtManager.LiquidationTokenData({ token: collateralToken, amount: collateralAmountForDebt + liquidationBonus, liquidationBonus: liquidationBonus });

                repayDebtUsdAmt = 0;
            }

            if (repayDebtUsdAmt == 0) {
                uint256 arrLen = i + 1;
                assembly ("memory-safe") {
                    mstore(collateral, arrLen)
                }

                break;
            }

            unchecked {
                ++i;
            }
        }

        return (collateral, repayDebtUsdAmt);
    }

    /**
     * @notice Whether a Safe's position has been migrated to Aave
     * @param safe The Safe to query
     */
    function hasMigratedToLendGateway(address safe) external view returns (bool) {
        return _getDebtManagerStorage().migratedToLendGateway[safe];
    }

    /**
     * @notice Migrates a Safe's position from DebtManager to the Aave instance, atomically and without a
     *         flash loan: the Safe's collateral is supplied to Aave, the outstanding debt is borrowed against
     *         it, and that borrow funds the DebtManager repayment. End state: same collateral and debt size,
     *         now on Aave, with the legacy DebtManager debt cleared.
     * @dev The order (supply -> borrow -> repay) is load-bearing — the repayment is funded by the Aave borrow,
     *      which is only possible once the collateral is on Aave. The whole thing reverts (leaving the Safe
     *      untouched) if the Safe has no debt, the Aave reserve lacks liquidity, or the position does not fit
     *      Aave's LTVs. Only callable by ETHER_FI_WALLET_ROLE (the migration runner). Exactly-once per
     *      Safe: reverts for a Safe already on the gateway engine, whether migrated or gateway-onboarded.
     *      Requires the gateway to be a default module on the Safe and DebtManager to be an authorized gateway
     *      driver; the gateway self-approves as the Safe's Aave position manager on its first op.
     * @param safe The Safe to migrate
     */
    function migrateToLendGateway(address safe) external whenNotPaused nonReentrant onlyRole(ETHER_FI_WALLET_ROLE) {
        _onlyEtherFiSafe(safe);
        _onlyLegacySafe(safe);

        // Single source of truth: the gateway lives on CashModule (this contract already reaches it for the
        // settlement dispatcher), so migration reads it from there rather than keeping its own copy.
        ICashModule cashModule = ICashModule(etherFiDataProvider.getCashModule());
        ILendGateway _gateway = cashModule.getLendGateway();
        if (address(_gateway) == address(0)) revert GatewayNotSet();

        // 1. Snapshot the outstanding DebtManager debt. A debt-free Safe still migrates its collateral (below),
        //    so a batch runner can call this over every legacy Safe without special-casing debt. Migration is
        //    exactly-once: a repeat call reverts on the engine flag above (a silent re-run would sweep new
        //    loose balances into Aave and re-emit the migration event), so the runner skips migrated Safes.
        //    Debt at or below MIGRATION_DUST_DEBT_USD is written off rather than re-borrowed.
        (TokenData[] memory borrowings, uint256 totalDebtUsd) = borrowingOf(safe);
        uint256 bLen = borrowings.length;
        bool reborrow = totalDebtUsd > MIGRATION_DUST_DEBT_USD;

        // A safe that opted out of lend has no Aave position by choice: skip the supply below and just mark it
        // migrated (freezing legacy borrow/repay). It should be debt-free (opting out of lend requires zero borrows),
        // but it can still call DebtManager.borrow directly afterward, so reject an opted-out safe with debt rather
        // than let the gateway borrow/supply revert opaquely. Dust debt is written off, so it does not block.
        bool lendOptedOut = cashModule.isLendOptedOut(safe);
        if (lendOptedOut && reborrow) revert LendOptedOutSafeHasDebt();

        // 2. Clear the legacy DebtManager debt FIRST (if any), capturing the token amount to re-borrow, and
        //    check Aave can fund it (pool liquidity within the reserve's borrow cap). Clearing first is load-bearing: supplying collateral (step 3)
        //    moves it out of the Safe via execTransactionFromModule, which runs the EtherFiHook's DebtManager
        //    health check — that would revert while the debt is still open. The Aave borrow (step 5) re-funds
        //    the pool; the whole tx reverts on any failure, so the Safe is never left half-migrated nor the pool short.
        //    Dust debt is cleared the same way but never re-borrowed.
        uint256[] memory debtTokenAmts = new uint256[](bLen);
        for (uint256 i = 0; i < bLen;) {
            if (borrowings[i].amount != 0) {
                uint256 debtTokenAmt = _clearLegacyDebt(safe, borrowings[i].token);
                if (reborrow) {
                    if (_gateway.borrowLiquidity(borrowings[i].token) < debtTokenAmt) revert InsufficientLendGatewayLiquidity(borrowings[i].token);
                    debtTokenAmts[i] = debtTokenAmt;
                }
            }
            unchecked {
                ++i;
            }
        }

        // 3. Supply the Safe's collateral into Aave, enabled as collateral (Safe is now debt-free on
        //    DebtManager, so the hook's health check passes as the collateral moves). This runs even for a
        //    debt-free Safe: once migrated, credit spends borrow against the Aave position, so the collateral
        //    must actually move to Aave rather than sit idle in the Safe. Skipped for an opted-out safe,
        //    which keeps its funds idle in the Safe by choice. Amounts reserved by a pending withdrawal stay
        //    loose in the Safe: the queued withdrawal is a plain transfer of the Safe's balance, so supplying
        //    them would brick it. Pending withdrawals reserve funds; migration must not outrank them.
        if (!lendOptedOut) {
            address[] memory collateralTokens = getCollateralTokens();
            uint256 cLen = collateralTokens.length;
            for (uint256 i = 0; i < cLen;) {
                uint256 bal = _suppliableBalance(cashModule, safe, collateralTokens[i]);
                if (bal != 0) {
                    // Typed pre-check mirroring the borrow side, so a reserve that cannot take the
                    // supply surfaces as a routable error for the runner, not a raw Aave revert
                    if (_gateway.supplyHeadroom(collateralTokens[i]) < bal) revert LendGatewayCannotAcceptSupply(collateralTokens[i]);
                    _gateway.supplyUnmetered(safe, collateralTokens[i], bal);
                }
                unchecked {
                    ++i;
                }
            }
        }

        // 4/5. Only when there is debt to re-home: check the supplied collateral (weighted by Aave's LTVs) covers
        //      it — specific error so the runner can route positions that fit DebtManager's params but not Aave's —
        //      then borrow each debt from Aave into this contract, re-funding the debt cleared in step 2. Dust
        //      debt was written off in step 2, so there is nothing to re-borrow.
        if (reborrow) {
            // Gate on the Aave-priced headroom above Aave's raw 1.00 bound, which is exactly what the borrows
            // below enforce (borrow takes no floor). getAccountData's availableBorrowsUsd is PriceProvider
            // display data and would let the typed error disagree with whether the borrow actually fits.
            if (_gateway.rawWithdrawHeadroom(safe) < _reborrowValue(_gateway, borrowings, debtTokenAmts)) revert PositionExceedsLendGatewayLtv();

            for (uint256 i = 0; i < bLen;) {
                if (debtTokenAmts[i] != 0) _gateway.borrow(safe, borrowings[i].token, debtTokenAmts[i], address(this));
                unchecked {
                    ++i;
                }
            }
        }

        _getDebtManagerStorage().migratedToLendGateway[safe] = true;
        // Flip the CashModule routing flag in the same tx, so the freeze latch here and the routing of
        // spend/repay/lens can never disagree about which engine serves the Safe.
        cashModule.markUsesLendGateway(safe);
        emit MigratedToLendGateway(safe, totalDebtUsd);
    }

    /**
     * @notice Migrates a debt-free Safe to the lend gateway engine without moving its funds: the Safe is marked
     *         migrated and opted out of lend, so its balances stay in the Safe. The owner can opt back in later
     *         with toggleLend, after which the keeper's supplyToLend moves the funds to Aave.
     * @dev For Safes whose owners never agreed to supply to Aave. Debt at or below MIGRATION_DUST_DEBT_USD is
     *      written off (see migrateToLendGateway); any larger debt reverts, since an opted-out Safe cannot hold
     *      a gateway borrow. Opting out forces the Safe into Debit mode. Emits MigratedToLendGateway with the
     *      debt written off, matching the DebtManager Repaid events in the same tx. Only callable by
     *      ETHER_FI_WALLET_ROLE, exactly once per Safe.
     * @param safe The Safe to migrate
     * @custom:throws MigrationWithoutSupplyHasDebt if the Safe's legacy debt exceeds MIGRATION_DUST_DEBT_USD
     */
    function migrateToLendGatewayWithoutSupply(address safe) external whenNotPaused nonReentrant onlyRole(ETHER_FI_WALLET_ROLE) {
        _onlyEtherFiSafe(safe);
        _onlyLegacySafe(safe);

        ICashModule cashModule = ICashModule(etherFiDataProvider.getCashModule());
        if (address(cashModule.getLendGateway()) == address(0)) revert GatewayNotSet();

        (TokenData[] memory borrowings, uint256 totalDebtUsd) = borrowingOf(safe);
        if (totalDebtUsd > MIGRATION_DUST_DEBT_USD) revert MigrationWithoutSupplyHasDebt();
        for (uint256 i = 0; i < borrowings.length;) {
            if (borrowings[i].amount != 0) _clearLegacyDebt(safe, borrowings[i].token);
            unchecked {
                ++i;
            }
        }

        _getDebtManagerStorage().migratedToLendGateway[safe] = true;
        // Opt out while the Safe is still on the legacy engine, so there is no Aave position to unwind
        cashModule.markLendOptedOut(safe);
        cashModule.markUsesLendGateway(safe);
        emit MigratedToLendGateway(safe, totalDebtUsd);
    }

    /// @dev Sum of the Aave-priced weighted-collateral value each re-borrow requires at Aave's 1.00 bound,
    ///      padded up so Aave's draw share rounding cannot let the gate pass and then the borrow revert (see
    ///      MIGRATION_REBORROW_BUFFER_BPS). borrowValue is additive in Aave's debt accumulator, so the sum is
    ///      order-independent even though the borrows run one reserve at a time. In its own function to keep
    ///      migrateToLendGateway off the stack limit.
    function _reborrowValue(ILendGateway gateway, TokenData[] memory borrowings, uint256[] memory debtTokenAmts) internal view returns (uint256) {
        uint256 total;
        for (uint256 i = 0; i < borrowings.length;) {
            if (debtTokenAmts[i] != 0) total += gateway.borrowValue(borrowings[i].token, debtTokenAmts[i]);
            unchecked {
                ++i;
            }
        }
        return total.mulDiv(10_000 + MIGRATION_REBORROW_BUFFER_BPS, 10_000, Math.Rounding.Ceil);
    }

    /// @dev A Safe's balance of `token` minus what a pending withdrawal has reserved - the amount migration may supply
    function _suppliableBalance(ICashModule cashModule, address safe, address token) internal view returns (uint256) {
        uint256 bal = IERC20(token).balanceOf(safe);
        uint256 reserved = cashModule.getPendingWithdrawalAmount(safe, token);
        return bal > reserved ? bal - reserved : 0;
    }

    /**
     * @dev Clears a Safe's full outstanding debt in `token` from DebtManager's books and returns the debt in
     *      token units (to be re-borrowed from Aave). Only the accounting is cleared here; the re-borrowed
     *      funds arriving later ARE the repayment that replenishes the lent-out balance.
     */
    function _clearLegacyDebt(address safe, address token) internal returns (uint256) {
        DebtManagerStorage storage $ = _getDebtManagerStorage();

        uint256 interestIndex = _updateInterestIndex(token);
        uint256 normalizedAmount = $.userNormalizedBorrowings[safe][token];
        if (normalizedAmount == 0) return 0;

        uint256 debtUsd = _getActualBorrowAmount(normalizedAmount, interestIndex);
        uint256 debtTokenAmt = convertUsdToCollateralToken(token, debtUsd);

        $.userNormalizedBorrowings[safe][token] = 0;
        $.borrowTokenConfig[token].totalNormalizedBorrowingAmount = 
            $.borrowTokenConfig[token].totalNormalizedBorrowingAmount > normalizedAmount ? $.borrowTokenConfig[token].totalNormalizedBorrowingAmount - normalizedAmount : 0; 

        emit Repaid(safe, address(this), token, debtUsd);
        return debtTokenAmt;
    }

    /**
     * @notice Fetches the liquid stable amounts in the contract
     * @dev Calculated as the stable balances of the contract for each supported borrow token
     * @return Array of TokenData containing tokens and their available balances
     */
    function _liquidStableAmounts() internal view returns (TokenData[] memory) {
        address[] memory supportedBorrowTokens = _getDebtManagerStorage().supportedBorrowTokens.values();
        uint256 len = supportedBorrowTokens.length;
        TokenData[] memory tokenData = new TokenData[](len);
        uint256 m = 0;

        uint256 totalStableBalances = 0;
        for (uint256 i = 0; i < len;) {
            uint256 bal = IERC20(supportedBorrowTokens[i]).balanceOf(address(this));

            if (bal > 0) {
                tokenData[m] = TokenData({ token: supportedBorrowTokens[i], amount: bal });
                totalStableBalances += bal;
                unchecked {
                    ++m;
                }
            }

            unchecked {
                ++i;
            }
        }

        assembly ("memory-safe") {
            mstore(tokenData, m)
        }

        return tokenData;
    }

    /**
     * @notice Returns the address of DebtManagerAdmin implementation
     * @return address DebtManagerAdmin implmentaion
     */
    function getDebtManagerAdmin() external view returns (address) {
        address addr;
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            addr := sload(ADMIN_IMPL_POSITION)
        }

        return addr;
    }

    /**
     * @notice Sets a new DebtManagerAdmin implementation
     * @dev Can only be called by the owner of the role registry contract.
     * @param newImpl Address of the new DebtManagerAdmin contract
     */
    function setAdminImpl(address newImpl) external onlyRoleRegistryOwner {
        bytes32 position = ADMIN_IMPL_POSITION;
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            sstore(position, newImpl)
        }
    }

    /**
     * @notice Checks if an account is an EtherFi Safe
     * @dev Reverts with OnlyEtherFiSafe error if account is not an EtherFi Safe
     * @param account Address to check
     */
    function _onlyEtherFiSafe(address account) internal view {
        if (!etherFiDataProvider.isEtherFiSafe(account)) revert OnlyEtherFiSafe();
    }

    /**
     * @dev Restricts legacy DebtManager operations to Safes on the legacy engine. The engine flag covers
     *      both ways a Safe leaves it: migration flips the flag in the same tx, and gateway-onboarded
     *      Safes get it at setup (they never migrate, so the migration latch alone would let them open
     *      legacy debt the Cash flows no longer look at).
     * @param safe The Safe to check
     * @custom:throws SafeUsesLendGateway if the Safe's engine is the lend gateway
     */
    modifier onlyLegacySafe(address safe) {
        _onlyLegacySafe(safe);
        _;
    }

    /// @dev See onlyLegacySafe; a function keeps the modifier's stack footprint flat
    function _onlyLegacySafe(address safe) internal view {
        if (ICashModule(etherFiDataProvider.getCashModule()).usesLendGateway(safe)) revert SafeUsesLendGateway();
    }

    /**
     * @notice Modifier to restrict function access to EtherFi Safe accounts only
     * @dev Calls _onlyEtherFiSafe to verify the caller is an EtherFi Safe
     */
    modifier onlyEtherFiSafe() {
        _onlyEtherFiSafe(msg.sender);
        _;
    }

    /**
     * @dev Fallback function that delegates calls to the admin implementation
     * @notice This is a catch-all for all functions not declared in core
     * @dev Uses assembly to perform the delegation to preserve calldata and return data
     */
    // solhint-disable-next-line no-complex-fallback
    fallback() external {
        bytes32 slot = ADMIN_IMPL_POSITION;
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            // Copy msg.data. We take full control of memory in this inline assembly
            // block because it will not return to Solidity code. We overwrite the
            // Solidity scratch pad at memory position 0.
            calldatacopy(0, 0, calldatasize())

            // Call the implementation.
            // out and outsize are 0 because we don't know the size yet.
            let result := delegatecall(gas(), sload(slot), 0, calldatasize(), 0, 0)

            // Copy the returned data.
            returndatacopy(0, 0, returndatasize())

            switch result
            // delegatecall returns 0 on error.
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

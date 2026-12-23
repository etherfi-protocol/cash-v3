// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { UpgradeableProxy } from "../../utils/UpgradeableProxy.sol";
import { IDebtManager } from "../../interfaces/IDebtManager.sol";
import { IPriceProvider } from "../../interfaces/IPriceProvider.sol";
import { ModuleCheckBalance } from "../ModuleCheckBalance.sol";
import { ModuleLendGatewaySandwich } from "../ModuleLendGatewaySandwich.sol";
import { IEtherFiDataProvider } from "../../interfaces/IEtherFiDataProvider.sol";
import { IEtherFiSafe } from "../../interfaces/IEtherFiSafe.sol";
import { IBoringOnChainQueue } from "../../interfaces/IBoringOnChainQueue.sol";
import { Constants } from "../../utils/Constants.sol";

/**
 * @title LiquidUSDLiquifierOPModule
 * @notice Module for liquifying Liquid USD into USDC and repaying the user's debt
 * @dev Dual-engine: a gateway safe's debt is repaid on Aave through the lend gateway (the liquifier's USDC
 *      hops through the safe, since the gateway pulls repayment from it), a legacy safe's on the DebtManager.
 */
contract LiquidUSDLiquifierOPModule is Constants, UpgradeableProxy, ModuleCheckBalance, ModuleLendGatewaySandwich {
    using SafeERC20 for IERC20;

    /// @custom:storage-location erc7201:etherfi.storage.LiquidUSDLiquifierOPModule
    struct LiquidUSDLiquifierStorage {
        /// @notice Proportional repayment fee in basis points of the Liquid USD payment
        uint16 feeBps;
        /// @notice Flat repayment fee in USDC units, charged in Liquid USD at the same price
        uint128 flatFee;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.LiquidUSDLiquifierOPModule")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LiquidUSDLiquifierStorageLocation = 0xe796ce727c25dce2109c141d4b07704287f6dbb3731608cc02869b070d941400;

    /// @notice Address of the Liquid USD token
    IERC20 public constant LIQUID_USD = IERC20(0x08c6F91e2B681FaF5e17227F2a44C307b3C1364C);

    /// @notice Address of the USDC token
    IERC20 public constant USDC = IERC20(0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85);

    /// @notice Address of the Liquid USD boring queue
    IBoringOnChainQueue public constant LIQUID_USD_BORING_QUEUE = IBoringOnChainQueue(0x38FC1BA73b7ED289955a07d9F11A85b6E388064A);

    /// @notice Role identifier for Etherfi wallet
    bytes32 public constant ETHER_FI_WALLET_ROLE = keccak256("ETHER_FI_WALLET_ROLE");
    
    /// @notice Role identifier for Settlement Dispatcher Bridger
    bytes32 public constant SETTLEMENT_DISPATCHER_BRIDGER_ROLE = keccak256("SETTLEMENT_DISPATCHER_BRIDGER_ROLE");

    /// @notice Denominator for basis point values
    uint256 public constant BPS_DENOMINATOR = 10_000;

    /// @notice Upper bound for the proportional repayment fee, 10%
    uint16 public constant MAX_FEE_BPS = 1000;

    /// @notice Address of the Debt Manager
    IDebtManager public immutable debtManager;
    
    /// @notice Address of the EtherFi Data Provider
    IEtherFiDataProvider public immutable etherFiDataProvider;

    /**
     * @notice Emitted when user repays using Liquid USD
     * @param user Address of the user
     * @param usdcRepaid Amount of USDC repaid
     * @param liquidUsdAmountRepaid Amount of Liquid USD repaid
     */
    event RepaidUsingLiquidUSD(address indexed user, uint256 usdcRepaid, uint256 liquidUsdAmountRepaid);

    /**
     * @notice Emitted after RepaidUsingLiquidUSD when a repayment fee is charged on top of the payment
     * @param user Address of the user
     * @param feeAmount Amount of Liquid USD taken as fee, in addition to liquidUsdAmountRepaid
     */
    event LiquidUSDRepaymentFeeCharged(address indexed user, uint256 feeAmount);

    /**
     * @notice Emitted when the repayment fee is set
     * @param feeBps Proportional fee in basis points of the Liquid USD payment
     * @param flatFee Flat fee per repayment in USDC units
     */
    event RepaymentFeeSet(uint16 feeBps, uint128 flatFee);

    /**
     * @notice Emitted when Liquid USD withdrawal is requested
     * @param amount Amount of Liquid USD to withdraw
     * @param amountOutFromQueue Amount of USDC to receive
     */
    event LiquidUSDWithdrawalRequested(uint128 amount, uint128 amountOutFromQueue);

    /**
     * @notice Emitted when funds are withdrawn
     * @param token Address of the token withdrawn
     * @param amount Amount of tokens withdrawn
     * @param recipient Address of the recipient
     */
    event FundsWithdrawn(address indexed token, uint256 amount, address indexed recipient);
    
    /// @notice Thrown when the account is not an instance of the deployed EtherfiSafe
    error OnlyEtherFiSafe();
    /// @notice Thrown when the contract has insufficient USDC balance
    error InsufficientUsdcBalance();
    /// @notice Thrown when the caller is not an Etherfi wallet
    error OnlyEtherFiWallet();
    /// @notice Thrown when the conversion is invalid
    error InvalidConversion();
    /// @notice Thrown when the return amount is less than the minimum return
    error InsufficientReturnAmount();
    /// @notice Thrown when the caller is not a Settlement Dispatcher Bridger
    error OnlySettlementDispatcherBridger();
    /// @notice Thrown when the value is invalid
    error InvalidValue();
    /// @notice Thrown when the amount is 0
    error CannotWithdrawZeroAmount();
    /// @notice Thrown when the withdrawal of funds fails
    error WithdrawFundsFailed();
    /// @notice Thrown when the amount is zero
    error AmountZero();
    /// @notice Thrown when the amount is zero for Liquid USD
    error LiquidUsdAmountZero();
    /// @notice Thrown when the proportional fee is above MAX_FEE_BPS
    error FeeTooHigh();
    /// @notice Thrown when the Liquid USD payment plus fee exceeds the caller's bound
    error MaxPaymentExceeded();

    /**
     * @notice Contract constructor
     * @param _debtManager Address of the Debt Manager
     * @param _etherFiDataProvider Address of the EtherFi Data Provider
     * @dev Initializes the contract with the Debt Manager and EtherFi Data Provider
     */
    constructor(address _debtManager, address _etherFiDataProvider) ModuleCheckBalance(_etherFiDataProvider) {
        debtManager = IDebtManager(_debtManager);
        etherFiDataProvider = IEtherFiDataProvider(_etherFiDataProvider);
        _disableInitializers();
    }


    /**
     * @notice Initializes the contract
     * @param _roleRegistry Address of the Role Registry
     * @dev Initializes the contract with the Role Registry
     */
    function initialize(address _roleRegistry) external initializer {
        __UpgradeableProxy_init(_roleRegistry);
    }

    /**
     * @notice Sets the repayment fee charged in Liquid USD on top of each repayment
     * @param feeBps Proportional fee in basis points of the Liquid USD payment, at most MAX_FEE_BPS
     * @param flatFee Flat fee per repayment in USDC units, charged in Liquid USD at the same price
     */
    function setRepaymentFee(uint16 feeBps, uint128 flatFee) external onlyAdminTimelock {
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        LiquidUSDLiquifierStorage storage $ = _getLiquidUSDLiquifierStorage();
        $.feeBps = feeBps;
        $.flatFee = flatFee;
        emit RepaymentFeeSet(feeBps, flatFee);
    }

    /**
     * @notice Returns the repayment fee settings
     * @return feeBps Proportional fee in basis points of the Liquid USD payment
     * @return flatFee Flat fee per repayment in USDC units
     */
    function getRepaymentFee() external view returns (uint16 feeBps, uint128 flatFee) {
        LiquidUSDLiquifierStorage storage $ = _getLiquidUSDLiquifierStorage();
        return ($.feeBps, $.flatFee);
    }

    /**
     * @notice Quotes the Liquid USD a repayment of usdAmount takes from the safe
     * @dev Prices the full usdAmount; the repayment itself prices the debt actually repaid, which is less when
     *      usdAmount exceeds the outstanding debt. Bind payment + fee as maxLiquidUsdAmount.
     * @param usdAmount Amount of USD (USDC units) to repay
     * @return liquidUsdAmount Liquid USD for the repaid amount, before fee
     * @return feeAmount Liquid USD charged as fee on top
     */
    function quoteRepay(uint256 usdAmount) external view returns (uint256 liquidUsdAmount, uint256 feeAmount) {
        liquidUsdAmount = convertUsdToLiquidUSD(usdAmount);
        feeAmount = _repaymentFee(liquidUsdAmount);
    }

    /**
     * @notice Repays using Liquid USD, charging the repayment fee on top
     * @param user Address of the user
     * @param usdAmount Amount of USD to repay
     * @dev Repays using Liquid USD. Blocked while the module is paused, and not re-entrant.
     */
    function repayUsingLiquidUSD(address user, uint256 usdAmount) external nonReentrant whenNotPaused onlyEtherFiSafe(user) onlyEtherFiWallet() {
        if (usdAmount == 0) revert AmountZero();
        _repayUsingLiquidUSD(user, usdAmount, type(uint256).max);
    }

    /**
     * @notice Repays using Liquid USD, charging the repayment fee on top, bounded by the caller's quote
     * @param user Address of the user
     * @param usdAmount Amount of USD to repay
     * @param maxLiquidUsdAmount Most Liquid USD, fee included, the safe may be charged; binds the quote the caller
     *        priced against, so a price or fee change between quoting and mining reverts
     * @dev Blocked while the module is paused, and not re-entrant.
     */
    function repayUsingLiquidUSD(address user, uint256 usdAmount, uint256 maxLiquidUsdAmount) external nonReentrant whenNotPaused onlyEtherFiSafe(user) onlyEtherFiWallet() {
        if (usdAmount == 0) revert AmountZero();
        _repayUsingLiquidUSD(user, usdAmount, maxLiquidUsdAmount);
    }

    /**
     * @notice Internal function to repay using Liquid USD
     * @param user Address of the user
     * @param usdAmount Amount of USD to repay
     * @param maxLiquidUsdAmount Most Liquid USD, fee included, the safe may be charged
     */
    function _repayUsingLiquidUSD(address user, uint256 usdAmount, uint256 maxLiquidUsdAmount) internal {
        uint256 healthFactorBefore = _gatewayHealthFactor(user);
        uint256 usdcRepaid;
        bool usesLendGateway = cashModule.usesLendGateway(user);
        if (usesLendGateway) {
            // Cap at the user's Aave debt: the gateway refunds any unconsumed repayment to the safe, and an
            // uncapped transfer would strand the liquifier's float there.
            uint256 debt = gateway().debtOf(user, address(USDC));
            if (usdAmount > debt) usdAmount = debt;
            if (usdAmount == 0) revert AmountZero();
            if (USDC.balanceOf(address(this)) < usdAmount) revert InsufficientUsdcBalance();

            // The gateway pulls repayment from the safe, so the float hops through it within this transaction.
            // Charge for what left the float: anything Aave did not consume is refunded loose to the safe.
            USDC.safeTransfer(user, usdAmount);
            gateway().repay(user, address(USDC), usdAmount);
            usdcRepaid = usdAmount;
        } else {
            if (USDC.balanceOf(address(this)) < usdAmount) revert InsufficientUsdcBalance();

            uint256 usdcAmountBefore = USDC.balanceOf(address(this));

            USDC.forceApprove(address(debtManager), usdAmount);
            debtManager.repay(user, address(USDC), usdAmount);
            USDC.forceApprove(address(debtManager), 0);

            usdcRepaid = usdcAmountBefore - USDC.balanceOf(address(this));

            if (usdcRepaid > usdAmount) revert InvalidConversion();
        }

        uint256 liquidUsdAmountRepaid = convertUsdToLiquidUSD(usdcRepaid);

        if (liquidUsdAmountRepaid == 0) revert LiquidUsdAmountZero();

        // The fee is charged on top, priced from the debt actually repaid, and kept by this contract
        uint256 feeAmount = _repaymentFee(liquidUsdAmountRepaid);
        uint256 totalPayment = liquidUsdAmountRepaid + feeAmount;
        if (totalPayment > maxLiquidUsdAmount) revert MaxPaymentExceeded();

        // LiquidUSD is a listed reserve, so a gateway safe's holdings may be supplied to Aave: pull the
        // shortfall loose before reclaiming (no-op for legacy safes; engine-gated, so it still works for
        // an opted-out safe — including a matured opt-out whose unwind open borrows block — because this
        // repayment is exactly the deleveraging that unblocks it). Instead of the floor, the flow ends with
        // the not-worsened check below: a repay may never lower health, and a genuine de-risk always passes.
        _pullAndRequire(user, address(LIQUID_USD), totalPayment);

        address[] memory to = new address[](1);
        bytes[] memory data = new bytes[](1);
        uint256[] memory values = new uint256[](1);

        to[0] = address(LIQUID_USD);
        data[0] = abi.encodeWithSelector(IERC20.approve.selector, address(this), totalPayment);
        values[0] = 0;

        IEtherFiSafe(user).execTransactionFromModule(to, values, data);

        LIQUID_USD.safeTransferFrom(user, address(this), totalPayment);
        // A PriceProvider-vs-Aave gap on LiquidUSD, or a fee, could take more collateral than the debt it clears
        _ensureGatewayHealthNotWorsened(user, healthFactorBefore);
        // Legacy prices both sides the same, so only a fee can lower a legacy safe's health
        if (feeAmount > 0 && !usesLendGateway) debtManager.ensureHealth(user);

        emit RepaidUsingLiquidUSD(user, usdcRepaid, liquidUsdAmountRepaid);
        if (feeAmount > 0) emit LiquidUSDRepaymentFeeCharged(user, feeAmount);
    }

    /**
     * @notice Computes the repayment fee in Liquid USD for a Liquid USD payment
     * @param liquidUsdAmount Liquid USD payment the fee is charged on
     * @return Proportional fee on the payment plus the flat fee priced in Liquid USD
     */
    function _repaymentFee(uint256 liquidUsdAmount) internal view returns (uint256) {
        LiquidUSDLiquifierStorage storage $ = _getLiquidUSDLiquifierStorage();
        uint256 feeAmount = (liquidUsdAmount * $.feeBps) / BPS_DENOMINATOR;
        if ($.flatFee > 0) feeAmount += convertUsdToLiquidUSD($.flatFee);
        return feeAmount;
    }

    function _getLiquidUSDLiquifierStorage() private pure returns (LiquidUSDLiquifierStorage storage $) {
        assembly {
            $.slot := LiquidUSDLiquifierStorageLocation
        }
    }

    /**
     * @notice Withdraws Liquid USD
     * @param amount Amount of Liquid USD to withdraw
     * @param minReturn Minimum return amount
     * @param discount Discount in bps
     * @param secondsToDeadline Expiry deadline in seconds
     */
    function withdrawLiquidUSD(uint128 amount, uint128 minReturn, uint16 discount, uint24 secondsToDeadline) external {
        if (!roleRegistry().hasRole(SETTLEMENT_DISPATCHER_BRIDGER_ROLE, msg.sender)) revert OnlySettlementDispatcherBridger();

        uint128 amountOutFromQueue = LIQUID_USD_BORING_QUEUE.previewAssetsOut(address(USDC), amount, discount);
        if (amountOutFromQueue < minReturn) revert InsufficientReturnAmount();

        LIQUID_USD.forceApprove(address(LIQUID_USD_BORING_QUEUE), amount);
        LIQUID_USD_BORING_QUEUE.requestOnChainWithdraw(address(USDC), amount, discount, secondsToDeadline);

        emit LiquidUSDWithdrawalRequested(amount, amountOutFromQueue);
    }

    /**
     * @notice Withdraws funds from the contract
     * @param token Address of the token to withdraw
     * @param recipient Address to receive the withdrawn funds
     * @param amount Amount of tokens to withdraw
     */
    function withdrawFunds(address token, address recipient, uint256 amount) external onlyAdminTimelock {
        if (recipient == address(0)) revert InvalidValue();
        amount = _withdrawFunds(token, recipient, amount);
        emit FundsWithdrawn(token, amount, recipient);
    }

    /**
     * @notice Internal function to handle withdrawal of tokens or ETH
     * @dev Used by both withdrawFunds and transferFundsToRefundWallet
     * @param token Address of the token to withdraw 
     * @param recipient Address to receive the withdrawn funds
     * @param amount Amount to withdraw (0 to withdraw all available balance)
     * @custom:throws CannotWithdrawZeroAmount If attempting to withdraw zero tokens or ETH
     * @custom:throws WithdrawFundsFailed If ETH transfer fails
     */    
    function _withdrawFunds(address token, address recipient, uint256 amount) internal returns (uint256) {
        if (token == ETH) {
            if (amount == 0) amount = address(this).balance;
            if (amount == 0) revert CannotWithdrawZeroAmount();
            (bool success, ) = payable(recipient).call{value: amount}("");
            if (!success) revert  WithdrawFundsFailed();
        } else {
            if (amount == 0) amount = IERC20(token).balanceOf(address(this));
            if (amount == 0) revert CannotWithdrawZeroAmount();
            IERC20(token).safeTransfer(recipient, amount);
        }

        return amount;
    }
    
    /**
     * @notice Converts USD to Liquid USD
     * @dev Prices against the PriceProvider directly (the DebtManager's formula without its collateral-token
     *      gate), so the conversion survives the DebtManager's retirement and both engines share it.
     * @param usdAmount Amount of USD to convert
     * @return Amount of Liquid USD
     */
    function convertUsdToLiquidUSD(uint256 usdAmount) public view returns (uint256) {
        return (usdAmount * 10 ** IERC20Metadata(address(LIQUID_USD)).decimals()) / IPriceProvider(etherFiDataProvider.getPriceProvider()).price(address(LIQUID_USD));
    }

    /**
     * @notice Converts Liquid USD to USD
     * @dev Prices against the PriceProvider directly; see convertUsdToLiquidUSD.
     * @param liquidUsdAmount Amount of Liquid USD to convert
     * @return Amount of USD
     */
    function convertLiquidUSDToUsd(uint256 liquidUsdAmount) public view returns (uint256) {
        return (liquidUsdAmount * IPriceProvider(etherFiDataProvider.getPriceProvider()).price(address(LIQUID_USD))) / 10 ** IERC20Metadata(address(LIQUID_USD)).decimals();
    }

    /**
     * @notice Ensures that the account is an instance of the deployed EtherfiSafe
     * @param account The account address to check
     */
    modifier onlyEtherFiSafe(address account) {
        if (!etherFiDataProvider.isEtherFiSafe(account)) revert OnlyEtherFiSafe();
        _;
    }

    /**
     * @notice Ensures that the caller is an Etherfi wallet
     */
    modifier onlyEtherFiWallet() {
        if (!roleRegistry().hasRole(ETHER_FI_WALLET_ROLE, msg.sender)) revert OnlyEtherFiWallet();
        _;
    }
}
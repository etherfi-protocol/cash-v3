// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";

import { ICashModule, WithdrawalRequest } from "../interfaces/ICashModule.sol";
import { IEtherFiDataProvider } from "../interfaces/IEtherFiDataProvider.sol";
import { IEtherFiSafe } from "../interfaces/IEtherFiSafe.sol";
import { IStableVault } from "../interfaces/IStableVault.sol";
import { SignatureUtils } from "../libraries/SignatureUtils.sol";
import { Constants } from "../utils/Constants.sol";

/**
 * @title ModuleCheckBalance
 * @author ether.fi
 * @notice Contract for checking available balance of a user's safe
 */
abstract contract ModuleCheckBalance is Constants {
    using SignatureUtils for bytes32;

    ICashModule public immutable cashModule;
    /// @dev The EtherFiDataProvider, read for the stablecoin-to-wrapper pairs. Private, so it does not clash with
    ///      ModuleBase's etherFiDataProvider in a module that inherits both.
    IEtherFiDataProvider private immutable _dataProvider;

    /// @notice Emitted when a module unwraps a safe's stable wrapper to source the stablecoin for an operation
    event StableUnwrapped(address indexed safe, address indexed wrapper, address indexed stablecoin, uint256 amount);

    /// @notice Thrown when insufficient amount is available for use from the safe
    error InsufficientAvailableBalanceOnSafe();
    /// @notice Thrown when the safe's balance no longer covers its pending withdrawal
    error PendingWithdrawalUnderBacked();

    constructor(address _etherFiDataProvider) {
        cashModule = ICashModule(IEtherFiDataProvider(_etherFiDataProvider).getCashModule());
        _dataProvider = IEtherFiDataProvider(_etherFiDataProvider);
    }

    /**
     * @notice The StableVault wrapper a safe holds `asset` in, zero if the asset has none
     * @param asset Address of the asset
     * @return The wrapper
     */
    function _stableWrapperOf(address asset) internal view returns (address) {
        if (asset == ETH) return address(0);
        return _dataProvider.getStableWrapper(asset);
    }

    /**
     * @notice Unwraps up to `shortfall` of the safe's stable wrapper into `asset`, so an operation can use the stablecoin
     * @dev A safe holds a supported stablecoin as its StableVault wrapper. An operation names the stablecoin, and this
     *      sources what the safe is missing loose by unwrapping 1:1, capped at the wrapper balance net of pending
     *      withdrawals. No-op for an asset without a wrapper. The calling module must be enabled on the safe.
     * @param safe The safe whose wrapper is unwrapped
     * @param asset The stablecoin the operation needs
     * @param shortfall How much of the stablecoin the safe is missing loose
     * @return unwrapped Amount of the stablecoin now loose in the safe from this call
     */
    function _unwrapStableShortfall(address safe, address asset, uint256 shortfall) internal returns (uint256 unwrapped) {
        if (shortfall == 0) return 0;
        address wrapper = _stableWrapperOf(asset);
        if (wrapper == address(0)) return 0;

        unwrapped = _getAvailableAmount(safe, wrapper);
        if (unwrapped > shortfall) unwrapped = shortfall;
        if (unwrapped == 0) return 0;

        address[] memory to = new address[](1);
        bytes[] memory data = new bytes[](1);
        to[0] = wrapper;
        data[0] = abi.encodeCall(IStableVault.withdraw, (unwrapped));
        IEtherFiSafe(safe).execTransactionFromModule(to, new uint256[](1), data);

        emit StableUnwrapped(safe, wrapper, asset, unwrapped);
    }

    /**
     * @notice Returns the available amount for an asset for a safe (balance - pendingWithdrawal)
     * @param safe The Safe address to query
     * @param asset Address of the asset
     * @return Available amount (balance - pendingWithdrawal)
     */
    function _getAvailableAmount(address safe, address asset) internal view returns (uint256) {
        uint256 pendingWithdrawalAmount = cashModule.getPendingWithdrawalAmount(safe, asset);
        uint256 balance;
        if (asset == ETH) balance = safe.balance;
        else balance = IERC20(asset).balanceOf(safe);

        if (pendingWithdrawalAmount > balance) return 0;

        return balance - pendingWithdrawalAmount;
    }

    /**
     * @notice Checks if amount is available to use from the safe
     * @param safe The Safe address to query
     * @param asset Address of the asset
     * @param amount Amount to check with
     * @custom:throws InsufficientAvailableBalanceOnSafe if amount not available
     */
    function _checkAmountAvailable(address safe, address asset, uint256 amount) internal view {
        if (amount > _getAvailableAmount(safe, asset)) revert InsufficientAvailableBalanceOnSafe();
    }

    /**
     * @notice Wraps the stablecoin loose in the safe, net of pending withdrawals, into its stable wrapper
     * @dev For a caller about to reserve the wrapper: stablecoin that arrived and is not wrapped yet would sit
     *      outside the reservation. The calling module must be enabled on the safe.
     * @param safe The safe whose stablecoin is wrapped
     * @param stablecoin The stablecoin to wrap
     * @param wrapper The stablecoin's StableVault wrapper
     */
    function _wrapLooseStable(address safe, address stablecoin, address wrapper) internal {
        uint256 amount = _getAvailableAmount(safe, stablecoin);
        if (amount == 0) return;

        address[] memory to = new address[](3);
        bytes[] memory data = new bytes[](3);
        to[0] = stablecoin;
        data[0] = abi.encodeCall(IERC20.approve, (wrapper, amount));
        to[1] = wrapper;
        data[1] = abi.encodeCall(IStableVault.deposit, (amount));
        to[2] = stablecoin;
        data[2] = abi.encodeCall(IERC20.approve, (wrapper, 0));
        IEtherFiSafe(safe).execTransactionFromModule(to, new uint256[](3), data);
    }

    /**
     * @notice Unwraps the safe's stable wrapper to cover whatever part of `amount` of `asset` is not loose
     * @dev For modules that check the balance themselves. Gateway consumers use _pullAndRequire, which also pulls from Aave.
     * @param safe The safe whose wrapper is unwrapped
     * @param asset The stablecoin the operation needs
     * @param amount The full amount the operation needs
     */
    function _unwrapStableIfShort(address safe, address asset, uint256 amount) internal {
        uint256 available = _getAvailableAmount(safe, asset);
        if (amount > available) _unwrapStableShortfall(safe, asset, amount - available);
    }

    /**
     * @notice Checks that the safe still holds every amount reserved by its pending withdrawal
     * @dev Run after handing control to an external integration: a callback during that call can place a
     *      hold against tokens the integration then pulls, which the hold's own request-time check cannot see
     * @param safe The Safe address to check
     * @custom:throws PendingWithdrawalUnderBacked if any reserved amount exceeds the safe's balance
     */
    function _checkPendingWithdrawalBacked(address safe) internal view {
        if (address(cashModule) == address(0)) return;
        WithdrawalRequest memory request = cashModule.getData(safe).pendingWithdrawalRequest;
        uint256 len = request.tokens.length;
        for (uint256 i = 0; i < len;) {
            address token = request.tokens[i];
            uint256 balance = token == ETH ? safe.balance : IERC20(token).balanceOf(safe);
            if (balance < request.amounts[i]) revert PendingWithdrawalUnderBacked();
            unchecked {
                ++i;
            }
        }
    }
}

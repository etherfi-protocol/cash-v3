// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import { IEtherFiDataProvider } from "../interfaces/IEtherFiDataProvider.sol";

/**
 * @title EnsoSwapExecutor
 * @author ether.fi
 * @notice Runs one Enso swap for its caller and enforces the minimum on what the route delivered.
 * @dev `EnsoSwapModule` has the safe call this for keeper-routed swaps, so the router's caller and the
 *      route's receiver are this contract and not the safe. Output is this contract's own balance
 *      change: nothing else pays it, so a route cannot pass the minimum with tokens the safe already
 *      owned. It holds no member funds between calls, and tokens sent here by mistake stay put until
 *      the admin timelock recovers them. Only an EtherFi safe can call `swap`, so nobody else can have
 *      it approve a spender who then takes tokens while a later swap is running.
 */
contract EnsoSwapExecutor is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice Data provider that says which callers are EtherFi safes.
    IEtherFiDataProvider public immutable etherFiDataProvider;

    /// @notice Emitted when the admin timelock recovers tokens sent here by mistake.
    event TokensRecovered(address indexed token, address indexed to, uint256 amount);

    /// @notice Reverts on a zero address or a zero recovery amount.
    error InvalidInput();
    /// @notice Reverts when the caller is not an EtherFi safe.
    error OnlyEtherFiSafe();
    /// @notice Reverts when the router call fails, whatever the route's own reason.
    error RouteFailed();
    /// @notice Reverts when the route delivers less than `minOut` to this contract.
    error InsufficientOutputAmount();

    /// @param _etherFiDataProvider Data provider of the chain's EtherFi safes
    /// @custom:throws InvalidInput if `_etherFiDataProvider` is zero
    constructor(address _etherFiDataProvider) {
        if (_etherFiDataProvider == address(0)) revert InvalidInput();
        etherFiDataProvider = IEtherFiDataProvider(_etherFiDataProvider);
    }

    /**
     * @notice Pulls `srcAmount` from the caller, swaps it through `router`, and returns the result.
     * @param router Enso router to approve and call
     * @param srcToken Input token; the caller must have approved this contract for `srcAmount`
     * @param srcAmount Input amount
     * @param dstToken Output token; the route must send it to this contract
     * @param swapData Router calldata
     * @param minOut Minimum `dstToken` the route must deliver to this contract
     * @custom:throws OnlyEtherFiSafe if the caller is not an EtherFi safe
     * @custom:throws RouteFailed if the router call reverts
     * @custom:throws InsufficientOutputAmount if the route delivers less than `minOut`
     */
    function swap(address router, address srcToken, uint256 srcAmount, address dstToken, bytes calldata swapData, uint256 minOut) external nonReentrant {
        if (!etherFiDataProvider.isEtherFiSafe(msg.sender)) revert OnlyEtherFiSafe();
        uint256 srcBefore = IERC20(srcToken).balanceOf(address(this));
        uint256 balanceBefore = IERC20(dstToken).balanceOf(address(this));
        IERC20(srcToken).safeTransferFrom(msg.sender, address(this), srcAmount);
        IERC20(srcToken).forceApprove(router, srcAmount);
        (bool success,) = router.call(swapData);
        if (!success) revert RouteFailed();
        IERC20(srcToken).forceApprove(router, 0);

        uint256 amountOut = IERC20(dstToken).balanceOf(address(this)) - balanceBefore;
        if (amountOut < minOut) revert InsufficientOutputAmount();
        IERC20(dstToken).safeTransfer(msg.sender, amountOut);
        // Only this swap's leftover: tokens sent here by mistake belong to someone else.
        uint256 unspent = IERC20(srcToken).balanceOf(address(this)) - srcBefore;
        if (unspent != 0) IERC20(srcToken).safeTransfer(msg.sender, unspent);
    }

    /**
     * @notice Sends tokens that reached this contract by mistake to `to`.
     * @dev Cannot run during a swap, the only time this contract holds a member's funds.
     * @param token Token to recover
     * @param to Recipient
     * @param amount Amount to send
     * @custom:throws OnlyAdminTimelock if the caller lacks `ADMIN_TIMELOCK_ROLE`
     * @custom:throws InvalidInput if `to` or `amount` is zero
     */
    function recoverTokens(address token, address to, uint256 amount) external nonReentrant {
        etherFiDataProvider.roleRegistry().onlyAdminTimelock(msg.sender);
        if (to == address(0) || amount == 0) revert InvalidInput();
        IERC20(token).safeTransfer(to, amount);
        emit TokensRecovered(token, to, amount);
    }
}

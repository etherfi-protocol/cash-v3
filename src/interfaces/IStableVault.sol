// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title IStableVault
 * @notice Interface of StableVault, the 1:1 wrapper for one stablecoin
 */
interface IStableVault is IERC20 {
    /// @notice The token the vault wraps
    function underlying() external view returns (IERC20);

    /**
     * @notice Takes `amount` of the underlying token from the caller and mints what the vault received to the caller
     * @param amount Amount of the underlying token to send
     * @return received Amount of the wrapper minted
     */
    function deposit(uint256 amount) external returns (uint256 received);

    /**
     * @notice Burns `amount` of the caller's wrapper and sends `amount` of the underlying token to the caller
     * @param amount Amount to unwrap
     */
    function withdraw(uint256 amount) external;
}

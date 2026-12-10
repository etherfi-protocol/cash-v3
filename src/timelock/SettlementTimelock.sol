// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

/**
 * @title SettlementTimelock
 * @author ether.fi
 * @notice Timelock for settlement dispatcher withdrawals and settlement routing changes.
 *         Proposers schedule operations, executors run them after the delay, and cancellers
 *         can cancel them while they wait.
 * @dev OpenZeppelin's constructor only makes proposers cancellers, so this adds a separate
 *      `cancellers` list for accounts that may cancel but not schedule or execute. There is
 *      no external admin: only the timelock itself holds DEFAULT_ADMIN_ROLE, so every role or
 *      delay change has to be scheduled and wait out the delay like any other operation.
 */
contract SettlementTimelock is TimelockController {
    /// @notice Thrown when a canceller is the zero address
    error InvalidCanceller();

    /**
     * @param minDelay Initial minimum delay in seconds for operations
     * @param proposers Accounts granted the proposer and canceller roles
     * @param executors Accounts granted the executor role
     * @param cancellers Accounts granted only the canceller role
     */
    constructor(uint256 minDelay, address[] memory proposers, address[] memory executors, address[] memory cancellers) TimelockController(minDelay, proposers, executors, address(0)) {
        for (uint256 i = 0; i < cancellers.length; ++i) {
            if (cancellers[i] == address(0)) revert InvalidCanceller();
            _grantRole(CANCELLER_ROLE, cancellers[i]);
        }
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 * @title RoleRegistryMock
 * @notice Minimal stub of `IRoleRegistry` exposing only the `onlyTimedPauser` / `onlyPauseAdmin`
 *         checks consumed by `AssetRecoveryDispatcher` and `AssetRecoveryModule`. Hard-codes a single
 *         timed pauser and a single pause admin set at construction.
 */
contract RoleRegistryMock {
    address public timedPauser;
    address public pauseAdmin;

    error NotTimedPauser();
    error NotPauseAdmin();

    constructor(address _timedPauser, address _pauseAdmin) {
        timedPauser = _timedPauser;
        pauseAdmin = _pauseAdmin;
    }

    function onlyTimedPauser(address account) external view {
        if (account != timedPauser) revert NotTimedPauser();
    }

    function onlyPauseAdmin(address account) external view {
        if (account != pauseAdmin) revert NotPauseAdmin();
    }
}

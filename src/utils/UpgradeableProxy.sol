// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { ReentrancyGuardTransientUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardTransientUpgradeable.sol";

import { IRoleRegistry } from "../interfaces/IRoleRegistry.sol";

/**
 * @title UpgradeableProxy
 * @author ether.fi
 * @notice An UpgradeableProxy contract which can be upgraded by RoleRegistry contract
 */
contract UpgradeableProxy is UUPSUpgradeable, PausableUpgradeable, ReentrancyGuardTransientUpgradeable {
    /// @custom:storage-location erc7201:etherfi.storage.UpgradeableProxy
    struct UpgradeableProxyStorage {
        /// @notice Reference to the role registry contract for access control
        IRoleRegistry roleRegistry;
    }

    /**
     * @dev OpenZeppelin's Pausable slot: keccak256(abi.encode(uint256(keccak256("openzeppelin.storage.Pausable")) - 1)) & ~bytes32(uint256(0xff)).
     *      All pause state lives in this one slot, so one storage read answers paused():
     *        bits 0-7      indefinite pause flag, where OpenZeppelin keeps it
     *        bits 8-71     duration that pauseUntil applies
     *        bits 192-255  timestamp the timed pause runs until
     *      This contract reads and writes the slot directly and never calls OpenZeppelin's _pause or
     *      _unpause, which keeps the bytecode of every inheriting contract inside the EIP-170 size limit
     */
    bytes32 private constant PausableStorageLocation = 0xcd5ed15c6e187e77e9aee88184c21f4f2182ab5827cb3b7e07fbedcd63f03300;

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.UpgradeableProxy")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant UpgradeableProxyStorageLocation = 0xa5586bb7fe6c4d1a576fc53fefe6d5915940638d338769f6905020734977f500;

    /// @notice Error thrown when caller is unauthorized to perform an operation
    error Unauthorized();

    /// @notice Error thrown when caller is not the role registry owner
    error OnlyRoleRegistryOwner();

    /// @notice Error thrown when pauseUntil is called while a timed pause is in force
    error ContractPausedUntil(uint256 pausedUntil);

    /// @notice Error thrown when unpauseUntil is called while no timed pause is in force
    error ContractNotPausedUntil();

    /// @notice Error thrown when a pause duration is shorter than MIN_PAUSE_DURATION or longer than MAX_PAUSE_DURATION
    error InvalidPauseUntilDuration();

    /// @notice Shortest duration that setPauseUntilDuration accepts, and the duration pauseUntil applies when none is set
    uint256 internal constant MIN_PAUSE_DURATION = 8 hours;

    /// @notice Longest duration that setPauseUntilDuration accepts
    uint256 internal constant MAX_PAUSE_DURATION = 30 days;

    /// @notice Emitted when the duration that pauseUntil applies is set
    event PauseUntilDurationSet(uint256 pauseUntilDuration);

    /// @notice Emitted when a timed pause starts
    event PausedUntil(uint256 pausedUntil);

    /// @notice Emitted when a timed pause is lifted before it expires
    event UnpausedUntil();

    /**
     * @notice Returns the address of the Role Registry contract
     * @return roleRegistry Reference to the role registry contract
     */
    function roleRegistry() public view returns (IRoleRegistry) {
        UpgradeableProxyStorage storage $ = _getUpgradeableProxyStorage();
        return $.roleRegistry;
    }

    /**
     * @dev Initializes the contract with Role Registry
     * @param _roleRegistry Address of the role registry contract
     */
    function __UpgradeableProxy_init(address _roleRegistry) internal onlyInitializing {
        UpgradeableProxyStorage storage $ = _getUpgradeableProxyStorage();
        $.roleRegistry = IRoleRegistry(_roleRegistry);

        __ReentrancyGuardTransient_init();
        __Pausable_init_unchained();
    }

    /**
     * @dev Returns the storage struct from the specified storage slot
     * @return $ Reference to the UpgradeableProxyStorage struct
     */
    function _getUpgradeableProxyStorage() internal pure returns (UpgradeableProxyStorage storage $) {
        assembly {
            $.slot := UpgradeableProxyStorageLocation
        }
    }

    /**
     * @dev Updates the role registry contract address
     * @param _roleRegistry The address of the new role registry contract
     * @custom:security This is a critical function that updates access control
     */
    function _setRoleRegistry(address _roleRegistry) internal {
        UpgradeableProxyStorage storage $ = _getUpgradeableProxyStorage();
        $.roleRegistry = IRoleRegistry(_roleRegistry);
    }

    /**
     * @dev Ensures only authorized upgraders can upgrade the contract
     * @param newImplementation Address of the new implementation contract
     */
    function _authorizeUpgrade(address newImplementation) internal view override {
        _checkRegistry(IRoleRegistry.onlyUpgrader.selector);

        // Silence compiler warning on unused variables.
        newImplementation = newImplementation;
    }

    /**
     * @notice Returns true while an indefinite pause or an unexpired timed pause is in force
     * @dev A timed pause lifts by itself once its timestamp has passed, with no transaction
     */
    function paused() public view virtual override returns (bool) {
        uint256 state = _pauseState();
        return uint8(state) != 0 || state >> 192 >= block.timestamp;
    }

    /**
     * @notice Returns the timestamp the timed pause runs until
     * @return Zero if no timed pause was set or it was lifted with unpauseUntil
     */
    function pausedUntil() external view returns (uint256) {
        return _pauseState() >> 192;
    }

    /**
     * @notice Returns the duration that pauseUntil applies
     * @return Zero if never set, in which case pauseUntil applies MIN_PAUSE_DURATION
     */
    function pauseUntilDuration() external view returns (uint256) {
        return uint64(_pauseState() >> 8);
    }

    /**
     * @notice Pauses the contract for the configured duration, after which the pause lifts by itself
     * @dev Only callable by accounts with the timed pauser role. Applies MIN_PAUSE_DURATION when no
     *      duration was set, so the pause is never a no-op
     * @custom:throws ContractPausedUntil If a timed pause is already in force
     */
    function pauseUntil() external {
        _checkRegistry(IRoleRegistry.onlyTimedPauser.selector);

        uint256 state = _pauseState();
        uint256 until = state >> 192;
        if (until >= block.timestamp) revert ContractPausedUntil(until);

        uint256 duration = uint64(state >> 8);
        if (duration == 0) duration = MIN_PAUSE_DURATION;
        unchecked {
            until = block.timestamp + duration;
        }
        _setPauseState((state << 64 >> 64) | (until << 192));

        emit PausedUntil(until);
    }

    /**
     * @notice Lifts a timed pause before it expires
     * @dev Only callable by accounts with the pause admin role. Does not lift an indefinite pause
     * @custom:throws ContractNotPausedUntil If no timed pause is in force
     */
    function unpauseUntil() external {
        _checkRegistry(IRoleRegistry.onlyPauseAdmin.selector);

        uint256 state = _pauseState();
        if (state >> 192 < block.timestamp) revert ContractNotPausedUntil();
        _setPauseState(state << 64 >> 64);

        emit UnpausedUntil();
    }

    /**
     * @notice Sets the duration that pauseUntil applies
     * @dev Only callable by accounts with the admin timelock role. Does not change a pause already in force
     * @param duration Length of a timed pause in seconds, from MIN_PAUSE_DURATION to MAX_PAUSE_DURATION
     * @custom:throws InvalidPauseUntilDuration If the duration is outside the allowed range
     */
    function setPauseUntilDuration(uint256 duration) external {
        _requireAdminTimelock();
        if (duration < MIN_PAUSE_DURATION || duration > MAX_PAUSE_DURATION) revert InvalidPauseUntilDuration();
        _setPauseState((_pauseState() & ~(uint256(type(uint64).max) << 8)) | (duration << 8));

        emit PauseUntilDurationSet(duration);
    }

    /**
     * @notice Pauses the contract until it is unpaused
     * @dev Only callable by accounts with the pause admin role. Independent of the timed pause
     * @custom:throws EnforcedPause If the contract is already paused indefinitely
     */
    function pause() external {
        _checkRegistry(IRoleRegistry.onlyPauseAdmin.selector);

        uint256 state = _pauseState();
        if (uint8(state) != 0) revert EnforcedPause();
        _setPauseState(state | 1);

        emit Paused(msg.sender);
    }

    /**
     * @notice Lifts an indefinite pause
     * @dev Only callable by accounts with the pause admin role. Does not lift a timed pause
     * @custom:throws ExpectedPause If the contract is not paused indefinitely
     */
    function unpause() external {
        _checkRegistry(IRoleRegistry.onlyPauseAdmin.selector);

        uint256 state = _pauseState();
        if (uint8(state) == 0) revert ExpectedPause();
        _setPauseState(state >> 8 << 8);

        emit Unpaused(msg.sender);
    }

    function _pauseState() private view returns (uint256 state) {
        assembly ("memory-safe") {
            state := sload(PausableStorageLocation)
        }
    }

    function _setPauseState(uint256 state) private {
        assembly ("memory-safe") {
            sstore(PausableStorageLocation, state)
        }
    }

    /**
     * @dev Modifier to restrict access to specific roles
     * @param role Role identifier
     */
    modifier onlyRole(bytes32 role) {
        _requireRole(role);
        _;
    }

    /**
     * @dev Modifier to restrict access to owner of the role registry
     */
    modifier onlyRoleRegistryOwner() {
        _requireRoleRegistryOwner();
        _;
    }

    /**
     * @dev Modifier to restrict access to holders of the registry's ADMIN_ROLE
     */
    modifier onlyAdmin() {
        _requireAdmin();
        _;
    }

    /**
     * @dev Modifier to restrict access to holders of the registry's ADMIN_TIMELOCK_ROLE
     */
    modifier onlyAdminTimelock() {
        _requireAdminTimelock();
        _;
    }

    // The role checks live in functions so that each use compiles to a jump and not to another copy of
    // the registry call. Inheriting contracts sit close to the EIP-170 size limit

    function _requireRole(bytes32 role) internal view {
        address registry = address(roleRegistry());
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x91d1485400000000000000000000000000000000000000000000000000000000) // hasRole(bytes32,address)
            mstore(add(ptr, 0x04), role)
            mstore(add(ptr, 0x24), caller())
            mstore(0x00, 0)
            if iszero(staticcall(gas(), registry, ptr, 0x44, 0x00, 0x20)) {
                returndatacopy(ptr, 0x00, returndatasize())
                revert(ptr, returndatasize())
            }
            if iszero(mload(0x00)) {
                mstore(0x00, 0x82b42900) // Unauthorized()
                revert(0x1c, 0x04)
            }
        }
    }

    function _requireRoleRegistryOwner() internal view {
        address registry = address(roleRegistry());
        assembly ("memory-safe") {
            mstore(0x00, 0x8da5cb5b) // owner()
            let ok := staticcall(gas(), registry, 0x1c, 0x04, 0x00, 0x20)
            if iszero(and(ok, eq(mload(0x00), caller()))) {
                mstore(0x00, 0xab1899a7) // OnlyRoleRegistryOwner()
                revert(0x1c, 0x04)
            }
        }
    }

    function _requireAdmin() internal view {
        _checkRegistry(IRoleRegistry.onlyAdmin.selector);
    }

    function _requireAdminTimelock() internal view {
        _checkRegistry(IRoleRegistry.onlyAdminTimelock.selector);
    }

    /**
     * @dev Calls one of the role registry's only* checks for msg.sender and bubbles up its revert.
     *      Reverts when the registry has no code, so an uninitialized contract fails closed
     * @param check Selector of the registry's check
     */
    function _checkRegistry(bytes4 check) private view {
        address registry = address(roleRegistry());
        assembly ("memory-safe") {
            mstore(0x00, check)
            mstore(0x04, caller())
            if iszero(mul(extcodesize(registry), staticcall(gas(), registry, 0x00, 0x24, 0x00, 0x00))) {
                let ptr := mload(0x40)
                returndatacopy(ptr, 0x00, returndatasize())
                revert(ptr, returndatasize())
            }
        }
    }
}

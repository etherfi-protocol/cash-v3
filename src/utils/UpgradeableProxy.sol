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
     *      OpenZeppelin keeps the indefinite pause flag in its lowest byte. This contract keeps the
     *      expiry of the timed pause in the bits above it, so one storage read answers paused().
     *      It reads and writes the slot directly and never calls OpenZeppelin's _pause or _unpause,
     *      which keeps the bytecode of every inheriting contract inside the EIP-170 size limit
     */
    bytes32 private constant PausableStorageLocation = 0xcd5ed15c6e187e77e9aee88184c21f4f2182ab5827cb3b7e07fbedcd63f03300;

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.UpgradeableProxy")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant UpgradeableProxyStorageLocation = 0xa5586bb7fe6c4d1a576fc53fefe6d5915940638d338769f6905020734977f500;

    /// @notice Error thrown when caller is unauthorized to perform an operation
    error Unauthorized();

    /// @notice Error thrown when caller is not the role registry owner
    error OnlyRoleRegistryOwner();

    /// @notice Error thrown when a timed pause is shorter than MIN_PAUSE_DURATION or longer than MAX_PAUSE_DURATION
    error InvalidPauseDuration();

    /// @notice Shortest timed pause that pauseUntil accepts
    uint256 internal constant MIN_PAUSE_DURATION = 4 hours;

    /// @notice Longest timed pause that pauseUntil accepts
    uint256 internal constant MAX_PAUSE_DURATION = 1 days;

    /**
     * @notice Emitted when a timed pause is set
     * @param account Address that set the pause
     * @param until Timestamp at which the pause lifts
     */
    event PausedUntil(address account, uint256 until);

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
        UpgradeableProxyStorage storage $ = _getUpgradeableProxyStorage();
        $.roleRegistry.onlyUpgrader(msg.sender);

        // Silence compiler warning on unused variables.
        newImplementation = newImplementation;
    }

    /**
     * @notice Returns true while an indefinite pause or an unexpired timed pause is in force
     * @dev A timed pause lifts by itself once its expiry passes, with no transaction
     */
    function paused() public view virtual override returns (bool result) {
        assembly ("memory-safe") {
            let state := sload(PausableStorageLocation)
            result := iszero(iszero(or(and(state, 0xff), gt(shr(8, state), timestamp()))))
        }
    }

    /**
     * @notice Pauses the contract for a fixed duration, after which the pause lifts by itself
     * @dev Only callable by accounts with the timed pauser role. Calling it during a timed pause
     *      moves the expiry later, never earlier, so a holder cannot shorten a pause
     * @param duration Length of the pause in seconds, from MIN_PAUSE_DURATION to MAX_PAUSE_DURATION
     * @custom:throws InvalidPauseDuration If the duration is outside the allowed range
     * @custom:throws EnforcedPause If the contract is paused indefinitely
     */
    function pauseUntil(uint256 duration) external {
        roleRegistry().onlyTimedPauser(msg.sender);
        if (duration < MIN_PAUSE_DURATION || duration > MAX_PAUSE_DURATION) revert InvalidPauseDuration();

        uint256 until;
        assembly ("memory-safe") {
            let state := sload(PausableStorageLocation)
            if and(state, 0xff) {
                mstore(0x00, 0xd93c0665) // EnforcedPause()
                revert(0x1c, 0x04)
            }
            until := add(timestamp(), duration)
            if gt(shr(8, state), until) { until := shr(8, state) }
            sstore(PausableStorageLocation, shl(8, until))
        }

        emit PausedUntil(msg.sender, until);
    }

    /**
     * @notice Pauses the contract until it is unpaused
     * @dev Only callable by accounts with the pause admin role. Replaces a timed pause that is in force
     * @custom:throws EnforcedPause If the contract is already paused indefinitely
     */
    function pause() external {
        _requirePauseAdmin();
        assembly ("memory-safe") {
            if and(sload(PausableStorageLocation), 0xff) {
                mstore(0x00, 0xd93c0665) // EnforcedPause()
                revert(0x1c, 0x04)
            }
            sstore(PausableStorageLocation, 1)
        }
        emit Paused(msg.sender);
    }

    /**
     * @notice Unpauses the contract, lifting an indefinite pause and a timed pause alike
     * @dev Only callable by accounts with the pause admin role
     * @custom:throws ExpectedPause If the contract is not paused
     */
    function unpause() external {
        _requirePauseAdmin();
        _requirePaused();
        assembly ("memory-safe") {
            sstore(PausableStorageLocation, 0)
        }
        emit Unpaused(msg.sender);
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
        if (!roleRegistry().hasRole(role, msg.sender)) revert Unauthorized();
    }

    function _requireRoleRegistryOwner() internal view {
        if (roleRegistry().owner() != msg.sender) revert OnlyRoleRegistryOwner();
    }

    function _requireAdmin() internal view {
        roleRegistry().onlyAdmin(msg.sender);
    }

    function _requireAdminTimelock() internal view {
        roleRegistry().onlyAdminTimelock(msg.sender);
    }

    function _requirePauseAdmin() private view {
        roleRegistry().onlyPauseAdmin(msg.sender);
    }
}

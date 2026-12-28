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
     * @dev Pause state, stored in OpenZeppelin's Pausable slot so that one storage read answers paused().
     *      `paused` sits where OpenZeppelin keeps its flag, so a contract paused before this layout stays
     *      paused. The two fields after it use bytes OpenZeppelin leaves empty.
     *      OpenZeppelin's _pause and _unpause are not used: they check paused(), which is also true during
     *      a timed pause, and the indefinite and timed pauses are independent here
     */
    struct PauseStorage {
        /// @notice True while the contract is paused indefinitely
        bool paused;
        /// @notice Duration that pauseUntil applies; zero means MIN_PAUSE_DURATION
        uint64 pauseUntilDuration;
        /// @notice Timestamp the timed pause runs until
        uint64 pausedUntil;
    }

    // keccak256(abi.encode(uint256(keccak256("openzeppelin.storage.Pausable")) - 1)) & ~bytes32(uint256(0xff))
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
    uint256 public constant MIN_PAUSE_DURATION = 8 hours;

    /// @notice Longest duration that setPauseUntilDuration accepts
    uint256 public constant MAX_PAUSE_DURATION = 30 days;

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
        roleRegistry().onlyUpgrader(msg.sender);

        // Silence compiler warning on unused variables.
        newImplementation = newImplementation;
    }

    /**
     * @notice Returns true while an indefinite pause or an unexpired timed pause is in force
     * @dev A timed pause lifts by itself once its timestamp has passed, with no transaction
     */
    function paused() public view virtual override returns (bool) {
        PauseStorage storage $ = _getPauseStorage();
        return $.paused || $.pausedUntil >= block.timestamp;
    }

    /**
     * @notice Returns the timestamp the timed pause runs until
     * @return Zero if no timed pause was set or it was lifted with unpauseUntil
     */
    function pausedUntil() external view returns (uint256) {
        return _getPauseStorage().pausedUntil;
    }

    /**
     * @notice Returns the duration that pauseUntil applies
     * @return Zero if never set, in which case pauseUntil applies MIN_PAUSE_DURATION
     */
    function pauseUntilDuration() external view returns (uint256) {
        return _getPauseStorage().pauseUntilDuration;
    }

    /**
     * @notice Pauses the contract for the configured duration, after which the pause lifts by itself
     * @dev Only callable by accounts with the timed pauser role. Applies MIN_PAUSE_DURATION when no
     *      duration was set, so the pause is never a no-op
     * @custom:throws ContractPausedUntil If a timed pause is already in force
     */
    function pauseUntil() external {
        roleRegistry().onlyTimedPauser(msg.sender);

        PauseStorage storage $ = _getPauseStorage();
        uint256 until = $.pausedUntil;
        if (until >= block.timestamp) revert ContractPausedUntil(until);

        uint256 duration = $.pauseUntilDuration;
        if (duration == 0) duration = MIN_PAUSE_DURATION;
        until = block.timestamp + duration;
        $.pausedUntil = uint64(until);

        emit PausedUntil(until);
    }

    /**
     * @notice Lifts a timed pause before it expires
     * @dev Only callable by accounts with the pause admin role. Does not lift an indefinite pause
     * @custom:throws ContractNotPausedUntil If no timed pause is in force
     */
    function unpauseUntil() external {
        _requirePauseAdmin();

        PauseStorage storage $ = _getPauseStorage();
        if ($.pausedUntil < block.timestamp) revert ContractNotPausedUntil();
        $.pausedUntil = 0;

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
        _getPauseStorage().pauseUntilDuration = uint64(duration);

        emit PauseUntilDurationSet(duration);
    }

    /**
     * @notice Pauses the contract until it is unpaused
     * @dev Only callable by accounts with the pause admin role. Independent of the timed pause
     * @custom:throws EnforcedPause If the contract is already paused indefinitely
     */
    function pause() external {
        _requirePauseAdmin();

        PauseStorage storage $ = _getPauseStorage();
        if ($.paused) revert EnforcedPause();
        $.paused = true;

        emit Paused(msg.sender);
    }

    /**
     * @notice Lifts an indefinite pause
     * @dev Only callable by accounts with the pause admin role. Does not lift a timed pause
     * @custom:throws ExpectedPause If the contract is not paused indefinitely
     */
    function unpause() external {
        _requirePauseAdmin();

        PauseStorage storage $ = _getPauseStorage();
        if (!$.paused) revert ExpectedPause();
        $.paused = false;

        emit Unpaused(msg.sender);
    }

    /**
     * @dev Returns the pause storage struct from OpenZeppelin's Pausable slot
     * @return $ Reference to the PauseStorage struct
     */
    function _getPauseStorage() private pure returns (PauseStorage storage $) {
        assembly {
            $.slot := PausableStorageLocation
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

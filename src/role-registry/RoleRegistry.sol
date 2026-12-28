// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { EnumerableRoles } from "solady/auth/EnumerableRoles.sol";
import { Ownable } from "solady/auth/Ownable.sol";

import { IEtherFiDataProvider } from "../interfaces/IEtherFiDataProvider.sol";

/**
 * @title RoleRegistry
 * @notice An upgradeable role-based access control system
 * @dev Implements UUPS upgradeability pattern and uses Solady's EnumerableRoles for efficient role management
 * @author ether.fi
 */
contract RoleRegistry is Ownable, UUPSUpgradeable, EnumerableRoles {
    /**
     * @notice Reference to the EtherFi data provider contract
     * @dev Used for validating Safe addresses and other protocol integrations
     */
    IEtherFiDataProvider public immutable etherFiDataProvider;

    /**
     * @notice Legacy role identifier for pausing operations
     * @dev Holds no power on contracts that expose pauseUntil. Implementations from before
     *      pauseUntil still check it through onlyPauser
     */
    bytes32 public constant PAUSER = keccak256("PAUSER");

    /**
     * @notice Role identifier for timed pauses
     * @dev Holders can call pauseUntil, which lifts on its own. They cannot pause indefinitely or unpause
     */
    bytes32 public constant TIMED_PAUSER = keccak256("TIMED_PAUSER");

    /**
     * @notice Role identifier for indefinite pauses and for unpausing
     * @dev Holders can call pause() and unpause(). unpause() lifts both an indefinite and a timed pause
     */
    bytes32 public constant PAUSE_ADMIN = keccak256("PAUSE_ADMIN");

    /**
     * @notice Role identifier for the fast admin multisig
     * @dev Gates parameter tuning: risk params, token whitelists, delays, fees,
     *      contract cross-pointers and incident recovery to pre-configured wallets
     */
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    /**
     * @notice Role identifier for the admin (operating) timelock
     * @dev Gates trust changes: fund destinations, oracles, module whitelists,
     *      recovery signers, drivers and arbitrary-recipient withdrawals
     */
    bytes32 public constant ADMIN_TIMELOCK_ROLE = keccak256("ADMIN_TIMELOCK_ROLE");

    /**
     * @notice Role type for safe admin
     */
    bytes32 public constant SAFE_ADMIN_ROLE_TYPE = keccak256("SAFE_ADMIN_ROLE");

    /**
     * @notice Thrown when a non-owner attempts to upgrade the contract
     */
    error OnlyUpgrader();

    /**
     * @notice Thrown when an account without pauser role attempts to pause operations
     */
    error OnlyPauser();

    /**
     * @notice Thrown when an account without the timed pauser role attempts a timed pause
     */
    error OnlyTimedPauser();

    /**
     * @notice Thrown when an account without the pause admin role attempts to pause indefinitely or unpause
     */
    error OnlyPauseAdmin();

    /**
     * @notice Thrown when an account without the admin role attempts an admin operation
     */
    error OnlyAdmin();

    /**
     * @notice Thrown when an account without the admin-timelock role attempts a timelocked admin operation
     */
    error OnlyAdminTimelock();

    /**
     * @notice Thrown when revokeFast targets a protected role (ADMIN_ROLE or ADMIN_TIMELOCK_ROLE)
     */
    error InvalidRoleToRevoke();

    /**
     * @notice Emitted when a role is instantly revoked via revokeFast
     * @param role The role that was revoked
     * @param account The account the role was revoked from
     */
    event RoleRevokedFast(bytes32 indexed role, address indexed account);

    /**
     * @notice Thrown when an invalid input is passed as argument
     */
    error InvalidInput();

    /**
     * @notice Thrown when the account is not the safe admin for the particular safe
     */
    error OnlySafeAdmin();

    /**
     * @notice Thrown when array lengths mismatch
     */
    error ArrayLengthMismatch();

    /**
     * @notice Thrown when the caller is not an EtherFi Safe
     */
    error OnlyEtherFiSafe();

    /**
     * @notice Sets up the immutable state variables
     * @dev Disables initializers to prevent implementation contract initialization
     * @param _etherFiDataProvider Address of the EtherFi data provider contract
     * @custom:oz-upgrades-unsafe-allow constructor
     */
    constructor(address _etherFiDataProvider) {
        _disableInitializers();

        etherFiDataProvider = IEtherFiDataProvider(_etherFiDataProvider);
    }

    /**
     * @notice Initializes the contract with an owner
     * @dev Sets up the initial owner and initializes upgradeability
     * @param _owner Address that will be granted ownership of the contract
     */
    function initialize(address _owner) external initializer {
        _initializeOwner(_owner);
        __UUPSUpgradeable_init();
    }
    
    /**
     * @notice Returns the maximum allowed role value
     * @dev This is used by EnumerableRoles._validateRole to ensure roles are within valid range
     * @return uint256 The maximum role value
    */
    function MAX_ROLE() public pure returns (uint256) {
        return type(uint256).max;
    }

    /**
     * @notice Generates a unique role identifier for safe administrators
     * @dev Creates a unique bytes32 identifier by hashing the safe address with a role type
     * @param safe The address of the safe for which to generate the admin role
     * @return bytes32 A unique role identifier for the specified safe's admins
     * @custom:throws InvalidInput if safe is a zero address
     */
    function getSafeAdminRole(address safe) public pure returns (bytes32) {
        if (safe == address(0)) revert InvalidInput();
        return keccak256(abi.encode(SAFE_ADMIN_ROLE_TYPE, safe));
    }

    /**
     * @notice Configures admin roles for a specific safe
     * @dev Grants/revokes admin privileges to specified addresses for a particular safe
     * @param accounts Array of admin addresses to configure
     * @param shouldAdd Array indicating whether to add or remove each admin
     * @custom:throws EtherFiDataProvider.OnlyEtherFiSafe if called by any address other than a registered EtherFiSafe
     * @custom:throws InvalidInput if the admins array is empty or contains a zero address
     * @custom:throws ArrayLengthMismatch if the array lengths mismatch
     */
    function configureSafeAdmins(address[] calldata accounts, bool[] calldata shouldAdd) external {
        if (!etherFiDataProvider.isEtherFiSafe(msg.sender)) revert OnlyEtherFiSafe();

        bytes32 role = getSafeAdminRole(msg.sender);
        uint256 len = accounts.length;
        if (len == 0) revert InvalidInput();
        if (len != shouldAdd.length) revert ArrayLengthMismatch();

        for (uint256 i = 0; i < len;) {
            if (accounts[i] == address(0)) revert InvalidInput();
            _setRole(accounts[i], uint256(role), shouldAdd[i]);
            unchecked {
                ++i;
            }
        }
    }

    /**
     * @notice Verifies if an account has safe admin privileges
     * @dev Reverts if the account does not have the SafeAdmin role
     * @param safe The address of the safe
     * @param account The address to check for safe admin role
     * @custom:throws OnlySafeAdmin if the account does not have the SafeAdmin role
     */
    function onlySafeAdmin(address safe, address account) external view {
        if (!hasRole(getSafeAdminRole(safe), account)) revert OnlySafeAdmin();
    }

    /**
     * @notice Returns if an account has safe admin privileges
     * @dev Non-reverting version of onlySafeAdmin
     * @param safe The address of the safe
     * @param account The address to check for safe admin role
     * @return bool True if the account has the safe admin role, false otherwise
     */
    function isSafeAdmin(address safe, address account) external view returns (bool) {
        return hasRole(getSafeAdminRole(safe), account);
    }

    /**
     * @notice Retrieves all addresses that have the safe admin role for a particular safe
     * @dev Uses the roleHolders function from EnumerableRoles
     * @param safe The address of the safe
     * @return Array of addresses that have the safe admin role
     */
    function getSafeAdmins(address safe) external view returns (address[] memory) {
        return roleHolders(getSafeAdminRole(safe));
    }

    /**
     * @notice Checks if an account has any of the specified roles
     * @dev Reverts if the account doesn't have at least one of the roles
     * @param account The address to check roles for
     * @param encodedRoles ABI encoded roles (abi.encode(ROLE_1, ROLE_2, ...))
     * @custom:throws EnumerableRolesUnauthorized if the account has none of the specified roles
     */
    function checkRoles(address account, bytes memory encodedRoles) external view {
        if (!_hasAnyRoles(account, encodedRoles)) __revertEnumerableRolesUnauthorized();
    }

    /**
     * @notice Checks if an account has a specific role
     * @dev Public view function for external role verification
     * @param role The role identifier to check
     * @param account The address to check the role for
     * @return bool True if the account has the role, false otherwise
     */
    function hasRole(bytes32 role, address account) public view returns (bool) {
        return hasRole(account, uint256(role));
    }

    /**
     * @notice Grants a role to an account
     * @dev Only callable by the contract owner (handled in setRole function)
     * @param role The role identifier to grant
     * @param account The address to grant the role to
     */
    function grantRole(bytes32 role, address account) external {
        setRole(account, uint256(role), true);
    }

    /**
     * @notice Revokes a role from an account
     * @dev Only callable by the contract owner (handled in setRole function)
     * @param role The role identifier to revoke
     * @param account The address to revoke the role from
     */
    function revokeRole(bytes32 role, address account) external {
        setRole(account, uint256(role), false);
    }

    /**
     * @notice Gets all addresses that have a specific role
     * @dev Wrapper around EnumerableRoles roleHolders function converting bytes32 to uint256
     * @param role The role identifier to query
     * @return Array of addresses that have the specified role
     */
    function roleHolders(bytes32 role) public view returns (address[] memory) {
        return roleHolders(uint256(role));
    }

    /**
     * @notice Verifies if an account has upgrader privileges
     * @dev Reverts if the account is not the owner
     * @param account The address to check for upgrader role
     * @custom:throws OnlyUpgrader if the account is not the contract owner
     */
    function onlyUpgrader(address account) external view {
        if (owner() != account) revert OnlyUpgrader();
    }

    /**
     * @notice Verifies if an account has pauser privileges
     * @dev Reverts if the account does not have the PAUSER role
     * @param account The address to check for pauser role
     * @custom:throws OnlyPauser if the account does not have the PAUSER role
     */
    function onlyPauser(address account) external view {
        if (!hasRole(PAUSER, account)) revert OnlyPauser();
    }

    /**
     * @notice Verifies if an account can set a timed pause
     * @dev Reverts if the account does not have the TIMED_PAUSER role
     * @param account The address to check for the timed pauser role
     * @custom:throws OnlyTimedPauser if the account does not have the TIMED_PAUSER role
     */
    function onlyTimedPauser(address account) external view {
        if (!hasRole(TIMED_PAUSER, account)) revert OnlyTimedPauser();
    }

    /**
     * @notice Verifies if an account can pause indefinitely and unpause
     * @dev Reverts if the account does not have the PAUSE_ADMIN role
     * @param account The address to check for the pause admin role
     * @custom:throws OnlyPauseAdmin if the account does not have the PAUSE_ADMIN role
     */
    function onlyPauseAdmin(address account) external view {
        if (!hasRole(PAUSE_ADMIN, account)) revert OnlyPauseAdmin();
    }

    /**
     * @notice Verifies if an account can unpause an implementation from before pauseUntil
     * @dev Those implementations call this from unpause(). It checks PAUSE_ADMIN, the role that replaced UNPAUSER
     * @param account The address to check for the pause admin role
     * @custom:throws OnlyPauseAdmin if the account does not have the PAUSE_ADMIN role
     */
    function onlyUnpauser(address account) external view {
        if (!hasRole(PAUSE_ADMIN, account)) revert OnlyPauseAdmin();
    }

    /**
     * @notice Instantly revokes an operational/guardian role from an account
     * @dev The emergency valve for leaked keys: bypasses the timelocked role admin.
     *      Only callable by the admin multisig (ADMIN_ROLE). Cannot revoke ADMIN_ROLE
     *      or ADMIN_TIMELOCK_ROLE - those changes stay behind the owner (upgrade timelock)
     * @param role The role to revoke
     * @param account The account to revoke the role from
     * @custom:throws OnlyAdmin if the caller does not have ADMIN_ROLE
     * @custom:throws InvalidRoleToRevoke if the role is ADMIN_ROLE or ADMIN_TIMELOCK_ROLE
     */
    function revokeFast(bytes32 role, address account) external {
        if (!hasRole(ADMIN_ROLE, msg.sender)) revert OnlyAdmin();
        if (role == ADMIN_ROLE || role == ADMIN_TIMELOCK_ROLE) revert InvalidRoleToRevoke();
        _setRole(account, uint256(role), false);
        emit RoleRevokedFast(role, account);
    }

    /**
     * @notice Verifies if an account has admin privileges
     * @dev Reverts if the account does not have the ADMIN_ROLE
     * @param account The address to check for the admin role
     * @custom:throws OnlyAdmin if the account does not have the ADMIN_ROLE
     */
    function onlyAdmin(address account) external view {
        if (!hasRole(ADMIN_ROLE, account)) revert OnlyAdmin();
    }

    /**
     * @notice Verifies if an account has admin-timelock privileges
     * @dev Reverts if the account does not have the ADMIN_TIMELOCK_ROLE
     * @param account The address to check for the admin-timelock role
     * @custom:throws OnlyAdminTimelock if the account does not have the ADMIN_TIMELOCK_ROLE
     */
    function onlyAdminTimelock(address account) external view {
        if (!hasRole(ADMIN_TIMELOCK_ROLE, account)) revert OnlyAdminTimelock();
    }

    /**
     * @dev Internal function to revert with EnumerableRolesUnauthorized error
     * @custom:assembly Uses memory-safe assembly for gas optimization
     */
    function __revertEnumerableRolesUnauthorized() private pure {
        /// @solidity memory-safe-assembly
        assembly {
            mstore(0x00, 0x99152cca) // `EnumerableRolesUnauthorized()`.
            revert(0x1c, 0x04)
        }
    }

    /**
     * @dev Function that should revert when `msg.sender` is not authorized to upgrade the contract
     * @param newImplementation Address of the new implementation contract
     * @custom:throws Unauthorized if the caller is not the contract owner
     */
    function _authorizeUpgrade(address newImplementation) internal view override onlyOwner { }
}

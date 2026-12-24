// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface ITradingSafeLighterModule {
    /// @notice The actions that can be paused, each on its own. The whole-module pause stops both.
    enum Action {
        Deposit,
        RegisterKey
    }

    /// @notice Emitted when the safe's owners ask Lighter to set `pubKey` as the safe's trading key.
    event KeyRegistrationRequested(address indexed safe, uint48 indexed accountIndex, bytes pubKey);
    /// @notice Emitted when `amount` of a Lighter asset moves from the safe into its Lighter account.
    event Deposited(address indexed safe, uint16 indexed assetIndex, uint8 routeType, uint256 amount);
    /// @notice Emitted when the safe's owners request a withdrawal through Lighter's Ethereum contract.
    event WithdrawRequested(address indexed safe, uint48 indexed accountIndex, uint16 indexed assetIndex, uint8 routeType, uint256 amount);
    /// @notice Emitted when the safe's owners request a public pool share burn through Lighter's Ethereum contract.
    event BurnSharesRequested(address indexed safe, uint48 indexed accountIndex, uint48 indexed publicPoolIndex, uint64 shareAmount);
    /// @notice Emitted on every revoke. `accountIndex` is 0 when the safe had no Lighter account,
    ///         in which case no request went to Lighter.
    event KeyRevocationRequested(address indexed safe, uint48 indexed accountIndex, uint256 keyEpoch);
    /// @notice Emitted when an action's own pause is set or cleared. The whole-module pause emits
    ///         `Paused(address)` and `Unpaused(address)` instead.
    event Paused(Action indexed action);
    event Unpaused(Action indexed action);

    /// @notice Reverts when a constructor argument is unusable.
    error InvalidConfiguration();
    /// @notice Reverts when the owner authorization has expired.
    error RequestExpired();
    /// @notice Reverts when an amount is zero or is not a whole number of the asset's Lighter ticks.
    error InvalidAmount();
    /// @notice Reverts when Lighter has no token registered for the asset index.
    error InvalidAsset();
    /// @notice Reverts when the safe owns no Lighter account yet; its first deposit opens one.
    error NoLighterAccount();
    /// @notice Reverts when the safe holds less of the asset than the deposit.
    error InsufficientBalance();
    /// @notice Reverts when the safe's balance did not fall by exactly the deposit.
    error DepositTransferFailed();
    /// @notice Reverts when a master account index is named that is not the safe's own.
    error InvalidAccountIndex();
    /// @notice Reverts when the caller does not hold the revoke role.
    error OnlyRevokeRole();
    /// @notice Reverts when the action is paused.
    error ActionPaused(Action action);

    // InvalidSignature() comes from ModuleBase; redeclaring here would collide on inheritance.

    /// @notice Registers a trading key on the safe's Lighter master account. Owner-signed.
    function registerKey(address safe, bytes calldata pubKey, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /// @notice Deposits a Lighter asset from the safe into its own Lighter account. Owner-signed.
    function deposit(address safe, uint16 assetIndex, uint8 routeType, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /// @notice Requests a withdrawal from one of the safe's Lighter accounts through Lighter's Ethereum contract. Owner-signed.
    function forceWithdraw(address safe, uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /// @notice Requests a public pool share burn through Lighter's Ethereum contract. Owner-signed.
    function forceBurnShares(address safe, uint48 accountIndex, uint48 publicPoolIndex, uint64 shareAmount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /// @notice Cuts off the trading key of the safe's Lighter master account. Revoke role only.
    function emergencyRevoke(address safe) external;
}

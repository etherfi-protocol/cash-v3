// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface ITradingSafeLighterModule {
    /// @notice The actions that can be paused, each on its own.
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

    /**
     * @notice Registers `pubKey` in the trading-key slot of the safe's Lighter master account.
     * @param safe TradingSafe that owns the Lighter account.
     * @param pubKey 40-byte Lighter public key.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the registration digest.
     */
    function registerKey(address safe, bytes calldata pubKey, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /**
     * @notice Deposits exactly `amount` of a Lighter asset from the safe into its own Lighter account.
     * @param safe TradingSafe to debit and to credit on Lighter.
     * @param assetIndex Lighter asset index. Index 1 is ETH.
     * @param routeType Lighter balance to credit: 0 perps, 1 spot.
     * @param amount Amount in token units.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the deposit digest.
     */
    function deposit(address safe, uint16 assetIndex, uint8 routeType, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /**
     * @notice Requests a withdrawal from one of the safe's Lighter accounts through Lighter's
     *         Ethereum contract. Lighter pays withdrawals to the owner of the master account,
     *         which is the safe.
     * @param safe TradingSafe that owns the Lighter account.
     * @param accountIndex The safe's master account or one of its sub-accounts.
     * @param assetIndex Lighter asset index.
     * @param routeType Lighter balance to debit: 0 perps, 1 spot.
     * @param amount Amount in token units; a whole number of the asset's Lighter ticks.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the withdrawal digest.
     */
    function forceWithdraw(address safe, uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /**
     * @notice Requests a burn of public pool shares held by one of the safe's Lighter accounts
     *         through Lighter's Ethereum contract.
     * @param safe TradingSafe that owns the Lighter account.
     * @param accountIndex The safe's master account or one of its sub-accounts.
     * @param publicPoolIndex Lighter account index of the public pool.
     * @param shareAmount Number of shares to burn.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the burn digest.
     */
    function forceBurnShares(address safe, uint48 accountIndex, uint48 publicPoolIndex, uint64 shareAmount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /**
     * @notice Voids key registrations and deposits signed for the current key epoch, then replaces
     *         the trading key of the safe's master account with the fixed unusable key and cancels
     *         its open orders. Sub-accounts hold no key this module can set.
     * @param safe TradingSafe whose trading key is cut off.
     */
    function emergencyRevoke(address safe) external;
}

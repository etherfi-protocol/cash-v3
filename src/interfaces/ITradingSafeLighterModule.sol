// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface ITradingSafeLighterModule {
    /// @notice Emitted when the safe's owners ask Lighter to set `pubKey` as the safe's trading key.
    event KeyRegistrationRequested(address indexed safe, uint48 indexed accountIndex, bytes pubKey);
    /// @notice Emitted when `amount` of USDC moves from the safe into its Lighter perps account.
    event Deposited(address indexed safe, uint256 amount);
    /// @notice Emitted when the safe's owners request a withdrawal through Lighter's Ethereum contract.
    event WithdrawRequested(address indexed safe, uint48 indexed accountIndex, uint64 baseAmount);
    /// @notice Emitted when the revoke role asks Lighter to replace the safe's trading key and cancel its orders.
    event KeyRevocationRequested(address indexed safe, uint48 indexed accountIndex, uint256 keyEpoch);

    /// @notice Reverts when a constructor argument is unusable.
    error InvalidConfiguration();
    /// @notice Reverts when the owner authorization has expired.
    error RequestExpired();
    /// @notice Reverts when an amount is zero.
    error InvalidAmount();
    /// @notice Reverts when the safe owns no Lighter account yet; its first deposit opens one.
    error NoLighterAccount();
    /// @notice Reverts when the safe holds less USDC than the deposit.
    error InsufficientBalance();
    /// @notice Reverts when the safe's USDC balance did not fall by exactly the deposit.
    error DepositTransferFailed();
    /// @notice Reverts when the caller does not hold the revoke role.
    error OnlyRevokeRole();
    // InvalidSignature() comes from ModuleBase; redeclaring here would collide on inheritance.

    /**
     * @notice Registers `pubKey` in the safe's Lighter trading-key slot.
     * @param safe TradingSafe that owns the Lighter account.
     * @param pubKey 40-byte Lighter public key.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the registration digest.
     */
    function registerKey(address safe, bytes calldata pubKey, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /**
     * @notice Deposits exactly `amount` of the safe's USDC into its own Lighter perps account.
     * @param safe TradingSafe to debit and to credit on Lighter.
     * @param amount USDC amount, in token units.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the deposit digest.
     */
    function deposit(address safe, uint256 amount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /**
     * @notice Requests a USDC withdrawal from the safe's Lighter perps account through Lighter's
     *         Ethereum contract. Lighter pays withdrawals to the account owner, which is the safe.
     * @param safe TradingSafe that owns the Lighter account.
     * @param baseAmount Amount in Lighter base units.
     * @param deadline Unix timestamp after which the owner authorization is void.
     * @param signers Safe owner addresses that signed the authorization.
     * @param signatures Signatures from `signers` over the withdrawal digest.
     */
    function forceWithdraw(address safe, uint64 baseAmount, uint256 deadline, address[] calldata signers, bytes[] calldata signatures) external;

    /**
     * @notice Replaces the safe's trading key with the fixed unusable key and cancels its open orders.
     * @param safe TradingSafe whose trading key is cut off.
     */
    function emergencyRevoke(address safe) external;
}

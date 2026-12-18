// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice The parts of Lighter's Ethereum collateral contract the Lighter module uses.
interface IZkLighter {
    /// @notice Lighter master account index owned by an Ethereum address; 0 when it has none.
    function addressToAccountIndex(address owner) external view returns (uint48);

    function assetConfigs(uint16 assetIndex) external view returns (address tokenAddress, uint8 withdrawalsEnabled, uint56 extensionMultiplier, uint128 tickSize, uint64 depositCapTicks, uint64 minDepositTicks);

    /// @notice Takes `amount` of the asset from the caller and credits the Lighter account owned by `to`.
    function deposit(address to, uint16 assetIndex, uint8 routeType, uint256 amount) external payable;
}

/// @notice The owner-callable priority requests on Lighter's Ethereum messaging contract. Each one
///         records the caller's own master account next to the account index it names. This
///         contract does not compare the two; Lighter's core drops a request whose named account
///         does not belong to that master account.
interface IL1CoreMessaging {
    function changePubKey(uint48 accountIndex, uint8 apiKeyIndex, bytes calldata pubKey) external;

    function withdraw(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint64 baseAmount) external;

    function cancelAllOrders(uint48 accountIndex) external;

    function burnShares(uint48 accountIndex, uint48 publicPoolIndex, uint64 shareAmount) external;
}

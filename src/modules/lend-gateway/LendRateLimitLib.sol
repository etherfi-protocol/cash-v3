// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { IEtherFiDataProvider } from "../../interfaces/IEtherFiDataProvider.sol";
import { IPriceProvider } from "../../interfaces/IPriceProvider.sol";
import { IRoleRegistry } from "../../interfaces/IRoleRegistry.sol";
import { BucketLimiter } from "../../libraries/BucketLimiter.sol";

/**
 * @title LendRateLimitLib
 * @notice USD rate limits on the LendGateway's borrows and supplies, so a compromised collateral cannot
 *         be supplied and borrowed against faster than the limits allow.
 * @dev Linked external library: it runs in the gateway's context and keeps its own ERC-7201 storage, so
 *      the gateway only pays for the call sites. Each limit is a BucketLimiter bucket in 6-decimal USD at
 *      the PriceProvider price. A bucket holds `capacity` and refills to it over WINDOW.
 *
 *      Buckets exist per asset and market-wide (keyed by MARKET), separately for borrows and supplies. A
 *      metered borrow or supply draws from the asset's bucket and the market-wide one, and reverts if
 *      either is short. A bucket with zero capacity is unset and limits nothing.
 *
 *      Buckets track net flow, so nobody can block other members by borrowing and repaying, or supplying
 *      and withdrawing, in a loop. A repayment refills the asset's borrow bucket and the market-wide borrow
 *      bucket. A withdrawal refills only that asset's supply bucket: refilling the market-wide supply
 *      bucket would let a withdrawal of one asset make room for a supply of another.
 *
 *      Every repayment and withdrawal refills, including ones that settle unmetered card-spend debt, so
 *      the amount that can leave in one WINDOW is at most the capacity, plus one WINDOW of refill, plus
 *      what other members repaid in that time.
 * @author ether.fi
 */
library LendRateLimitLib {
    using BucketLimiter for BucketLimiter.Limit;

    /// @notice The time an empty bucket takes to refill to its capacity
    uint256 internal constant WINDOW = 30 minutes;
    /// @notice Key of the market-wide bucket in each mapping
    address internal constant MARKET = address(0);
    /// @notice RoleRegistry timed pauser role, allowed to lower a limit
    bytes32 internal constant TIMED_PAUSER_ROLE = keccak256("TIMED_PAUSER");

    /// @custom:storage-location erc7201:etherfi.storage.LendRateLimit
    struct LendRateLimitStorage {
        /// @notice asset -> borrow bucket; MARKET holds the market-wide bucket
        mapping(address asset => BucketLimiter.Limit) borrow;
        /// @notice asset -> supply bucket; MARKET holds the market-wide bucket
        mapping(address asset => BucketLimiter.Limit) supply;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.LendRateLimit")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LendRateLimitStorageLocation = 0x54a43f3f062dafbf2869c74cae0ca6f8683815d12fc2ea30c1272f5a44cb7700;

    /// @notice Emitted when a limit is set; `asset` is the zero address for the market-wide limit
    event RateLimitSet(bool indexed isBorrow, address indexed asset, uint64 capacityUsd);

    /// @notice Thrown when a borrow or supply needs more than a bucket holds; `asset` is the zero address
    ///         for the market-wide bucket. Amounts are 6-decimal USD.
    error RateLimitExceeded(bool isBorrow, address asset, uint256 requestedUsd, uint256 availableUsd);

    /**
     * @notice Sets the capacity of a borrow or supply bucket
     * @dev ADMIN_TIMELOCK_ROLE can set any value; zero removes the limit. A TIMED_PAUSER holder can only
     *      lower an existing limit to another non-zero value. A new bucket starts full. Changing an existing
     *      one keeps what is left in it, capped at the new capacity.
     * @param registry The gateway's RoleRegistry
     * @param isBorrow True for a borrow limit, false for a supply limit
     * @param asset The asset, or the zero address for the market-wide limit
     * @param capacityUsd The bucket capacity in 6-decimal USD
     */
    function setLimit(IRoleRegistry registry, bool isBorrow, address asset, uint64 capacityUsd) external {
        BucketLimiter.Limit storage limit = _limits(isBorrow)[asset];
        uint64 current = limit.capacity;
        bool lowering = capacityUsd != 0 && capacityUsd < current;
        if (!lowering || !registry.hasRole(TIMED_PAUSER_ROLE, msg.sender)) registry.onlyAdminTimelock(msg.sender);

        if (capacityUsd == 0) {
            delete _limits(isBorrow)[asset];
        } else {
            uint64 refillRate = uint64(capacityUsd / WINDOW);
            if (refillRate == 0) refillRate = 1;
            if (current == 0) {
                _limits(isBorrow)[asset] = BucketLimiter.create(capacityUsd, refillRate);
            } else {
                limit.setCapacity(capacityUsd);
                limit.refillRate = refillRate;
            }
        }
        emit RateLimitSet(isBorrow, asset, capacityUsd);
    }

    /**
     * @notice Draws `amount` of `asset` from the buckets, or refills them with it
     * @dev A draw reverts if the asset has no price while a limit applies to it. A refill never reverts on
     *      a missing price, so a withdrawal or repayment cannot be blocked by the oracle.
     * @param dataProvider The EtherFiDataProvider, used to resolve the PriceProvider
     * @param isBorrow True for the borrow buckets (borrow, repay), false for the supply buckets
     * @param isRefill True for a repayment or withdrawal, false for a borrow or supply
     * @param asset The asset moved
     * @param amount The amount moved, in asset units
     * @custom:throws RateLimitExceeded if a draw needs more than a bucket holds
     */
    function record(IEtherFiDataProvider dataProvider, bool isBorrow, bool isRefill, address asset, uint256 amount) external {
        mapping(address asset => BucketLimiter.Limit) storage limits = _limits(isBorrow);
        bool assetLimited = limits[asset].capacity != 0;
        bool marketLimited = limits[MARKET].capacity != 0 && (isBorrow || !isRefill);
        if (!assetLimited && !marketLimited) return;

        IPriceProvider priceProvider = IPriceProvider(dataProvider.getPriceProvider());
        uint256 unit = 10 ** IERC20Metadata(asset).decimals();

        if (isRefill) {
            try priceProvider.price(asset) returns (uint256 price) {
                uint256 refillUsd = (amount * price) / unit;
                if (assetLimited) _refill(limits[asset], refillUsd);
                if (marketLimited) _refill(limits[MARKET], refillUsd);
            } catch { }
            return;
        }

        uint256 usd = (amount * priceProvider.price(asset) + unit - 1) / unit;
        if (assetLimited) _draw(limits[asset], isBorrow, asset, usd);
        if (marketLimited) _draw(limits[MARKET], isBorrow, MARKET, usd);
    }

    /**
     * @notice Returns a bucket's capacity, what it holds now, and how fast it refills
     * @param isBorrow True for a borrow limit, false for a supply limit
     * @param asset The asset, or the zero address for the market-wide limit
     * @return capacityUsd The bucket capacity in 6-decimal USD; zero means no limit is set
     * @return availableUsd The amount that can be drawn now, in 6-decimal USD
     * @return refillRateUsd The refill rate in 6-decimal USD per second
     */
    function limitOf(bool isBorrow, address asset) external view returns (uint64 capacityUsd, uint64 availableUsd, uint64 refillRateUsd) {
        BucketLimiter.Limit memory limit = _limits(isBorrow)[asset];
        return (limit.capacity, limit.consumable(), limit.refillRate);
    }

    /// @dev Takes `usd` out of the bucket, reverting if it holds less
    function _draw(BucketLimiter.Limit storage limit, bool isBorrow, address asset, uint256 usd) private {
        if (usd > type(uint64).max || !limit.consume(uint64(usd))) revert RateLimitExceeded(isBorrow, asset, usd, limit.consumable());
    }

    /// @dev Puts `usd` back into the bucket, up to its capacity
    function _refill(BucketLimiter.Limit storage limit, uint256 usd) private {
        limit.refill();
        uint256 remaining = limit.remaining + usd;
        uint64 capacity = limit.capacity;
        limit.remaining = remaining > capacity ? capacity : uint64(remaining);
    }

    /// @dev The borrow or supply bucket mapping
    function _limits(bool isBorrow) private view returns (mapping(address asset => BucketLimiter.Limit) storage) {
        LendRateLimitStorage storage $;
        assembly {
            $.slot := LendRateLimitStorageLocation
        }
        if (isBorrow) return $.borrow;
        return $.supply;
    }
}

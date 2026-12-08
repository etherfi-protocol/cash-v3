// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { console } from "forge-std/console.sol";

import { IAaveV4PriceFeed } from "../src/interfaces/IAaveV4PriceFeed.sol";
import { IAggregatorV3 } from "../src/interfaces/IAggregatorV3.sol";
import { ChainlinkPriceFeed } from "../src/oracle/ChainlinkPriceFeed.sol";
import { Utils } from "./utils/Utils.sol";

interface IAaveOracle {
    function getReservePrice(uint256 reserveId) external view returns (uint256);
}

/**
 * @title DeployWtbllxChainlinkFeed
 * @notice Deploys the wTBLLx/USD Aave v4 price feed for the Cash spoke on Optimism: a
 *         ChainlinkPriceFeed over Chainlink's "wTBLLx / USD (Calculated, Regular Hours Only)"
 *         aggregator, which already applies the wTBLLx -> TBLLx rate. It replaces the
 *         ERC4626RatePriceFeed (reserve 28, wTBLLx) and OracleSinkPriceFeed (reserve 22, iwTBLLx)
 *         sources after the TBLL/USD feed misreported on 2026-12-01 and 2026-12-02 (SEC-1027).
 *
 *         Same parameters as the live TBLL / USD adapter 0xeb1A9eBBe265E3f0Bd69d0eF27536cD1DC77Bc73
 *         except the feed and description. Deploy-only: pointing reserves 22 and 28 at it is a
 *         timelocked SpokeConfigurator.updateReservePriceSource batch.
 *
 *         Deployed on Optimism at 0x7298Cdc4802B0D5C10220f572F69C6CFFCa0A9fd, transaction
 *         0x78030d935e5c7eca206999a4ad5cccfa51b120f85b5f87b02161d91ac16c557d (3CP-787).
 *
 * Usage (simulate by dropping --broadcast):
 *   forge script scripts/DeployWtbllxChainlinkFeed.s.sol:DeployWtbllxChainlinkFeed \
 *     --rpc-url $OPTIMISM_RPC --ledger --sender <ledger address> --broadcast -vvvv
 */
contract DeployWtbllxChainlinkFeed is Utils {
    /// @dev Chainlink wTBLLx / USD (Calculated, Regular Hours Only) proxy on Optimism, 8 decimals
    address constant WTBLLX_USD_FEED = 0x7c6cb9Fa3c85F3Efb6c36AE53C2AAb6366911254;
    /// @dev Cash spoke AaveOracle, used only to compare the new price with the live reserve 28 price
    address constant AAVE_ORACLE = 0xe8cbd37210bF1E29436dAe183d7b9fe45E886fA8;
    uint256 constant WTBLLX_RESERVE_ID = 28;

    uint8 constant FEED_DECIMALS = 8;
    /// @dev Regular-hours feed: must survive the Friday-close -> Monday-open gap (~66h, ~90h on a
    ///      long weekend). Matches the live TBLL / USD adapter's 7 days
    uint256 constant MAX_STALENESS = 7 days;
    /// @dev Max allowed gap between the new feed and the live reserve 28 price at deploy time
    uint256 constant MAX_DEVIATION_BPS = 100;

    function run() public {
        require(block.chainid == 10, "Must run on Optimism (10)");
        require(IAggregatorV3(WTBLLX_USD_FEED).decimals() == FEED_DECIMALS, "feed decimals != 8");

        vm.startBroadcast();

        ChainlinkPriceFeed feed = new ChainlinkPriceFeed(IAggregatorV3(WTBLLX_USD_FEED), IAaveV4PriceFeed(address(0)), FEED_DECIMALS, MAX_STALENESS, false, "wTBLLx / USD");

        vm.stopBroadcast();

        require(address(feed.rateFeed()) == WTBLLX_USD_FEED, "rateFeed mismatch");
        require(address(feed.underlyingUsdFeed()) == address(0), "underlyingUsdFeed must be unset");
        require(feed.decimals() == FEED_DECIMALS, "decimals mismatch");
        require(feed.rateMaxStaleness() == MAX_STALENESS, "staleness mismatch");
        require(!feed.isStableToken(), "must not be a stable");

        uint256 newPrice = uint256(feed.latestAnswer());
        uint256 livePrice = IAaveOracle(AAVE_ORACLE).getReservePrice(WTBLLX_RESERVE_ID);
        uint256 diff = newPrice > livePrice ? newPrice - livePrice : livePrice - newPrice;
        require(diff * 10_000 <= livePrice * MAX_DEVIATION_BPS, "new price deviates >1% from live reserve 28 price");

        console.log("wTBLLx / USD feed:      ", address(feed));
        console.log("  latestAnswer (8 dec): ", newPrice);
        console.log("  live reserve 28 price:", livePrice);
    }
}

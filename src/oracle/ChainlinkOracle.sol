// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title ChainlinkOracle
/// @notice Reads Chainlink USD feeds and rejects any price that is unsafe to lend against.
/// @dev Checks, in order: L2 sequencer is up and past its grace period, answer > 0, round is complete,
///      answer is not older than the feed heartbeat, and answer is inside admin-set sanity bounds
///      (protects against a feed clamping at its floor during a crash, as happened with LUNA).
///      Each asset can also have a secondary AggregatorV3-compatible source (a second Chainlink feed, a RedStone
///      or Pyth adapter, or a TWAP adapter). The primary price is always the one returned; the secondary is a
///      cross-check: when it is stale, invalid or further than `maxDeviationBps` from the primary,
///      `isPriceDeviated` returns true and the pool refuses new borrows (repay and liquidate keep working).
///      Admin functions need DEFAULT_ADMIN_ROLE, meant to be held by the TimelockController.
contract ChainlinkOracle is IPriceOracle, AccessControl {
    struct FeedConfig {
        IAggregatorV3 feed;
        uint32 heartbeat; // max seconds between updates before the price is stale
        uint8 feedDecimals;
        uint256 minPrice; // 1e18-scaled USD bounds; 0 disables the check
        uint256 maxPrice;
    }

    /// @notice Chainlink L2 sequencer uptime feed. Zero address on L1 or local chains.
    IAggregatorV3 public sequencerUptimeFeed;
    /// @notice Seconds to wait after the sequencer comes back up before prices are trusted again.
    uint256 public sequencerGracePeriod = 1 hours;

    struct SecondaryConfig {
        IAggregatorV3 feed;
        uint32 heartbeat;
        uint8 feedDecimals;
        uint16 maxDeviationBps;
    }

    uint256 internal constant BPS = 10_000;

    mapping(address asset => FeedConfig) public feeds;
    mapping(address asset => SecondaryConfig) public secondaryFeeds;

    event FeedSet(address indexed asset, address indexed feed, uint32 heartbeat, uint256 minPrice, uint256 maxPrice);
    event SequencerFeedSet(address indexed feed, uint256 gracePeriod);
    event SecondaryFeedSet(address indexed asset, address indexed feed, uint32 heartbeat, uint16 maxDeviationBps);

    error FeedNotSet(address asset);
    error InvalidFeedConfig();
    error InvalidPrice(address asset, int256 answer);
    error StalePrice(address asset, uint256 updatedAt);
    error PriceOutOfBounds(address asset, uint256 price);
    error SequencerDown();
    error SequencerGracePeriodNotOver();

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /// @notice Register or update the feed for `asset`.
    function setFeed(address asset, address feed, uint32 heartbeat, uint256 minPrice, uint256 maxPrice)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (asset == address(0) || feed == address(0) || heartbeat == 0) revert InvalidFeedConfig();
        if (maxPrice != 0 && minPrice >= maxPrice) revert InvalidFeedConfig();
        uint8 dec = IAggregatorV3(feed).decimals();
        if (dec > 18) revert InvalidFeedConfig();
        feeds[asset] = FeedConfig(IAggregatorV3(feed), heartbeat, dec, minPrice, maxPrice);
        emit FeedSet(asset, feed, heartbeat, minPrice, maxPrice);
    }

    /// @notice Set the L2 sequencer uptime feed. Pass address(0) to disable (L1 / local).
    function setSequencerUptimeFeed(address feed, uint256 gracePeriod) external onlyRole(DEFAULT_ADMIN_ROLE) {
        sequencerUptimeFeed = IAggregatorV3(feed);
        sequencerGracePeriod = gracePeriod;
        emit SequencerFeedSet(feed, gracePeriod);
    }

    /// @notice Set the secondary (cross-check) source for `asset`. Pass feed = address(0) to remove it.
    /// @param maxDeviationBps Largest allowed gap between the two sources, in bps of the primary price.
    function setSecondaryFeed(address asset, address feed, uint32 heartbeat, uint16 maxDeviationBps)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (asset == address(0)) revert InvalidFeedConfig();
        if (feed == address(0)) {
            delete secondaryFeeds[asset];
        } else {
            if (heartbeat == 0 || maxDeviationBps == 0 || maxDeviationBps > BPS) revert InvalidFeedConfig();
            uint8 dec = IAggregatorV3(feed).decimals();
            if (dec > 18) revert InvalidFeedConfig();
            secondaryFeeds[asset] = SecondaryConfig(IAggregatorV3(feed), heartbeat, dec, maxDeviationBps);
        }
        emit SecondaryFeedSet(asset, feed, heartbeat, maxDeviationBps);
    }

    /// @inheritdoc IPriceOracle
    function isPriceDeviated(address asset) external view returns (bool) {
        SecondaryConfig memory s = secondaryFeeds[asset];
        if (address(s.feed) == address(0)) return false;
        (bool ok, uint256 deviation) = _deviation(asset, s);
        return !ok || deviation > s.maxDeviationBps;
    }

    /// @notice Gap between primary and secondary prices in bps of the primary (for monitoring).
    /// @return ok False when there is no secondary, or either source is unusable.
    /// @return deviationBps The gap when `ok`.
    function getPriceDeviation(address asset) external view returns (bool ok, uint256 deviationBps) {
        SecondaryConfig memory s = secondaryFeeds[asset];
        if (address(s.feed) == address(0)) return (false, 0);
        return _deviation(asset, s);
    }

    function _deviation(address asset, SecondaryConfig memory s) internal view returns (bool, uint256) {
        FeedConfig memory p = feeds[asset];
        (bool ok1, uint256 p1) = _tryRead(p.feed, p.heartbeat, p.feedDecimals);
        (bool ok2, uint256 p2) = _tryRead(s.feed, s.heartbeat, s.feedDecimals);
        if (!ok1 || !ok2) return (false, 0);
        uint256 gap = p1 > p2 ? p1 - p2 : p2 - p1;
        return (true, gap * BPS / p1);
    }

    /// @dev Like the checks in `getPrice`, but returns ok = false instead of reverting.
    function _tryRead(IAggregatorV3 feed, uint32 heartbeat, uint8 dec) internal view returns (bool, uint256) {
        if (address(feed) == address(0)) return (false, 0);
        // Round ids are deprecated; staleness uses updatedAt, as in getPrice.
        // slither-disable-next-line unused-return
        try feed.latestRoundData() returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80) {
            if (answer <= 0 || updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > heartbeat)
            {
                return (false, 0);
            }
            // casting to 'uint256' is safe because answer > 0 was checked above
            // forge-lint: disable-next-line(unsafe-typecast)
            return (true, uint256(answer) * 10 ** (18 - dec));
        } catch {
            return (false, 0);
        }
    }

    /// @inheritdoc IPriceOracle
    function getPrice(address asset) external view returns (uint256 price) {
        _checkSequencer();

        FeedConfig memory cfg = feeds[asset];
        if (address(cfg.feed) == address(0)) revert FeedNotSet(asset);

        // roundId/answeredInRound are deprecated in Chainlink's OCR feeds; staleness is checked via updatedAt.
        // slither-disable-next-line unused-return
        (, int256 answer,, uint256 updatedAt,) = cfg.feed.latestRoundData();
        if (answer <= 0) revert InvalidPrice(asset, answer);
        if (updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > cfg.heartbeat) {
            revert StalePrice(asset, updatedAt);
        }

        // casting to 'uint256' is safe because answer > 0 was checked above
        // forge-lint: disable-next-line(unsafe-typecast)
        price = uint256(answer) * 10 ** (18 - cfg.feedDecimals);
        if ((cfg.minPrice != 0 && price < cfg.minPrice) || (cfg.maxPrice != 0 && price > cfg.maxPrice)) {
            revert PriceOutOfBounds(asset, price);
        }
    }

    function _checkSequencer() internal view {
        IAggregatorV3 seq = sequencerUptimeFeed;
        if (address(seq) == address(0)) return;
        // slither-disable-next-line unused-return
        (, int256 answer, uint256 startedAt,,) = seq.latestRoundData();
        // answer: 0 = up, 1 = down. startedAt = when the current status began.
        if (answer != 0) revert SequencerDown();
        if (startedAt == 0 || block.timestamp - startedAt <= sequencerGracePeriod) {
            revert SequencerGracePeriodNotOver();
        }
    }
}

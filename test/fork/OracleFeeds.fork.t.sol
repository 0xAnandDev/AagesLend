// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ChainlinkOracle} from "../../src/oracle/ChainlinkOracle.sol";
import {IAggregatorV3} from "../../src/interfaces/IAggregatorV3.sol";
import {RiskConfig} from "../../script/config/RiskConfig.sol";

/// @notice Config test against the real feeds on a fork of the target chain: every feed in .env must return a
///         fresh price with the decimals it reports, inside the plausible USD range from RiskConfig. This is the
///         check that catches a wrong feed address or a missing multiplication before a market goes live.
/// @dev Skipped unless FORK_RPC_URL is set. Feeds: ETH_USD_FEED, BTC_USD_FEED, USDC_USD_FEED (and the *_2
///      secondaries when set). Example:
///      FORK_RPC_URL=$ARBITRUM_SEPOLIA_RPC_URL forge test --match-path test/fork/OracleFeeds.fork.t.sol -vv
contract OracleFeedsForkTest is Test {
    ChainlinkOracle internal oracle;

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        oracle = new ChainlinkOracle(address(this));
    }

    function test_realFeedsArePlausible() public {
        _check("USDC_USD_FEED", "USDC_USD_FEED_2", RiskConfig.usdc());
        _check("ETH_USD_FEED", "ETH_USD_FEED_2", RiskConfig.weth());
        _check("BTC_USD_FEED", "BTC_USD_FEED_2", RiskConfig.wbtc());
    }

    function _check(string memory primaryVar, string memory secondaryVar, RiskConfig.Market memory m) internal {
        address feed = vm.envOr(primaryVar, address(0));
        if (feed == address(0)) return;
        address asset = makeAddr(m.symbol);
        uint8 dec = IAggregatorV3(feed).decimals();
        assertLe(dec, 18, string.concat(m.symbol, ": feed decimals > 18"));
        oracle.setFeed(asset, feed, 1 days + 1 hours, m.oracleMinUsd, m.oracleMaxUsd);
        uint256 price = oracle.getPrice(asset); // reverts if stale, non-positive or outside oracle bounds
        assertGe(price, m.minPriceUsd, string.concat(m.symbol, ": price below plausible range"));
        assertLe(price, m.maxPriceUsd, string.concat(m.symbol, ": price above plausible range"));
        emit log_named_decimal_uint(string.concat(m.symbol, " USD"), price, 18);
        _checkSecondary(asset, vm.envOr(secondaryVar, address(0)), m);
    }

    function _checkSecondary(address asset, address second, RiskConfig.Market memory m) internal {
        if (second == address(0)) return;
        oracle.setSecondaryFeed(asset, second, 1 days + 1 hours, m.maxDeviationBps);
        (bool ok, uint256 bps) = oracle.getPriceDeviation(asset);
        assertTrue(ok, string.concat(m.symbol, ": secondary unusable"));
        assertLe(bps, m.maxDeviationBps, string.concat(m.symbol, ": sources disagree"));
    }
}

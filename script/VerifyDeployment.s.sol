// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {PoolConfigurator} from "../src/PoolConfigurator.sol";
import {ChainlinkOracle} from "../src/oracle/ChainlinkOracle.sol";
import {ALToken} from "../src/tokens/ALToken.sol";
import {IAggregatorV3} from "../src/interfaces/IAggregatorV3.sol";
import {RiskConfig} from "./config/RiskConfig.sol";

/// @title VerifyDeployment
/// @notice Read-only post-deploy check. Reads `deployments/<chainId>.json` and reverts with a clear message unless:
///         - the TimelockController holds DEFAULT_ADMIN and RISK_ADMIN on the configurator and DEFAULT_ADMIN on the
///           oracle, the deployer holds none of them, the guardian holds GUARDIAN_ROLE, and the timelock's delay
///           and proposer are as expected;
///         - pool, configurator and oracle point at each other;
///         - every market's risk parameters and caps equal script/config/RiskConfig.sol, no market is frozen or
///           paused, and its ALToken matches the underlying;
///         - every price feed returns a fresh, non-zero price inside the plausible USD range, with the decimals the
///           oracle stored, and the secondary source agrees with the primary.
/// @dev Run: forge script script/VerifyDeployment.s.sol --rpc-url <rpc>
///      Optional env: EXPECTED_GUARDIAN, EXPECTED_PROPOSER (default: the values in the JSON),
///      EXPECTED_TIMELOCK_DELAY (default 48h, or 60s on Anvil), REQUIRE_SECONDARY_FEEDS (default true),
///      DEPLOYMENT_FILE (default deployments/<chainId>.json).
contract VerifyDeployment is Script {
    struct Deployment {
        address deployer;
        LendingPool pool;
        PoolConfigurator configurator;
        TimelockController timelock;
        ChainlinkOracle oracle;
        address guardian;
        address proposer;
        uint256 minDelay;
        bool requireSecondary;
        address usdc;
        address weth;
        address wbtc;
    }

    uint256 public checks;

    function run() external {
        Deployment memory d = load();
        verify(d);
        console.log("VerifyDeployment: all checks passed:", checks);
    }

    function load() public view returns (Deployment memory d) {
        string memory path = vm.envOr(
            "DEPLOYMENT_FILE", string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json")
        );
        string memory json = vm.readFile(path);
        d.deployer = vm.parseJsonAddress(json, ".deployer");
        d.pool = LendingPool(vm.parseJsonAddress(json, ".LendingPool"));
        d.configurator = PoolConfigurator(vm.parseJsonAddress(json, ".PoolConfigurator"));
        d.timelock = TimelockController(payable(vm.parseJsonAddress(json, ".TimelockController")));
        d.oracle = ChainlinkOracle(vm.parseJsonAddress(json, ".ChainlinkOracle"));
        d.guardian = vm.envOr("EXPECTED_GUARDIAN", vm.parseJsonAddress(json, ".Guardian"));
        d.proposer = vm.envOr("EXPECTED_PROPOSER", vm.parseJsonAddress(json, ".TimelockProposer"));
        uint256 defaultDelay = block.chainid == 31_337 ? RiskConfig.LOCAL_TIMELOCK_DELAY : RiskConfig.TIMELOCK_DELAY;
        d.minDelay = vm.envOr("EXPECTED_TIMELOCK_DELAY", defaultDelay);
        d.requireSecondary = vm.envOr("REQUIRE_SECONDARY_FEEDS", true);
        d.usdc = vm.parseJsonAddress(json, ".USDC");
        d.weth = vm.parseJsonAddress(json, ".WETH");
        d.wbtc = vm.parseJsonAddress(json, ".WBTC");
    }

    /// @notice Every check; reverts on the first failure. Public so tests can run it against a fresh deploy.
    function verify(Deployment memory d) public {
        _wiring(d);
        _roles(d);
        _market(d, d.usdc, RiskConfig.usdc());
        _market(d, d.weth, RiskConfig.weth());
        _market(d, d.wbtc, RiskConfig.wbtc());
    }

    function _wiring(Deployment memory d) internal {
        _check(d.pool.configurator() == address(d.configurator), "pool.configurator != configurator");
        _check(address(d.configurator.pool()) == address(d.pool), "configurator.pool != pool");
        _check(address(d.pool.oracle()) == address(d.oracle), "pool.oracle != oracle");
        _check(d.pool.getAssets().length == 3, "expected 3 markets");
        _check(d.pool.dustThresholdUsd() == RiskConfig.DUST_THRESHOLD_USD, "dust threshold != RiskConfig");
    }

    function _roles(Deployment memory d) internal {
        PoolConfigurator c = d.configurator;
        address tl = address(d.timelock);
        bytes32 adminRole = c.DEFAULT_ADMIN_ROLE();
        _check(c.hasRole(adminRole, tl), "timelock lacks configurator DEFAULT_ADMIN_ROLE");
        _check(c.hasRole(c.RISK_ADMIN_ROLE(), tl), "timelock lacks RISK_ADMIN_ROLE");
        _check(c.hasRole(c.GUARDIAN_ROLE(), d.guardian), "guardian lacks GUARDIAN_ROLE");
        _check(d.oracle.hasRole(adminRole, tl), "timelock lacks oracle DEFAULT_ADMIN_ROLE");
        if (d.deployer != tl) {
            _check(!c.hasRole(adminRole, d.deployer), "deployer still has configurator DEFAULT_ADMIN_ROLE");
            _check(!c.hasRole(c.RISK_ADMIN_ROLE(), d.deployer), "deployer still has RISK_ADMIN_ROLE");
            _check(!d.oracle.hasRole(adminRole, d.deployer), "deployer still has oracle DEFAULT_ADMIN_ROLE");
            _check(!d.timelock.hasRole(adminRole, d.deployer), "deployer is timelock admin");
        }
        _check(d.timelock.hasRole(adminRole, tl), "timelock does not administer itself");
        _check(d.timelock.getMinDelay() >= d.minDelay, "timelock delay below expected");
        _check(d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), d.proposer), "proposer lacks PROPOSER_ROLE");
        _check(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), d.proposer), "proposer lacks CANCELLER_ROLE");
    }

    function _market(Deployment memory d, address asset, RiskConfig.Market memory m) internal {
        LendingPool.MarketView memory v = d.pool.getMarket(asset);
        uint8 dec = IERC20Metadata(asset).decimals();
        LendingPool.AssetConfig memory want = RiskConfig.assetConfig(m, dec);
        LendingPool.AssetConfig memory got = v.config;
        _check(
            got.ltv == want.ltv && got.liquidationThreshold == want.liquidationThreshold
                && got.liquidationBonus == want.liquidationBonus && got.reserveFactor == want.reserveFactor
                && got.borrowEnabled == want.borrowEnabled,
            string.concat(m.symbol, ": risk parameters != RiskConfig")
        );
        _check(
            got.supplyCap == want.supplyCap && got.borrowCap == want.borrowCap,
            string.concat(m.symbol, ": caps != RiskConfig")
        );
        _check(v.flags == 0, string.concat(m.symbol, ": market is frozen or paused"));
        ALToken al = ALToken(v.alToken);
        _check(
            al.pool() == address(d.pool) && al.underlying() == asset && al.decimals() == dec,
            string.concat(m.symbol, ": ALToken mismatch")
        );

        _feeds(d, asset, m);
    }

    /// @dev Price feeds: decimals as stored, bounds as reviewed, fresh price in the plausible range, sources agree.
    function _feeds(Deployment memory d, address asset, RiskConfig.Market memory m) internal {
        (IAggregatorV3 feed, uint32 heartbeat, uint8 feedDecimals, uint256 minP, uint256 maxP) = d.oracle.feeds(asset);
        _check(address(feed) != address(0) && heartbeat != 0, string.concat(m.symbol, ": no primary feed"));
        _check(feed.decimals() == feedDecimals, string.concat(m.symbol, ": feed decimals changed"));
        _check(
            minP == m.oracleMinUsd && maxP == m.oracleMaxUsd, string.concat(m.symbol, ": oracle bounds != RiskConfig")
        );
        uint256 price = d.oracle.getPrice(asset); // reverts if stale, non-positive or out of bounds
        _check(
            price >= m.minPriceUsd && price <= m.maxPriceUsd,
            string.concat(m.symbol, ": price outside plausible USD range: ", vm.toString(price))
        );

        _secondary(d, asset, m);
        console.log("ok:", m.symbol, "price (1e18 USD):", price);
    }

    function _secondary(Deployment memory d, address asset, RiskConfig.Market memory m) internal {
        (IAggregatorV3 second,, uint8 secondDecimals, uint16 maxDev) = d.oracle.secondaryFeeds(asset);
        if (address(second) == address(0)) {
            _check(!d.requireSecondary, string.concat(m.symbol, ": no secondary price source"));
            return;
        }
        _check(second.decimals() == secondDecimals, string.concat(m.symbol, ": secondary decimals changed"));
        _check(maxDev == m.maxDeviationBps, string.concat(m.symbol, ": max deviation != RiskConfig"));
        _check(!d.oracle.isPriceDeviated(asset), string.concat(m.symbol, ": price sources disagree"));
    }

    function _check(bool ok, string memory what) internal {
        require(ok, string.concat("VerifyDeployment: ", what));
        ++checks;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {PoolConfigurator} from "../src/PoolConfigurator.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {RiskConfig} from "./config/RiskConfig.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {ChainlinkOracle} from "../src/oracle/ChainlinkOracle.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockV3Aggregator} from "../src/mocks/MockV3Aggregator.sol";
import {ALToken} from "../src/tokens/ALToken.sol";
import {ALTokenVault} from "../src/vault/ALTokenVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title Deploy
/// @notice Deploys the full protocol: test tokens, oracle (real Chainlink feeds when given, mocks otherwise) with a
///         secondary price source per asset, rate models, the PoolConfigurator, the pool and its three markets
///         (parameters from script/config/RiskConfig.sol), an ERC-4626 vault per market and a TimelockController.
///         Seeds liquidity, then hands every admin role to the timelock and the guardian role to GUARDIAN, and the
///         deployer keeps no admin power. Writes `deployments/<chainId>.json` for the frontend, indexer, keeper and
///         monitor. Check the result with script/VerifyDeployment.s.sol.
/// @dev Optional env vars:
///      GUARDIAN                Emergency multisig (GUARDIAN_ROLE: freeze / pause / lower limits). Default: deployer.
///      TIMELOCK_PROPOSER       Who may schedule and cancel timelock operations (your Safe). Default: deployer.
///      TIMELOCK_EXECUTOR       Who may execute ready operations. Default: anyone (address(0)).
///      TIMELOCK_DELAY          Seconds. Default 48h, or 60s on Anvil (chain 31337).
///      ETH_USD_FEED, BTC_USD_FEED, USDC_USD_FEED  Chainlink proxy addresses. Unset = deploy a mock feed.
///      ETH_USD_FEED_2, BTC_USD_FEED_2, USDC_USD_FEED_2  Secondary AggregatorV3-compatible sources (Chainlink,
///                              RedStone, Pyth or TWAP adapter). Unset = a mock when the primary is a mock,
///                              otherwise no secondary (logged as a warning).
///      SEQUENCER_UPTIME_FEED   Chainlink L2 sequencer feed. Unset on a non-local chain = deploy a mock
///                              (Chainlink only publishes this feed on mainnets, not Arbitrum Sepolia).
///      FEED_HEARTBEAT          Max price age in seconds (default 1 day + 1 hour of slack for real feeds,
///                              30 days for mocks).
///      SEED_LIQUIDITY          true/false, default true. Supplies starter liquidity from the deployer.
///      WRITE_DEPLOYMENT        true/false, default true. Tests set it to false.
contract Deploy is Script {
    struct Feeds {
        address usdc;
        address weth;
        address wbtc;
        address usdc2;
        address weth2;
        address wbtc2;
        address sequencer;
        bool usdcMock;
        bool wethMock;
        bool wbtcMock;
        bool sequencerMock;
    }

    LendingPool public pool;
    PoolConfigurator public configurator;
    TimelockController public timelock;
    address public guardian;
    address public proposer;
    ChainlinkOracle public oracle;
    MockERC20 public usdc;
    MockERC20 public weth;
    MockERC20 public wbtc;
    InterestRateModel public stableIrm;
    InterestRateModel public volatileIrm;
    Feeds public feeds;
    ALTokenVault public usdcVault;
    ALTokenVault public wethVault;
    ALTokenVault public wbtcVault;

    function run() external {
        bool isLocal = block.chainid == 31_337;
        vm.startBroadcast();
        // The broadcasting account (from --account / --private-key) becomes the owner.
        (, address deployer,) = vm.readCallers();
        console.log("Deployer:", deployer);
        console.log("Chain id:", block.chainid);

        // 1. Test tokens with a public daily faucet.
        usdc = new MockERC20("USD Coin", "USDC", 6, 10_000);
        weth = new MockERC20("Wrapped Ether", "WETH", 18, 5);
        wbtc = new MockERC20("Wrapped BTC", "WBTC", 8, 1);

        // 2. Price feeds: real Chainlink if configured, otherwise mocks the admin can move for demos.
        feeds = _feeds(isLocal);

        // 3. Oracle: primary feed with sanity bounds, plus a secondary source for the deviation check.
        oracle = new ChainlinkOracle(deployer);
        uint32 realHeartbeat = uint32(vm.envOr("FEED_HEARTBEAT", uint256(1 days + 1 hours)));
        uint32 mockHeartbeat = uint32(vm.envOr("FEED_HEARTBEAT", uint256(30 days)));
        _setFeeds(
            address(usdc), RiskConfig.usdc(), feeds.usdc, feeds.usdc2, feeds.usdcMock ? mockHeartbeat : realHeartbeat
        );
        _setFeeds(
            address(weth), RiskConfig.weth(), feeds.weth, feeds.weth2, feeds.wethMock ? mockHeartbeat : realHeartbeat
        );
        _setFeeds(
            address(wbtc), RiskConfig.wbtc(), feeds.wbtc, feeds.wbtc2, feeds.wbtcMock ? mockHeartbeat : realHeartbeat
        );
        if (feeds.sequencer != address(0)) {
            oracle.setSequencerUptimeFeed(feeds.sequencer, RiskConfig.SEQUENCER_GRACE_PERIOD);
        }

        // 4. Rate models. Stable: 4% at 90% utilization, steep above. Volatile: 7% at 80%, steeper above.
        stableIrm = new InterestRateModel(0, 0.04e18, 0.6e18, 0.9e18);
        volatileIrm = new InterestRateModel(0, 0.07e18, 3e18, 0.8e18);

        // 5. Configurator (roles), pool and markets. The deployer holds the admin roles only until step 8.
        guardian = vm.envOr("GUARDIAN", deployer);
        configurator = new PoolConfigurator(deployer, deployer, guardian);
        pool = new LendingPool(address(configurator), address(oracle));
        configurator.setPool(pool);
        _list(usdc, RiskConfig.usdc());
        _list(weth, RiskConfig.weth());
        _list(wbtc, RiskConfig.wbtc());
        configurator.setDustThreshold(RiskConfig.DUST_THRESHOLD_USD);

        // 6. ERC-4626 wrappers so aggregators can integrate each market through the standard vault interface.
        usdcVault = new ALTokenVault(pool, IERC20(address(usdc)), "Wrapped AagesLend USDC", "walUSDC");
        wethVault = new ALTokenVault(pool, IERC20(address(weth)), "Wrapped AagesLend WETH", "walWETH");
        wbtcVault = new ALTokenVault(pool, IERC20(address(wbtc)), "Wrapped AagesLend WBTC", "walWBTC");

        // 7. Starter liquidity so the app is usable straight away.
        if (vm.envOr("SEED_LIQUIDITY", true)) _seed(deployer);

        // 8. Timelock takes every admin role; the deployer gives its roles up.
        _handOver(deployer, isLocal);

        vm.stopBroadcast();

        if (vm.envOr("WRITE_DEPLOYMENT", true)) _write(deployer);
    }

    function _feeds(bool isLocal) internal returns (Feeds memory f) {
        f.usdc = vm.envOr("USDC_USD_FEED", address(0));
        f.weth = vm.envOr("ETH_USD_FEED", address(0));
        f.wbtc = vm.envOr("BTC_USD_FEED", address(0));
        f.usdc2 = vm.envOr("USDC_USD_FEED_2", address(0));
        f.weth2 = vm.envOr("ETH_USD_FEED_2", address(0));
        f.wbtc2 = vm.envOr("BTC_USD_FEED_2", address(0));
        f.sequencer = vm.envOr("SEQUENCER_UPTIME_FEED", address(0));

        if (f.usdc == address(0)) (f.usdc, f.usdcMock) = (address(new MockV3Aggregator(8, 1e8)), true);
        if (f.weth == address(0)) (f.weth, f.wethMock) = (address(new MockV3Aggregator(8, 3000e8)), true);
        if (f.wbtc == address(0)) (f.wbtc, f.wbtcMock) = (address(new MockV3Aggregator(8, 90_000e8)), true);
        // Mock primaries get a mock secondary at the same price (move both with SetMockPrice).
        if (f.usdc2 == address(0) && f.usdcMock) f.usdc2 = address(new MockV3Aggregator(8, 1e8));
        if (f.weth2 == address(0) && f.wethMock) f.weth2 = address(new MockV3Aggregator(8, 3000e8));
        if (f.wbtc2 == address(0) && f.wbtcMock) f.wbtc2 = address(new MockV3Aggregator(8, 90_000e8));

        if (f.sequencer == address(0) && !isLocal) {
            // Status 0 = up, and "up since" 1 day ago so the grace period is already over.
            MockV3Aggregator seq = new MockV3Aggregator(0, 0);
            seq.setRoundData(0, block.timestamp - 1 days, block.timestamp);
            (f.sequencer, f.sequencerMock) = (address(seq), true);
        }
    }

    function _setFeeds(address asset, RiskConfig.Market memory m, address primary, address secondary, uint32 heartbeat)
        internal
    {
        oracle.setFeed(asset, primary, heartbeat, m.oracleMinUsd, m.oracleMaxUsd);
        if (secondary != address(0)) {
            oracle.setSecondaryFeed(asset, secondary, heartbeat, m.maxDeviationBps);
        } else {
            console.log("WARNING: no secondary price source for", m.symbol);
        }
    }

    function _list(MockERC20 token, RiskConfig.Market memory m) internal {
        address irm = m.stableRateModel ? address(stableIrm) : address(volatileIrm);
        configurator.listMarket(address(token), _alToken(token), irm, RiskConfig.assetConfig(m, token.decimals()));
    }

    function _handOver(address deployer, bool isLocal) internal {
        uint256 delay =
            vm.envOr("TIMELOCK_DELAY", uint256(isLocal ? RiskConfig.LOCAL_TIMELOCK_DELAY : RiskConfig.TIMELOCK_DELAY));
        proposer = vm.envOr("TIMELOCK_PROPOSER", deployer);
        address executor = vm.envOr("TIMELOCK_EXECUTOR", address(0)); // address(0) = anyone may execute
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;
        address[] memory executors = new address[](1);
        executors[0] = executor;
        // admin = address(0): the timelock administers itself, so role changes also wait out the delay.
        timelock = new TimelockController(delay, proposers, executors, address(0));

        bytes32 adminRole = configurator.DEFAULT_ADMIN_ROLE();
        bytes32 riskRole = configurator.RISK_ADMIN_ROLE();
        configurator.grantRole(adminRole, address(timelock));
        configurator.grantRole(riskRole, address(timelock));
        oracle.grantRole(adminRole, address(timelock));
        configurator.renounceRole(riskRole, deployer);
        configurator.renounceRole(adminRole, deployer);
        oracle.renounceRole(adminRole, deployer);
        console.log("Timelock:", address(timelock));
        console.log("Timelock delay (s):", delay);
        console.log("Guardian:", guardian);
    }

    function _alToken(MockERC20 token) internal returns (address) {
        string memory sym = token.symbol();
        return address(
            new ALToken(
                address(pool),
                address(token),
                token.decimals(),
                string.concat("AagesLend ", sym),
                string.concat("al", sym)
            )
        );
    }

    function _seed(address deployer) internal {
        uint256 u = 1_000_000e6;
        uint256 e = 300e18;
        uint256 b = 10e8;
        usdc.mint(deployer, u);
        weth.mint(deployer, e);
        wbtc.mint(deployer, b);
        usdc.approve(address(pool), u);
        weth.approve(address(pool), e);
        wbtc.approve(address(pool), b);
        pool.supply(address(usdc), u, deployer);
        pool.supply(address(weth), e, deployer);
        pool.supply(address(wbtc), b, deployer);
    }

    function _write(address deployer) internal {
        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "startBlock", block.number);
        vm.serializeAddress(o, "deployer", deployer);
        vm.serializeAddress(o, "LendingPool", address(pool));
        vm.serializeAddress(o, "PoolConfigurator", address(configurator));
        vm.serializeAddress(o, "TimelockController", address(timelock));
        vm.serializeAddress(o, "Guardian", guardian);
        vm.serializeAddress(o, "TimelockProposer", proposer);
        vm.serializeUint(o, "timelockDelay", timelock.getMinDelay());
        vm.serializeAddress(o, "ChainlinkOracle", address(oracle));
        vm.serializeAddress(o, "StableRateModel", address(stableIrm));
        vm.serializeAddress(o, "VolatileRateModel", address(volatileIrm));
        vm.serializeAddress(o, "USDC", address(usdc));
        vm.serializeAddress(o, "WETH", address(weth));
        vm.serializeAddress(o, "WBTC", address(wbtc));
        vm.serializeAddress(o, "alUSDC", pool.getALToken(address(usdc)));
        vm.serializeAddress(o, "alWETH", pool.getALToken(address(weth)));
        vm.serializeAddress(o, "alWBTC", pool.getALToken(address(wbtc)));
        vm.serializeAddress(o, "walUSDC", address(usdcVault));
        vm.serializeAddress(o, "walWETH", address(wethVault));
        vm.serializeAddress(o, "walWBTC", address(wbtcVault));
        vm.serializeAddress(o, "USDC_USD_FEED", feeds.usdc);
        vm.serializeAddress(o, "ETH_USD_FEED", feeds.weth);
        vm.serializeAddress(o, "BTC_USD_FEED", feeds.wbtc);
        vm.serializeAddress(o, "USDC_USD_FEED_2", feeds.usdc2);
        vm.serializeAddress(o, "ETH_USD_FEED_2", feeds.weth2);
        vm.serializeAddress(o, "BTC_USD_FEED_2", feeds.wbtc2);
        vm.serializeAddress(o, "SEQUENCER_UPTIME_FEED", feeds.sequencer);
        string memory json = vm.serializeBool(o, "mockFeeds", feeds.usdcMock || feeds.wethMock || feeds.wbtcMock);

        string memory path = string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);
        console.log("Wrote", path);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LendingPool} from "../../src/LendingPool.sol";

/// @title RiskConfig
/// @notice The reviewed risk parameters for every AagesLend market. `Deploy.s.sol` lists markets with these values
///         and `VerifyDeployment.s.sol` checks the live deployment against them, so a change here is the only way
///         to change what "correct" means. Review changes with docs/RISK_METHODOLOGY.md.
library RiskConfig {
    uint48 internal constant TIMELOCK_DELAY = 48 hours; // testnet / mainnet
    uint48 internal constant LOCAL_TIMELOCK_DELAY = 60; // Anvil, so e2e tests and drills can run the flow
    uint256 internal constant DUST_THRESHOLD_USD = 100e18; // $100: smaller positions can be closed in full
    uint32 internal constant SEQUENCER_GRACE_PERIOD = 1 hours;
    /// @notice Largest allowed gap between primary and secondary price sources, in bps.
    uint16 internal constant STABLE_MAX_DEVIATION_BPS = 100; // 1%
    uint16 internal constant VOLATILE_MAX_DEVIATION_BPS = 300; // 3%

    struct Market {
        string symbol;
        uint16 ltv;
        uint16 liquidationThreshold;
        uint16 liquidationBonus;
        uint16 reserveFactor;
        uint256 supplyCap; // whole tokens
        uint256 borrowCap; // whole tokens
        uint256 minPriceUsd; // plausible USD range (1e18), checked after deploy
        uint256 maxPriceUsd;
        uint256 oracleMinUsd; // sanity bounds stored in the oracle (0 = off)
        uint256 oracleMaxUsd;
        uint16 maxDeviationBps;
        bool stableRateModel;
    }

    function usdc() internal pure returns (Market memory) {
        return Market("USDC", 8000, 8500, 500, 1000, 10_000_000, 8_000_000, 0.9e18, 1.1e18, 0.9e18, 1.1e18, 100, true);
    }

    function weth() internal pure returns (Market memory) {
        return Market("WETH", 7500, 8000, 500, 1500, 5000, 4000, 500e18, 20_000e18, 0, 0, 300, false);
    }

    function wbtc() internal pure returns (Market memory) {
        return Market("WBTC", 7000, 7500, 1000, 2000, 200, 150, 10_000e18, 500_000e18, 0, 0, 300, false);
    }

    function assetConfig(Market memory m, uint8 decimals) internal pure returns (LendingPool.AssetConfig memory) {
        return LendingPool.AssetConfig({
            ltv: m.ltv,
            liquidationThreshold: m.liquidationThreshold,
            liquidationBonus: m.liquidationBonus,
            reserveFactor: m.reserveFactor,
            borrowEnabled: true,
            supplyCap: m.supplyCap * 10 ** decimals,
            borrowCap: m.borrowCap * 10 ** decimals
        });
    }
}

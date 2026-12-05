// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {PauseDrill} from "../../script/PauseDrill.s.sol";
import {VerifyDeployment} from "../../script/VerifyDeployment.s.sol";

/// @notice Runs the incident drill against a fresh local deployment, so a change that breaks the emergency path
///         (guardian can't freeze, repay or liquidation blocked while frozen) fails CI.
contract PauseDrillTest is Test {
    function test_pauseDrillPassesOnFreshDeployment() public {
        vm.setEnv("WRITE_DEPLOYMENT", "false");
        vm.setEnv("SEED_LIQUIDITY", "true");
        vm.chainId(31_337);
        vm.warp(1_700_000_000);
        Deploy d = new Deploy();
        d.run();
        VerifyDeployment.Deployment memory x;
        x.pool = d.pool();
        x.configurator = d.configurator();
        x.oracle = d.oracle();
        x.guardian = d.guardian();
        x.usdc = address(d.usdc());
        x.weth = address(d.weth());
        PauseDrill drill = new PauseDrill();
        drill.drill(x);
        assertEq(d.pool().getMarket(address(d.weth())).flags & 1, 1, "WETH frozen");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LendingPool} from "../../src/LendingPool.sol";
import {PoolConfigurator} from "../../src/PoolConfigurator.sol";

/// @notice Role boundaries of the PoolConfigurator, bounded risk changes, and the timelock delay.
contract RolesTest is BaseTest {
    uint8 internal constant FROZEN = 1;
    uint8 internal constant ALL = 15;

    function _unauthorized(address who, bytes32 role) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, who, role);
    }

    function _usdcCfg() internal view returns (LendingPool.AssetConfig memory) {
        return pool.getAssetConfig(address(usdc));
    }

    // ------------------------------------------------------------------ wiring

    function test_rolesAreSplit() public view {
        assertTrue(configurator.hasRole(configurator.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(configurator.hasRole(configurator.RISK_ADMIN_ROLE(), admin));
        assertTrue(configurator.hasRole(configurator.GUARDIAN_ROLE(), guardian));
        assertFalse(configurator.hasRole(configurator.GUARDIAN_ROLE(), admin));
        assertFalse(configurator.hasRole(configurator.RISK_ADMIN_ROLE(), guardian));
        assertEq(pool.configurator(), address(configurator));
    }

    function test_setPoolIsOneTime() public {
        vm.prank(admin);
        vm.expectRevert(PoolConfigurator.PoolAlreadySet.selector);
        configurator.setPool(pool);
    }

    function test_setPoolRejectsPoolOfAnotherConfigurator() public {
        PoolConfigurator c = new PoolConfigurator(admin, admin, guardian);
        vm.startPrank(admin);
        vm.expectRevert(PoolConfigurator.ZeroAddress.selector);
        c.setPool(pool); // pool.configurator() is the fixture's configurator, not `c`
        vm.expectRevert(PoolConfigurator.ZeroAddress.selector);
        c.setPool(LendingPool(address(0)));
        vm.stopPrank();
    }

    function test_configuratorNeedsPoolAndAdmin() public {
        vm.expectRevert(PoolConfigurator.ZeroAddress.selector);
        new PoolConfigurator(address(0), admin, guardian);
        PoolConfigurator c = new PoolConfigurator(admin, address(0), address(0));
        vm.prank(admin);
        vm.expectRevert(PoolConfigurator.PoolNotSet.selector);
        c.setOracle(address(oracle));
    }

    function test_poolRejectsZeroConfigurator() public {
        vm.expectRevert(LendingPool.ZeroAddress.selector);
        new LendingPool(address(0), address(oracle));
    }

    // ------------------------------------------------------------------ guardian

    function test_guardianCanFreezePauseAndLowerLimits() public {
        vm.startPrank(guardian);
        configurator.guardianFreeze(address(usdc));
        configurator.guardianSetFlags(address(weth), 2 | 4 | 8);
        configurator.guardianReduceRisk(address(usdc), 0, 1000e6, 500e6, false);
        vm.stopPrank();

        assertEq(pool.getMarket(address(usdc)).flags, FROZEN);
        assertEq(pool.getMarket(address(weth)).flags, 14);
        LendingPool.AssetConfig memory c = _usdcCfg();
        assertEq(c.ltv, 0);
        assertEq(c.supplyCap, 1000e6);
        assertEq(c.borrowCap, 500e6);
        assertFalse(c.borrowEnabled);
        assertEq(c.liquidationThreshold, 8500, "threshold untouched");
    }

    function test_guardianFreezeAll() public {
        vm.prank(guardian);
        configurator.guardianFreezeAll();
        assertEq(pool.getMarket(address(usdc)).flags, FROZEN);
        assertEq(pool.getMarket(address(weth)).flags, FROZEN);
        assertEq(pool.getMarket(address(wbtc)).flags, FROZEN);
    }

    function test_guardianCannotRaiseAnything() public {
        vm.prank(guardian);
        configurator.guardianReduceRisk(address(usdc), 7000, 1000e6, 500e6, true);

        vm.startPrank(guardian);
        vm.expectRevert(PoolConfigurator.GuardianCannotRaise.selector);
        configurator.guardianReduceRisk(address(usdc), 7001, 1000e6, 500e6, true); // LTV up
        vm.expectRevert(PoolConfigurator.GuardianCannotRaise.selector);
        configurator.guardianReduceRisk(address(usdc), 7000, 1001e6, 500e6, true); // supply cap up
        vm.expectRevert(PoolConfigurator.GuardianCannotRaise.selector);
        configurator.guardianReduceRisk(address(usdc), 7000, 1000e6, 0, true); // borrow cap removed
        vm.stopPrank();

        vm.prank(guardian);
        configurator.guardianReduceRisk(address(usdc), 7000, 1000e6, 500e6, false);
        vm.prank(guardian);
        vm.expectRevert(PoolConfigurator.GuardianCannotRaise.selector);
        configurator.guardianReduceRisk(address(usdc), 7000, 1000e6, 500e6, true); // borrowing back on
    }

    function test_guardianCannotUnfreezeSwapOracleOrMoveFunds() public {
        vm.startPrank(guardian);
        configurator.guardianFreeze(address(usdc));
        bytes memory notRisk = _unauthorized(guardian, configurator.RISK_ADMIN_ROLE());
        bytes memory notAdmin = _unauthorized(guardian, bytes32(0));
        vm.expectRevert(notRisk);
        configurator.setMarketFlags(address(usdc), 0);
        LendingPool.AssetConfig memory c = _usdcCfg();
        vm.expectRevert(notRisk);
        configurator.setAssetConfig(address(usdc), c);
        vm.expectRevert(notRisk);
        configurator.setDustThreshold(0);
        vm.expectRevert(notRisk);
        configurator.absorbDeficitWithReserves(address(usdc), 1);
        vm.expectRevert(notRisk);
        configurator.setInterestRateModel(address(usdc), address(volatileIrm));
        vm.expectRevert(notAdmin);
        configurator.setOracle(guardian);
        vm.expectRevert(notAdmin);
        configurator.withdrawReserves(address(usdc), 1, guardian);
        vm.expectRevert(notAdmin);
        configurator.listMarket(address(usdc), address(alUsdc), address(stableIrm), _cfg(0, 0, 0, 0));
        bytes32 riskRole = configurator.RISK_ADMIN_ROLE();
        vm.expectRevert(notAdmin);
        configurator.grantRole(riskRole, guardian);
        vm.expectRevert(notAdmin);
        oracle.setFeed(address(usdc), address(wethFeed), HEARTBEAT, 0, 0);
        vm.stopPrank();
    }

    function test_guardianFlagsOnlyAdd() public {
        vm.prank(guardian);
        configurator.guardianSetFlags(address(usdc), 4);
        vm.prank(guardian);
        configurator.guardianSetFlags(address(usdc), 0); // can't clear bit 4
        assertEq(pool.getMarket(address(usdc)).flags, 4);
        vm.prank(admin);
        configurator.setMarketFlags(address(usdc), 0); // risk admin (timelock) can
        assertEq(pool.getMarket(address(usdc)).flags, 0);
    }

    // ------------------------------------------------------------------ bounded risk admin

    function test_riskAdminStepLimits() public {
        LendingPool.AssetConfig memory c = _usdcCfg(); // ltv 8000, lt 8500, bonus 500
        vm.startPrank(admin);
        c.ltv = 7400; // -600
        vm.expectRevert(PoolConfigurator.StepTooLarge.selector);
        configurator.setAssetConfig(address(usdc), c);
        c.ltv = 8000;
        c.liquidationThreshold = 7900; // -600 would liquidate users in one call
        vm.expectRevert(PoolConfigurator.StepTooLarge.selector);
        configurator.setAssetConfig(address(usdc), c);
        c.liquidationThreshold = 8500;
        c.liquidationBonus = 800; // +300
        vm.expectRevert(PoolConfigurator.StepTooLarge.selector);
        configurator.setAssetConfig(address(usdc), c);
        vm.stopPrank();
    }

    function test_riskAdminDailyLimitAndWindowReset() public {
        LendingPool.AssetConfig memory c = _usdcCfg();
        vm.startPrank(admin);
        c.ltv = 7500;
        configurator.setAssetConfig(address(usdc), c); // 500 used
        c.ltv = 7000;
        configurator.setAssetConfig(address(usdc), c); // 1000 used
        c.ltv = 6900;
        vm.expectRevert(PoolConfigurator.DailyLimitExceeded.selector);
        configurator.setAssetConfig(address(usdc), c);
        vm.stopPrank();

        skip(1 days);
        _refreshFeeds();
        vm.prank(admin);
        configurator.setAssetConfig(address(usdc), c); // new window
        assertEq(_usdcCfg().ltv, 6900);
    }

    function test_riskAdminCapBounds() public {
        LendingPool.AssetConfig memory c = _usdcCfg();
        vm.startPrank(admin);
        c.supplyCap = 1000e6; // from unlimited: a decrease
        configurator.setAssetConfig(address(usdc), c);
        c.supplyCap = 1501e6; // +50.1%
        vm.expectRevert(PoolConfigurator.CapIncreaseTooLarge.selector);
        configurator.setAssetConfig(address(usdc), c);
        c.supplyCap = 0; // removing the cap
        vm.expectRevert(PoolConfigurator.CapIncreaseTooLarge.selector);
        configurator.setAssetConfig(address(usdc), c);
        vm.stopPrank();

        // Window started with no cap (base 0), so only the per-call bound applies today.
        skip(1 days);
        _refreshFeeds();
        vm.startPrank(admin);
        c.supplyCap = 1500e6;
        configurator.setAssetConfig(address(usdc), c); // window base = 1000e6
        c.supplyCap = 2000e6; // +33% this call, but +100% vs window base
        configurator.setAssetConfig(address(usdc), c);
        c.supplyCap = 2001e6; // > 2x the window's starting cap
        vm.expectRevert(PoolConfigurator.CapIncreaseTooLarge.selector);
        configurator.setAssetConfig(address(usdc), c);
        c.supplyCap = 1e6; // lowering is always fine
        configurator.setAssetConfig(address(usdc), c);
        vm.stopPrank();
    }

    function test_guardianChangesDoNotSpendRiskBudget() public {
        vm.prank(guardian);
        configurator.guardianReduceRisk(address(usdc), 0, 0, 0, true);
        LendingPool.AssetConfig memory c = _usdcCfg();
        c.ltv = 500; // 0 -> 500 is within one step
        vm.prank(admin);
        configurator.setAssetConfig(address(usdc), c);
        assertEq(_usdcCfg().ltv, 500);
    }

    function test_riskAdminCanSetDustAndRateModel() public {
        vm.startPrank(admin);
        configurator.setDustThreshold(100e18);
        configurator.setInterestRateModel(address(usdc), address(volatileIrm));
        vm.stopPrank();
        assertEq(pool.dustThresholdUsd(), 100e18);
    }

    // ------------------------------------------------------------------ timelock

    /// Production wiring: the timelock holds both admin roles, the deployer none.
    function _timelocked(uint256 delay) internal returns (TimelockController tl, address proposer) {
        proposer = makeAddr("safe");
        address[] memory p = new address[](1);
        p[0] = proposer;
        address[] memory e = new address[](1);
        e[0] = address(0);
        tl = new TimelockController(delay, p, e, address(0));
        vm.startPrank(admin);
        configurator.grantRole(configurator.DEFAULT_ADMIN_ROLE(), address(tl));
        configurator.grantRole(configurator.RISK_ADMIN_ROLE(), address(tl));
        configurator.renounceRole(configurator.RISK_ADMIN_ROLE(), admin);
        configurator.renounceRole(configurator.DEFAULT_ADMIN_ROLE(), admin);
        vm.stopPrank();
    }

    function test_timelockEnforcesDelay() public {
        (TimelockController tl, address proposer) = _timelocked(48 hours);
        vm.prank(guardian);
        configurator.guardianFreeze(address(usdc));

        bytes memory call = abi.encodeCall(PoolConfigurator.setMarketFlags, (address(usdc), 0));
        vm.prank(proposer);
        tl.schedule(address(configurator), 0, call, bytes32(0), bytes32(0), 48 hours);

        skip(48 hours - 1);
        vm.expectRevert(); // TimelockUnexpectedOperationState: not ready yet
        tl.execute(address(configurator), 0, call, bytes32(0), bytes32(0));

        skip(1);
        _refreshFeeds();
        tl.execute(address(configurator), 0, call, bytes32(0), bytes32(0)); // anyone can execute once ready
        assertEq(pool.getMarket(address(usdc)).flags, 0);
    }

    function test_timelockRejectsShortDelayAndStrangers() public {
        (TimelockController tl, address proposer) = _timelocked(48 hours);
        bytes memory call = abi.encodeCall(PoolConfigurator.setOracle, (address(oracle)));
        vm.prank(proposer);
        vm.expectRevert(); // TimelockInsufficientDelay
        tl.schedule(address(configurator), 0, call, bytes32(0), bytes32(0), 1 hours);
        vm.prank(bob);
        vm.expectRevert(); // missing PROPOSER_ROLE
        tl.schedule(address(configurator), 0, call, bytes32(0), bytes32(0), 48 hours);
    }

    function test_adminCannotBypassTimelockAfterHandOver() public {
        _timelocked(48 hours);
        vm.startPrank(admin);
        vm.expectRevert(_unauthorized(admin, configurator.RISK_ADMIN_ROLE()));
        configurator.setMarketFlags(address(usdc), 1);
        vm.expectRevert(_unauthorized(admin, bytes32(0)));
        configurator.withdrawReserves(address(usdc), 0, admin);
        vm.stopPrank();
    }

    function test_proposerCanCancelBeforeExecution() public {
        (TimelockController tl, address proposer) = _timelocked(48 hours);
        bytes memory call = abi.encodeCall(PoolConfigurator.setDustThreshold, (1e18));
        bytes32 id = tl.hashOperation(address(configurator), 0, call, bytes32(0), bytes32(0));
        vm.startPrank(proposer);
        tl.schedule(address(configurator), 0, call, bytes32(0), bytes32(0), 48 hours);
        tl.cancel(id);
        vm.stopPrank();
        assertFalse(tl.isOperation(id));
    }
}

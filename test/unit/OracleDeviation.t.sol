// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest} from "../utils/BaseTest.sol";
import {LendingPool} from "../../src/LendingPool.sol";
import {ChainlinkOracle} from "../../src/oracle/ChainlinkOracle.sol";
import {MockV3Aggregator} from "../../src/mocks/MockV3Aggregator.sol";

/// @dev A secondary source that reverts, like a broken adapter.
contract RevertingFeed {
    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external pure returns (uint80, int256, uint256, uint256, uint80) {
        revert("broken");
    }
}

/// @notice Secondary price sources: deviation detection, and that it blocks only new borrows.
contract OracleDeviationTest is BaseTest {
    MockV3Aggregator internal wethFeed2;
    MockV3Aggregator internal usdcFeed2;

    function setUp() public override {
        super.setUp();
        wethFeed2 = new MockV3Aggregator(18, 2000e18); // different decimals on purpose
        usdcFeed2 = new MockV3Aggregator(8, 1e8);
        vm.startPrank(admin);
        oracle.setSecondaryFeed(address(weth), address(wethFeed2), HEARTBEAT, 300); // 3%
        oracle.setSecondaryFeed(address(usdc), address(usdcFeed2), HEARTBEAT, 100); // 1%
        vm.stopPrank();

        _supply(alice, usdc, 100_000e6);
        _supply(alice, weth, 100e18);
        _supply(bob, weth, 2e18); // $4000
    }

    function test_noDeviationWhenSourcesAgree() public view {
        assertFalse(oracle.isPriceDeviated(address(weth)));
        assertFalse(oracle.isPriceDeviated(address(wbtc))); // no secondary configured
        (bool ok, uint256 bps) = oracle.getPriceDeviation(address(weth));
        assertTrue(ok);
        assertEq(bps, 0);
        (ok,) = oracle.getPriceDeviation(address(wbtc));
        assertFalse(ok);
    }

    function test_deviationDetectedPastThreshold() public {
        wethFeed2.updateAnswer(2060e18); // +3.0%: at the limit
        assertFalse(oracle.isPriceDeviated(address(weth)));
        wethFeed2.updateAnswer(2061e18); // +3.05%
        assertTrue(oracle.isPriceDeviated(address(weth)));
        (bool ok, uint256 bps) = oracle.getPriceDeviation(address(weth));
        assertTrue(ok);
        assertEq(bps, 305);
    }

    function test_staleOrBrokenSecondaryCountsAsDeviated() public {
        skip(HEARTBEAT + 1);
        wethFeed.updateAnswer(2000e8); // primary fresh, secondary stale
        assertTrue(oracle.isPriceDeviated(address(weth)));

        RevertingFeed broken = new RevertingFeed();
        vm.prank(admin);
        oracle.setSecondaryFeed(address(usdc), address(broken), HEARTBEAT, 100);
        assertTrue(oracle.isPriceDeviated(address(usdc)));
        (bool ok,) = oracle.getPriceDeviation(address(usdc));
        assertFalse(ok);
    }

    function test_borrowBlockedWhenBorrowedAssetDeviates() public {
        usdcFeed2.updateAnswer(0.95e8);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(LendingPool.PriceDeviation.selector, address(usdc)));
        pool.borrow(address(usdc), 100e6);
    }

    /// The classic attack: pump the collateral's price on one source, borrow against it.
    function test_borrowBlockedWhenCollateralDeviates() public {
        wethFeed2.updateAnswer(1500e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(LendingPool.PriceDeviation.selector, address(weth)));
        pool.borrow(address(usdc), 100e6);
    }

    function test_repayAndLiquidateStillWorkDuringDeviation() public {
        _borrow(bob, usdc, 3000e6);
        wethFeed2.updateAnswer(1000e18);
        _setPrice(wethFeed, 1800e8); // HF = 3600*0.8/3000 = 0.96
        vm.prank(bob);
        pool.repay(address(usdc), 100e6, bob);
        usdc.mint(carol, 1000e6);
        vm.prank(carol);
        (uint256 repaid,) = pool.liquidate(address(weth), address(usdc), bob, 500e6);
        assertEq(repaid, 500e6);
    }

    function test_borrowResumesWhenSourcesAgainAgree() public {
        wethFeed2.updateAnswer(1500e18);
        wethFeed2.updateAnswer(2000e18);
        _borrow(bob, usdc, 100e6);
    }

    function test_removeSecondary() public {
        wethFeed2.updateAnswer(1500e18);
        vm.prank(admin);
        oracle.setSecondaryFeed(address(weth), address(0), 0, 0);
        assertFalse(oracle.isPriceDeviated(address(weth)));
    }

    function test_secondaryConfigValidation() public {
        vm.startPrank(admin);
        vm.expectRevert(ChainlinkOracle.InvalidFeedConfig.selector);
        oracle.setSecondaryFeed(address(0), address(wethFeed2), HEARTBEAT, 300);
        vm.expectRevert(ChainlinkOracle.InvalidFeedConfig.selector);
        oracle.setSecondaryFeed(address(weth), address(wethFeed2), 0, 300);
        vm.expectRevert(ChainlinkOracle.InvalidFeedConfig.selector);
        oracle.setSecondaryFeed(address(weth), address(wethFeed2), HEARTBEAT, 0);
        vm.expectRevert(ChainlinkOracle.InvalidFeedConfig.selector);
        oracle.setSecondaryFeed(address(weth), address(wethFeed2), HEARTBEAT, 10_001);
        MockV3Aggregator tooPrecise = new MockV3Aggregator(19, 1);
        vm.expectRevert(ChainlinkOracle.InvalidFeedConfig.selector);
        oracle.setSecondaryFeed(address(weth), address(tooPrecise), HEARTBEAT, 300);
        vm.stopPrank();
        vm.prank(bob);
        vm.expectRevert();
        oracle.setSecondaryFeed(address(weth), address(wethFeed2), HEARTBEAT, 300);
    }

    function test_primaryUnusableCountsAsDeviated() public {
        wethFeed.updateAnswer(0);
        assertTrue(oracle.isPriceDeviated(address(weth)));
    }
}

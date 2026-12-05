// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest} from "../utils/BaseTest.sol";
import {LendingPool} from "../../src/LendingPool.sol";

/// @notice Per-market freeze and per-action pauses: what they block, and the hard guarantee that repay, liquidate
///         and withdrawals that can't hurt a borrower are never blocked.
contract MarketFlagsTest is BaseTest {
    uint8 internal constant FROZEN = 1;
    uint8 internal constant SUPPLY = 2;
    uint8 internal constant BORROW = 4;
    uint8 internal constant WITHDRAW = 8;

    function setUp() public override {
        super.setUp();
        _supply(alice, usdc, 100_000e6);
        _supply(bob, weth, 1e18); // $2000 collateral
        _borrow(bob, usdc, 1000e6);
    }

    function _frozen(address a) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(LendingPool.MarketFrozen.selector, a);
    }

    function _paused(address a) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(LendingPool.ActionPaused.selector, a);
    }

    function test_freezeIsPerMarket() public {
        _guardianFlags(usdc, FROZEN);
        usdc.mint(carol, 1e6);
        vm.startPrank(carol);
        vm.expectRevert(_frozen(address(usdc)));
        pool.supply(address(usdc), 1e6, carol);
        vm.stopPrank();
        // Other markets keep working.
        _supply(carol, weth, 1e18);
        _borrow(carol, weth, 0.1e18);
    }

    function test_frozenBlocksSupplyBorrowFlashAndCollateralEnable() public {
        _supply(carol, wbtc, 1e8);
        vm.prank(carol);
        pool.setCollateral(address(wbtc), false);
        _guardianFlags(usdc, FROZEN);
        _guardianFlags(wbtc, FROZEN);

        vm.startPrank(bob);
        vm.expectRevert(_frozen(address(usdc)));
        pool.borrow(address(usdc), 1e6);
        vm.stopPrank();

        vm.prank(carol);
        vm.expectRevert(_frozen(address(wbtc)));
        pool.setCollateral(address(wbtc), true);

        assertEq(pool.maxFlashLoan(address(usdc)), 0);
    }

    function test_borrowPauseOnlyBlocksBorrow() public {
        _guardianFlags(usdc, BORROW);
        vm.prank(bob);
        vm.expectRevert(_paused(address(usdc)));
        pool.borrow(address(usdc), 1e6);
        _supply(carol, usdc, 1e6); // supply still open
    }

    function test_everythingStopped_repayLiquidateAndDebtFreeWithdrawStillWork() public {
        _guardianFlags(usdc, FROZEN | SUPPLY | BORROW | WITHDRAW);
        _guardianFlags(weth, FROZEN | SUPPLY | BORROW | WITHDRAW);

        // Debt-free supplier withdraws.
        vm.prank(alice);
        pool.withdraw(address(usdc), 10_000e6, alice);

        // Borrower repays part.
        vm.prank(bob);
        pool.repay(address(usdc), 200e6, bob);

        // Price drop, then a liquidation.
        _setPrice(wethFeed, 900e8); // collateral $900 * 0.8 = $720 < $800 debt: HF 0.9
        usdc.mint(carol, 1000e6);
        vm.prank(carol);
        (uint256 repaid,) = pool.liquidate(address(weth), address(usdc), bob, 400e6);
        assertGt(repaid, 0);
    }

    function test_withdrawPauseBlocksOnlyCollateralBackingDebt() public {
        _supply(bob, wbtc, 1e8);
        vm.prank(bob);
        pool.setCollateral(address(wbtc), false); // not collateral
        _guardianFlags(weth, WITHDRAW);
        _guardianFlags(wbtc, WITHDRAW);

        vm.startPrank(bob);
        vm.expectRevert(_paused(address(weth)));
        pool.withdraw(address(weth), 0.01e18, bob);
        vm.expectRevert(_paused(address(weth)));
        pool.setCollateral(address(weth), false);
        vm.expectRevert(_paused(address(weth)));
        alWeth.transfer(carol, 0.01e18);
        pool.withdraw(address(wbtc), 1e8, bob); // non-collateral supply: open
        vm.stopPrank();

        // Once the debt is repaid the collateral is free again, pause or not.
        usdc.mint(bob, 10e6);
        vm.startPrank(bob);
        pool.repay(address(usdc), type(uint256).max, bob);
        pool.withdraw(address(weth), type(uint256).max, bob);
        vm.stopPrank();
        assertEq(alWeth.balanceOf(bob), 0);
    }

    function test_flagsShowInMarketView() public {
        _guardianFlags(usdc, FROZEN | BORROW);
        LendingPool.MarketView memory m = pool.getMarket(address(usdc));
        assertEq(m.flags, FROZEN | BORROW);
        assertEq(pool.FLAG_FROZEN(), FROZEN);
        assertEq(pool.FLAG_SUPPLY_PAUSED(), SUPPLY);
        assertEq(pool.FLAG_BORROW_PAUSED(), BORROW);
        assertEq(pool.FLAG_WITHDRAW_PAUSED(), WITHDRAW);
    }

    function test_unfreezeRestoresActions() public {
        _guardianFlags(usdc, FROZEN);
        vm.prank(admin);
        configurator.setMarketFlags(address(usdc), 0);
        _borrow(bob, usdc, 1e6);
    }
}

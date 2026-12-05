// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {ALTokenVault} from "../../src/vault/ALTokenVault.sol";
import {LendingPool} from "../../src/LendingPool.sol";
import {MockERC20} from "../../src/mocks/MockERC20.sol";

contract ALTokenVaultTest is BaseTest {
    ALTokenVault internal vault;
    address internal attacker = makeAddr("attacker");
    address internal victim = makeAddr("victim");

    function setUp() public override {
        super.setUp();
        vault = new ALTokenVault(pool, IERC20(address(usdc)), "Wrapped alUSDC", "walUSDC");
        address[4] memory users = [alice, bob, attacker, victim];
        for (uint256 i; i < users.length; ++i) {
            vm.prank(users[i]);
            usdc.approve(address(vault), type(uint256).max);
        }
    }

    function _deposit(address user, uint256 amount) internal returns (uint256 shares) {
        usdc.mint(user, amount);
        vm.prank(user);
        shares = vault.deposit(amount, user);
    }

    function test_metadata() public view {
        assertEq(vault.asset(), address(usdc));
        assertEq(address(vault.alToken()), address(alUsdc));
        assertEq(vault.decimals(), 12); // 6 + offset 6
        assertEq(vault.symbol(), "walUSDC");
    }

    function test_constructor_rejectsUnlistedAsset() public {
        MockERC20 other = new MockERC20("Other", "OTH", 18, 1);
        vm.expectRevert(ALTokenVault.MarketNotListed.selector);
        new ALTokenVault(pool, IERC20(address(other)), "x", "x");
    }

    function test_depositSuppliesToPool() public {
        uint256 shares = _deposit(alice, 1000e6);
        assertEq(shares, vault.balanceOf(alice));
        assertEq(usdc.balanceOf(address(vault)), 0);
        assertEq(pool.getMarket(address(usdc)).cash, 1000e6);
        assertEq(vault.totalAssets(), 1000e6);
        assertEq(vault.convertToAssets(shares), 1000e6);
    }

    function test_mintAndRedeemRoundTrip() public {
        usdc.mint(alice, 1000e6);
        uint256 want = vault.previewDeposit(500e6);
        vm.prank(alice);
        uint256 paid = vault.mint(want, alice);
        assertLe(paid, 500e6 + 1);

        vm.prank(alice);
        uint256 out = vault.redeem(want, alice, alice);
        assertLe(out, paid); // never profitable
        assertApproxEqAbs(out, paid, 1);
        assertEq(vault.balanceOf(alice), 0);
    }

    function test_withdrawToOtherReceiverWithAllowance() public {
        uint256 shares = _deposit(alice, 1000e6);
        vm.prank(alice);
        vault.approve(bob, shares);
        vm.prank(bob);
        vault.withdraw(400e6, carol, alice);
        assertEq(usdc.balanceOf(carol), 400e6);
        assertApproxEqAbs(vault.maxWithdraw(alice), 600e6, 1);
    }

    function test_sharePriceGrowsWithInterest() public {
        _deposit(alice, 100_000e6);
        _supply(bob, weth, 100e18);
        _borrow(bob, usdc, 80_000e6);
        uint256 before = vault.totalAssets();
        _skip(365 days);
        uint256 afterYear = vault.totalAssets();
        assertGt(afterYear, before);

        // Bob repays everything; Alice redeems all her shares for more than she put in.
        usdc.mint(bob, 10_000e6);
        vm.prank(bob);
        pool.repay(address(usdc), type(uint256).max, bob);
        uint256 shares = vault.balanceOf(alice);
        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertGt(out, 100_000e6);
    }

    function test_maxWithdrawLimitedByPoolCash() public {
        _deposit(alice, 10_000e6);
        _supply(bob, weth, 10e18);
        _borrow(bob, usdc, 8000e6);
        assertEq(vault.maxWithdraw(alice), 2000e6);
        assertEq(vault.maxRedeem(alice), vault.convertToShares(2000e6));
        vm.prank(alice);
        vm.expectRevert();
        vault.withdraw(2000e6 + 1, alice, alice);
        vm.prank(alice);
        vault.withdraw(2000e6, alice, alice);
    }

    function test_maxDepositZeroWhenFrozenButWithdrawStaysOpen() public {
        _deposit(alice, 1000e6);
        _guardianFlags(usdc, 15);
        assertEq(vault.maxDeposit(alice), 0);
        assertEq(vault.maxMint(alice), 0);
        // the vault has no debt, so its withdrawals are never paused
        assertApproxEqAbs(vault.maxWithdraw(alice), 1000e6, 1);
        assertGt(vault.maxRedeem(alice), 0);
        vm.prank(alice);
        vault.withdraw(500e6, alice, alice);
    }

    function test_maxDepositRespectsSupplyCap() public {
        assertEq(vault.maxDeposit(alice), type(uint256).max);
        assertEq(vault.maxMint(alice), type(uint256).max);
        LendingPool.AssetConfig memory c = pool.getAssetConfig(address(usdc));
        c.supplyCap = 5000e6;
        vm.prank(admin);
        configurator.setAssetConfig(address(usdc), c);
        _deposit(alice, 1000e6);
        assertEq(vault.maxDeposit(alice), 4000e6);
        assertEq(vault.maxMint(alice), vault.convertToShares(4000e6));
        _deposit(alice, 4000e6);
        assertEq(vault.maxDeposit(alice), 0);
    }

    function test_underlyingDonationIsIgnored() public {
        _deposit(alice, 1000e6);
        usdc.mint(address(vault), 1_000_000e6);
        assertEq(vault.totalAssets(), 1000e6);
    }

    /// @notice Regression: classic ERC-4626 inflation attack. The attacker mints the first share, then donates
    ///         ALTokens to the vault so the victim's deposit rounds down to zero shares. The decimals offset
    ///         keeps the victim's loss negligible and makes the attack a large net loss for the attacker.
    function test_inflationAttackIsUnprofitable() public {
        uint256 donation = 100_000e6;
        uint256 victimDeposit = 50_000e6;

        vm.prank(attacker);
        usdc.approve(address(pool), type(uint256).max);
        _deposit(attacker, 1); // 1 wei of USDC
        _supply(attacker, usdc, donation);
        uint256 attackerCost = 1 + donation;
        uint256 al = alUsdc.balanceOf(attacker);
        vm.prank(attacker);
        alUsdc.transfer(address(vault), al);

        uint256 victimShares = _deposit(victim, victimDeposit);
        assertGt(victimShares, 0);

        uint256 attackerShares = vault.balanceOf(attacker);
        vm.prank(attacker);
        uint256 attackerOut = vault.redeem(attackerShares, attacker, attacker);
        vm.prank(victim);
        uint256 victimOut = vault.redeem(victimShares, victim, victim);

        // Victim keeps essentially everything (loss < 0.001%). The 1e6 virtual shares soak up a large part of
        // the donation, so the attacker gets back only about half of what they put in.
        assertGe(victimOut, victimDeposit - victimDeposit / 100_000);
        assertLt(attackerOut, attackerCost * 51 / 100);
    }

    /// @notice Deposit then full redeem never returns more than was deposited.
    function testFuzz_roundTripNeverProfits(uint256 seed, uint256 amount) public {
        _deposit(alice, bound(seed, 1e6, 1_000_000e6));
        amount = bound(amount, 1e6, 1_000_000e6);
        uint256 shares = _deposit(bob, amount);
        vm.prank(bob);
        uint256 out = vault.redeem(shares, bob, bob);
        assertLe(out, amount);
        assertGe(out + 2, amount);
    }
}

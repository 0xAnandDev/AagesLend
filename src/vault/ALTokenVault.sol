// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {LendingPool} from "../LendingPool.sol";
import {ALToken} from "../tokens/ALToken.sol";

/// @title ALTokenVault
/// @author AagesLend
/// @notice ERC-4626 vault over one LendingPool market, so other protocols (aggregators, yield routers) can hold
///         AagesLend supply positions through the standard vault interface. Depositing supplies the underlying to
///         the pool; the vault holds the market's ALToken shares and its share price grows with supply interest.
/// @dev - `totalAssets` reads the pool's `convertToAssets`, which includes interest not yet accrued.
///      - Donations of underlying to this contract are ignored (it only counts ALTokens). Donated ALTokens do
///        count, so the vault uses a decimals offset of 6 (1e6 virtual shares) to make the classic
///        first-depositor inflation attack cost the attacker far more than it could take.
///      - The vault never borrows, so the collateral flag the pool sets on its first supply has no effect.
///      - `maxDeposit`/`maxMint` return 0 while the market is frozen or its supply is paused, and respect the
///        supply cap. Withdrawals are never paused for the vault (it has no debt) and are limited only by cash.
contract ALTokenVault is ERC4626 {
    using SafeERC20 for IERC20;

    LendingPool public immutable pool;
    ALToken public immutable alToken;

    error MarketNotListed();

    constructor(LendingPool pool_, IERC20 underlying_, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        ERC4626(underlying_)
    {
        address al = pool_.getALToken(address(underlying_));
        if (al == address(0)) revert MarketNotListed();
        pool = pool_;
        alToken = ALToken(al);
        underlying_.forceApprove(address(pool_), type(uint256).max);
    }

    /// @notice Underlying the vault could redeem from the pool right now, including pending interest.
    function totalAssets() public view override returns (uint256) {
        return pool.convertToAssets(asset(), alToken.balanceOf(address(this)));
    }

    function maxDeposit(address) public view override returns (uint256) {
        LendingPool.MarketView memory m = pool.getMarket(asset());
        if (m.flags & (pool.FLAG_FROZEN() | pool.FLAG_SUPPLY_PAUSED()) != 0) return 0;
        if (m.config.supplyCap == 0) return type(uint256).max;
        return m.config.supplyCap > m.totalSupplied ? m.config.supplyCap - m.totalSupplied : 0;
    }

    function maxMint(address receiver) public view override returns (uint256) {
        uint256 assets = maxDeposit(receiver);
        return assets == type(uint256).max ? type(uint256).max : _convertToShares(assets, Math.Rounding.Floor);
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 own = _convertToAssets(balanceOf(owner), Math.Rounding.Floor);
        uint256 cash = pool.getMarket(asset()).cash;
        return own < cash ? own : cash;
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        uint256 own = balanceOf(owner);
        uint256 byCash = _convertToShares(pool.getMarket(asset()).cash, Math.Rounding.Floor);
        return own < byCash ? own : byCash;
    }

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    /// @dev Pull the underlying, then supply it to the pool on the vault's behalf.
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        IERC20(asset()).safeTransferFrom(caller, address(this), assets);
        // The pool's share count isn't needed: totalAssets() values the vault's whole ALToken balance.
        // slither-disable-next-line unused-return
        pool.supply(asset(), assets, address(this));
        _mint(receiver, shares);
        emit Deposit(caller, receiver, assets, shares);
    }

    /// @dev Burn vault shares, then withdraw exactly `assets` from the pool straight to the receiver.
    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        override
    {
        if (caller != owner) _spendAllowance(owner, caller, shares);
        _burn(owner, shares);
        // The pool withdraws exactly `assets` (or reverts), so its return value is always `assets`.
        // slither-disable-next-line unused-return
        pool.withdraw(asset(), assets, receiver);
        emit Withdraw(caller, receiver, owner, assets, shares);
    }
}

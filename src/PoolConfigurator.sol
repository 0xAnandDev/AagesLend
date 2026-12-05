// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {LendingPool} from "./LendingPool.sol";

/// @title PoolConfigurator
/// @author AagesLend
/// @notice Holds every admin power over a LendingPool and splits it into three roles:
///         - DEFAULT_ADMIN_ROLE (TimelockController, 48h): list markets, swap the oracle, withdraw reserves,
///           grant and revoke roles.
///         - RISK_ADMIN_ROLE (TimelockController): change risk parameters, but only in bounded steps per call and
///           per 24h; unfreeze and unpause markets; set the liquidation dust threshold; absorb deficits.
///         - GUARDIAN_ROLE (emergency multisig, no delay): can only reduce risk. Freeze or pause a market, lower
///           supply/borrow caps, lower LTV (down to 0), disable borrowing. It can never raise a limit, change
///           the liquidation threshold or bonus, touch the oracle or move funds.
/// @dev The pool only accepts admin calls from this contract (`LendingPool.configurator`).
contract PoolConfigurator is AccessControl {
    bytes32 public constant RISK_ADMIN_ROLE = keccak256("RISK_ADMIN_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    uint256 internal constant BPS = 10_000;
    uint256 public constant WINDOW = 1 days;
    /// @notice Largest change to LTV or liquidation threshold in one call, and in one 24h window (bps points).
    uint256 public constant MAX_LTV_STEP_BPS = 500;
    uint256 public constant MAX_LTV_DAILY_BPS = 1000;
    /// @notice Largest change to the liquidation bonus in one call, and in one 24h window (bps points).
    uint256 public constant MAX_BONUS_STEP_BPS = 200;
    uint256 public constant MAX_BONUS_DAILY_BPS = 400;
    /// @notice Largest cap increase in one call (+50%) and in one 24h window (+100%), relative to the cap.
    uint256 public constant MAX_CAP_STEP_BPS = 5000;
    uint256 public constant MAX_CAP_DAILY_BPS = 10_000;

    /// @dev Risk-admin change budget for one asset in the current 24h window.
    struct Window {
        uint40 start;
        uint16 ltvUsed;
        uint16 thresholdUsed;
        uint16 bonusUsed;
        uint256 supplyCapBase; // caps at the start of the window
        uint256 borrowCapBase;
    }

    LendingPool public pool;
    mapping(address asset => Window) public windows;

    event PoolSet(address indexed pool);

    error PoolAlreadySet();
    error PoolNotSet();
    error ZeroAddress();
    error StepTooLarge();
    error DailyLimitExceeded();
    error CapIncreaseTooLarge();
    error GuardianCannotRaise();

    constructor(address admin, address riskAdmin, address guardian) {
        if (admin == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        if (riskAdmin != address(0)) _grantRole(RISK_ADMIN_ROLE, riskAdmin);
        if (guardian != address(0)) _grantRole(GUARDIAN_ROLE, guardian);
    }

    /// @notice One-time link to the pool (the pool is deployed with this contract's address).
    function setPool(LendingPool pool_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (address(pool) != address(0)) revert PoolAlreadySet();
        if (address(pool_) == address(0)) revert ZeroAddress();
        if (pool_.configurator() != address(this)) revert ZeroAddress();
        pool = pool_;
        emit PoolSet(address(pool_));
    }

    // ---------------------------------------------------------------------
    // DEFAULT_ADMIN_ROLE (timelock)
    // ---------------------------------------------------------------------

    function listMarket(address asset, address alToken, address irm, LendingPool.AssetConfig calldata config)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        _pool().listMarket(asset, alToken, irm, config);
    }

    function setOracle(address oracle) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pool().setOracle(oracle);
    }

    function withdrawReserves(address asset, uint256 amount, address to) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pool().withdrawReserves(asset, amount, to);
    }

    // ---------------------------------------------------------------------
    // RISK_ADMIN_ROLE (timelock, bounded)
    // ---------------------------------------------------------------------

    /// @notice Change a market's risk parameters within the per-call and per-24h bounds. Reserve factor and the
    ///         borrow switch are not bounded; caps may always go down, and up by at most +50% per call and +100%
    ///         per window. A cap can't be removed (set to 0 = unlimited) this way.
    function setAssetConfig(address asset, LendingPool.AssetConfig calldata c) external onlyRole(RISK_ADMIN_ROLE) {
        LendingPool p = _pool();
        LendingPool.AssetConfig memory cur = p.getAssetConfig(asset);
        Window storage w = windows[asset];
        if (block.timestamp >= w.start + WINDOW) {
            w.start = uint40(block.timestamp);
            w.ltvUsed = 0;
            w.thresholdUsed = 0;
            w.bonusUsed = 0;
            w.supplyCapBase = cur.supplyCap;
            w.borrowCapBase = cur.borrowCap;
        }
        w.ltvUsed = _spend(cur.ltv, c.ltv, w.ltvUsed, MAX_LTV_STEP_BPS, MAX_LTV_DAILY_BPS);
        w.thresholdUsed = _spend(
            cur.liquidationThreshold, c.liquidationThreshold, w.thresholdUsed, MAX_LTV_STEP_BPS, MAX_LTV_DAILY_BPS
        );
        w.bonusUsed =
            _spend(cur.liquidationBonus, c.liquidationBonus, w.bonusUsed, MAX_BONUS_STEP_BPS, MAX_BONUS_DAILY_BPS);
        _checkCap(cur.supplyCap, c.supplyCap, w.supplyCapBase);
        _checkCap(cur.borrowCap, c.borrowCap, w.borrowCapBase);
        p.setAssetConfig(asset, c);
    }

    function setInterestRateModel(address asset, address irm) external onlyRole(RISK_ADMIN_ROLE) {
        _pool().setInterestRateModel(asset, irm);
    }

    /// @notice Set any combination of market flags, including clearing them (unfreeze / unpause).
    function setMarketFlags(address asset, uint8 flags) external onlyRole(RISK_ADMIN_ROLE) {
        _pool().setMarketFlags(asset, flags);
    }

    function setDustThreshold(uint256 thresholdUsd) external onlyRole(RISK_ADMIN_ROLE) {
        _pool().setDustThreshold(thresholdUsd);
    }

    function absorbDeficitWithReserves(address asset, uint256 amount) external onlyRole(RISK_ADMIN_ROLE) {
        _pool().absorbDeficitWithReserves(asset, amount);
    }

    // ---------------------------------------------------------------------
    // GUARDIAN_ROLE (risk-reducing only, no delay)
    // ---------------------------------------------------------------------

    /// @notice Add flag bits to a market (freeze, pause supply / borrow / withdraw). Can't clear any.
    function guardianSetFlags(address asset, uint8 flagsToAdd) external onlyRole(GUARDIAN_ROLE) {
        LendingPool p = _pool();
        p.setMarketFlags(asset, p.getMarket(asset).flags | flagsToAdd);
    }

    /// @notice Freeze a market: no new supply, borrow, flash loan or collateral enable.
    function guardianFreeze(address asset) external onlyRole(GUARDIAN_ROLE) {
        LendingPool p = _pool();
        p.setMarketFlags(asset, p.getMarket(asset).flags | p.FLAG_FROZEN());
    }

    /// @notice Freeze every listed market at once.
    function guardianFreezeAll() external onlyRole(GUARDIAN_ROLE) {
        LendingPool p = _pool();
        address[] memory assets = p.getAssets();
        uint8 frozen = p.FLAG_FROZEN();
        for (uint256 i; i < assets.length; ++i) {
            p.setMarketFlags(assets[i], p.getMarket(assets[i]).flags | frozen);
        }
    }

    /// @notice Lower LTV, caps, or turn borrowing off. Every field must be equal or safer than today; the
    ///         liquidation threshold, bonus and reserve factor can't change.
    function guardianReduceRisk(address asset, uint16 ltv, uint256 supplyCap, uint256 borrowCap, bool borrowEnabled)
        external
        onlyRole(GUARDIAN_ROLE)
    {
        LendingPool p = _pool();
        LendingPool.AssetConfig memory c = p.getAssetConfig(asset);
        if (ltv > c.ltv || (borrowEnabled && !c.borrowEnabled)) revert GuardianCannotRaise();
        if (!_isLowerCap(c.supplyCap, supplyCap) || !_isLowerCap(c.borrowCap, borrowCap)) {
            revert GuardianCannotRaise();
        }
        c.ltv = ltv;
        c.supplyCap = supplyCap;
        c.borrowCap = borrowCap;
        c.borrowEnabled = borrowEnabled;
        p.setAssetConfig(asset, c);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _pool() internal view returns (LendingPool p) {
        p = pool;
        if (address(p) == address(0)) revert PoolNotSet();
    }

    function _spend(uint16 cur, uint16 next, uint16 used, uint256 step, uint256 daily) internal pure returns (uint16) {
        uint256 delta = cur > next ? cur - next : next - cur;
        if (delta > step) revert StepTooLarge();
        uint256 total = used + delta;
        if (total > daily) revert DailyLimitExceeded();
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint16(total); // total <= daily <= 10_000
    }

    /// @dev 0 means "no cap". Any non-zero cap is lower than no cap; a cap is never lower than itself plus more.
    function _isLowerCap(uint256 cur, uint256 next) internal pure returns (bool) {
        if (next == cur) return true;
        if (next == 0) return false;
        return cur == 0 || next < cur;
    }

    function _checkCap(uint256 cur, uint256 next, uint256 base) internal pure {
        if (_isLowerCap(cur, next)) return;
        // Raising: from a finite cap to a higher finite cap (removing the cap is never allowed here).
        if (next == 0 || next > cur + cur * MAX_CAP_STEP_BPS / BPS) revert CapIncreaseTooLarge();
        if (base != 0 && next > base + base * MAX_CAP_DAILY_BPS / BPS) revert CapIncreaseTooLarge();
    }
}

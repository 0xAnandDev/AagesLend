// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LendingPool} from "../../src/LendingPool.sol";
import {PoolConfigurator} from "../../src/PoolConfigurator.sol";

/// @dev Minimal stand-in for the pool: just the storage the configurator reads and writes. Keeps the symbolic
///      state small so the solver proves the configurator's own rules, not the whole pool.
contract SymbolicPool {
    address public configurator;
    mapping(address => uint8) public flagsOf;
    mapping(address => LendingPool.AssetConfig) internal _cfg;
    address[] internal _assets;

    constructor(address configurator_) {
        configurator = configurator_;
    }

    function FLAG_FROZEN() external pure returns (uint8) {
        return 1;
    }

    function addAsset(address a, LendingPool.AssetConfig memory c, uint8 flags) external {
        _assets.push(a);
        _cfg[a] = c;
        flagsOf[a] = flags;
    }

    function getAssets() external view returns (address[] memory) {
        return _assets;
    }

    function getMarket(address a) external view returns (LendingPool.MarketView memory v) {
        v.asset = a;
        v.flags = flagsOf[a];
    }

    function getAssetConfig(address a) external view returns (LendingPool.AssetConfig memory) {
        return _cfg[a];
    }

    function setMarketFlags(address a, uint8 f) external {
        require(msg.sender == configurator);
        flagsOf[a] = f;
    }

    function setAssetConfig(address a, LendingPool.AssetConfig calldata c) external {
        require(msg.sender == configurator);
        _cfg[a] = c;
    }
}

contract ConfiguratorHarness is PoolConfigurator {
    constructor(address admin, address risk, address guardian) PoolConfigurator(admin, risk, guardian) {}

    function spend(uint16 cur, uint16 next, uint16 used, uint256 step, uint256 daily) external pure returns (uint16) {
        return _spend(cur, next, used, step, daily);
    }

    function checkCap(uint256 cur, uint256 next, uint256 base) external pure {
        _checkCap(cur, next, base);
    }
}

/// @notice Halmos specs (symbolic, all inputs): run with `halmos --contract ConfiguratorBoundsSpec`.
///         Functions are prefixed `check_` so `forge test` skips them. See test/symbolic/README.md.
contract ConfiguratorBoundsSpec is Test {
    ConfiguratorHarness internal cfg;
    SymbolicPool internal pool;
    address internal constant GUARDIAN = address(0x6A);
    address internal constant ASSET = address(0xA55E7);

    function setUp() public {
        cfg = new ConfiguratorHarness(address(this), address(this), GUARDIAN);
        pool = new SymbolicPool(address(cfg));
        cfg.setPool(LendingPool(address(pool)));
    }

    /// Any accepted LTV/threshold/bonus step stays within the per-call step and the 24h budget.
    function check_spendWithinStepAndDaily(uint16 cur, uint16 next, uint16 used, uint256 step, uint256 daily)
        public
        view
    {
        vm.assume(used <= daily && daily <= 10_000);
        uint16 total = cfg.spend(cur, next, used, step, daily);
        uint256 delta = cur > next ? cur - next : next - cur;
        assert(delta <= step);
        assert(total <= daily);
        assert(total == used + delta);
    }

    /// Any accepted cap increase is at most +50% per call and +100% over the window base; a cap is never removed.
    function check_capIncreaseBounded(uint256 cur, uint256 next, uint256 base) public view {
        cfg.checkCap(cur, next, base);
        bool lower = next == cur || (next != 0 && (cur == 0 || next < cur));
        if (!lower) {
            assert(next != 0);
            assert(next <= cur + cur * 5000 / 10_000);
            assert(base == 0 || next <= base + base * 10_000 / 10_000);
        }
    }

    /// The guardian can add flag bits but never clear one (it can't unfreeze or unpause).
    function check_guardianFlagsOnlyAdd(uint8 before, uint8 add) public {
        pool.addAsset(ASSET, _cfg(7000, 100, 100, true), before);
        vm.prank(GUARDIAN);
        cfg.guardianSetFlags(ASSET, add);
        uint8 afterFlags = pool.flagsOf(ASSET);
        assert(afterFlags & before == before);
        assert(afterFlags == before | add);
    }

    /// guardianReduceRisk never raises LTV or caps, never re-enables borrowing, and leaves the rest untouched.
    function check_guardianReduceRiskNeverRaises(
        uint16 ltv0,
        uint256 supplyCap0,
        uint256 borrowCap0,
        bool enabled0,
        uint16 ltv,
        uint256 supplyCap,
        uint256 borrowCap,
        bool enabled
    ) public {
        pool.addAsset(ASSET, _cfg(ltv0, supplyCap0, borrowCap0, enabled0), 0);
        vm.prank(GUARDIAN);
        cfg.guardianReduceRisk(ASSET, ltv, supplyCap, borrowCap, enabled);
        LendingPool.AssetConfig memory c = pool.getAssetConfig(ASSET);
        assert(c.ltv <= ltv0);
        assert(!c.borrowEnabled || enabled0);
        assert(_notHigher(supplyCap0, c.supplyCap));
        assert(_notHigher(borrowCap0, c.borrowCap));
        assert(c.liquidationThreshold == 8000 && c.liquidationBonus == 500 && c.reserveFactor == 1000);
    }

    /// Nobody without GUARDIAN_ROLE can touch market flags through the guardian path.
    function check_guardianPathNeedsRole(address caller, uint8 add) public {
        vm.assume(caller != GUARDIAN);
        pool.addAsset(ASSET, _cfg(7000, 100, 100, true), 0);
        vm.prank(caller);
        try cfg.guardianSetFlags(ASSET, add) {
            assert(false); // must have reverted
        } catch {}
        assert(pool.flagsOf(ASSET) == 0);
    }

    function _notHigher(uint256 before, uint256 next) internal pure returns (bool) {
        // 0 = no cap (highest). A non-zero cap is lower than no cap.
        return next == before || (next != 0 && (before == 0 || next < before));
    }

    function _cfg(uint16 ltv, uint256 supplyCap, uint256 borrowCap, bool enabled)
        internal
        pure
        returns (LendingPool.AssetConfig memory)
    {
        return LendingPool.AssetConfig({
            ltv: ltv,
            liquidationThreshold: 8000,
            liquidationBonus: 500,
            reserveFactor: 1000,
            borrowEnabled: enabled,
            supplyCap: supplyCap,
            borrowCap: borrowCap
        });
    }
}

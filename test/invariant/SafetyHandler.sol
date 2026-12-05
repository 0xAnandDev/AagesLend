// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {LendingPool} from "../../src/LendingPool.sol";
import {PoolConfigurator} from "../../src/PoolConfigurator.sol";
import {MockERC20} from "../../src/mocks/MockERC20.sol";
import {MockV3Aggregator} from "../../src/mocks/MockV3Aggregator.sol";

/// @notice Random user actions plus guardian freezes, crashes deep enough to create bad debt, and deficit
///         repayments. Tracks ghost state for the freeze, dust and deficit invariants.
contract SafetyHandler is Test {
    LendingPool public pool;
    PoolConfigurator public configurator;
    address public guardian;
    MockERC20[] public tokens;
    MockV3Aggregator[] public feeds;
    address[] public actors;

    bytes32 internal constant BAD_DEBT_TOPIC = keccak256("BadDebtWrittenOff(address,address,uint256,uint256)");

    // ghost state
    mapping(address asset => bool) public frozen;
    mapping(address asset => uint256) public lastFrozenScaledDebt;
    bool public frozenDebtIncreased;
    bool public frozenActionSucceeded; // a supply or borrow went through on a frozen market
    mapping(address asset => uint256) public ghostUncovered; // bad debt not covered by reserves
    mapping(address asset => uint256) public ghostRepaidDeficit;
    bool public dustLeft; // a liquidation left debt or collateral below half the dust threshold
    uint256 public freezes;
    uint256 public liquidations;
    uint256 public badDebtEvents;

    constructor(
        LendingPool pool_,
        PoolConfigurator configurator_,
        address guardian_,
        MockERC20[] memory tokens_,
        MockV3Aggregator[] memory feeds_
    ) {
        pool = pool_;
        configurator = configurator_;
        guardian = guardian_;
        tokens = tokens_;
        feeds = feeds_;
        for (uint256 i; i < 3; ++i) {
            address a = makeAddr(string.concat("safety-actor", vm.toString(i)));
            actors.push(a);
            for (uint256 j; j < tokens.length; ++j) {
                vm.prank(a);
                tokens[j].approve(address(pool), type(uint256).max);
            }
        }
    }

    function tokenCount() external view returns (uint256) {
        return tokens.length;
    }

    function supply(uint256 actorSeed, uint256 tokenSeed, uint256 amount) external {
        (address actor, MockERC20 t) = _pick(actorSeed, tokenSeed);
        amount = bound(amount, 1, 1_000_000 * 10 ** t.decimals());
        t.mint(actor, amount);
        vm.prank(actor);
        try pool.supply(address(t), amount, actor) {
            if (frozen[address(t)]) frozenActionSucceeded = true;
        } catch {}
        _after();
    }

    function borrow(uint256 actorSeed, uint256 tokenSeed, uint256 pct) external {
        (address actor, MockERC20 t) = _pick(actorSeed, tokenSeed);
        LendingPool.MarketView memory m = pool.getMarket(address(t));
        LendingPool.AccountData memory d = pool.getUserAccountData(actor);
        if (m.cash == 0 || m.price == 0 || d.borrowLimitUsd <= d.debtUsd) return;
        uint256 amount = (d.borrowLimitUsd - d.debtUsd) * 10 ** m.decimals / m.price * bound(pct, 50, 100) / 100;
        if (amount > m.cash) amount = m.cash;
        if (amount == 0) return;
        vm.prank(actor);
        try pool.borrow(address(t), amount) {
            if (frozen[address(t)]) frozenActionSucceeded = true;
        } catch {}
        _after();
    }

    function repay(uint256 actorSeed, uint256 tokenSeed, uint256 amount) external {
        (address actor, MockERC20 t) = _pick(actorSeed, tokenSeed);
        uint256 debt = pool.debtOf(actor, address(t));
        if (debt == 0) return;
        amount = bound(amount, 1, debt);
        t.mint(actor, amount);
        vm.prank(actor);
        pool.repay(address(t), amount, actor);
        _after();
    }

    function withdraw(uint256 actorSeed, uint256 tokenSeed, uint256 amount) external {
        (address actor, MockERC20 t) = _pick(actorSeed, tokenSeed);
        (uint256 supplied,,,) = pool.getUserPosition(actor, address(t));
        if (supplied == 0) return;
        amount = bound(amount, 1, supplied);
        vm.prank(actor);
        try pool.withdraw(address(t), amount, actor) {} catch {}
        _after();
    }

    function warp(uint256 dt) external {
        skip(bound(dt, 1, 30 days));
        for (uint256 i; i < feeds.length; ++i) {
            feeds[i].updateAnswer(feeds[i].answer());
        }
        _after();
    }

    /// -60%..+20% on a volatile asset, so bad debt actually happens.
    function crash(uint256 feedSeed, uint256 pct) external {
        uint256 i = 1 + bound(feedSeed, 0, feeds.length - 2);
        int256 p = feeds[i].answer() * int256(bound(pct, 40, 120)) / 100;
        if (p <= 0) return;
        feeds[i].updateAnswer(p);
        _after();
    }

    /// Freezes are rare (1 in 10 calls), so most runs see activity both before and after a freeze.
    function freeze(uint256 tokenSeed, uint256 dice) external {
        if (dice % 10 != 0) return;
        MockERC20 t = tokens[bound(tokenSeed, 0, tokens.length - 1)];
        vm.prank(guardian);
        configurator.guardianFreeze(address(t));
        if (!frozen[address(t)]) {
            frozen[address(t)] = true;
            lastFrozenScaledDebt[address(t)] = pool.getTotalScaledDebt(address(t));
            freezes++;
        }
        _after();
    }

    function liquidate(uint256 liqSeed, uint256 borrowerSeed, uint256 collSeed, uint256 debtSeed, uint256 amt)
        external
    {
        address liquidator = actors[bound(liqSeed, 0, actors.length - 1)];
        address borrower = actors[bound(borrowerSeed, 0, actors.length - 1)];
        if (liquidator == borrower) return;
        // Start at a random market and pick the first one where the borrower has debt / collateral.
        MockERC20 debtT;
        MockERC20 coll;
        uint256 n = tokens.length;
        for (uint256 k; k < n; ++k) {
            MockERC20 t = tokens[(debtSeed + k) % n];
            if (address(debtT) == address(0) && pool.debtOf(borrower, address(t)) != 0) debtT = t;
            MockERC20 c = tokens[(collSeed + k) % n];
            if (address(coll) == address(0) && pool.isCollateral(borrower, address(c))) {
                (uint256 bal,,,) = pool.getUserPosition(borrower, address(c));
                if (bal != 0) coll = c;
            }
        }
        if (address(debtT) == address(0) || address(coll) == address(0)) return;
        uint256 debt = pool.debtOf(borrower, address(debtT));
        // Half the time try to repay everything, otherwise a random amount (which may hit the dust rule).
        uint256 repayAmount = amt % 2 == 0 ? debt : bound(amt, 1, debt);
        debtT.mint(liquidator, repayAmount);
        vm.recordLogs();
        vm.prank(liquidator);
        try pool.liquidate(address(coll), address(debtT), borrower, repayAmount) {
            liquidations++;
            _recordBadDebt(vm.getRecordedLogs());
            _checkDust(borrower, coll, debtT);
        } catch {}
        _after();
    }

    function coverDeficit(uint256 tokenSeed, uint256 amount) external {
        MockERC20 t = tokens[bound(tokenSeed, 0, tokens.length - 1)];
        uint256 deficit = pool.getMarket(address(t)).deficit;
        if (deficit == 0) return;
        amount = bound(amount, 1, deficit);
        t.mint(address(this), amount);
        t.approve(address(pool), amount);
        uint256 paid = pool.coverDeficit(address(t), amount);
        ghostRepaidDeficit[address(t)] += paid;
        _after();
    }

    // ------------------------------------------------------------- helpers

    function _recordBadDebt(Vm.Log[] memory logs) internal {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pool) || logs[i].topics[0] != BAD_DEBT_TOPIC) continue;
            address asset = address(uint160(uint256(logs[i].topics[2])));
            (uint256 amount, uint256 covered) = abi.decode(logs[i].data, (uint256, uint256));
            ghostUncovered[asset] += amount - covered;
            badDebtEvents++;
        }
    }

    function _checkDust(address borrower, MockERC20 coll, MockERC20 debtT) internal {
        uint256 half = pool.dustThresholdUsd() / 2;
        uint256 debtLeft = pool.debtOf(borrower, address(debtT));
        if (half == 0 || debtLeft == 0) return;
        LendingPool.MarketView memory dm = pool.getMarket(address(debtT));
        // Value with the pool's own rounding: at least $1 slack for rounding.
        if (debtLeft * dm.price / 10 ** dm.decimals + 1e18 < half) dustLeft = true;
        (uint256 collLeft,,,) = pool.getUserPosition(borrower, address(coll));
        LendingPool.MarketView memory cm = pool.getMarket(address(coll));
        if (collLeft != 0 && collLeft * cm.price / 10 ** cm.decimals + 1e18 < half) dustLeft = true;
    }

    function _pick(uint256 actorSeed, uint256 tokenSeed) internal view returns (address, MockERC20) {
        return (actors[bound(actorSeed, 0, actors.length - 1)], tokens[bound(tokenSeed, 0, tokens.length - 1)]);
    }

    function _after() internal {
        for (uint256 j; j < tokens.length; ++j) {
            address a = address(tokens[j]);
            if (!frozen[a]) continue;
            uint256 scaled = pool.getTotalScaledDebt(a);
            if (scaled > lastFrozenScaledDebt[a]) frozenDebtIncreased = true;
            lastFrozenScaledDebt[a] = scaled;
        }
    }
}

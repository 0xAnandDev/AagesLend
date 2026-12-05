# AagesLend incident runbook

What to do, in order, when something goes wrong. Keep this file next to the deployment: the addresses come
from `deployments/<chainId>.json`, and every command below works with `cast` and the guardian key.

## 0. Roles at a glance

| Role | Holder (production) | Speed | Can do |
| --- | --- | --- | --- |
| `GUARDIAN_ROLE` (PoolConfigurator) | Guardian Safe (e.g. 2-of-4, signers on call) | Immediate | Freeze a market, freeze all markets, pause supply / borrow / withdraw, lower LTV, caps or disable borrowing. **Can only reduce risk.** |
| `PROPOSER_ROLE` (TimelockController) | Governance Safe (e.g. 3-of-5) | Schedules calls, 48 h delay | Queue any admin change |
| `EXECUTOR_ROLE` (TimelockController) | Anyone (`address(0)`) or the Safe | After the delay | Execute a queued change |
| `DEFAULT_ADMIN_ROLE` / `RISK_ADMIN_ROLE` (PoolConfigurator), `DEFAULT_ADMIN_ROLE` (ChainlinkOracle) | TimelockController only | 48 h | List markets, change oracle feeds, withdraw reserves, raise parameters (within per-call and per-day bounds), unfreeze / unpause, cover deficit from reserves |

`CANCELLER_ROLE` on the timelock is given to the proposer, so a malicious or wrong queued call can be cancelled
by the Governance Safe at any point during the 48 h.

What stays open during any freeze or pause: **repay, liquidation, and withdrawals by users with no debt or of
assets that are not backing debt.** Nothing the guardian does can trap a user who is not borrowing.

## 1. Detection

Alerts come from `monitor/` (Telegram / Discord):

| Alert | Severity | Meaning | First action |
| --- | --- | --- | --- |
| `<asset> primary feed stale / unreadable` | critical | Chainlink feed past its heartbeat or reverting. The pool already reverts any action that needs that price. | Section 3 |
| `<asset> price sources disagree` | critical | Primary vs secondary feed past `maxDeviationBps`. New borrows are already blocked on-chain. | Section 3 |
| `<asset> bad debt deficit grew` | critical | A liquidation left uncovered debt. | Section 5 |
| `Top borrower liquidatable` / `Keeper not liquidating` | critical | Keeper down or unprofitable. | Section 4 |
| `<asset> utilization > 95%` | warning | Suppliers may not be able to withdraw. | Section 6 |
| `PoolConfigurator.RoleGranted`, `TimelockController.CallScheduled`, `ChainlinkOracle.FeedSet` ... | critical | An admin action happened or was queued. | Section 7: verify it was expected |
| `Would freeze <asset> (dry run)` / `Froze <asset>` | critical | Auto-freeze triggered (dry run or real). | Confirm the cause, then continue below |

Severity targets: acknowledge a critical alert within **15 minutes**, decide on freeze within **30 minutes**.

## 2. Freeze first, investigate second

A freeze blocks new supply, new borrows, flash loans and enabling the asset as collateral. Existing positions
are untouched. It is cheap to undo (one timelocked call) and cannot hurt users who are not borrowing, so when in
doubt, freeze.

```powershell
# One market (Guardian Safe: build this as a Safe transaction, or with a guardian hot key in an emergency)
cast send $CONFIGURATOR "guardianFreeze(address)" $ASSET --rpc-url $RPC --account guardian
# Everything
cast send $CONFIGURATOR "guardianFreezeAll()" --rpc-url $RPC --account guardian
# Only stop one action (bits: 2 = supply, 4 = borrow, 8 = withdraw of collateral backing debt)
cast send $CONFIGURATOR "guardianSetFlags(address,uint8)" $ASSET 4 --rpc-url $RPC --account guardian
# Tighten parameters without a freeze: new LTV, supply cap, borrow cap (token units), borrowEnabled
cast send $CONFIGURATOR "guardianReduceRisk(address,uint16,uint256,uint256,bool)" $ASSET 6000 0 0 false --rpc-url $RPC --account guardian
```

Check the result: `cast call $POOL "getMarket(address)" $ASSET` (field `flags`: 1 = frozen), or the
**Risk & admin** page in the app.

Pausing **withdraw** (bit 8) only blocks withdrawing collateral that backs debt; use it only when an oracle is
under-reporting a collateral price (users could otherwise withdraw collateral they should not).

## 3. Oracle incident

1. Freeze the market (section 2). Borrows are already blocked by deviation / staleness, but freezing also stops
   new supply being used as collateral at a bad price.
2. Compare: `cast call $ORACLE "getPriceDeviation(address)(bool,uint256)" $ASSET` and both feeds'
   `latestRoundData()` against a CEX / another aggregator.
3. If the **primary** is wrong and liquidations are unsafe, there is no way to stop liquidations on purpose
   (by design, so the guardian cannot protect an insolvent position). Prioritise replacing the feed:
   queue `ChainlinkOracle.setFeed(asset, newFeed, heartbeat, min, max)` through the timelock (section 7).
4. If the sequencer was down, the oracle already reverts during the grace period (1 h). No action needed beyond
   watching for the alert to clear.
5. Unfreeze only after both feeds agree for at least one full heartbeat.

## 4. Liquidations not happening

1. `curl $INDEXER/healthz` and the keeper logs. Restart the keeper (`npm --prefix keeper start`).
2. Check the keeper wallet: gas balance and the debt-token balance it repays with.
3. If positions are close to bad debt and the keeper cannot be fixed quickly, liquidate manually through the app's
   contract (`liquidate(borrower, debtAsset, collateralAsset, amount)`) from any funded wallet.
4. Consider `guardianReduceRisk` on the affected market's LTV to stop new positions at the same risk.

## 5. Bad debt / deficit

1. Read `getMarket(asset).deficit`. The loss is already socialized (suppliers' exchange rate dropped) and the
   deficit records it.
2. Freeze the market if the cause is not understood (price manipulation, oracle, bug).
3. Restore suppliers: either `coverDeficit(asset, amount)` from a treasury wallet (anyone can call it), or queue
   `PoolConfigurator.absorbDeficitWithReserves(asset, amount)` through the timelock to use protocol reserves.
4. Write a post-mortem (section 9) before unfreezing.

## 6. Liquidity crunch (utilization near 100%)

Interest rates rise steeply above the kink (80-90%), which pulls repayments and new supply in. If it persists:
pause borrowing on that market with `guardianSetFlags(asset, 4)` so repayments rebuild cash; unpause via timelock.

## 7. Timelocked actions (unfreeze, parameter changes, feed changes)

Every change that adds risk goes through the 48 h timelock. From the Governance Safe:

```powershell
$DATA = cast calldata "setMarketFlags(address,uint8)" $ASSET 0          # example: unfreeze
$SALT = cast keccak "unfreeze-weth-2027-01-15"
cast send $TIMELOCK "schedule(address,uint256,bytes,bytes32,bytes32,uint256)" $CONFIGURATOR 0 $DATA 0x0000000000000000000000000000000000000000000000000000000000000000 $SALT 172800 --account proposer --rpc-url $RPC
# after 48 h, anyone:
cast send $TIMELOCK "execute(address,uint256,bytes,bytes32,bytes32)" $CONFIGURATOR 0 $DATA 0x0000000000000000000000000000000000000000000000000000000000000000 $SALT --rpc-url $RPC
```

The monitor alerts on `CallScheduled`. **Every scheduled call that nobody on the team proposed is an incident**:
cancel it with `cancel(id)` from the proposer Safe, then rotate the compromised signer.

## 8. Drill (do this monthly and after any role change)

```powershell
anvil
# new terminal
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
forge script script/VerifyDeployment.s.sol --rpc-url http://127.0.0.1:8545
forge script script/PauseDrill.s.sol --rpc-url http://127.0.0.1:8545
```

`PauseDrill` opens positions, moves the WETH secondary feed 25% (deviation detected, borrow blocked), freezes
WETH and pauses USDC borrowing as the guardian, then proves supply/borrow are blocked while repay, a liquidation
and a debt-free withdrawal still work. It prints the time each phase took. The same drill runs in CI
(`test/unit/PauseDrill.t.sol`) and in `npm run e2e:local`.

## 9. After the incident

Within 72 hours publish a post-mortem: timeline (alert → acknowledge → freeze → fix → unfreeze), root cause,
user impact in USD, what changed (code, parameters, monitoring), and whether this runbook needs a new section.

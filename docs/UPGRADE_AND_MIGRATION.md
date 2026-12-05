# Upgrades and migration

AagesLend's contracts are **not upgradeable**. There is no proxy, no `delegatecall`, and no admin function that
changes code. This is deliberate: an upgradeable lending pool is one compromised key (or one bad upgrade) away
from losing every deposit, and the timelock would be the only thing standing between users and that key.

What *can* change, and how:

| What | How | Delay |
| --- | --- | --- |
| Risk parameters, caps, rate models | `PoolConfigurator` via the timelock, bounded per call and per day | 48 h |
| Price feeds (primary, secondary, sequencer) | `ChainlinkOracle.setFeed / setSecondaryFeed / setSequencerFeed` via the timelock | 48 h |
| The oracle contract itself | `PoolConfigurator.setOracle(newOracle)` via the timelock | 48 h |
| Role holders (Safes, guardian) | `grantRole` / `revokeRole` via the timelock; the timelock's own delay via `updateDelay` (self-call) | 48 h |
| `LendingPool`, `ALToken`, `PoolConfigurator` code | A new deployment and a user-driven migration (below) | n/a |

`LendingPool.configurator` is immutable, so the configurator can't be swapped for a contract without the bounds.
A new configurator means a new pool.

## Migrating to a new pool version (v1 → v2)

The pattern used by Compound v2 → v3 and Aave v2 → v3: run both versions side by side, wind v1 down with the
controls it already has, and let users move with a one-transaction helper.

### Phase 1: deploy and verify v2 (week 0)

1. Deploy v2 with `script/Deploy.s.sol` (new addresses file), roles handed to the same Safes.
2. Run `script/VerifyDeployment.s.sol` against it, run the pause drill on a fork, publish the addresses and the
   audit report for the diff.
3. Point the frontend and indexer at both deployments (`frontend/src/contracts/deployments.ts` holds one entry
   per chain; add a `version` field and show a "Migrate" banner for v1 positions).

### Phase 2: stop growth on v1 (week 1)

Through the v1 timelock (48 h):

* Lower v1 supply and borrow caps to the current totals (`setAssetConfig` within the per-day bounds, or have the
  guardian do it instantly with `guardianReduceRisk`, since lowering caps is a risk reduction).
* Then freeze v1 markets (`guardianFreezeAll`). Users can still repay, withdraw, and be liquidated, so v1 stays
  solvent while it drains. Nothing ever forces a user out.

### Phase 3: move positions (weeks 1-8)

A migrator contract (deployed with v2, no privileges in either pool) moves a position in one transaction using a
v2 flash loan:

1. Flash-borrow the user's v1 debt from v2.
2. Repay the user's v1 debt (`repay(asset, amount, user)` works on behalf of anyone).
3. Pull the user's v1 alTokens (the user approves the migrator first) and withdraw the underlying from v1.
4. Supply the underlying to v2 on behalf of the user and enable it as collateral.
5. Borrow on v2 *for the user*, which requires a credit-delegation hook in v2 (`borrowOnBehalfOf` with a signed
   permit), and repay the flash loan.

Step 5 is the only v2 feature migration needs that v1 lacks; add it before deploying v2. Users with no debt need
none of this: they withdraw from v1 (still open while frozen) and supply to v2.

### Phase 4: wind down v1 (after ~3 months)

* Keep the keeper running on v1 until total debt is zero.
* Withdraw remaining v1 reserves to the treasury through the timelock; leave `coverDeficit` available.
* Keep the v1 frontend read-only page and indexer for at least a year so late users can still withdraw. v1 can
  never be shut off by an admin, which is the point.

## Storage and data

* `ALToken` shares and the exchange rate are per-pool; v2 shares are not interchangeable with v1 shares.
* The indexer is keyed by contract address, so v1 and v2 history coexist. With `DATABASE_URL` set, run the new
  Ponder version with `ponder start --schema aageslend_v2` and switch the API over once it is in sync
  (zero-downtime reindex).
* `deployments/<chainId>.json` should be archived as `deployments/<chainId>.v1.json` before deploying v2.

## Changing the timelock delay or the Safes

* Delay: schedule `timelock.updateDelay(newDelay)` with target = the timelock itself. Never set it below 24 h on a
  live deployment.
* Rotating a Safe: grant the role to the new Safe first, execute, verify with `VerifyDeployment`
  (`EXPECTED_PROPOSER`, `EXPECTED_GUARDIAN`), then revoke the old one in a second call. Never revoke first.

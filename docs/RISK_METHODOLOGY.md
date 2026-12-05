# Risk methodology

How AagesLend's market parameters are chosen, what each one protects against, and how they may change. The
reviewed values live in one place, `script/config/RiskConfig.sol`; `Deploy.s.sol` lists markets from it and
`VerifyDeployment.s.sol` checks a live deployment against it.

> These are testnet parameters set with the same method a production listing would use. A mainnet listing should
> be re-derived from current market data (volatility, on-chain liquidity, oracle quality) and reviewed by a risk
> provider before launch.

## 1. Current parameters

| Market | LTV | Liq. threshold | Liq. bonus | Reserve factor | Supply cap | Borrow cap | Rate model | Max feed deviation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| USDC | 80% | 85% | 5% | 10% | 10,000,000 | 8,000,000 | stable | 1% |
| WETH | 75% | 80% | 5% | 15% | 5,000 | 4,000 | volatile | 3% |
| WBTC | 70% | 75% | 10% | 20% | 200 | 150 | volatile | 3% |

Interest rate models (kinked, annual):

| Model | Base | Slope 1 | Slope 2 | Kink |
| --- | --- | --- | --- | --- |
| stable | 0% | 4% | 60% | 90% |
| volatile | 0% | 7% | 300% | 80% |

Protocol-wide: close factor 50% (100% when HF < 0.95 or the position is dust), dust threshold $100, flash-loan
fee 0.09%, sequencer grace period 1 h, oracle heartbeats from the feed's published heartbeat.

## 2. How each parameter is derived

**Liquidation threshold (LT).** The price drop the collateral can absorb between the last moment a position is
healthy and the moment a liquidator acts must stay inside the gap between LT and 100% minus the bonus. With σ the
daily volatility, *t* the liquidation delay in days (keeper latency plus block-inclusion risk, taken as 1 h for
volatile assets in a stress window) and *k* a confidence multiplier (k = 3), a market is safe when

`1 − LT ≥ k · σ · √t + bonus + slippage`.

ETH at a stressed daily σ of ~8% gives 3·0.08·√(1/24) ≈ 4.9%; plus a 5% bonus and ~5% slippage on a large
liquidation, LT ≤ ~85%. We use 80% for a margin. WBTC (a wrapped asset with bridge/custody risk and thinner
on-chain liquidity on L2) gets 75%. USDC's risk is a depeg rather than volatility; 85% covers a ~10% depeg
together with the 5% bonus.

**LTV.** Set 5 points under LT so a new maximal borrow survives a normal move before becoming liquidatable.

**Liquidation bonus.** Must pay the liquidator's gas plus DEX slippage when selling the seized collateral. 5% for
the deepest markets, 10% for WBTC. The pool also caps the bonus at 20%, and LT × (1 + bonus) must stay below 100%
(checked on-chain), so a liquidation never seizes more value than the collateral has.

**Supply and borrow caps.** Sized so that the whole market could be liquidated through the chain's DEX liquidity
in one day with < 10% slippage. Borrow cap at 80% of supply cap keeps headroom for withdrawals. Caps are the main
defence against an illiquid or manipulated collateral and are the first parameter the guardian lowers.

**Reserve factor.** Share of interest kept as reserves; reserves are the first buffer against bad debt
(`absorbDeficitWithReserves`). Riskier markets keep more.

**Rate model kink.** Stablecoins can run closer to full utilization (90%) because their demand is elastic; volatile
assets use 80% and a steep slope 2 (300%) so a utilization spike forces repayment fast.

**Oracle deviation.** The secondary feed must agree with the primary within 1% (stable) or 3% (volatile) or new
borrows are blocked. The tolerance is above the normal spread between two healthy aggregators and well under the
LTV-to-LT gap (5 points), so a manipulated primary cannot open a position that is immediately insolvent.

**Dust threshold.** Positions worth less than $100 in the liquidated pair may be closed in full, and a liquidation
may not leave debt or backing collateral worth less than $50. Below that size, gas exceeds the bonus and no keeper
would ever clean the position up; it would only accrue bad debt.

## 3. Change control

| Change | Who | Delay | On-chain bound |
| --- | --- | --- | --- |
| Lower LTV / caps, disable borrowing, freeze, pause | Guardian | none | must reduce risk (`GuardianCannotRaise`) |
| LTV or LT | Timelock (risk admin) | 48 h | ≤ 5 points per call, ≤ 10 points per 24 h, both directions |
| Liquidation bonus | Timelock | 48 h | ≤ 2 points per call, ≤ 4 points per 24 h |
| Supply / borrow cap increase | Timelock | 48 h | ≤ +50% per call, ≤ +100% over 24 h; a cap can't be removed |
| Rate model, oracle feeds, new market, reserves | Timelock (admin) | 48 h | validated by the pool and the oracle |
| Unfreeze / unpause | Timelock | 48 h | n/a |

Bounds are enforced in `PoolConfigurator` and covered by `test/unit/Roles.t.sol`. A compromised timelock proposer
still needs 48 h (visible in the monitor) and several days of calls to move a market far.

## 4. Review cadence

* Monthly: recompute σ (30-day and 1-year stressed) and DEX depth per asset; check that LT, bonus and caps still
  satisfy section 2; log the result in the PR that changes `RiskConfig.sol`.
* On any event: a depeg, a feed incident, a chain halt, or a deficit triggers an immediate review.
* Every change to `RiskConfig.sol` must pass `VerifyDeployment` against the live deployment after execution.

## 5. Known limitations

* A single deployer-set primary feed per asset; the secondary only blocks borrows, it does not replace the price.
* No isolation mode or e-mode: every collateral backs every borrow.
* Socialized bad debt: losses are shared by the market's suppliers until reserves or `coverDeficit` restore them.

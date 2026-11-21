# AagesLend Security Review

Scope: `src/LendingPool.sol` (including EIP-3156 flash loans), `src/tokens/ALToken.sol`, `src/vault/ALTokenVault.sol` (ERC-4626), `src/oracle/ChainlinkOracle.sol`, `src/InterestRateModel.sol`, plus the frontend and keeper transaction paths.
Type: internal self-review plus automated testing. **This is not a professional audit.** Do not deploy with real funds.

## 1. Issues in the previous version (v0.1, `AagesLendCore`)

| ID | Severity | Issue | Status |
|---|---|---|---|
| V1-01 | Critical | `addSupportedToken` had no access control. Anyone could list a worthless token as collateral. | Fixed: `listMarket` is `onlyOwner` (Ownable2Step). Test: `test_onlyOwnerCanListMarkets` |
| V1-02 | Critical | `borrow` valued every token at $1 ("1:1 for demonstration"). | Fixed: all limits use Chainlink USD prices. Test: `test_borrow_usesOraclePrice` |
| V1-03 | Critical | Collateral and deposits shared one balance, and `withdraw` had no health check: borrow, then withdraw collateral, drains the pool. Reproduced with a 4-transaction PoC. | Fixed: every withdraw, transfer and collateral toggle is gated by the LTV limit. Test: `test_borrowThenWithdrawCollateralIsBlocked` |
| V1-04 | High | Liquidation was a stub; `LiquidationEngine.liquidate` took the liquidator's tokens and did nothing with them. | Fixed: real liquidation with close factor, bonus and bad-debt handling |
| V1-05 | High | No interest: lenders earned 0%, debt never grew. | Fixed: kinked rate model with per-market borrow index |
| V1-06 | Medium | Manual owner-set oracle with no staleness check. | Fixed: Chainlink with heartbeat, round completeness, bounds and sequencer checks |

## 2. Findings from reviewing the new code (all fixed before deployment)

| ID | Severity | Finding | Fix |
|---|---|---|---|
| R-01 | Medium | **Debt forgiven while the borrower still had funds in the pool.** Bad debt was written off when the borrower had no *collateral-enabled* supply left, so a borrower who kept a deposit with collateral turned off would keep it and lose their debt. | Write-off now requires zero supply in every market. Test: `test_badDebt_notWrittenOffWhileBorrowerHoldsNonCollateralSupply` |
| R-02 | Low | **Collateral griefing via `supply(onBehalfOf)`.** A third party could supply 1 wei on behalf of a victim and auto-enable it as collateral, making the victim's health checks depend on another price feed (a stale feed would then block their borrows and withdrawals). | Auto-enable only when `onBehalfOf == msg.sender`. Test: `test_supply_onBehalfOf` |
| R-03 | Low | **Dust collateral could block cleanup.** If a borrower's remaining collateral was worth less than 1 unit of the debt token, `repaid` rounded to 0 and the liquidation reverted, leaving the bad debt stuck. | Liquidation now allows `repaid == 0` when sweeping all remaining collateral, after which the debt is written off. |
| R-04 | Medium | **`LendingPool` was over the 24 KB contract size limit (EIP-170)** because it deployed each ALToken itself. Unit tests don't enforce the limit, so this only showed up when deploying to a real node (Anvil). It would have made mainnet-style deployment impossible. | ALTokens are now deployed separately and `listMarket` checks they point at this pool, the right asset and decimals, and have no supply. Pool is now 20.2 KB. CI runs `forge build --sizes`. Test: `test_listMarketRejectsMismatchedALToken` |
| R-06 | Medium (off-chain) | **Transactions sent with an exact gas estimate could run out of gas.** The estimate runs against the current block; if the market's interest has already been accrued in that block, the estimate skips accrual's storage writes. When the tx lands in a later block, accrual runs and the `nonReentrant` exit hits `ReentrancySentryOOG`. Found by the Anvil e2e suite (a 1,000 USDC borrow failed on-chain after a clean simulation). | The frontend, keeper and e2e suite now send with the estimate + 25%. |
| R-05 | Info | Invariant testing initially reported accounts with HF < 1 and no price drop. Root cause: the test's assumption was wrong (interest and *rises* in a debt asset's price also lower HF). The invariant was corrected to "no successful borrow or withdraw leaves a user over their LTV limit". | Test fix only |

## 3. Attack vectors considered

| Vector | Mitigation | Tests |
|---|---|---|
| Stale state (acting before interest accrues) | Every state-changing function calls `_accrue(asset)` first. Health checks on other markets use `_simulate`, which applies pending interest in memory. | `test_interestMatchesRateModel`, `testFuzz_debtGrowsAndFullRepayClears` |
| Oracle: stale, zero/negative, incomplete round | `ChainlinkOracle.getPrice` reverts | `ChainlinkOracle.t.sol` |
| Oracle: feed clamped at min/max answer during a crash (LUNA) | Per-feed admin `minPrice`/`maxPrice`; out-of-range reverts instead of pricing | `test_revertsOutsideSanityBounds` |
| L2 sequencer downtime | Chainlink sequencer uptime feed with a 1h grace period after restart; price reads revert while down. Chainlink only publishes this feed on mainnets (Arbitrum One: `0xFdB631F5EE196F0ed6FAa767959853A9F217697D`), so the Arbitrum Sepolia deployment uses a mock that `script/SetSequencerStatus.s.sol` can flip for demos | `test_sequencerDownBlocksPrices`, `test_sequencerGracePeriod`, `test_sequencerDownBlocksBorrow` |
| Rounding | Shares minted and collateral valued round down; shares burned, debt and debt value round up | `testFuzz_supplyWithdrawRoundTripNeverProfits`, `invariant_suppliersClaimsAreBacked` |
| First-depositor inflation (donation) attack | Market cash tracked internally (donations ignored) plus a virtual share and asset | `test_inflationAttackDoesNotWork` |
| Bad debt blocking liquidations | If collateral < repay + bonus, liquidator takes all of it and repays less; leftover debt is written off against reserves, then suppliers | `test_badDebt_*` |
| Flash loan used to manipulate share prices | `flashLoan` is `nonReentrant`, so the borrower can't supply, withdraw, borrow or liquidate while the cash is out; the fee is added to cash and reserves together, so suppliers' claims and the ALToken share price don't move | `test_flashLoan_cannotReenterPool`, `testFuzz_flashLoan`, `invariant_flashLoanFeesGoToReserves` |
| Flash loan not repaid / bad callback | Principal + fee pulled with `safeTransferFrom` after the callback; the callback must return the EIP-3156 magic value | `test_flashLoan_revertsWithoutRepayment`, `test_flashLoan_revertsOnBadCallbackReturn` |
| ERC-4626 vault inflation (donated ALTokens) | Vault counts only its ALTokens (underlying donations ignored) and uses a decimals offset of 6. A 100k donation against a 50k victim deposit costs the attacker about half the donation and the victim < 0.001% | `test_inflationAttackIsUnprofitable`, `test_underlyingDonationIsIgnored` |
| Self-liquidation | `borrower == msg.sender` reverts | `test_cannotSelfLiquidate` |
| Moving collateral out via ALToken transfer | `transfer`/`transferFrom` call `pool.validateTransfer`, which enforces the LTV limit | `test_transferOfCollateralBlockedIfItBreaksLimit`, `test_transferFromAlsoChecked` |
| Reentrancy | `nonReentrant` on every external state-changing function; checks before transfers out | — |
| Admin key | `Ownable2Step`; pause never blocks repay or liquidate; config bounds (bonus ≤ 20%, reserve factor ≤ 50%, threshold × (1 + bonus) < 100%) | `test_configValidation`, `test_repay_worksWhilePaused`, `test_liquidationWorksWhilePaused` |
| Unbounded loops | At most 10 markets | `test_cannotListTwiceOrPastMax` |

## 4. Invariants (stateful fuzzing, 256 runs × 64 calls)

1. The pool's token balance is always ≥ its tracked cash.
2. Users' scaled debt adds up exactly to each market's total scaled debt.
3. Users' claims never exceed `cash + debt − reserves`, and reserves never exceed `cash + debt`.
4. No successful borrow or withdraw leaves a user over their LTV limit.
5. The ALToken share price never decreases unless bad debt was written off.
6. A flash loan changes reserves by exactly its fee.

## 5. Known limitations (accepted for a portfolio protocol)

- Admin is a single EOA. Production would use a multisig plus a timelock.
- Interest is linear between accruals (not compounded per second). The difference is negligible when markets are touched regularly.
- Fee-on-transfer, rebasing and ERC-777 tokens are not supported.
- Liquidators receive ALToken shares, not the underlying, so a liquidation never fails for lack of market cash.
- Prices fall back to reverting, not to a secondary oracle. During an oracle outage, borrow, withdraw (with debt) and liquidate are blocked. Repay still works.
- No isolation mode or e-mode.
- Flash loans can't re-enter the pool (so they can't be used for flash liquidations of this pool). That is the price of keeping share prices safe while cash is out.
- The ERC-4626 vault's first supply auto-enables its ALTokens as collateral in the pool. The vault never borrows, so this has no effect.

## 6. Tooling

- Foundry unit, fuzz (1,000 runs; 5,000 in CI) and invariant tests (256 x 64 calls; 512 x 100 in CI): 114 tests. Coverage on `src/` excluding mocks: 99.8% lines, 96.1% statements, 76.4% branches, 100% functions. CI fails under 95% lines.
- End-to-end on Anvil (`npm run e2e:local`): deploys the protocol, runs the Ponder indexer, a Playwright UI flow and an 11-step protocol suite that checks every UI preview against `getUserAccountData`, pausing, interest accrual, the ERC-4626 vault, and a keeper-bot liquidation after a price drop.
- `forge lint` is clean. The `block-timestamp` lint is disabled on purpose because timestamps are only used for interest, staleness and the faucet.
- Slither 0.11.6 (`slither.config.json`, CI fails on medium or higher): 0 high, 0 medium after triage. Remaining: 26 low (calls in loops over at most 10 listed markets, benign reentrancy/event ordering around trusted ALToken calls).

### Slither triage

| Detector | Where | Verdict |
|---|---|---|
| `arbitrary-send-erc20` (high) | `flashLoan` pulls `amount + fee` from `receiver` | By design (EIP-3156). The receiver approves the pool inside its own callback. A receiver that doesn't check `initiator` could be made to pay fees by anyone; that's the standard EIP-3156 receiver requirement. Suppressed inline. |
| `reentrancy-no-eth` (medium) | `liquidate` writes off bad debt after `ALToken.seize` | The call is to the market's own ALToken (no hooks), and `liquidate` is `nonReentrant`. Suppressed inline. |
| `uninitialized-local` (medium) | `SeizeVars memory v` in `_computeSeize` | Every field is assigned before use; the struct only exists to avoid stack-too-deep. Suppressed inline. |
| `unused-return` (medium) | `latestRoundData` fields; vault ignoring `supply`/`withdraw` returns | Deprecated round fields are intentionally unused (staleness uses `updatedAt`). The vault values its whole ALToken balance, and `withdraw` returns exactly `assets` or reverts. Suppressed inline. |
| `incorrect-equality` (medium, 12) | `== 0` checks, `lastAccrual == block.timestamp` | None compares a balance an attacker can move to a target value, except `firstSupply` (balance == 0), where the worst case is that a donated share stops collateral from being auto-enabled; the user can enable it manually. Excluded in the config. |
| `missing-zero-check` (low) | `ALToken` constructor | Fixed: constructor now rejects zero addresses (`test_alTokenRejectsZeroAddresses`). |

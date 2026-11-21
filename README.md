# AagesLend

[![CI](https://github.com/0xAnandDev/AagesLend/actions/workflows/main.yml/badge.svg)](https://github.com/0xAnandDev/AagesLend/actions/workflows/main.yml)
![Line coverage](https://img.shields.io/badge/line%20coverage-99.8%25-brightgreen)
![Tests](https://img.shields.io/badge/forge%20tests-114%20passing-brightgreen)
![Solidity](https://img.shields.io/badge/solidity-0.8.24-363636)
![Network](https://img.shields.io/badge/network-Arbitrum%20Sepolia-28A0F0)

An over-collateralized lending protocol in the style of Aave and Compound, built small enough to read in an afternoon and tested hard enough to trust on a testnet. Supply assets to earn interest, borrow against them, and let a keeper bot liquidate positions that go under water.

**Live demo:** _<!-- VERCEL_URL -->not deployed yet_ · **Network:** Arbitrum Sepolia · **Contracts:** [addresses below](#deployed-addresses)

<!-- DEMO_GIF: record a 30-60s capture (faucet -> supply -> borrow -> price drop -> keeper liquidates) and replace the line below -->
![Dashboard](docs/screenshots/dashboard.png)

> Testnet only, mock tokens, not audited. See [docs/security-review.md](docs/security-review.md).

## What's in here

| Part | Stack | Where |
|---|---|---|
| Contracts | Solidity 0.8.24, OpenZeppelin 5, Foundry | [`src/`](src), [`test/`](test), [`script/`](script) |
| Frontend | React 18, Vite, TypeScript, wagmi v2, viem, RainbowKit, TanStack Query | [`frontend/`](frontend) |
| Indexer | Ponder (PGlite locally, Postgres in prod), Hono REST + GraphQL | [`indexer/`](indexer) |
| Keeper bot | Node + viem, gas-aware liquidations | [`keeper/`](keeper) |
| CI | Forge fmt/build/test/coverage, Slither, ESLint, typecheck, unit tests | [`.github/workflows/main.yml`](.github/workflows/main.yml) |

Highlights:

- **One pool, receipt tokens.** Each market mints an ERC-20 `ALToken` (cToken-style shares) whose value grows with interest. Transfers are health-checked, so you can't move collateral out from under a loan.
- **Real risk engine.** Chainlink prices with staleness, round, min/max-answer and L2 sequencer-uptime checks; per-asset LTV, liquidation threshold, bonus, reserve factor and caps; kinked interest rate curve.
- **Liquidations with bad-debt handling.** 50% close factor (100% below HF 0.95), bonus to the liquidator, leftover debt written off against reserves first.
- **EIP-3156 flash loans** (0.09% fee to reserves) and an **ERC-4626 vault** per market for aggregators.
- **Tested like it matters.** 114 Foundry tests (unit, fuzz, 6 stateful invariants), 99.8% line coverage, plus an end-to-end suite on Anvil that checks the UI's pre-sign math against the chain and runs the keeper bot.

## Architecture

```mermaid
flowchart LR
    subgraph User
        W[Wallet<br/>RainbowKit]
    end
    subgraph Frontend[frontend - React + wagmi/viem]
        UI[Dashboard / Faucet / Activity]
        M[lib/math.ts<br/>HF preview]
    end
    subgraph Chain[Arbitrum Sepolia]
        P[LendingPool]
        AL[ALToken x3<br/>receipt shares]
        V[ALTokenVault x3<br/>ERC-4626]
        O[ChainlinkOracle]
        IRM[InterestRateModel x2]
        F[Chainlink feeds +<br/>sequencer uptime feed]
        T[Mock USDC / WETH / WBTC<br/>with faucet]
    end
    subgraph Offchain
        I[Ponder indexer<br/>REST + GraphQL]
        K[Keeper bot]
    end

    W --> UI
    UI -- simulate, write --> P
    UI -- reads getAllMarkets / getUserAccountData --> P
    UI -- activity --> I
    UI -. fallback: getLogs .-> P
    P --> AL
    P --> O --> F
    P --> IRM
    V -- supply / withdraw --> P
    P -- events --> I
    I -- borrower list --> K
    K -- getUserAccountData, liquidate --> P
    T --> P
```

Contract layout:

| Contract | Size | Role |
|---|---|---|
| `LendingPool` | 21,219 B (limit 24,576) | Markets, supply/withdraw/borrow/repay, collateral, liquidation, flash loans, views |
| `ALToken` | 2,771 B | Receipt token per market; only the pool mints/burns/seizes; transfers health-checked |
| `ALTokenVault` | 6,838 B | ERC-4626 wrapper over one market (deposit = supply to pool) |
| `ChainlinkOracle` | 3,021 B | USD prices (1e18) with heartbeat, bounds and sequencer checks |
| `InterestRateModel` | 1,229 B | Kinked borrow-rate curve |

`LendingPool` deploys nothing itself: ALTokens are deployed separately and validated in `listMarket`, which keeps the pool comfortably under the EIP-170 limit.

## Risk parameters

| Market | LTV | Liquidation threshold | Liquidation bonus | Reserve factor | Supply cap | Borrow cap | Rate model |
|---|---|---|---|---|---|---|---|
| USDC (6 dec) | 80% | 85% | 5% | 10% | 10,000,000 | 8,000,000 | Stable |
| WETH (18 dec) | 75% | 80% | 5% | 15% | 5,000 | 4,000 | Volatile |
| WBTC (8 dec) | 70% | 75% | 10% | 20% | 200 | 150 | Volatile |

| Rate model | Base | Slope 1 (rate at kink) | Kink (optimal utilization) | Slope 2 (added from kink to 100%) |
|---|---|---|---|---|
| Stable | 0% | 4% | 90% | 60% |
| Volatile | 0% | 7% | 80% | 300% |

Protocol constants: close factor 50% (100% when HF < 0.95), max 10 markets, max bonus 20%, max reserve factor 50%, flash loan fee 0.09%, sequencer grace period 1 hour. Config validation rejects any market where `threshold × (1 + bonus) ≥ 100%`, since liquidating it would lower the health factor.

## Formulas

All USD values are 1e18-scaled. Prices come from Chainlink and are normalized to 1e18.

**Health factor**

$$HF = \frac{\sum_{i \in collateral} value_i \times liquidationThreshold_i}{\sum_j debtValue_j}$$

An account can be liquidated when HF < 1. Borrows, withdrawals, collateral toggles and ALToken transfers must keep debt within the stricter **borrow limit** $\sum value_i \times LTV_i$, so no action can take you straight to the edge of liquidation.

**Interest rate** (utilization $U = \frac{debt}{cash + debt - reserves}$)

$$borrowRate = \begin{cases} base + slope_1 \cdot \frac{U}{U_{opt}} & U \le U_{opt} \\ base + slope_1 + slope_2 \cdot \frac{U - U_{opt}}{1 - U_{opt}} & U > U_{opt} \end{cases}$$

$$supplyRate = borrowRate \times U \times (1 - reserveFactor)$$

Debt is tracked as scaled balances against a per-market `borrowIndex` that grows linearly between accruals: $index_{t} = index_{t-1} \times (1 + rate_{perSecond} \times \Delta t)$. Every state-changing call accrues first; views simulate pending interest.

**Liquidation**

$$collateralSeized = \frac{repay \times price_{debt}}{price_{collateral}} \times (1 + bonus)$$

If the borrower's collateral can't cover that, the liquidator takes all of it and repays proportionally less. If the borrower is left with debt and no supply anywhere, the debt is written off: reserves absorb it first, then suppliers.

**Rounding** always favors the protocol: shares minted and collateral valued round down; shares burned, debt and debt value round up. The frontend preview (`frontend/src/lib/math.ts`) uses the same rounding, and the Anvil e2e suite checks it against `getUserAccountData` after every action.

## Threat model and known limitations

The full write-up with test references is in [docs/security-review.md](docs/security-review.md). In short:

| Threat | Mitigation |
|---|---|
| Stale, zero, incomplete or clamped oracle prices | Heartbeat per feed, `answer > 0`, round completeness, admin min/max bounds; reads revert instead of mispricing |
| L2 sequencer downtime | Chainlink sequencer uptime feed with a 1-hour grace period after restart |
| First-depositor share inflation | Internal cash accounting (donations ignored) + virtual share/asset; ERC-4626 vault adds a 1e6 decimals offset |
| Borrow-then-withdraw drain | Every withdraw, transfer and collateral toggle is checked against the borrow limit |
| Self-liquidation, bad debt stuck | Self-liquidation reverts; dust collateral can be swept and the rest written off |
| Flash-loan share price games | `flashLoan` is non-reentrant and its fee goes to cash and reserves together |
| Reentrancy | `nonReentrant` on every external state-changing function |
| Admin key | `Ownable2Step`; pausing never blocks repay or liquidate; config bounds enforced on-chain |

Known limitations, accepted for a portfolio protocol:

- **Testnet sequencer feed is a mock.** Chainlink only publishes the L2 sequencer uptime feed on mainnets (Arbitrum One: `0xFdB631F5EE196F0ed6FAa767959853A9F217697D`). On Arbitrum Sepolia the deploy script deploys a mock, which `script/SetSequencerStatus.s.sol` can flip to demo the outage path. Price feeds are mocks too unless you pass real Chainlink addresses, so prices can be moved for liquidation demos.
- Single-EOA admin (production would use a multisig + timelock).
- Linear interest between accruals; fee-on-transfer and rebasing tokens unsupported; no isolation mode or e-mode.
- Flash loans can't re-enter the pool, so they can't fund flash liquidations of this pool.
- Liquidators receive ALToken shares rather than the underlying.

## Gas

`forge test --gas-report` on the main entry points (median gas, warm storage, three markets listed). Full table and design notes: [docs/gas-optimizations.md](docs/gas-optimizations.md).

| Function | Median gas |
|---|---|
| `supply` | 180,203 |
| `borrow` | 232,268 |
| `repay` | 70,126 |
| `withdraw` | 122,880 |
| `liquidate` | 250,659 |
| `flashLoan` (incl. callback) | 155,526 |
| ERC-4626 `deposit` / `redeem` | 290,307 / 195,132 |

## Tests

| Suite | What it covers |
|---|---|
| `test/unit` | Supply/withdraw, borrow/repay, liquidation and bad debt, oracle, rate model, flash loans, ERC-4626 vault, security regressions, views, deploy script |
| `test/fuzz` | Round trips never profit, debt growth and full repay, liquidation bounds (1,000 runs; 5,000 in CI) |
| `test/invariant` | 6 invariants over random action sequences incl. price moves, time warps, liquidations and flash loans |
| `frontend` vitest | HF preview, max borrow/withdraw, decimals (6/8/18) and rounding |
| `frontend` Playwright | Faucet, supply, borrow, blocked over-borrow, repay MAX through the real UI |
| `frontend` Anvil e2e | Every preview checked against the chain; pause; interest; ERC-4626; price drop; keeper liquidation; activity via indexer and RPC |
| `keeper` node:test | Liquidation planning and gas-aware profit |

```bash
forge test                          # unit + fuzz + invariant
forge coverage --report summary --no-match-coverage "(test|script|mocks)"
forge build --sizes                 # EIP-170 check
npm run e2e:local                   # whole stack on a fresh Anvil (needs Foundry + Playwright Chromium)
```

Coverage on `src/` (excluding mocks):

| File | Lines | Branches | Functions |
|---|---|---|---|
| LendingPool.sol | 100% (320/320) | 72.7% | 100% |
| ALTokenVault.sol | 100% (38/38) | 100% | 100% |
| ChainlinkOracle.sol | 100% (29/29) | 90% | 100% |
| InterestRateModel.sol | 100% (19/19) | 60% | 100% |
| ALToken.sol | 95.7% (22/23) | 100% | 100% |
| **Total** | **99.8% (428/429)** | 76.4% | 100% |

CI fails if line coverage drops under 95% (`scripts/check-coverage.mjs`) and posts this table to the job summary.

## Run it locally

Prereqs: Node 20.12+ (22 recommended), [Foundry](https://book.getfoundry.sh/getting-started/installation) (on Windows use WSL or Git Bash for `anvil`/`forge`).

```bash
npm install                                   # contract deps (OpenZeppelin, forge-std)
(cd frontend && npm install) && (cd indexer && npm install) && (cd keeper && npm install)

anvil                                         # terminal 1
npm run deploy:local && npm run export-abis   # terminal 2: deploy + write ABIs/addresses for every package
(cd indexer && npm run dev)                   # terminal 3: http://localhost:42069
(cd keeper && npm start)                      # terminal 4
(cd frontend && cp .env.example .env.local && npm run dev)   # http://localhost:5173
```

Click **Use Anvil dev account** in the app to connect Anvil account #1 without a browser wallet. The **Faucet & demo** page mints test tokens, moves mock prices and toggles a sequencer outage, so you can push a position under water and watch the keeper liquidate it.

## Deploy to Arbitrum Sepolia

```bash
cp .env.example .env                          # RPC URL + Etherscan API key (one key works for Arbiscan)
cast wallet import deployer --interactive     # key goes into Foundry's encrypted keystore, never into .env
npm run deploy:arbitrum-sepolia               # deploys, seeds liquidity, verifies on Arbiscan
npm run export-abis                           # writes deployments/421614.json addresses into frontend/indexer/keeper
```

Then commit `deployments/421614.json` and `frontend/src/contracts/`, and deploy `frontend/` to Vercel (root directory `frontend`, env vars from `frontend/.env.example`; `vercel.json` handles SPA routing).

## Deployed addresses

Arbitrum Sepolia (chain id 421614). _Fill in after `npm run deploy:arbitrum-sepolia`; all values are in `deployments/421614.json`._

| Contract | Address |
|---|---|
| LendingPool | `TBD` |
| ChainlinkOracle | `TBD` |
| USDC / WETH / WBTC (mock, faucet) | `TBD` / `TBD` / `TBD` |
| alUSDC / alWETH / alWBTC | `TBD` / `TBD` / `TBD` |
| walUSDC / walWETH / walWBTC (ERC-4626) | `TBD` / `TBD` / `TBD` |
| Sequencer uptime feed (mock) | `TBD` |

## Repository layout

```
src/                 contracts (pool, ALToken, ERC-4626 vault, oracle, rate model, mocks)
test/                unit, fuzz and invariant tests
script/              Deploy, SetMockPrice, SetSequencerStatus
scripts/             export-abis.mjs, e2e-local.mjs
deployments/         <chainId>.json written by the deploy script
frontend/            React app (+ vitest, Playwright and Anvil e2e suites)
indexer/             Ponder indexer and API
keeper/              liquidation bot
docs/                security review, gas notes, screenshots
```

## License

MIT

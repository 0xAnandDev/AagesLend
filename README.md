# AagesLend

[![CI](https://github.com/0xAnandDev/AagesLend/actions/workflows/main.yml/badge.svg)](https://github.com/0xAnandDev/AagesLend/actions/workflows/main.yml)
![Line coverage](https://img.shields.io/badge/line%20coverage-99.7%25-brightgreen)
![Tests](https://img.shields.io/badge/forge%20tests-167%20passing-brightgreen)
![Solidity](https://img.shields.io/badge/solidity-0.8.24-363636)
![Network](https://img.shields.io/badge/network-Arbitrum%20Sepolia-28A0F0)

An over-collateralized lending protocol in the style of Aave and Compound, built small enough to read in an afternoon and tested hard enough to trust on a testnet. Supply assets to earn interest, borrow against them, and let a keeper bot liquidate positions that go under water.

**Live demo:** _<!-- VERCEL_URL -->not deployed yet_ · **Network:** Arbitrum Sepolia · **Contracts:** [addresses below](#deployed-addresses)

<!-- DEMO_GIF: record a 30-60s capture (faucet -> supply -> borrow -> price drop -> keeper liquidates) and replace the line below -->
![Dashboard](docs/screenshots/dashboard.png)

> Testnet only, mock tokens, not audited. See [docs/security-review.md](docs/security-review.md), the
> [incident runbook](docs/INCIDENT_RUNBOOK.md), the [risk methodology](docs/RISK_METHODOLOGY.md) and
> [upgrades and migration](docs/UPGRADE_AND_MIGRATION.md).

## What's in here

| Part | Stack | Where |
|---|---|---|
| Contracts | Solidity 0.8.24, OpenZeppelin 5, Foundry | [`src/`](src), [`test/`](test), [`script/`](script) |
| Frontend | React 18, Vite, TypeScript, wagmi v2, viem, RainbowKit, TanStack Query | [`frontend/`](frontend) |
| Indexer | Ponder (PGlite locally, Postgres in prod), Hono REST + GraphQL | [`indexer/`](indexer) |
| Keeper bot | Node + viem, gas-aware liquidations | [`keeper/`](keeper) |
| Monitor | Node + viem: oracle, utilization, top-borrower HF, admin-call alerts to Telegram/Discord, guardian auto-freeze, `/health` | [`monitor/`](monitor) |
| Governance | OpenZeppelin `AccessControl` + `TimelockController` (48 h), guardian role that can only reduce risk | [`src/PoolConfigurator.sol`](src/PoolConfigurator.sol) |
| CI | Forge fmt/build/test/coverage, Halmos, Slither, ESLint, typecheck, unit tests, Anvil e2e | [`.github/workflows/main.yml`](.github/workflows/main.yml) |

Highlights:

- **One pool, receipt tokens.** Each market mints an ERC-20 `ALToken` (cToken-style shares) whose value grows with interest. Transfers are health-checked, so you can't move collateral out from under a loan.
- **Real risk engine.** Chainlink prices with staleness, round, min/max-answer and L2 sequencer-uptime checks; per-asset LTV, liquidation threshold, bonus, reserve factor and caps; kinked interest rate curve.
- **Liquidations with bad-debt handling.** 50% close factor (100% below HF 0.95), bonus to the liquidator, leftover debt written off against reserves first.
- **EIP-3156 flash loans** (0.09% fee to reserves) and an **ERC-4626 vault** per market for aggregators.
- **Governed like a production protocol.** No owner key: a 48 h `TimelockController` holds every admin role, risk changes are bounded per call and per day on-chain (LTV ±5 pts, caps +50%), and a guardian can freeze markets or pause single actions instantly but can never raise risk or unfreeze. Repay, liquidation and debt-free withdrawals can't be paused by anyone.
- **Two price sources.** An optional secondary feed per asset; when it disagrees with Chainlink past a per-asset limit, new borrows stop by themselves.
- **No dust, no hidden losses.** Small positions can be closed in full, liquidations can't leave unliquidatable dust, and uncovered bad debt is recorded per market (`deficit`) until reserves or a top-up restore it.
- **Tested like it matters.** 167 Foundry tests (unit, fuzz, 11 stateful invariants), 5 Halmos symbolic proofs of the governance bounds, 99.7% line coverage, plus an end-to-end suite on Anvil that verifies the deployment against the reviewed config, runs a pause drill, checks the UI's pre-sign math against the chain and runs the keeper bot and monitor.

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
        MON[Monitor<br/>alerts + auto-freeze]
    end
    subgraph Gov[Governance]
        TL[TimelockController<br/>48 h]
        G[Guardian Safe]
        PC[PoolConfigurator<br/>roles + bounds]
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
    TL -- admin / risk calls --> PC
    G -- freeze, pause, lower risk --> PC
    PC -- only caller of admin functions --> P
    MON -- reads, events --> P
    MON -. guardianFreeze .-> PC
    T --> P
```

Contract layout:

| Contract | Size | Role |
|---|---|---|
| `LendingPool` | 17,341 B (limit 24,576, via-IR) | Markets, supply/withdraw/borrow/repay, collateral, liquidation, flash loans, freeze/pause flags, deficit, views |
| `PoolConfigurator` | 6,498 B | The pool's only admin: roles (admin, risk admin, guardian), per-call and per-day parameter bounds |
| `TimelockController` | 5,279 B | OpenZeppelin timelock holding the admin roles (48 h on testnet/mainnet) |
| `ALToken` | 2,852 B | Receipt token per market; only the pool mints/burns/seizes; transfers health-checked |
| `ALTokenVault` | 5,982 B | ERC-4626 wrapper over one market (deposit = supply to pool) |
| `ChainlinkOracle` | 4,420 B | USD prices (1e18) with heartbeat, bounds and sequencer checks; optional secondary feed and deviation check |
| `InterestRateModel` | 1,085 B | Kinked borrow-rate curve |

`LendingPool` deploys nothing itself: ALTokens are deployed separately and validated in `listMarket`, and all role and bounds logic lives in `PoolConfigurator`. The default profile compiles with via-IR; CI fails if any contract exceeds EIP-170 (`forge build --sizes`).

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

How these were chosen and how they may change: [docs/RISK_METHODOLOGY.md](docs/RISK_METHODOLOGY.md). The reviewed values live in `script/config/RiskConfig.sol`, and `script/VerifyDeployment.s.sol` checks a live deployment against them.

Protocol constants: close factor 50% (100% when HF < 0.95 or the position is under the $100 dust threshold), max 10 markets, max bonus 20%, max reserve factor 50%, flash loan fee 0.09%, sequencer grace period 1 hour. Config validation rejects any market where `threshold × (1 + bonus) ≥ 100%`, since liquidating it would lower the health factor.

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
| Admin key | No owner: 48 h timelock holds admin roles; per-call and per-day parameter bounds; guardian can only reduce risk; repay and liquidate can't be paused |
| Oracle manipulation / bad feed | Optional secondary feed; borrows stop when sources diverge past 1-3%; monitor auto-freezes |

Known limitations, accepted for a portfolio protocol:

- **Testnet sequencer feed is a mock.** Chainlink only publishes the L2 sequencer uptime feed on mainnets (Arbitrum One: `0xFdB631F5EE196F0ed6FAa767959853A9F217697D`). On Arbitrum Sepolia the deploy script deploys a mock, which `script/SetSequencerStatus.s.sol` can flip to demo the outage path. Price feeds are mocks too unless you pass real Chainlink addresses, so prices can be moved for liquidation demos.
- On testnet the deployer can be guardian and timelock proposer; production uses Safes (see the manual steps in [docs/INCIDENT_RUNBOOK.md](docs/INCIDENT_RUNBOOK.md)).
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
| `test/unit` (new) | Roles and timelock, parameter bounds, market flags, oracle deviation, dust and deficit, pause drill |
| `test/invariant` | 11 invariants over random action sequences incl. price moves, time warps, liquidations, flash loans and freezes (a frozen market's debt never grows) |
| `test/symbolic` | 5 Halmos proofs: parameter steps and daily budgets, cap increases, the guardian can only add flags or lower risk |
| `test/fork` | Real Chainlink feeds respond, are fresh, and agree with each other (needs `FORK_RPC_URL`) |
| `frontend` vitest | HF preview, max borrow/withdraw, decimals (6/8/18) and rounding |
| `frontend` Playwright | Faucet, supply, borrow, blocked over-borrow, repay MAX through the real UI |
| `frontend` Anvil e2e | Every preview checked against the chain; pause; interest; ERC-4626; price drop; keeper liquidation; activity via indexer and RPC |
| `keeper` node:test | Liquidation planning and gas-aware profit |
| `monitor` node:test | Every alert rule, auto-freeze decisions, `/health`, Telegram/Discord delivery with mocked webhooks |

```bash
forge test                          # unit + fuzz + invariant
forge coverage --report summary --no-match-coverage "(test|script|mocks)"
forge build --sizes                 # EIP-170 check
npm run e2e:local                   # whole stack on a fresh Anvil (needs Foundry + Playwright Chromium)
FOUNDRY_PROFILE=fast halmos --contract ConfiguratorBoundsSpec   # symbolic proofs (pip install halmos)
```

Coverage on `src/` (excluding mocks):

| File | Lines | Branches | Functions |
|---|---|---|---|
| LendingPool.sol | 99.7% (387/388) | 81.6% | 100% |
| PoolConfigurator.sol | 100% (82/82) | 100% | 100% |
| ChainlinkOracle.sol | 100% (64/64) | 90.9% | 100% |
| ALTokenVault.sol | 100% (36/36) | 100% | 100% |
| InterestRateModel.sol | 100% (19/19) | 60% | 100% |
| ALToken.sol | 95.7% (22/23) | 100% | 100% |
| **Total** | **99.7% (610/612)** | 85.4% | 100% |

CI fails if line coverage drops under 95% (`scripts/check-coverage.mjs`) and posts this table to the job summary.

## Run it locally

Prereqs: Node 20.12+ (22 recommended), [Foundry](https://book.getfoundry.sh/getting-started/installation) (on Windows use WSL or Git Bash for `anvil`/`forge`).

```bash
npm install                                   # contract deps (OpenZeppelin, forge-std)
(cd frontend && npm install) && (cd indexer && npm install) && (cd keeper && npm install) && (cd monitor && npm install)

anvil                                         # terminal 1
npm run deploy:local && npm run export-abis   # terminal 2: deploy + write ABIs/addresses for every package
(cd indexer && npm run dev)                   # terminal 3: http://localhost:42069
(cd keeper && npm start)                      # terminal 4
(cd monitor && npm start)                     # terminal 5 (optional): alerts + /health on :8787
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
test/                unit, fuzz, invariant, fork and symbolic (Halmos) tests
script/              Deploy, VerifyDeployment, PauseDrill, SetMockPrice, SetSequencerStatus; config/RiskConfig.sol
scripts/             export-abis.mjs, e2e-local.mjs
deployments/         <chainId>.json written by the deploy script
frontend/            React app (+ vitest, Playwright and Anvil e2e suites)
indexer/             Ponder indexer and API
keeper/              liquidation bot
monitor/             risk monitor: alerts (Telegram/Discord), guardian auto-freeze, /health
docs/                security review, incident runbook, risk methodology, upgrades/migration, gas notes
```

## License

MIT

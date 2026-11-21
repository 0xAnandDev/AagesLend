# PR: Rebuild AagesLend as a working, tested lending protocol

**Title:** `Rebuild AagesLend: Foundry lending pool, flash loans, ERC-4626 vaults, wagmi frontend, Ponder indexer and keeper bot`

## Summary

Replaces the previous demo (stubbed liquidations, $1-for-everything pricing, unprotected admin functions, random frontend data) with a working over-collateralized lending protocol and the off-chain pieces around it.

**Contracts (Foundry, Solidity 0.8.24, OpenZeppelin 5)**
- `LendingPool`: supply, withdraw, borrow, repay, collateral toggles, liquidation with close factor, bonus and bad-debt write-off, EIP-3156 flash loans (0.09% fee to reserves), pause that never blocks repay or liquidate. 21,219 B (EIP-170 margin 3,357 B).
- `ALToken` receipt shares per market with health-checked transfers; `ALTokenVault` ERC-4626 wrapper per market.
- `ChainlinkOracle` with heartbeat, round, min/max bounds and L2 sequencer-uptime checks; kinked `InterestRateModel`.
- Deploy script for Anvil and Arbitrum Sepolia (mock feeds and sequencer feed on testnet), `export-abis` that wires addresses into every package and takes the real L2 start block from the broadcast receipts.

**Off-chain**
- Frontend: React + Vite + TypeScript, wagmi v2, viem, RainbowKit. Pre-sign health-factor preview using the contract's rounding, simulate → estimate (+25% gas) → write → receipt flow, custom-error decoding including oracle errors, faucet and demo controls, activity from the indexer with an RPC fallback. Vercel-ready (`frontend/vercel.json`).
- Indexer: Ponder with REST + GraphQL; activity, borrower list and per-block market rate snapshots.
- Keeper: viem bot that finds underwater borrowers, plans the liquidation, simulates it and only sends it if the bonus minus gas clears `MIN_PROFIT_USD`.

## Testing

| Check | Result |
|---|---|
| `forge test` (CI profile: 5,000 fuzz runs, 512 x 100 invariant) | 114 passed, 0 failed |
| `forge coverage` (src/, excl. mocks) | 99.8% lines, 96.1% statements, 76.4% branches, 100% functions |
| `forge build --sizes` | All contracts under 24,576 B |
| `forge fmt --check`, `forge lint` | Clean |
| Slither 0.11.6 | 0 high, 0 medium (triage in `docs/security-review.md`) |
| Frontend `lint`, `typecheck`, `test` (vitest), `build` | Clean, 14 tests passed |
| Indexer `typecheck` | Clean |
| Keeper `typecheck`, `test` | Clean, 6 tests passed |
| `npm run e2e:local` (fresh Anvil, deploy, indexer, Playwright, protocol suite, keeper) | Playwright 1/1, protocol suite 11/11 |

The e2e suite found one real bug that unit tests couldn't: transactions sent with an exact gas estimate ran out of gas when interest accrued between estimate and inclusion (`ReentrancySentryOOG`). Fixed with 25% headroom in the app and keeper (R-06 in the security review).

## Security

See `docs/security-review.md`: previous-version issues (V1-01..06), findings from reviewing this code (R-01..06), attack vectors with test references, invariants, Slither triage and known limitations. Not audited; testnet only.

## Before merging

- [ ] CI green on this branch (contracts, Slither, frontend, indexer, keeper, e2e)
- [ ] Deployed to Arbitrum Sepolia and verified on Arbiscan; `deployments/421614.json` and `frontend/src/contracts/` committed
- [ ] README addresses table, Vercel URL and demo GIF filled in

## Screenshots

Dashboard, borrow modal with HF preview, blocked over-borrow, faucet and demo controls, activity feed: see `docs/screenshots/`.

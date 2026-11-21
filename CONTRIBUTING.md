# Contributing

1. Fork, then branch from `main`.
2. Contracts: `forge fmt`, `forge build --sizes` (LendingPool must stay under 24,576 bytes) and `forge test`. New behavior needs a unit test; new state should get an invariant.
3. Frontend: `npm run typecheck`, `npm run lint`, `npm test` in `frontend/`.
4. Indexer and keeper: `npm run typecheck` (and `npm test` in `keeper/`).
5. If you touch user flows, run `npm run e2e:local` from the repo root (needs Foundry and Playwright's Chromium).
6. Open a PR describing what changed and how you tested it. CI must be green.

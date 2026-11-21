# Gas and contract size

Numbers from `forge test --gas-report --match-path "test/unit/*"` (Solidity 0.8.24, optimizer 200 runs, Cancun), with three markets listed (USDC 6 decimals, WETH 18, WBTC 8). CI prints the same report in the job summary on every push.

## Contract sizes (EIP-170 limit 24,576 bytes)

| Contract | Runtime size | Margin |
|---|---|---|
| LendingPool | 21,219 B | 3,357 B |
| ALTokenVault (ERC-4626) | 6,838 B | 17,738 B |
| ChainlinkOracle | 3,021 B | 21,555 B |
| ALToken | 2,771 B | 21,805 B |
| InterestRateModel | 1,229 B | 23,347 B |

`LendingPool` was 24,913 B (over the limit) when it deployed its own ALTokens. Moving ALToken deployment out of the pool (it now only validates a pre-deployed token in `listMarket`) took it to 20,217 B. EIP-3156 flash loans added 1,002 B. CI runs `forge build --sizes`, which fails if any contract crosses the limit.

## Gas per action (LendingPool)

| Function | Median | Max | Notes |
|---|---|---|---|
| `supply` | 180,203 | 180,380 | First supply also mints ALToken shares and enables collateral |
| `withdraw` | 122,880 | 207,618 | Max path runs a full health check across markets |
| `borrow` | 232,268 | 232,952 | Includes the cross-market health check (3 oracle reads) |
| `repay` | 70,126 | 117,555 | No health check needed |
| `setCollateral` | 131,531 | 154,692 | Disabling runs a health check |
| `liquidate` | 250,659 | 257,083 | Accrues two markets, prices both, seizes shares |
| `flashLoan` | 155,526 | 169,644 | Includes the receiver's callback |
| `accrueInterest` | 77,736 | 77,736 | |
| `getUserAccountData` (view) | 125,212 | 125,212 | Off-chain read; 3 markets |
| `getAllMarkets` (view) | 182,971 | 182,971 | One call powers the whole markets table |

ERC-4626 vault: `deposit` median 290,307 (vault mint + pool supply), `redeem` median 195,132.

## Design notes

- **Scaled debt + one index per market.** Borrowers store `scaledDebt`; debt is `scaled × borrowIndex`. Accrual is O(1) per market regardless of the number of borrowers.
- **Accrue only the markets a call touches.** Health checks across other markets use `_simulate`, an in-memory copy with pending interest applied, instead of writing every market's storage.
- **Skip accrual within a block.** `_accrue` returns early when `lastAccrual == block.timestamp`, so a second action in the same block pays no accrual writes. (This is also why an exact gas estimate can be too low when the next action lands in a later block; the app and keeper add 25% headroom.)
- **Bounded loops.** At most 10 markets (`MAX_ASSETS`), and the account loop skips markets where the user has neither collateral shares nor debt before doing any price read.
- **Packed market header.** `listed`, `decimals`, `lastAccrual` (uint40), the ALToken and the rate model share slots; the four bps parameters in `AssetConfig` are `uint16` and pack into one slot with `borrowEnabled`.
- **Immutables** for the ALToken's pool/underlying/decimals and every rate model parameter: no storage reads on the hot path.
- **Custom errors** instead of revert strings everywhere.
- **Views built for the frontend.** `getAllMarkets` and `getUserAccountData` return everything a page needs in one RPC call each, so the UI doesn't fan out dozens of reads.

## What I deliberately didn't do

- No assembly or unchecked math in accounting paths: the risk isn't worth a few hundred gas in a lending protocol.
- No per-second compounding: linear accrual between touches is what Compound v2 does and the difference is negligible for markets that are touched regularly.
- No bitmap of a user's active markets (Aave v3 style). With at most 10 markets, the plain loop is cheaper to audit, and it already skips empty markets early.

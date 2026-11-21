import { index, onchainTable } from "ponder";

/** One row per pool event, newest first in the API. */
export const activity = onchainTable(
  "activity",
  (t) => ({
    id: t.text().primaryKey(), // `${txHash}-${logIndex}`
    chainId: t.integer().notNull(),
    kind: t.text().notNull(), // supply | withdraw | borrow | repay | liquidation | collateral | badDebt | flashLoan
    user: t.hex().notNull(),
    asset: t.hex().notNull(),
    amount: t.bigint().notNull(),
    counterparty: t.hex(), // liquidator, flash loan receiver, or payer/caller when different from user
    txHash: t.hex().notNull(),
    blockNumber: t.bigint().notNull(),
    timestamp: t.bigint().notNull(),
  }),
  (table) => ({
    userIdx: index().on(table.user),
    timeIdx: index().on(table.timestamp),
  }),
);

/** Every address that has ever borrowed: the keeper's watch list. */
export const borrower = onchainTable("borrower", (t) => ({
  address: t.hex().primaryKey(),
  firstBorrowBlock: t.bigint().notNull(),
  lastActivity: t.bigint().notNull(),
  borrowCount: t.integer().notNull(),
  liquidationCount: t.integer().notNull(),
}));

/**
 * Market state at the end of every block in which the market accrued interest: rates, utilization and index.
 * Read from LendingPool.getMarket at that block, so it is exactly what the contract reported.
 */
export const marketSnapshot = onchainTable(
  "market_snapshot",
  (t) => ({
    id: t.text().primaryKey(), // `${asset}-${blockNumber}`
    chainId: t.integer().notNull(),
    asset: t.hex().notNull(),
    blockNumber: t.bigint().notNull(),
    timestamp: t.bigint().notNull(),
    utilization: t.bigint().notNull(), // 1e18 = 100%
    borrowRate: t.bigint().notNull(), // annual, 1e18 = 100%
    supplyRate: t.bigint().notNull(), // annual, 1e18 = 100%
    borrowIndex: t.bigint().notNull(),
    totalSupplied: t.bigint().notNull(),
    totalDebt: t.bigint().notNull(),
    reserves: t.bigint().notNull(),
  }),
  (table) => ({
    assetTimeIdx: index().on(table.asset, table.timestamp),
  }),
);

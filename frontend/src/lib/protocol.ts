import type { Abi, Address } from "viem";
import { aLTokenAbi, chainlinkOracleAbi, mockERC20Abi } from "../contracts/abis";
import { deployments } from "../contracts/deployments";

export type Deployment = {
  chainId: number;
  LendingPool: Address;
  PoolConfigurator?: Address;
  TimelockController?: Address;
  Guardian?: Address;
  TimelockProposer?: Address;
  timelockDelay?: number;
  ChainlinkOracle: Address;
  USDC: Address;
  WETH: Address;
  WBTC: Address;
  alUSDC: Address;
  alWETH: Address;
  alWBTC: Address;
  USDC_USD_FEED: Address;
  ETH_USD_FEED: Address;
  BTC_USD_FEED: Address;
  USDC_USD_FEED_2?: Address;
  ETH_USD_FEED_2?: Address;
  BTC_USD_FEED_2?: Address;
  SEQUENCER_UPTIME_FEED: Address;
  mockFeeds: boolean;
  startBlock: number;
};

export type TokenInfo = {
  symbol: "USDC" | "WETH" | "WBTC";
  name: string;
  address: Address;
  feed: Address;
  color: string;
};

export function getDeployment(chainId: number | undefined): Deployment | undefined {
  if (chainId === undefined) return undefined;
  return (deployments as unknown as Record<string, Deployment>)[String(chainId)];
}

export function tokensFor(d: Deployment): TokenInfo[] {
  return [
    { symbol: "USDC", name: "USD Coin", address: d.USDC, feed: d.USDC_USD_FEED, color: "#2775CA" },
    { symbol: "WETH", name: "Wrapped Ether", address: d.WETH, feed: d.ETH_USD_FEED, color: "#8C8CF7" },
    { symbol: "WBTC", name: "Wrapped Bitcoin", address: d.WBTC, feed: d.BTC_USD_FEED, color: "#F7931A" },
  ];
}

export function explorerTx(chainId: number, hash: string): string | undefined {
  if (chainId === 421614) return `https://sepolia.arbiscan.io/tx/${hash}`;
  return undefined;
}

export function explorerAddress(chainId: number, address: string): string | undefined {
  if (chainId === 421614) return `https://sepolia.arbiscan.io/address/${address}`;
  return undefined;
}

/**
 * Custom errors of the contracts the pool calls into. The oracle's errors (stale price, sequencer down) and token
 * errors bubble up through the pool unchanged, so they're added to every simulation's ABI for decoding.
 */
export const errorAbi = [...chainlinkOracleAbi, ...mockERC20Abi, ...aLTokenAbi].filter(
  (item) => item.type === "error",
) as Abi;

/** Friendly text for the protocol's custom errors. */
export const ERROR_MESSAGES: Record<string, string> = {
  ExceedsBorrowLimit: "This would put you over your borrow limit.",
  InsufficientLiquidity: "Not enough liquidity in this market right now.",
  InsufficientShares: "You don't have that much supplied.",
  SupplyCapExceeded: "This market's supply cap has been reached.",
  BorrowCapExceeded: "This market's borrow cap has been reached.",
  BorrowNotEnabled: "Borrowing is disabled for this asset.",
  HealthyPosition: "This position is healthy and can't be liquidated.",
  SelfLiquidation: "You can't liquidate your own position.",
  NoDebt: "There is no debt to repay.",
  NotCollateral: "This asset isn't enabled as collateral.",
  ZeroAmount: "Enter an amount greater than zero.",
  StalePrice: "The price feed is stale. Try again after it updates.",
  SequencerDown: "The Arbitrum sequencer is down, so prices can't be trusted right now.",
  SequencerGracePeriodNotOver: "The sequencer just came back up. Prices unlock after a 1-hour grace period.",
  PriceOutOfBounds: "The oracle price is outside its safety bounds.",
  FaucetCooldown: "You can use the faucet once per day per token.",
  InvalidPrice: "The oracle returned an invalid price for this asset.",
  FeedNotSet: "This asset has no price feed configured.",
  MarketNotListed: "This asset isn't listed in the pool.",
  ERC20InsufficientBalance: "Your wallet doesn't hold enough of this token.",
  ERC20InsufficientAllowance: "The pool isn't approved to move that much. Approve again and retry.",
  MarketFrozen: "This market is frozen by the guardian: no new supply or borrowing. Repay and withdraw still work.",
  ActionPaused: "This action is paused on this market right now. Repay always works.",
  PriceDeviation:
    "The price sources for this asset (or your collateral) disagree, so new borrows are on hold until they agree again.",
  DustLeftover: "This would leave a tiny position behind. Repay less, or repay the whole debt.",
  OnlyConfigurator: "Only the protocol's configurator can do this.",
  AccessControlUnauthorizedAccount: "Your address doesn't have the role this action needs.",
  GuardianCannotRaise: "The guardian can only lower limits, never raise them.",
};

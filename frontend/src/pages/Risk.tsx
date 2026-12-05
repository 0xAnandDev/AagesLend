import { useMemo } from "react";
import type { Address } from "viem";
import { useReadContract, useReadContracts } from "wagmi";
import { chainlinkOracleAbi, lendingPoolAbi, timelockControllerAbi } from "../contracts/abis";
import { useMarkets } from "../hooks/useProtocol";
import { statusLabel } from "../lib/flags";
import { formatBps, formatToken, formatUsd, shortAddress } from "../lib/format";
import { explorerAddress } from "../lib/protocol";
import { TokenIcon } from "../components/TokenIcon";

const ZERO = "0x0000000000000000000000000000000000000000";

/** What each admin role can and cannot do, straight from PoolConfigurator. */
const POWERS: { action: string; timelock: string; guardian: string }[] = [
  { action: "Freeze a market or pause supply / borrow / withdraw", timelock: "Yes (after the delay)", guardian: "Yes, instantly" },
  { action: "Unfreeze or unpause", timelock: "Yes (after the delay)", guardian: "No" },
  { action: "Lower LTV, caps, or turn borrowing off", timelock: "Yes, in bounded steps", guardian: "Yes, instantly (lower only)" },
  { action: "Raise LTV or caps", timelock: "Bounded: LTV ±5 pts per change, ±10 per day; caps +50% per change, +100% per day", guardian: "No" },
  { action: "Change liquidation threshold or bonus", timelock: "Bounded: threshold ±5 pts per change, bonus ±2 pts", guardian: "No" },
  { action: "Swap the oracle or a price feed", timelock: "Yes (after the delay)", guardian: "No" },
  { action: "List a new market", timelock: "Yes (after the delay)", guardian: "No" },
  { action: "Withdraw protocol reserves", timelock: "Yes (after the delay)", guardian: "No" },
  { action: "Move user funds, block repay or liquidation", timelock: "No (not possible)", guardian: "No (not possible)" },
];

function AddressLink({ chainId, address }: { chainId: number; address?: string }) {
  if (!address || address === ZERO) return <span className="text-gray-500">not set</span>;
  const href = explorerAddress(chainId, address);
  return href ? (
    <a className="font-mono text-sky-300 hover:underline" href={href} target="_blank" rel="noreferrer">
      {shortAddress(address)}
    </a>
  ) : (
    <span className="font-mono">{shortAddress(address)}</span>
  );
}

export default function Risk() {
  const { markets, deployment, chainId, isLoading } = useMarkets();
  const oracle = deployment?.ChainlinkOracle;

  const oracleReads = useMemo(
    () =>
      oracle
        ? markets.flatMap((m) => [
            { chainId, address: oracle, abi: chainlinkOracleAbi, functionName: "feeds", args: [m.token.address] } as const,
            { chainId, address: oracle, abi: chainlinkOracleAbi, functionName: "secondaryFeeds", args: [m.token.address] } as const,
            { chainId, address: oracle, abi: chainlinkOracleAbi, functionName: "getPriceDeviation", args: [m.token.address] } as const,
          ])
        : [],
    [markets, oracle, chainId],
  );
  const feeds = useReadContracts({ contracts: oracleReads, query: { enabled: oracleReads.length > 0, refetchInterval: 15_000 } });

  const delay = useReadContract({
    chainId,
    address: deployment?.TimelockController,
    abi: timelockControllerAbi,
    functionName: "getMinDelay",
    query: { enabled: !!deployment?.TimelockController },
  });
  const dust = useReadContract({
    chainId,
    address: deployment?.LendingPool,
    abi: lendingPoolAbi,
    functionName: "dustThresholdUsd",
    query: { enabled: !!deployment },
  });

  if (!deployment) return <p className="text-gray-400">Connect to a network where AagesLend is deployed.</p>;
  const hours = delay.data !== undefined ? Number(delay.data) / 3600 : undefined;

  return (
    <div className="space-y-6">
      <header>
        <h1 className="text-3xl font-light">Risk parameters and admin powers</h1>
        <p className="mt-2 max-w-3xl text-sm text-gray-400">
          Everything here is read live from the contracts. Changes to parameters go through a timelock, so you can see
          them coming and leave before they apply. The guardian can only make the protocol safer, never riskier.
        </p>
      </header>

      <section className="card !p-0">
        <h2 className="px-5 pt-5 text-xl md:px-6">Markets</h2>
        <div className="mt-4 overflow-x-auto">
          <table className="w-full min-w-[980px] text-sm" aria-label="Risk parameters">
            <thead>
              <tr className="border-y border-white/10 text-left">
                {["Asset", "Status", "LTV", "Liq. threshold", "Liq. bonus", "Reserve factor", "Supply cap", "Borrow cap", "Price sources", "Deficit"].map((h) => (
                  <th key={h} className="label px-4 py-3 font-semibold">
                    {h}
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {isLoading && (
                <tr>
                  <td className="px-4 py-4 text-gray-500" colSpan={10}>
                    Loading…
                  </td>
                </tr>
              )}
              {markets.map((m, i) => {
                const primary = feeds.data?.[i * 3]?.result as readonly [Address, number, number, bigint, bigint] | undefined;
                const secondary = feeds.data?.[i * 3 + 1]?.result as readonly [Address, number, number, number] | undefined;
                const deviation = feeds.data?.[i * 3 + 2]?.result as readonly [boolean, bigint] | undefined;
                const hasSecondary = !!secondary && secondary[0] !== ZERO;
                const status = statusLabel(m.flags);
                const deviated = hasSecondary && (!deviation?.[0] || Number(deviation[1]) > secondary![3]);
                return (
                  <tr key={m.token.address} className="border-b border-white/5 last:border-0 align-top">
                    <td className="px-4 py-4">
                      <div className="flex items-center gap-2">
                        <TokenIcon token={m.token} />
                        <span>{m.token.symbol}</span>
                      </div>
                    </td>
                    <td className="px-4 py-4">
                      {status ? <span className="rounded-full bg-amber-500/15 px-2 py-0.5 text-xs text-amber-200">{status}</span> : <span className="text-xs text-emerald-400">Open</span>}
                    </td>
                    <td className="px-4 py-4 font-mono">{formatBps(m.ltv)}</td>
                    <td className="px-4 py-4 font-mono">{formatBps(m.liquidationThreshold)}</td>
                    <td className="px-4 py-4 font-mono">{formatBps(m.liquidationBonus)}</td>
                    <td className="px-4 py-4 font-mono">{formatBps(m.reserveFactor)}</td>
                    <td className="px-4 py-4 font-mono">{m.supplyCap === 0n ? "none" : formatToken(m.supplyCap, m.decimals, 0)}</td>
                    <td className="px-4 py-4 font-mono">{m.borrowCap === 0n ? "none" : formatToken(m.borrowCap, m.decimals, 0)}</td>
                    <td className="px-4 py-4 text-xs">
                      <div>
                        Primary <AddressLink chainId={chainId} address={primary?.[0]} />
                        {primary && <span className="text-gray-500"> · heartbeat {Math.round(primary[1] / 3600)}h</span>}
                      </div>
                      <div>
                        Secondary <AddressLink chainId={chainId} address={hasSecondary ? secondary![0] : undefined} />
                        {hasSecondary && <span className="text-gray-500"> · max gap {formatBps(secondary![3])}</span>}
                      </div>
                      {hasSecondary && (
                        <div className={deviated ? "text-red-400" : "text-emerald-400"}>
                          {deviated
                            ? "Sources disagree: new borrows on hold"
                            : `Sources agree (gap ${formatBps(Number(deviation?.[1] ?? 0n))})`}
                        </div>
                      )}
                    </td>
                    <td className="px-4 py-4 font-mono">{m.deficit === 0n ? "0" : formatToken(m.deficit, m.decimals)}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        <p className="px-5 pb-5 pt-3 text-xs text-gray-500 md:px-6">
          Liquidation dust threshold: {dust.data !== undefined ? formatUsd(dust.data) : "…"}. Positions smaller than this can be
          liquidated in full, and no liquidation may leave less than half of it behind. Deficit is bad debt that reserves didn't
          cover; it is paid back from future reserves first.
        </p>
      </section>

      <section className="card">
        <h2 className="text-xl">Who can change what</h2>
        <dl className="mt-3 grid gap-2 text-sm sm:grid-cols-3">
          <div>
            <dt className="text-gray-400">Timelock (all parameter changes)</dt>
            <dd>
              <AddressLink chainId={chainId} address={deployment.TimelockController} />
              {hours !== undefined && <span className="text-gray-400"> · {hours >= 1 ? `${hours}h` : `${Number(delay.data)}s`} delay</span>}
            </dd>
          </div>
          <div>
            <dt className="text-gray-400">Proposer (can queue and cancel)</dt>
            <dd>
              <AddressLink chainId={chainId} address={deployment.TimelockProposer} />
            </dd>
          </div>
          <div>
            <dt className="text-gray-400">Guardian (emergency, risk-reducing only)</dt>
            <dd>
              <AddressLink chainId={chainId} address={deployment.Guardian} />
            </dd>
          </div>
        </dl>
        <div className="mt-4 overflow-x-auto">
          <table className="w-full min-w-[640px] text-sm" aria-label="Admin powers">
            <thead>
              <tr className="border-y border-white/10 text-left">
                <th className="label py-2 pr-4 font-semibold">Action</th>
                <th className="label py-2 pr-4 font-semibold">Timelock</th>
                <th className="label py-2 font-semibold">Guardian</th>
              </tr>
            </thead>
            <tbody>
              {POWERS.map((p) => (
                <tr key={p.action} className="border-b border-white/5 last:border-0">
                  <td className="py-2 pr-4">{p.action}</td>
                  <td className="py-2 pr-4 text-gray-300">{p.timelock}</td>
                  <td className="py-2 text-gray-300">{p.guardian}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        <p className="mt-3 text-xs text-gray-500">
          Repay and liquidation can never be paused, and a supplier with no debt can always withdraw. See
          docs/INCIDENT_RUNBOOK.md in the repository for how these roles are used.
        </p>
      </section>
    </div>
  );
}

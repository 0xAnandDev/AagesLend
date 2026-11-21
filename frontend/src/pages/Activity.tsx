import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { useAccount, usePublicClient } from "wagmi";
import { FiExternalLink } from "react-icons/fi";
import { useDeployment, useMarkets } from "../hooks/useProtocol";
import { explorerTx } from "../lib/protocol";
import { formatToken, shortAddress } from "../lib/format";
import { fetchFromIndexer, fetchFromRpc, type ActivityItem, type ActivitySource } from "../lib/activity";

/** Ponder indexer URL. Unset = read recent events straight from the RPC instead. */
const INDEXER: string | undefined = import.meta.env.VITE_INDEXER_URL || undefined;

type Item = ActivityItem;

const KIND_LABEL: Partial<Record<Item["kind"], string>> = {
  badDebt: "Bad debt written off",
  flashLoan: "Flash loan",
};

const KIND_STYLE: Record<Item["kind"], string> = {
  supply: "text-emerald-400",
  withdraw: "text-gray-300",
  borrow: "text-amber-300",
  repay: "text-sky-300",
  liquidation: "text-red-400",
  collateral: "text-gray-400",
  badDebt: "text-red-500",
  flashLoan: "text-violet-300",
};

export default function Activity() {
  const { address } = useAccount();
  const { chainId, deployment, tokens } = useDeployment();
  const { markets } = useMarkets();
  const client = usePublicClient({ chainId });
  const [mine, setMine] = useState(false);
  const user = mine && address ? address : undefined;

  const { data, error, isLoading } = useQuery({
    queryKey: ["activity", chainId, user, INDEXER],
    enabled: !!deployment && !!client,
    queryFn: async (): Promise<{ items: Item[]; source: ActivitySource; indexerDown: boolean }> => {
      if (INDEXER) {
        try {
          return { items: await fetchFromIndexer(INDEXER, chainId, user), source: "indexer", indexerDown: false };
        } catch {
          // fall through to RPC
        }
      }
      const items = await fetchFromRpc(client!, deployment!.LendingPool, BigInt(deployment!.startBlock), user);
      return { items, source: "rpc", indexerDown: !!INDEXER };
    },
    refetchInterval: (q) => (q.state.data?.source === "rpc" ? 30_000 : 5_000),
    retry: 1,
  });

  const token = (a: string) => tokens.find((t) => t.address.toLowerCase() === a.toLowerCase());
  const decimalsOf = (a: string) => markets.find((m) => m.token.address.toLowerCase() === a.toLowerCase())?.decimals;
  const rows = data?.items;

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-end justify-between gap-4">
        <div>
          <h1 className="text-3xl md:text-4xl">Activity</h1>
          <p className="mt-1 text-gray-400">
            {data?.source === "rpc"
              ? "Recent pool events, read directly from the chain."
              : "Every pool event, indexed by Ponder."}
          </p>
        </div>
        <div className="flex gap-1 rounded-full bg-white/5 p-1 text-sm">
          <button className={`rounded-full px-3 py-1 ${!mine ? "bg-white text-black" : "text-gray-400"}`} onClick={() => setMine(false)}>
            All
          </button>
          <button
            className={`rounded-full px-3 py-1 ${mine ? "bg-white text-black" : "text-gray-400"}`}
            disabled={!address}
            onClick={() => setMine(true)}
          >
            Mine
          </button>
        </div>
      </div>

      {data?.indexerDown && (
        <div className="card text-sm text-amber-200">
          The indexer isn't reachable at <code>{INDEXER}</code>, so this shows recent events from the RPC. Start it with{" "}
          <code>cd indexer && npm run dev</code> for full history.
        </div>
      )}

      {error ? (
        <div className="card text-sm text-gray-300">Couldn't load activity: {error.message}</div>
      ) : isLoading ? (
        <div className="card h-40 animate-pulse" />
      ) : !rows?.length ? (
        <div className="card text-sm text-gray-400">No activity yet.</div>
      ) : (
        <div className="card !p-0 overflow-x-auto">
          <table className="w-full min-w-[640px] text-sm">
            <thead>
              <tr className="border-b border-white/10 text-left">
                {["Event", "Account", "Amount", "Time", "Tx"].map((h) => (
                  <th key={h} className="label px-5 py-3">
                    {h}
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {rows.map((i) => {
                const t = token(i.asset);
                const decimals = decimalsOf(i.asset);
                const link = explorerTx(chainId, i.txHash);
                return (
                  <tr key={i.id} className="border-b border-white/5 last:border-0">
                    <td className={`px-5 py-3 capitalize ${KIND_STYLE[i.kind]}`}>{KIND_LABEL[i.kind] ?? i.kind}</td>
                    <td className="px-5 font-mono text-gray-300">{shortAddress(i.user)}</td>
                    <td className="px-5 font-mono">
                      {i.kind === "collateral"
                        ? `${t?.symbol ?? shortAddress(i.asset)} ${i.amount === "1" ? "on" : "off"}`
                        : t && decimals !== undefined
                          ? `${formatToken(BigInt(i.amount), decimals)} ${t.symbol}`
                          : i.amount}
                    </td>
                    <td className="px-5 text-gray-400">{new Date(Number(i.timestamp) * 1000).toLocaleString()}</td>
                    <td className="px-5 font-mono text-gray-400">
                      {link ? (
                        <a href={link} target="_blank" rel="noreferrer" className="inline-flex items-center gap-1 hover:text-white">
                          {shortAddress(i.txHash)} <FiExternalLink />
                        </a>
                      ) : (
                        shortAddress(i.txHash)
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}

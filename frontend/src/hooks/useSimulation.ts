import { useEffect, useState } from "react";
import type { Abi, Address } from "viem";
import { usePublicClient } from "wagmi";
import { errorAbi } from "../lib/protocol";
import { describeError } from "./useTransactor";

export type SimulationState =
  | { status: "idle" }
  | { status: "running" }
  | { status: "ok" }
  | { status: "revert"; message: string };

type Request = {
  address: Address;
  abi: Abi;
  functionName: string;
  args: readonly unknown[];
  account: Address;
};

/**
 * Dry-runs a contract call against the latest block (eth_call) while the user types, so the modal can say
 * "this will go through" or show the exact revert reason before the wallet opens. Debounced; `null` = idle.
 */
export function useSimulation(req: Request | null, chainId: number | undefined): SimulationState {
  const client = usePublicClient({ chainId });
  const [state, setState] = useState<SimulationState>({ status: "idle" });
  const key = req ? JSON.stringify(req, (_, v) => (typeof v === "bigint" ? v.toString() : v)) : "";

  useEffect(() => {
    if (!req || !client) {
      setState({ status: "idle" });
      return;
    }
    let cancelled = false;
    setState({ status: "running" });
    const timer = setTimeout(async () => {
      try {
        await client.simulateContract({ ...req, abi: [...req.abi, ...errorAbi] as Abi } as never);
        if (!cancelled) setState({ status: "ok" });
      } catch (err) {
        if (!cancelled) setState({ status: "revert", message: describeError(err) });
      }
    }, 350);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps -- `key` captures every field of `req`
  }, [key, client]);

  return state;
}

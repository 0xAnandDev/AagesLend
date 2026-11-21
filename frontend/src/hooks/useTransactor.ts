import { useCallback, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { BaseError, ContractFunctionRevertedError, type Abi, type Address } from "viem";
import { useAccount, useConfig } from "wagmi";
import { getPublicClient, simulateContract, waitForTransactionReceipt, writeContract } from "wagmi/actions";
import { ERROR_MESSAGES, errorAbi, explorerTx } from "../lib/protocol";
import { useToasts } from "./useToasts";

export type TxRequest = {
  address: Address;
  abi: Abi;
  functionName: string;
  args?: readonly unknown[];
};

/** Turn a viem error into something a user can act on. Custom errors map to plain English. */
export function describeError(err: unknown): string {
  if (err instanceof BaseError) {
    const revert = err.walk((e) => e instanceof ContractFunctionRevertedError);
    if (revert instanceof ContractFunctionRevertedError) {
      const name = revert.data?.errorName;
      if (name && ERROR_MESSAGES[name]) return ERROR_MESSAGES[name];
      if (name) return `Reverted: ${name}`;
      if (revert.reason) return revert.reason;
    }
    if (err.name === "UserRejectedRequestError" || /rejected|denied/i.test(err.shortMessage)) {
      return "You rejected the request in your wallet.";
    }
    return err.shortMessage;
  }
  return err instanceof Error ? err.message : String(err);
}

/**
 * Gas headroom over the estimate. Estimates run against the current block; if the market's interest hasn't
 * been accrued yet when the tx is mined, accrual adds storage writes and an exact estimate runs out of gas.
 */
export const GAS_BUFFER_BPS = 12_500n; // +25%

/**
 * Runs a contract write the safe way: simulate first (so reverts show a clear reason before the wallet
 * opens), estimate gas with headroom, send, wait for the receipt, then refresh every on-chain query.
 */
export function useTransactor() {
  const config = useConfig();
  const { address, chainId } = useAccount();
  const queryClient = useQueryClient();
  const { push, update } = useToasts();
  const [pending, setPending] = useState<string | null>(null);

  const run = useCallback(
    async (label: string, req: TxRequest): Promise<boolean> => {
      if (!address || !chainId) {
        push({ kind: "error", title: "Connect a wallet first" });
        return false;
      }
      setPending(label);
      const id = push({ kind: "pending", title: label, body: "Confirm in your wallet…" });
      try {
        // Simulate with the target ABI plus the oracle/token errors so any revert decodes to a named error.
        const abi = [...req.abi, ...errorAbi] as Abi;
        const { request } = await simulateContract(config, { ...req, abi, account: address, chainId } as never);
        const client = getPublicClient(config, { chainId });
        const estimate = await client!.estimateContractGas({ ...req, abi, account: address } as never);
        const gas = (estimate * GAS_BUFFER_BPS) / 10_000n;
        const hash = await writeContract(config, { ...(request as object), gas } as never);
        update(id, { body: "Waiting for confirmation…", href: explorerTx(chainId, hash) });
        const receipt = await waitForTransactionReceipt(config, { hash, chainId });
        if (receipt.status !== "success") throw new Error("Transaction reverted");
        update(id, { kind: "success", body: "Confirmed", href: explorerTx(chainId, hash) });
        await queryClient.invalidateQueries();
        return true;
      } catch (err) {
        update(id, { kind: "error", body: describeError(err) });
        return false;
      } finally {
        setPending(null);
      }
    },
    [address, chainId, config, push, update, queryClient],
  );

  return { run, pending };
}

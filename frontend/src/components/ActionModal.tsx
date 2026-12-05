import { useEffect, useMemo, useState } from "react";
import { useAccount } from "wagmi";
import type { Abi } from "viem";
import { erc20Abi, formatUnits, parseUnits } from "viem";
import { FiX } from "react-icons/fi";
import { lendingPoolAbi } from "../contracts/abis";
import type { Market, Position } from "../hooks/useProtocol";
import { useTransactor } from "../hooks/useTransactor";
import { useSimulation } from "../hooks/useSimulation";
import { blockedReason } from "../lib/flags";
import { formatToken, formatUsd } from "../lib/format";
import {
  exceedsBorrowLimit,
  MAX_UINT,
  maxBorrow,
  maxWithdraw,
  previewAccount,
  toUsd,
  WAD,
  type AccountData,
  type Action,
} from "../lib/math";
import { HealthFactorChange } from "./HealthFactor";
import { TokenIcon } from "./TokenIcon";

const LABELS: Record<Action, string> = { supply: "Supply", withdraw: "Withdraw", borrow: "Borrow", repay: "Repay" };

type Props = {
  pool: `0x${string}`;
  market: Market;
  position: Position;
  account: AccountData;
  initialAction: Action;
  onClose: () => void;
};

export function ActionModal({ pool, market, position, account, initialAction, onClose }: Props) {
  const [action, setAction] = useState<Action>(initialAction);
  const [input, setInput] = useState("");
  const [useMax, setUseMax] = useState(false);
  const { run, pending } = useTransactor();
  const { token, decimals } = market;
  const { address: user, chainId } = useAccount();

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && onClose();
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  const countsAsCollateral = position.isCollateral || (position.supplied === 0n && market.ltv > 0);

  const max = useMemo(() => {
    switch (action) {
      case "supply":
        return position.walletBalance;
      case "withdraw":
        return maxWithdraw(account, market.params, position.supplied, market.cash, position.isCollateral);
      case "borrow":
        return maxBorrow(account, market.params, market.cash);
      case "repay":
        return position.debt < position.walletBalance ? position.debt : position.walletBalance;
    }
  }, [action, account, market, position]);

  const amount = useMemo(() => {
    if (useMax) return max;
    try {
      return input ? parseUnits(input, decimals) : 0n;
    } catch {
      return null;
    }
  }, [input, useMax, max, decimals]);

  const preview = amount ? previewAccount(account, action, amount, market.params, action === "supply" ? countsAsCollateral : position.isCollateral) : account;
  const tooMuch = amount !== null && amount > max;

  // Full withdraw / full repay send type(uint256).max so dust interest accrued meanwhile is included. A full
  // withdraw is only safe to send as MAX when it can't affect the borrow limit.
  const isFullWithdraw =
    action === "withdraw" && amount === position.supplied && (account.debtUsd === 0n || !position.isCollateral);
  const isFullRepay = action === "repay" && amount === position.debt && position.walletBalance > position.debt;
  const sendAmount = isFullWithdraw || isFullRepay ? MAX_UINT : (amount ?? 0n);

  // Repaying everything needs a little extra allowance for interest that accrues before the tx lands.
  // Approve debt + 0.5% but only ask again under debt + 0.1%: otherwise the debt read after the approval block
  // (which has accrued a little more interest) would ask for a second approval right away.
  const required = action === "supply" ? (amount ?? 0n) : action === "repay" ? (isFullRepay ? (position.debt * 1005n) / 1000n : (amount ?? 0n)) : 0n;
  const minAllowance = isFullRepay ? (position.debt * 1001n) / 1000n : required;
  const needsApproval = required > 0n && position.allowance < minAllowance;
  const blocked = blockedReason(market.flags, action, account.debtUsd > 0n, position.isCollateral);

  const callArgs =
    action === "borrow" ? [token.address, sendAmount] : [token.address, sendAmount, user]; // supply(onBehalfOf) / withdraw(to) / repay(onBehalfOf)
  // Dry-run the exact call the wallet will be asked to sign (skipped until the approval is in place).
  const simulation = useSimulation(
    user && amount && amount > 0n && amount <= max && !needsApproval
      ? { address: pool, abi: lendingPoolAbi as Abi, functionName: action, args: callArgs, account: user }
      : null,
    chainId,
  );

  // Before / after of everything this action changes, for the preview table.
  const walletAfter =
    action === "supply" || action === "repay"
      ? position.walletBalance - (amount ?? 0n)
      : position.walletBalance + (amount ?? 0n);
  const suppliedAfter =
    action === "supply" ? position.supplied + (amount ?? 0n) : action === "withdraw" ? position.supplied - (amount ?? 0n) : position.supplied;
  const debtAfter =
    action === "borrow" ? position.debt + (amount ?? 0n) : action === "repay" ? position.debt - (amount ?? 0n) : position.debt;
  const powerBefore = account.borrowLimitUsd > account.debtUsd ? account.borrowLimitUsd - account.debtUsd : 0n;
  const powerAfter = preview.borrowLimitUsd > preview.debtUsd ? preview.borrowLimitUsd - preview.debtUsd : 0n;

  const submit = async () => {
    if (!amount || !user) return;
    if (needsApproval) {
      await run(`Approve ${token.symbol}`, {
        address: token.address,
        abi: erc20Abi,
        functionName: "approve",
        args: [pool, required],
      });
      return;
    }
    const ok = await run(`${LABELS[action]} ${formatToken(amount, decimals)} ${token.symbol}`, {
      address: pool,
      abi: lendingPoolAbi,
      functionName: action,
      args: callArgs,
    });
    if (ok) onClose();
  };

  const balanceLine: Record<Action, [string, bigint]> = {
    supply: ["Wallet balance", position.walletBalance],
    withdraw: ["Supplied", position.supplied],
    borrow: ["Available to borrow", max],
    repay: ["Debt", position.debt],
  };
  const [balanceLabel, balanceValue] = balanceLine[action];
  const usdValue = amount ? toUsd(amount, decimals, market.price) : 0n;
  const showHf = account.debtUsd > 0n || action === "borrow";

  let buttonLabel = needsApproval ? `Approve ${token.symbol}` : LABELS[action];
  let disabled = !!pending || !amount || amount === 0n || tooMuch;
  if (blocked) {
    buttonLabel = action === "withdraw" ? "Withdraw paused" : action === "supply" ? "Supply unavailable" : "Borrow unavailable";
    disabled = true;
  } else if (amount === null) buttonLabel = "Invalid amount";
  else if (tooMuch) buttonLabel = action === "borrow" ? "Exceeds borrow limit" : "Amount too high";
  else if ((action === "borrow" || action === "withdraw") && amount && exceedsBorrowLimit(preview)) {
    // The contract reverts with ExceedsBorrowLimit; block it here so the wallet never opens.
    buttonLabel = preview.healthFactor < WAD ? "Would be liquidatable" : "Exceeds borrow limit";
    disabled = true;
  }
  if (!blocked && simulation.status === "revert" && amount && !tooMuch) disabled = true;
  if (pending) buttonLabel = pending + "…";

  return (
    <div className="fixed inset-0 z-50 flex items-end justify-center bg-black/70 p-0 backdrop-blur-sm sm:items-center sm:p-4" onClick={onClose}>
      <div
        role="dialog"
        aria-label={`${LABELS[action]} ${token.symbol}`}
        className="w-full max-w-md rounded-t-2xl border border-white/10 bg-[#111] p-5 sm:rounded-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="flex items-center justify-between">
          <div className="flex items-center gap-3">
            <TokenIcon token={token} />
            <h3 className="text-xl">{token.symbol}</h3>
          </div>
          <button onClick={onClose} className="text-gray-400 hover:text-white" aria-label="Close">
            <FiX size={20} />
          </button>
        </div>

        <div role="tablist" className="mt-5 grid grid-cols-4 gap-1 rounded-full bg-white/5 p-1">
          {(Object.keys(LABELS) as Action[]).map((a) => (
            <button
              key={a}
              role="tab"
              aria-selected={a === action}
              onClick={() => {
                setAction(a);
                setInput("");
                setUseMax(false);
              }}
              className={`rounded-full py-1.5 text-sm transition ${a === action ? "bg-white text-black" : "text-gray-400 hover:text-white"}`}
            >
              {LABELS[a]}
            </button>
          ))}
        </div>

        <div className="mt-5">
          <div className="flex justify-between text-xs text-gray-400">
            <span>Amount</span>
            <span>
              {balanceLabel}: <span className="font-mono text-gray-200">{formatToken(balanceValue, decimals)}</span>
            </span>
          </div>
          <div className="relative mt-2">
            <input
              className="input pr-20"
              inputMode="decimal"
              placeholder="0.0"
              aria-label="Amount"
              value={useMax ? formatUnits(max, decimals) : input}
              onChange={(e) => {
                setUseMax(false);
                setInput(e.target.value.replace(",", "."));
              }}
            />
            <button
              className="absolute right-3 top-1/2 -translate-y-1/2 rounded-full bg-white/10 px-3 py-1 text-xs text-gray-200 hover:bg-white/20"
              onClick={() => setUseMax(true)}
            >
              MAX
            </button>
          </div>
          <p className="mt-1 text-xs text-gray-500">{formatUsd(usdValue)}</p>
        </div>

        {blocked && (
          <p role="alert" className="mt-4 rounded-xl border border-amber-400/30 bg-amber-500/10 p-3 text-xs text-amber-200">
            {blocked}
          </p>
        )}

        <div className="mt-5 rounded-xl border border-white/5 bg-black/40 p-4 text-sm">
          <p className="label mb-2">Transaction preview</p>
          <table className="w-full" aria-label="Before and after">
            <thead>
              <tr className="text-left text-xs text-gray-500">
                <th className="pb-1 font-normal"></th>
                <th className="pb-1 text-right font-normal">Now</th>
                <th className="pb-1 text-right font-normal">After</th>
              </tr>
            </thead>
            <tbody className="font-mono">
              <DiffRow label={`Wallet ${token.symbol}`} from={formatToken(position.walletBalance, decimals)} to={formatToken(walletAfter < 0n ? 0n : walletAfter, decimals)} />
              <DiffRow label="Supplied" from={formatToken(position.supplied, decimals)} to={formatToken(suppliedAfter < 0n ? 0n : suppliedAfter, decimals)} />
              <DiffRow label="Debt" from={formatToken(position.debt, decimals)} to={formatToken(debtAfter < 0n ? 0n : debtAfter, decimals)} />
              <DiffRow label="Borrow limit" from={formatUsd(account.borrowLimitUsd)} to={formatUsd(preview.borrowLimitUsd)} />
              <DiffRow label="Borrowing power" from={formatUsd(powerBefore)} to={formatUsd(powerAfter)} />
              {showHf && (
                <tr>
                  <td className="py-0.5 font-sans text-gray-400">Health factor</td>
                  <td colSpan={2} className="py-0.5 text-right">
                    <HealthFactorChange from={account.healthFactor} to={preview.healthFactor} />
                  </td>
                </tr>
              )}
            </tbody>
          </table>
          {action === "supply" && (
            <p className="mt-2 text-xs text-gray-400">Used as collateral: {countsAsCollateral ? "yes" : "no"}</p>
          )}
          <SimulationLine state={simulation} needsApproval={needsApproval} hasAmount={!!amount && amount > 0n} />
          {action === "repay" && position.walletBalance < position.debt && (
            <p className="pt-1 text-xs text-amber-200">
              Your wallet holds less {token.symbol} than you owe, so MAX repays part of the debt.
            </p>
          )}
          {needsApproval && (
            <p className="pt-1 text-xs text-gray-500">
              Step 1 of 2: approve the pool to move exactly this much {token.symbol}. Then confirm the {LABELS[action].toLowerCase()}.
            </p>
          )}
        </div>

        <button className="btn-primary mt-5 w-full !py-3 text-base" disabled={disabled} onClick={submit}>
          {buttonLabel}
        </button>
      </div>
    </div>
  );
}

function DiffRow({ label, from, to }: { label: string; from: string; to: string }) {
  const changed = from !== to;
  return (
    <tr>
      <td className="py-0.5 font-sans text-gray-400">{label}</td>
      <td className="py-0.5 text-right text-gray-300">{from}</td>
      <td className={`py-0.5 text-right ${changed ? "text-white" : "text-gray-500"}`}>{changed ? `→ ${to}` : "unchanged"}</td>
    </tr>
  );
}

function SimulationLine({
  state,
  needsApproval,
  hasAmount,
}: {
  state: ReturnType<typeof useSimulation>;
  needsApproval: boolean;
  hasAmount: boolean;
}) {
  if (!hasAmount) return null;
  if (needsApproval) return <p className="mt-2 text-xs text-gray-500">Simulation runs after the approval.</p>;
  if (state.status === "running") return <p className="mt-2 text-xs text-gray-500">Simulating on the latest block…</p>;
  if (state.status === "ok")
    return (
      <p className="mt-2 text-xs text-emerald-400" data-testid="simulation-ok">
        Simulated on the latest block: this transaction goes through.
      </p>
    );
  if (state.status === "revert")
    return (
      <p className="mt-2 text-xs text-red-400" role="alert" data-testid="simulation-revert">
        Simulation failed: {state.message}
      </p>
    );
  return null;
}

# Symbolic specs (Halmos)

`check_*` functions here are proved for **all** inputs by [Halmos](https://github.com/a16z/halmos), not sampled
like fuzz tests. `forge test` ignores them (no `test` prefix).

| Spec | Property |
| --- | --- |
| `check_spendWithinStepAndDaily` | An accepted LTV / threshold / bonus change never exceeds the per-call step or the 24 h budget |
| `check_capIncreaseBounded` | An accepted cap increase is ≤ +50% per call and ≤ +100% over the window; a cap is never removed |
| `check_guardianFlagsOnlyAdd` | The guardian can set flag bits but never clear one (cannot unfreeze or unpause) |
| `check_guardianReduceRiskNeverRaises` | `guardianReduceRisk` never raises LTV or caps, never re-enables borrowing, never touches LT / bonus / reserve factor |
| `check_guardianPathNeedsRole` | Any caller without `GUARDIAN_ROLE` is rejected and nothing changes |

The configurator runs against `SymbolicPool`, a stand-in holding only the storage the configurator touches, so the
solver proves the configurator's rules rather than exploring the whole pool.

Run (about 2 s once compiled):

```bash
pip install halmos            # 0.3.x
FOUNDRY_PROFILE=fast halmos --contract ConfiguratorBoundsSpec
```

Not covered symbolically: interest-rate monotonicity and share/exchange-rate rounding. Both involve 256-bit
multiplication and division that the solver times out on (tried: `getBorrowRate` monotonicity timed out at 120 s even
on a 0.01% utilization grid). They are covered by fuzz tests (`testFuzz_rateIsMonotonic`) and the invariant suites.

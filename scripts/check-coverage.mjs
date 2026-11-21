#!/usr/bin/env node
// Reads Foundry's lcov.info and fails if line coverage of src/ (excluding mocks) is under the threshold.
// Also prints a Markdown table, appended to the GitHub Actions job summary when running in CI.
// Usage: forge coverage --report lcov && node scripts/check-coverage.mjs [minLinePct=95]
import { appendFileSync, readFileSync } from "node:fs";

const min = Number(process.argv[2] ?? 95);
const lcov = readFileSync("lcov.info", "utf8");

const files = [];
for (const record of lcov.split("end_of_record")) {
  const sf = record.match(/^SF:(.+)$/m)?.[1]?.trim();
  if (!sf || !sf.startsWith("src/") || sf.startsWith("src/mocks/")) continue;
  const n = (tag) => Number(record.match(new RegExp(`^${tag}:(\\d+)$`, "m"))?.[1] ?? 0);
  files.push({ file: sf, lf: n("LF"), lh: n("LH"), brf: n("BRF"), brh: n("BRH"), fnf: n("FNF"), fnh: n("FNH") });
}
if (files.length === 0) throw new Error("No src/ files in lcov.info");

const pct = (h, f) => (f === 0 ? 100 : (100 * h) / f);
const sum = (k) => files.reduce((a, f) => a + f[k], 0);
const total = { file: "**Total**", lf: sum("lf"), lh: sum("lh"), brf: sum("brf"), brh: sum("brh"), fnf: sum("fnf"), fnh: sum("fnh") };

const row = (f) =>
  `| ${f.file} | ${pct(f.lh, f.lf).toFixed(1)}% (${f.lh}/${f.lf}) | ${pct(f.brh, f.brf).toFixed(1)}% (${f.brh}/${f.brf}) | ${pct(f.fnh, f.fnf).toFixed(1)}% (${f.fnh}/${f.fnf}) |`;
const table = ["| File | Lines | Branches | Functions |", "|---|---|---|---|", ...files.map(row), row(total)].join("\n");
console.log(table);

const linePct = pct(total.lh, total.lf);
if (process.env.GITHUB_STEP_SUMMARY) {
  appendFileSync(process.env.GITHUB_STEP_SUMMARY, `## Coverage (src/, excluding mocks)\n\n${table}\n`);
}
if (linePct < min) {
  console.error(`\nLine coverage ${linePct.toFixed(2)}% is below the ${min}% threshold`);
  process.exit(1);
}
console.log(`\nLine coverage ${linePct.toFixed(2)}% (threshold ${min}%)`);

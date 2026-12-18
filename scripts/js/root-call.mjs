#!/usr/bin/env bun
// Turns a Root plan into the call Root dispatches, and proves it against the live chain first.
//
// A plan is what a step under scripts/deploy writes to root-calls/<network>/<Step>.json: the
// ordered `(dest, data)` pairs that only Root may send. This script wraps each pair in a
// `Revive.call`, puts them in one `Utility.batch_all`, sizes every weight limit from a dry run and
// dry-runs the finished batch as Root at the finalized head. Nothing is signed or submitted.
//
// It prints the batch as call data, and the same batch wrapped in `Sudo.sudo` where the chain has
// the sudo pallet. Hand either to the account that can dispatch as Root.
//
// Usage: bun scripts/js/root-call.mjs <plan.json> [--rollback] [--url <wss-url>]
//          [--margin <percent>] [--out <file.md>]
//
//   --rollback  Build the batch that returns every proxy the plan upgrades to the implementation
//               it ran before, in the reverse of the upgrade order.
//   --url       Node to dry-run against. Defaults to Paseo Asset Hub Next.
//   --margin    Headroom added to each measured weight, in percent. Defaults to 50.
//   --out       Also write the report to this file, as Markdown.
//
// Exits 1 when a call fails under Root, or when the batch does not fit one extrinsic.

import { ApiPromise, WsProvider } from "@polkadot/api";
import fs from "node:fs";
import { parseArgs } from "node:util";
import { encodeFunctionData, parseAbi } from "viem";

const DEFAULT_URL = "wss://paseo-asset-hub-next-rpc.polkadot.io";

// Roomy limits for the measuring runs. The limits in the printed call come from what those runs
// consumed.
const MEASURE_LIMIT = { refTime: 20_000_000_000_000n, proofSize: 128n << 20n };

// The storage deposit limit of each call is left open, as the weight benchmarks leave it.
const MAX_DEPOSIT = (1n << 128n) - 1n;

const XCM_VERSION = 5;

const UUPS = parseAbi(["function upgradeToAndCall(address newImplementation, bytes data)"]);

const { values: args, positionals } = parseArgs({
  options: {
    rollback: { type: "boolean", default: false },
    url: { type: "string", default: DEFAULT_URL },
    margin: { type: "string", default: "50" },
    out: { type: "string" },
  },
  allowPositionals: true,
});

if (positionals.length !== 1) {
  console.error("usage: root-call.mjs <plan.json> [--rollback] [--url <wss-url>] [--margin <percent>] [--out <file.md>]");
  process.exit(2);
}
const margin = BigInt(args.margin);
const plan = JSON.parse(fs.readFileSync(positionals[0], "utf8"));

// The calls to dispatch, in order: the plan's own, or the swaps that undo its upgrades.
function plannedCalls() {
  if (!args.rollback) {
    return plan.dest.map((dest, i) => ({ dest, data: plan.data[i], note: plan.note[i] }));
  }
  return plan.proxy
    .map((proxy, i) => ({
      dest: proxy,
      data: encodeFunctionData({
        abi: UUPS,
        functionName: "upgradeToAndCall",
        args: [plan.previous[i], "0x"],
      }),
      note: `roll ${plan.label[i]} back to ${plan.previous[i]}`,
    }))
    .reverse();
}

const calls = plannedCalls();
const title = `${plan.script}${args.rollback ? " (rollback)" : ""}`;
if (calls.length === 0) {
  const empty = `### Root call for ${title}\n\nThe plan holds no call, so there is nothing for Root to dispatch.`;
  console.log(empty);
  if (args.out) fs.writeFileSync(args.out, `${empty}\n`);
  process.exit(0);
}

const api = await ApiPromise.create({ provider: new WsProvider(args.url), noInitWarn: true });
const head = await api.rpc.chain.getFinalizedHead();
const at = await api.at(head);
const blockNumber = (await api.rpc.chain.getHeader(head)).number.toNumber();

const weightOf = (w) => ({ refTime: BigInt(w.refTime), proofSize: BigInt(w.proofSize) });
const reviveCall = (call, weight) => api.tx.revive.call(call.dest, 0, weight, MAX_DEPOSIT, call.data);

const errorName = (e) => {
  if (!e?.module) return JSON.stringify(e);
  const meta = api.registry.findMetaError({
    index: api.createType("u8", e.module.index),
    error: api.createType("[u8;4]", e.module.error),
  });
  return `${meta.section}.${meta.name}`;
};

async function dryRun(batch) {
  const tx = api.tx.utility.batchAll(batch);
  const r = (await at.call.dryRunApi.dryRunCall({ system: "Root" }, tx, XCM_VERSION)).toJSON();
  const exec = r.ok?.executionResult;
  if (!exec) throw new Error(`dry run rejected: ${JSON.stringify(r).slice(0, 300)}`);
  const info = exec.ok ?? exec.err.postInfo;
  return { ok: !!exec.ok, error: exec.err?.error, weight: weightOf(info.actualWeight) };
}

function fail(message) {
  console.error(`root-call: ${message}`);
  process.exit(1);
}

// Each call is measured after the ones before it, because a later call can depend on an earlier
// one: a declaration reads the implementation an upgrade put in place. A call's cost is the
// batch's weight with it minus the batch's weight with a remark in its place.
const sized = [];
const limits = [];
for (const call of calls) {
  const base = await dryRun([...sized, api.tx.system.remark("0x")]);
  if (!base.ok) fail(`the calls before "${call.note}" fail under Root: ${errorName(base.error)}`);
  const roomy = await dryRun([...sized, reviveCall(call, MEASURE_LIMIT)]);
  if (!roomy.ok) fail(`"${call.note}" fails under Root: ${errorName(roomy.error)}`);
  const limit = {
    refTime: ((roomy.weight.refTime - base.weight.refTime) * (100n + margin)) / 100n,
    proofSize: ((roomy.weight.proofSize - base.weight.proofSize) * (100n + margin)) / 100n,
  };
  limits.push(limit);
  sized.push(reviveCall(call, limit));
}

const final = await dryRun(sized);
if (!final.ok) fail(`the sized batch fails under Root: ${errorName(final.error)}`);

const batch = api.tx.utility.batchAll(sized);
const sudo = api.tx.sudo ? api.tx.sudo.sudo(batch) : null;

// The weight an extrinsic declares is what has to fit a block, and it is the sum of the limits
// above plus the dispatch overhead.
const info = (await at.call.transactionPaymentCallApi.queryCallInfo(batch.method, batch.method.encodedLength)).toJSON();
const declared = weightOf(info.weight);
const maxExtrinsic = weightOf(api.consts.system.blockWeights.toJSON().perClass.normal.maxExtrinsic);
const share = (used, max) => Number((used * 1000n) / max) / 10;
const refShare = share(declared.refTime, maxExtrinsic.refTime);
const proofShare = share(declared.proofSize, maxExtrinsic.proofSize);

const decodeUrl = (hex) =>
  `https://polkadot.js.org/apps/?rpc=${encodeURIComponent(args.url)}#/extrinsics/decode/${hex}`;

const lines = [
  `### Root call for ${title}`,
  "",
  `Dry-run as Root at finalized block ${blockNumber} of \`${args.url}\`: **passes**.`,
  `The batch declares ${refShare}% of the largest extrinsic's ref time and ${proofShare}% of its proof size.`,
  "",
  "| # | Contract | Call | Ref time limit | Proof size limit |",
  "|---|---|---|---:|---:|",
  ...calls.map((c, i) => `| ${i + 1} | \`${c.dest}\` | ${c.note} | ${limits[i].refTime} | ${limits[i].proofSize} |`),
  "",
  "`Utility.batch_all`, to dispatch as Root:",
  "",
  "```",
  batch.method.toHex(),
  "```",
];
if (sudo) {
  lines.push("", "The same batch in `Sudo.sudo`:", "", "```", sudo.method.toHex(), "```");
  lines.push("", `[Decode it in Polkadot-JS Apps](${decodeUrl(sudo.method.toHex())})`);
}
const report = lines.join("\n");
console.log(report);
if (args.out) fs.writeFileSync(args.out, `${report}\n`);

await api.disconnect();
if (refShare > 100 || proofShare > 100) {
  fail("the batch does not fit one extrinsic: split the plan into smaller steps");
}

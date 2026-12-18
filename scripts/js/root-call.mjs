#!/usr/bin/env bun
// Turns a Root plan into the call Root dispatches, and proves it against the live chain first.
//
// A plan is what a step under scripts/deploy writes to root-calls/<network>/<Step>.json: the
// ordered `(dest, data)` pairs that only Root may send, and the pairs that undo them. This script
// wraps each pair in a `Revive.call`, puts them in one `Utility.batch_all`, sizes every weight
// limit from a dry run and dry-runs the finished batch as Root at the finalized head. Nothing is
// signed or submitted.
//
// Before it builds anything it reads the chain: every implementation the plan names must hold the
// code the plan was built from, and every proxy and beacon must serve the implementation the plan
// starts from. It waits for implementations a step has just deployed to be finalized.
//
// It prints the batch as call data, and the same batch wrapped in `Sudo.sudo` where the chain has
// the sudo pallet. Hand either to the account that can dispatch as Root.
//
// Usage: bun scripts/js/root-call.mjs <plan.json> [--rollback] [--url <wss-url>]
//          [--margin <percent>] [--wait <seconds>] [--out <file.md>]
//
//   --rollback  Build the batch of the plan's rollback calls. It returns every proxy and beacon
//               the plan upgrades to the implementation it served before and restores the
//               declarations, in the reverse of the plan's order.
//   --url       Node to dry-run against. Defaults to Paseo Asset Hub Next.
//   --margin    Headroom added to each measured weight, in percent. Defaults to 50.
//   --wait      How long to wait for the plan's implementations to be finalized. Defaults to 180.
//   --out       Also write the report to this file, as Markdown.
//
// Exits 1 when the chain is not in the state the plan starts from, when a call fails under Root,
// when the rollback fails after the plan, or when the batch does not fit one extrinsic.

import { ApiPromise, WsProvider } from "@polkadot/api";
import fs from "node:fs";
import { parseArgs } from "node:util";

const DEFAULT_URL = "wss://paseo-asset-hub-next-rpc.polkadot.io";

// Roomy limits for the measuring runs. The limits in the printed call come from what those runs
// consumed.
const MEASURE_LIMIT = { refTime: 20_000_000_000_000n, proofSize: 128n << 20n };

// The storage deposit limit of each call is left open, as the weight benchmarks leave it.
const MAX_DEPOSIT = (1n << 128n) - 1n;

const XCM_VERSION = 5;

const ERC1967_IMPLEMENTATION_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";

// `implementation()` of an upgradeable beacon.
const BEACON_IMPLEMENTATION = "0x5c60da1b";

// A link longer than this is left out of the report: browsers and comment boxes cut it.
const MAX_LINK_LENGTH = 8000;

function fail(message) {
  console.error(`root-call: ${message}`);
  process.exit(1);
}

const { values: args, positionals } = parseArgs({
  options: {
    rollback: { type: "boolean", default: false },
    url: { type: "string", default: DEFAULT_URL },
    margin: { type: "string", default: "50" },
    wait: { type: "string", default: "180" },
    out: { type: "string" },
  },
  allowPositionals: true,
});

if (positionals.length !== 1) {
  console.error(
    "usage: root-call.mjs <plan.json> [--rollback] [--url <wss-url>] [--margin <percent>] [--wait <seconds>] [--out <file.md>]",
  );
  process.exit(2);
}
if (!/^\d+$/.test(args.margin)) fail("--margin takes a whole number of percent");
if (!/^\d+$/.test(args.wait)) fail("--wait takes a whole number of seconds");
const margin = BigInt(args.margin);
const waitSeconds = Number(args.wait);

const plan = JSON.parse(fs.readFileSync(positionals[0], "utf8"));

// Every list of a plan is positional, so lists of one group must have one length.
function requireLists(group, keys) {
  for (const key of keys) {
    if (!Array.isArray(plan[key])) fail(`the plan has no "${key}" list`);
    if (plan[key].length !== plan[keys[0]].length) fail(`the plan's ${group} lists differ in length`);
  }
}
requireLists("call", ["dest", "data", "note"]);
requireLists("rollback", ["rollbackDest", "rollbackData", "rollbackNote"]);
requireLists("upgrade", ["label", "proxy", "beacon", "implementation", "codehash", "previous"]);

const pairs = (dest, data, note) => plan[dest].map((d, i) => ({ dest: d, data: plan[data][i], note: plan[note][i] }));
const forward = pairs("dest", "data", "note");
const rollback = pairs("rollbackDest", "rollbackData", "rollbackNote");
const calls = args.rollback ? rollback : forward;
const title = `${plan.script}${args.rollback ? " (rollback)" : ""}`;

function finish(report, code) {
  console.log(report);
  if (args.out) fs.writeFileSync(args.out, `${report}\n`);
  process.exit(code);
}

if (calls.length === 0) {
  finish(`### Root call for ${title}\n\nThe plan holds no call, so there is nothing for Root to dispatch.`, 0);
}

const api = await ApiPromise.create({ provider: new WsProvider(args.url), noInitWarn: true });

const chainId = api.consts.revive.chainId.toString();
if (chainId !== String(plan.chainId)) fail(`the plan is for chain ${plan.chainId} and ${args.url} is chain ${chainId}`);

const same = (a, b) => a.toLowerCase() === b.toLowerCase();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The codehash of the contract at `address`, or null when no contract is there.
async function codehashAt(at, address) {
  const info = (await at.query.revive.accountInfoOf(address)).toJSON();
  return info?.accountType?.contract?.codeHash ?? null;
}

// The implementation a proxy or a beacon serves.
async function servedAt(at, target, beacon) {
  if (!beacon) {
    const slot = (await at.call.reviveApi.getStorage(target, ERC1967_IMPLEMENTATION_SLOT)).toJSON();
    return slot.ok ? `0x${slot.ok.slice(-40)}` : `0x${"0".repeat(40)}`;
  }
  const origin = api.createType("AccountId32", new Uint8Array(32));
  const r = (await at.call.reviveApi.call(origin, target, 0, null, null, BEACON_IMPLEMENTATION)).toJSON();
  const returned = r.result?.ok;
  if (!returned || (returned.flags?.bits ?? returned.flags) !== 0 || returned.data.length !== 66) {
    fail(`could not read the implementation of beacon ${target}`);
  }
  return `0x${returned.data.slice(-40)}`;
}

// The finalized block at which every implementation the plan names holds the plan's code. A step
// deploys its implementations right before this runs, and finality follows the deployment by
// several blocks.
async function finalizedWithImplementations() {
  const deadline = Date.now() + waitSeconds * 1000;
  for (;;) {
    const head = await api.rpc.chain.getFinalizedHead();
    const at = await api.at(head);
    let missing = null;
    for (let i = 0; i < plan.implementation.length; i++) {
      const codehash = await codehashAt(at, plan.implementation[i]);
      if (codehash === null) {
        missing = plan.label[i];
      } else if (!same(codehash, plan.codehash[i])) {
        fail(`${plan.implementation[i]} holds other code than the plan records for ${plan.label[i]}`);
      }
    }
    if (missing === null) return { head, at };
    if (Date.now() > deadline) {
      fail(`the implementation of ${missing} is not on the finalized chain after ${waitSeconds} seconds`);
    }
    await sleep(6000);
  }
}

const { head, at } = await finalizedWithImplementations();
const blockNumber = (await api.rpc.chain.getHeader(head)).number.toNumber();

// The plan describes one move, from `previous` to `implementation`. It is built from the first
// and its rollback from the second, so any other state means the plan does not describe the chain.
for (let i = 0; i < plan.proxy.length; i++) {
  const served = await servedAt(at, plan.proxy[i], plan.beacon[i]);
  const expected = args.rollback ? plan.implementation[i] : plan.previous[i];
  if (same(served, expected)) continue;
  if (args.rollback) {
    fail(`${plan.label[i]} serves ${served}, and the plan's rollback starts from ${expected}: the plan is not dispatched`);
  }
  if (same(served, plan.implementation[i])) fail(`${plan.label[i]} already serves ${served}: the plan is dispatched`);
  fail(`${plan.label[i]} serves ${served}, and the plan starts from ${expected}: plan the step again`);
}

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
  if (!exec) fail(`dry run rejected: ${JSON.stringify(r).slice(0, 300)}`);
  const info = exec.ok ?? exec.err.postInfo;
  return { ok: !!exec.ok, error: exec.err?.error, weight: weightOf(info.actualWeight) };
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

// A rollback runs in the code the plan installs, so it is proven here, after the plan's own
// calls, while the plan is still undispatched.
let rollbackLine = null;
if (!args.rollback && rollback.length > 0) {
  const undone = await dryRun([...sized, ...rollback.map((call) => reviveCall(call, MEASURE_LIMIT))]);
  if (!undone.ok) fail(`the plan's rollback fails under Root after the plan: ${errorName(undone.error)}`);
  rollbackLine = `The plan's rollback (${rollback.length} calls), dry-run as Root after this batch: **passes**.`;
}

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
await api.disconnect();

if (refShare > 100 || proofShare > 100) {
  fail(
    `the batch declares ${refShare}% of the largest extrinsic's ref time and ${proofShare}% of its proof size: split the plan into smaller steps`,
  );
}

const lines = [
  `### Root call for ${title}`,
  "",
  `Dry-run as Root at finalized block ${blockNumber} of \`${args.url}\`: **passes**.`,
  `The batch declares ${refShare}% of the largest extrinsic's ref time and ${proofShare}% of its proof size.`,
];
if (rollbackLine) lines.push(rollbackLine);
if (plan.proxy.length > 0) {
  const from = args.rollback ? plan.implementation : plan.previous;
  const to = args.rollback ? plan.previous : plan.implementation;
  lines.push(
    "",
    "| Upgrade | From | To |",
    "|---|---|---|",
    ...plan.label.map((label, i) => `| ${label} | \`${from[i]}\` | \`${to[i]}\` |`),
  );
}
lines.push(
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
);
if (sudo) {
  const hex = sudo.method.toHex();
  lines.push("", "The same batch in `Sudo.sudo`:", "", "```", hex, "```");
  const link = `https://polkadot.js.org/apps/?rpc=${encodeURIComponent(args.url)}#/extrinsics/decode/${hex}`;
  if (link.length <= MAX_LINK_LENGTH) lines.push("", `[Decode it in Polkadot-JS Apps](${link})`);
}
finish(lines.join("\n"), 0);

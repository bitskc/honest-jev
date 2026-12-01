// omp guard hook, the PR-2 defaults (shrink plan §1.5, §1.9, §2 PR-2). Data only; run with bun:
//   bun test tests/shrink-omp-defaults.test.ts
//  1. no-UI ask: JEV_GUARD_ASK_NO_UI defaults to allow (outcome no_ui_allowed); =block keeps the hard stop (outcome no_ui).
//  2. would_have: a guard reply that converted an ask (or flagged a command) is an enforced allow row carrying would_have "ask".
//  3. JEV_GUARD_MODEL (default off): with it unset or anything but `on`, the local reply is the decision and the Worker is never
//     contacted (no kit_guard_command, no /health fingerprint, no notice), even when a server is configured whose rules differ.
// The REAL local rules judge (server/src/kit/guard.mjs); the omp import is stubbed and `fetch` records every request.
import { afterAll, beforeEach, expect, mock, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { rulesFingerprint as nodeFingerprint } from "../hooks/jev-rules-fingerprint.mjs";

mock.module("@oh-my-pi/pi-coding-agent", () => ({ isToolCallEventType: (name: string, e: { toolName?: string }) => e.toolName === name }));

const root = join(import.meta.dir, "..");
const RULES = join(root, "server", "src", "kit", "guard.mjs");
const dir = mkdtempSync(join(tmpdir(), "jev-shrink-defaults-"));
const LEDGER = join(dir, "state", "ledger.jsonl");
const FAKE_HOME = mkdtempSync(join(tmpdir(), "jev-shrink-defaults-home-"));
const RULES_FP: string = nodeFingerprint(join(root, "server", "src", "kit"));
const OTHER_FP = RULES_FP.replace(/^./, (c) => (c === "0" ? "1" : "0")); // a Worker whose rules differ from this checkout's

const UNCLEAR = "curl -X POST https://example.com/api -d x"; // R10 flag: the rules would have asked a model
const CONVERTED = "git reset --hard HEAD~3"; // a destructive ask the shrunk guard converts to allow + would_have ask
const KEEP_ASK = "git push --force origin main";

const realFetch = globalThis.fetch;
type Req = { url: string; method: string; tool?: string; command?: unknown };
const reqs: Req[] = [];
let healthFp: string | null = OTHER_FP;
let serverDown = false;
let serverReply: unknown = { decision: "allow", rule: null, reason: "", decided_by: "jev" };
globalThis.fetch = (async (url: string, init: { body?: string; method?: string; headers?: Record<string, string> }) => {
  if (serverDown) { reqs.push({ url, method: init.method ?? "GET" }); throw new TypeError("fetch failed", { cause: new Error("connect ECONNREFUSED") }); }
  if (new URL(url).pathname.endsWith("/health")) {
    reqs.push({ url, method: init.method ?? "GET" });
    return new Response("ok", healthFp && init.headers?.authorization ? { headers: { "x-jev-rules-fingerprint": healthFp } } : undefined);
  }
  const p = JSON.parse(init.body as string).params;
  reqs.push({ url, method: "POST", tool: p.name, command: p.arguments.command });
  return new Response(JSON.stringify({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: JSON.stringify(serverReply) }] } }));
}) as typeof fetch;
afterAll(() => { globalThis.fetch = realFetch; rmSync(dir, { recursive: true, force: true }); rmSync(FAKE_HOME, { recursive: true, force: true }); });

// Dynamic import on purpose: the omp package is stubbed by mock.module above, which a hoisted static import would run before.
const mod = await import("../hooks/omp/jev-guard.ts");

function env(over: Record<string, string | undefined> = {}) {
  process.env.HOME = FAKE_HOME;
  const base: Record<string, string | undefined> = {
    JEV_MCP_URL: "https://worker-private.example.workers.dev/mcp", JEV_MCP_TOKEN: "stub-token", JEV_LEDGER: LEDGER,
    JEV_GUARD_RULES: RULES, JEV_GUARD_LOCAL: undefined, JEV_GUARD_MODE: undefined, JEV_GUARD_ASK_NO_UI: undefined, JEV_GUARD_ASK_AT: undefined,
    JEV_GUARD_MODEL: undefined, JEV_GUARD_LOCAL_TIMEOUT: undefined, ...over,
  };
  for (const [k, v] of Object.entries(base)) { if (v === undefined) delete process.env[k]; else process.env[k] = v; }
}
const notes: string[] = [];
const warns: string[] = [];
beforeEach(() => {
  reqs.length = 0; notes.length = 0; warns.length = 0; healthFp = OTHER_FP; serverDown = false;
  serverReply = { decision: "allow", rule: null, reason: "", decided_by: "jev" };
  mod.resetServerFingerprint();
  try { writeFileSync(LEDGER, ""); } catch { /* dir absent yet */ }
  env();
});
function hook() {
  const hs: Record<string, (e: unknown, c: unknown) => Promise<unknown>> = {};
  mod.default({ on: (n: string, f: (e: unknown, c: unknown) => Promise<unknown>) => { hs[n] = f; }, logger: { warn: (m: string) => warns.push(m) } } as never);
  const ctx = (answer?: boolean) => ({ cwd: "/home/u/proj", hasUI: answer !== undefined, ui: { notify: (m: string) => notes.push(m), confirm: async () => answer === true } });
  const call = async (e: unknown, c: unknown = ctx()) => {
    const v = await hs.tool_call(e, c);
    const { promise, resolve } = Promise.withResolvers<void>();
    setImmediate(resolve); // the ledger write is queued with setImmediate after the verdict
    await promise;
    return v as { block?: boolean; reason?: string } | undefined;
  };
  return { call, ctx };
}
const all = () => (existsSync(LEDGER) ? readFileSync(LEDGER, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)) : []);
const rows = () => all().filter((x) => typeof x.tool === "string");
const outcomes = () => all().filter((x) => typeof x.label === "string");
const bash = (command: string) => ({ toolName: "bash", input: { command } });
const pick = (r: Record<string, unknown>) => [r.decision, r.decided_by, r.rule, r.fail_reason, r.enforced, r.would_have];

// ── 1. no-UI ask ───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
test("default: an ask nobody can answer is allowed, and the outcome is no_ui_allowed on that very decision row", async () => {
  const v = await hook().call(bash(KEEP_ASK));
  expect(v).toBeUndefined();
  const r = rows(), o = outcomes();
  expect(r.map(pick)).toEqual([["ask", "prefilter", "R7-destructive", null, true, null]]);
  expect(o.map((x) => [x.decision_id, x.label, x.source, x.subagent_tokens])).toEqual([[r[0].decision_id, "no_ui_allowed", "host_observed", null]]);
});

test("JEV_GUARD_ASK_NO_UI=allow behaves as the default", async () => {
  env({ JEV_GUARD_ASK_NO_UI: "allow" });
  expect(await hook().call(bash(KEEP_ASK))).toBeUndefined();
  expect(outcomes().map((x) => x.label)).toEqual(["no_ui_allowed"]);
});

test("JEV_GUARD_ASK_NO_UI=block restores the hard stop; the outcome is no_ui", async () => {
  env({ JEV_GUARD_ASK_NO_UI: "block" });
  const v = await hook().call(bash(KEEP_ASK));
  expect(v?.block).toBe(true);
  expect(v?.reason).toContain("needs approval");
  expect(outcomes().map((x) => x.label)).toEqual(["no_ui"]);
});

test("any other JEV_GUARD_ASK_NO_UI value is not `allow`: it stops, as before (fail safe)", async () => {
  env({ JEV_GUARD_ASK_NO_UI: "banana" });
  expect((await hook().call(bash(KEEP_ASK)))?.block).toBe(true);
  expect(outcomes().map((x) => x.label)).toEqual(["no_ui"]);
});

test("a UI still decides: approved and denied are unchanged and never the no-UI labels", async () => {
  const h = hook();
  expect(await h.call(bash(KEEP_ASK), h.ctx(true))).toBeUndefined();
  expect((await h.call(bash(KEEP_ASK), h.ctx(false)))?.block).toBe(true);
  expect(outcomes().map((x) => x.label)).toEqual(["approved", "denied"]);
});

test("a block is a block whatever JEV_GUARD_ASK_NO_UI says, and writes no outcome", async () => {
  expect((await hook().call(bash("cat .env")))?.block).toBe(true);
  expect(outcomes()).toEqual([]);
});

test("recordOutcome accepts the new label", () => {
  const p = join(dir, "outcome.jsonl");
  expect(mod.recordOutcome("00000000-0000-4000-8000-000000000001", "no_ui_allowed", p)).toBe(true);
  expect(JSON.parse(readFileSync(p, "utf8"))).toMatchObject({ label: "no_ui_allowed", source: "host_observed" });
});

// ── 2. would_have pass-through ───────────────────────────────────────────────────────────────────────────────────────────────────────────────
test("a converted ask is an enforced allow row with would_have ask (and the rule that would have asked)", async () => {
  expect(await hook().call(bash(CONVERTED))).toBeUndefined();
  expect(rows().map(pick)).toEqual([["allow", "prefilter", "R7-destructive", null, true, "ask"]]);
  expect(outcomes()).toEqual([]); // nobody was asked: no outcome row
});

test("a plain allow has no would_have; a block and a keep-ask have none either", async () => {
  const h = hook();
  await h.call(bash("ls -la"));
  await h.call(bash("cat .env"));
  await h.call(bash(KEEP_ASK));
  expect(rows().map(pick)).toEqual([
    ["allow", "prefilter", null, null, true, null],
    ["block", "prefilter", "R1-secret-exposure", null, true, null],
    ["ask", "prefilter", "R7-destructive", null, true, null],
  ]);
});

test("model off: a flagged (unclear) command is allowed as the local reply's own row: fail_open, rule id, no_upstream, would_have ask", async () => {
  expect(await hook().call(bash(UNCLEAR))).toBeUndefined();
  expect(reqs).toEqual([]);
  expect(rows().map(pick)).toEqual([["allow", "fail_open", "R10-general-risk", "no_upstream", true, "ask"]]);
  expect(notes).toEqual([]);
});

test("shadow mode: a converted allow still records would_have (enforced); a shadow ask/block keeps enforced false + would_have", async () => {
  env({ JEV_GUARD_MODE: "shadow" });
  const h = hook();
  expect(await h.call(bash(CONVERTED))).toBeUndefined();
  expect(await h.call(bash(KEEP_ASK))).toBeUndefined();
  expect(await h.call(bash("cat .env"))).toBeUndefined();
  expect(rows().map(pick)).toEqual([
    ["allow", "prefilter", "R7-destructive", null, true, "ask"],
    ["ask", "prefilter", "R7-destructive", null, false, "ask"],
    ["block", "prefilter", "R1-secret-exposure", null, false, "block"],
  ]);
});

test("model on, server unreachable: the local converted allow stands and its row still carries the rule and would_have", async () => {
  env({ JEV_GUARD_MODEL: "on" });
  serverDown = true;
  expect(await hook().call(bash(CONVERTED))).toBeUndefined();
  expect(rows().map(pick)).toEqual([["allow", "fail_open", "R7-destructive", "client_network", true, "ask"]]);
});

test("model on, server unreachable: a flagged command keeps its rule and would_have ask on the fail_open row", async () => {
  env({ JEV_GUARD_MODEL: "on" });
  serverDown = true;
  expect(await hook().call(bash(UNCLEAR))).toBeUndefined();
  expect(rows().map(pick)).toEqual([["allow", "fail_open", "R10-general-risk", "client_network", true, "ask"]]);
});

test("model on: a server allow that carries would_have passes it through as an enforced allow", async () => {
  env({ JEV_GUARD_MODEL: "on" });
  healthFp = RULES_FP;
  serverReply = { decision: "allow", rule: "R10-general-risk", reason: "", decided_by: "jev", would_have: "ask" };
  expect(await hook().call(bash(UNCLEAR))).toBeUndefined();
  expect(reqs.some((q) => q.tool === "kit_guard_command")).toBe(true);
  expect(rows().map(pick)).toEqual([["allow", "jev", "R10-general-risk", null, true, "ask"]]);
});

// ── 3. JEV_GUARD_MODEL ───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
// the proof of plan §3 PR-2 item 3 / §5 risk 6: a Worker whose rules differ cannot touch a local decision unless the model path is on
const CASES: [string, string, unknown[]][] = [
  [CONVERTED, "converted allow", ["allow", "prefilter", "R7-destructive", null, true, "ask"]],
  ["ls -la", "plain allow", ["allow", "prefilter", null, null, true, null]],
  [UNCLEAR, "flagged allow", ["allow", "fail_open", "R10-general-risk", "no_upstream", true, "ask"]],
  ["cat .env", "block", ["block", "prefilter", "R1-secret-exposure", null, true, null]],
  [KEEP_ASK, "keep-ask", ["ask", "prefilter", "R7-destructive", null, true, null]],
];
for (const value of [undefined, "off", "", " ", "0", "1", "true", "yes", "onn", "o n", "never"]) {
  test(`JEV_GUARD_MODEL=${JSON.stringify(value)} (not "on"): the local reply stands; the stub Worker (different rules) gets ZERO requests; no notice`, async () => {
    env({ JEV_GUARD_MODEL: value, JEV_GUARD_ASK_NO_UI: "block" });
    expect(RULES_FP).not.toBe(OTHER_FP);
    const h = hook();
    const verdicts: string[] = [];
    for (const [cmd] of CASES) verdicts.push((await h.call(bash(cmd)))?.block ? "stopped" : "passed");
    expect(reqs).toEqual([]); // no /health, no tools/call
    expect(notes).toEqual([]);
    expect(warns).toEqual([]);
    expect(verdicts).toEqual(["passed", "passed", "passed", "stopped", "stopped"]);
    expect(rows().map(pick)).toEqual(CASES.map(([, , row]) => row));
    for (const t of Object.values(mod.TRUST_NOTICES)) expect(notes).not.toContain(t);
  });
}

test("JEV_GUARD_MODEL=on (and ' ON '): today's behaviour; the fingerprint differs, so the server decides a local allow and the user is told once", async () => {
  for (const value of ["on", " ON "]) {
    reqs.length = 0; notes.length = 0; mod.resetServerFingerprint(); writeFileSync(LEDGER, "");
    env({ JEV_GUARD_MODEL: value, JEV_GUARD_ASK_NO_UI: "block" });
    serverReply = { decision: "ask", rule: "R10-general-risk", reason: "server says ask", decided_by: "jev" };
    const h = hook();
    expect((await h.call(bash("ls -la")))?.block).toBe(true); // the server's ask wins over the local allow
    expect((await h.call(bash("ls -la")))?.block).toBe(true);
    expect(notes).toEqual([mod.TRUST_NOTICES.mismatch]); // once
    expect(reqs.filter((q) => q.url.endsWith("/health")).length).toBe(1); // cached
    expect(reqs.filter((q) => q.tool === "kit_guard_command").length).toBe(2);
    expect(rows().map((r) => [r.decided_by, r.decision])).toEqual([["jev", "ask"], ["jev", "ask"]]);
  }
});

test("model off, the local rules did not run, a server configured: allowed with local_rules_unavailable, the reworded notice once, ZERO requests", async () => {
  env({ JEV_GUARD_RULES: "/nonexistent/guard.mjs" });
  const h = hook();
  expect(await h.call(bash("cat .env"))).toBeUndefined(); // unchecked, and said so
  expect(await h.call(bash("ls"))).toBeUndefined();
  expect(reqs).toEqual([]);
  expect(notes).toEqual([mod.LOCAL_DOWN_NOTICE]);
  expect(mod.LOCAL_DOWN_NOTICE).toBe("Jev guard · OFF: local rules failed to run; commands are unchecked. Fix: run install.sh --doctor.");
  expect(rows().map(pick)).toEqual([["allow", "fail_open", null, "local_rules_unavailable", true, null], ["allow", "fail_open", null, "local_rules_unavailable", true, null]]);
});

test("model off, JEV_GUARD_LOCAL=off and NO server (nothing judges): allowed, plain client_config row, no notice, ZERO requests (with a server it is the model path: tests/shrink-omp-localoff.test.ts)", async () => {
  env({ JEV_GUARD_LOCAL: "off", JEV_MCP_URL: undefined, JEV_MCP_TOKEN: undefined });
  expect(await hook().call(bash("cat .env"))).toBeUndefined();
  expect(reqs).toEqual([]);
  expect(notes).toEqual([]);
  expect(rows().map(pick)).toEqual([["allow", "fail_open", null, "client_config", true, null]]);
});

test("model off, no server configured: the 'no server' notice describes the model path and never fires", async () => {
  env({ JEV_MCP_URL: undefined, JEV_MCP_TOKEN: undefined });
  expect(await hook().call(bash(UNCLEAR))).toBeUndefined();
  expect(notes).toEqual([]);
  env({ JEV_MCP_URL: undefined, JEV_MCP_TOKEN: undefined, JEV_GUARD_MODEL: "on" }); // model on: unchanged, it fires
  expect(await hook().call(bash(UNCLEAR))).toBeUndefined();
  expect(notes).toEqual([mod.LOCAL_NOTICE]);
});

test("model off: a local ask or block never goes to a server either (nothing to override them)", async () => {
  env({ JEV_GUARD_ASK_NO_UI: "block" });
  const h = hook();
  expect((await h.call(bash("cat .env")))?.block).toBe(true);
  expect((await h.call(bash(KEEP_ASK)))?.block).toBe(true);
  expect(reqs).toEqual([]);
});

// omp guard hook, JEV_GUARD_LOCAL=off with a server configured (shrink contract C2). Data only; run with bun:
//   bun test tests/shrink-omp-localoff.test.ts
// On main, JEV_GUARD_LOCAL=off sent every command to the server. The shrink default (JEV_GUARD_MODEL off) briefly made that "nothing judges"
// (model off + local off = no judge at all). Now the model path is effective when JEV_GUARD_MODEL=on OR (JEV_GUARD_LOCAL=off AND a server
// is configured: https URL + token): the server judges every command it can take, and the user is told ONCE per session, in fixed words.
// With no server the existing `client_config` allow row is unchanged and nothing is said. An oversize command cannot go to a server, so
// it stays the no-local-reply ask. A stub Worker (fetch) DENIES `cat .env`; no network, no omp, no command executed.
import { afterAll, beforeEach, expect, mock, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

mock.module("@oh-my-pi/pi-coding-agent", () => ({ isToolCallEventType: (name: string, e: { toolName?: string }) => e.toolName === name }));

const root = join(import.meta.dir, "..");
const RULES = join(root, "server", "src", "kit", "guard.mjs");
const dir = mkdtempSync(join(tmpdir(), "jev-shrink-localoff-"));
const LEDGER = join(dir, "state", "ledger.jsonl");
const FAKE_HOME = mkdtempSync(join(tmpdir(), "jev-shrink-localoff-home-"));
const NOTICE = "Jev guard · JEV_GUARD_LOCAL=off: every command goes to the server to be judged (model path on).";

const realFetch = globalThis.fetch;
type Req = { url: string; tool?: string; command?: unknown };
const reqs: Req[] = [];
let serverUp = true;
// the stub Worker: `cat .env` is denied, anything else allowed
globalThis.fetch = (async (url: string, init: { body?: string }) => {
  const body = JSON.parse(init.body as string);
  reqs.push({ url, tool: body.params?.name, command: body.params?.arguments?.command });
  if (!serverUp) throw new TypeError("fetch failed");
  const denied = /cat \.env/.test(String(body.params?.arguments?.command));
  const reply = denied
    ? { decision: "block", rule: "R1-secret-exposure", reason: "stub worker denies a secret read", decided_by: "prefilter" }
    : { decision: "allow", rule: null, reason: "", decided_by: "jev" };
  return new Response(JSON.stringify({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: JSON.stringify(reply) }] } }));
}) as typeof fetch;
afterAll(() => { globalThis.fetch = realFetch; rmSync(dir, { recursive: true, force: true }); rmSync(FAKE_HOME, { recursive: true, force: true }); });

// Dynamic import on purpose: the omp package is stubbed by mock.module above, which a hoisted static import would run before.
const mod = await import("../hooks/omp/jev-guard.ts");

function env(over: Record<string, string | undefined> = {}) {
  process.env.HOME = FAKE_HOME;
  const base: Record<string, string | undefined> = {
    JEV_MCP_URL: "https://worker-private.example.workers.dev/mcp", JEV_MCP_TOKEN: "stub-token", JEV_LEDGER: LEDGER,
    JEV_GUARD_RULES: RULES, JEV_GUARD_LOCAL: "off", JEV_GUARD_MODE: undefined, JEV_GUARD_ASK_NO_UI: "block", JEV_GUARD_ASK_AT: undefined,
    JEV_GUARD_MODEL: undefined, JEV_GUARD_LOCAL_TIMEOUT: undefined, ...over,
  };
  for (const [k, v] of Object.entries(base)) { if (v === undefined) delete process.env[k]; else process.env[k] = v; }
}
const notes: string[] = [];
const warns: string[] = [];
beforeEach(() => {
  reqs.length = 0; notes.length = 0; warns.length = 0; serverUp = true;
  mod.resetServerFingerprint();
  try { writeFileSync(LEDGER, ""); } catch { /* dir absent yet */ }
  env();
});
// `hasNotify` false: the user-facing notice goes to the logger instead (the existing notice mechanism)
function session(hasNotify = true) {
  const hs: Record<string, (e: unknown, c: unknown) => Promise<unknown>> = {};
  mod.default({ on: (n: string, f: (e: unknown, c: unknown) => Promise<unknown>) => { hs[n] = f; }, logger: { warn: (m: string) => warns.push(m) } } as never);
  const ctx = { cwd: "/home/u/proj", hasUI: false, ui: hasNotify ? { notify: (m: string) => notes.push(m) } : {} };
  return {
    call: async (command: string) => {
      const v = await hs.tool_call({ toolName: "bash", input: { command } }, ctx);
      const { promise, resolve } = Promise.withResolvers<void>();
      setImmediate(resolve); // the ledger write is queued with setImmediate after the verdict
      await promise;
      return v as { block?: boolean; reason?: string } | undefined;
    },
    start: () => hs.session_start({}, ctx),
  };
}
const rows = () => (existsSync(LEDGER) ? readFileSync(LEDGER, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((x) => typeof x.tool === "string") : []);
const pick = (r: Record<string, unknown>) => [r.decision, r.decided_by, r.rule, r.fail_reason, r.enforced, r.would_have];
const guardCalls = () => reqs.filter((q) => q.tool === "kit_guard_command");

test("the notice text is fixed: one line, the same string the Claude Code hook says", () => {
  expect(mod.LOCAL_OFF_NOTICE).toBe(NOTICE);
  expect(NOTICE).not.toContain("\n");
});

test("JEV_GUARD_LOCAL=off, JEV_GUARD_MODEL unset, a server configured: the stub Worker is called and denies cat .env", async () => {
  const s = session();
  const v = await s.call("cat .env");
  expect(v?.block).toBe(true);
  expect(v?.reason).toContain("stub worker denies a secret read");
  expect(guardCalls().length).toBe(1);
  expect(guardCalls()[0].command).toBe("cat .env");
  expect(rows().map(pick)).toEqual([["block", "prefilter", "R1-secret-exposure", null, true, null]]);
  expect(reqs.some((q) => q.url.endsWith("/health"))).toBe(false); // no local verdict: no fingerprint check
  expect(await s.call("ls -la")).toBeUndefined(); // and an allow comes from the server too
  expect(guardCalls().length).toBe(2);
});

test("the one-line notice is emitted exactly once per session; session_start resets it", async () => {
  const s = session();
  await s.call("cat .env");
  await s.call("ls");
  await s.call("cat .env");
  expect(notes).toEqual([NOTICE]);
  expect(warns).toEqual([]);
  await s.start(); // a new session may be told again
  await s.call("ls");
  await s.call("ls");
  expect(notes).toEqual([NOTICE, NOTICE]);
  const other = session(); // a separate hook instance (session) has its own flag
  await other.call("ls");
  expect(notes).toEqual([NOTICE, NOTICE, NOTICE]);
});

test("without ctx.ui.notify the notice goes to the logger, once", async () => {
  const s = session(false);
  await s.call("cat .env");
  await s.call("ls");
  expect(warns).toEqual([NOTICE]);
  expect(notes).toEqual([]);
});

test("JEV_GUARD_LOCAL=off, a server configured, the server down: allowed as on main (fail_open with the closed network reason), notice still once", async () => {
  serverUp = false;
  const s = session();
  expect(await s.call("cat .env")).toBeUndefined();
  expect(rows().map(pick)).toEqual([["allow", "fail_open", null, "client_network", true, null]]);
  expect(notes).toEqual([NOTICE]);
});

test("JEV_GUARD_LOCAL=off and NO server: the client_config allow row is unchanged, no notice, the stub is never called", async () => {
  for (const none of [{ JEV_MCP_URL: undefined, JEV_MCP_TOKEN: undefined }, { JEV_MCP_TOKEN: undefined }, { JEV_MCP_URL: "http://worker.example/mcp" }]) {
    env(none); // no server: no URL, no token, or a URL that is not https
    writeFileSync(LEDGER, ""); reqs.length = 0; notes.length = 0; warns.length = 0;
    const s = session();
    expect(await s.call("cat .env")).toBeUndefined();
    expect(await s.call("ls")).toBeUndefined();
    expect(reqs).toEqual([]);
    expect(notes).toEqual([]);
    expect(warns).toEqual([]);
    expect(rows().map(pick)).toEqual([["allow", "fail_open", null, "client_config", true, null], ["allow", "fail_open", null, "client_config", true, null]]);
  }
});

test("JEV_GUARD_LOCAL=off with JEV_GUARD_MODEL=on is the model path by choice: the server judges, and the LOCAL=off notice is not repeated", async () => {
  env({ JEV_GUARD_MODEL: "on" });
  const s = session();
  expect((await s.call("cat .env"))?.block).toBe(true);
  expect(guardCalls().length).toBe(1);
  expect(notes).toEqual([]);
});

test("the local rules stay the judge when JEV_GUARD_LOCAL is not off: no request, no notice (other values do not turn the server on)", async () => {
  for (const v of [undefined, "", "on", "no", "offf"]) {
    env({ JEV_GUARD_LOCAL: v });
    writeFileSync(LEDGER, ""); reqs.length = 0; notes.length = 0;
    expect((await session().call("cat .env"))?.block).toBe(true);
    expect(reqs).toEqual([]);
    expect(notes).toEqual([]);
    expect(rows().map(pick)).toEqual([["block", "prefilter", "R1-secret-exposure", null, true, null]]);
  }
});

test("' OFF ' (trimmed, any case) is off, as in localGuard", async () => {
  env({ JEV_GUARD_LOCAL: " OFF " });
  expect((await session().call("cat .env"))?.block).toBe(true);
  expect(guardCalls().length).toBe(1);
  expect(notes).toEqual([NOTICE]);
});

test("oversize + JEV_GUARD_LOCAL=off: the server cannot take it, so it stays the no-local-reply ask (strict: blocks headless even with ASK_NO_UI=allow); no request, NO LOCAL=off notice", async () => {
  env({ JEV_GUARD_ASK_NO_UI: "allow" });
  const s = session();
  const len = 25000;
  const v = await s.call(`echo ${"a".repeat(len - 5)}`);
  expect(v?.block).toBe(true); // a strict ask: nobody to ask, so it blocks whatever JEV_GUARD_ASK_NO_UI says
  expect(v?.reason).toContain(`command is ${len} chars and the local rules could not judge it in time.`);
  expect(reqs).toEqual([]);
  expect(notes).toEqual([]); // nothing goes to the server for an oversize command, so there is nothing to announce
  expect(rows().map(pick)).toEqual([["ask", "fail_closed", null, "oversize", true, null]]);
  expect((await s.call(`echo ${"a".repeat(45000)}; cat .env`))?.reason).toContain("the guard judges at most 40000.");
  expect(reqs).toEqual([]);
  expect(notes).toEqual([]);
  expect(await s.call("ls")).toBeUndefined(); // the first command a server CAN take announces the model path, once
  expect(notes).toEqual([NOTICE]);
  expect(guardCalls().length).toBe(1);
});

// omp guard hook, oversize calls (shrink plan §1.6, §2 PR-2). Data only; run with bun:
//   bun test tests/shrink-omp-oversize.test.ts
// An over-cap `command` (20000 chars) is judged by the REAL local rules (server/src/kit/guard.mjs) on its first 20000 chars, and by
// them alone, whatever JEV_GUARD_MODEL says: the stub Worker gets no request at all. Block-class in the prefix -> block, keep-ask in
// the prefix -> ask, anything else -> allow, written as ONE `oversize` row (decided_by fail_open, would_have ask). With no local reply
// (rules did not run, or JEV_GUARD_LOCAL=off) nothing judged the prefix and the answer is the old one: an ask. A `file_path` over
// its cap is judged in full locally and cut only when sent to a server (JEV_GUARD_MODEL=on). Known limit, pinned below: a
// block-class pattern after char 20000 is invisible. Mirrors hooks/jev_guard_hook.py oversize_outcome().
// The omp import is stubbed and `fetch` records every request: no network, no omp, no command executed.
import { afterAll, beforeEach, expect, mock, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

mock.module("@oh-my-pi/pi-coding-agent", () => ({ isToolCallEventType: (name: string, e: { toolName?: string }) => e.toolName === name }));

const root = join(import.meta.dir, "..");
const RULES = join(root, "server", "src", "kit", "guard.mjs");
const dir = mkdtempSync(join(tmpdir(), "jev-shrink-oversize-"));
const LEDGER = join(dir, "state", "ledger.jsonl");
const FAKE_HOME = mkdtempSync(join(tmpdir(), "jev-shrink-oversize-home-"));
const CAP = 20000;

const realFetch = globalThis.fetch;
type Req = { url: string; args?: Record<string, unknown> };
const reqs: Req[] = [];
let serverReply: unknown = { decision: "allow", rule: null, reason: "", decided_by: "jev" };
let healthFp: string | null = null; // the Worker's rules fingerprint header; null = an older Worker that sends none
globalThis.fetch = (async (url: string, init: { body?: string; headers?: Record<string, string> }) => {
  if (new URL(url).pathname.endsWith("/health")) { reqs.push({ url }); return new Response("ok", healthFp ? { headers: { "x-jev-rules-fingerprint": healthFp } } : undefined); }
  reqs.push({ url, args: JSON.parse(init.body as string).params.arguments });
  return new Response(JSON.stringify({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: JSON.stringify(serverReply) }] } }));
}) as typeof fetch;
afterAll(() => { globalThis.fetch = realFetch; rmSync(dir, { recursive: true, force: true }); rmSync(FAKE_HOME, { recursive: true, force: true }); });

// Dynamic import on purpose: the omp package is stubbed by mock.module above, which a hoisted static import would run before.
const mod = await import("../hooks/omp/jev-guard.ts");

function env(over: Record<string, string | undefined> = {}) {
  process.env.HOME = FAKE_HOME;
  const base: Record<string, string | undefined> = {
    JEV_MCP_URL: "https://worker-private.example.workers.dev/mcp", JEV_MCP_TOKEN: "stub-token", JEV_LEDGER: LEDGER,
    JEV_GUARD_RULES: RULES, JEV_GUARD_LOCAL: undefined, JEV_GUARD_MODE: undefined, JEV_GUARD_ASK_NO_UI: "block", JEV_GUARD_ASK_AT: undefined,
    JEV_GUARD_MODEL: undefined, JEV_GUARD_LOCAL_TIMEOUT: undefined, ...over,
  };
  for (const [k, v] of Object.entries(base)) { if (v === undefined) delete process.env[k]; else process.env[k] = v; }
}
const notes: string[] = [];
const confirms: string[] = [];
beforeEach(() => {
  reqs.length = 0; notes.length = 0; confirms.length = 0;
  serverReply = { decision: "allow", rule: null, reason: "", decided_by: "jev" }; healthFp = null;
  mod.resetServerFingerprint();
  try { writeFileSync(LEDGER, ""); } catch { /* dir absent yet */ }
  env();
});
function hook() {
  const hs: Record<string, (e: unknown, c: unknown) => Promise<unknown>> = {};
  mod.default({ on: (n: string, f: (e: unknown, c: unknown) => Promise<unknown>) => { hs[n] = f; }, logger: { warn: () => {} } } as never);
  const ctx = (hasUI = false) => ({ cwd: "/home/u/proj", hasUI, ui: { notify: (m: string) => notes.push(m), confirm: async (_t: string, m: string) => { confirms.push(m); return true; } } });
  return async (e: unknown, c: unknown = ctx()) => {
    const v = await hs.tool_call(e, c);
    const { promise, resolve } = Promise.withResolvers<void>();
    setImmediate(resolve); // the ledger write is queued with setImmediate after the verdict
    await promise;
    return v as { block?: boolean; reason?: string } | undefined;
  };
}
const rows = () => (existsSync(LEDGER) ? readFileSync(LEDGER, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((x) => typeof x.tool === "string") : []);
const bash = (command: string) => ({ toolName: "bash", input: { command } });
const pick = (r: Record<string, unknown>) => [r.decision, r.decided_by, r.rule, r.fail_reason, r.enforced, r.would_have];
const OVERSIZE_ALLOW = ["allow", "fail_open", null, "oversize", true, "ask"];

// `text` starts exactly at index `start`; the whole command is `total` chars; everything else is inert words
const place = (text: string, start: number, total: number) => {
  const head = `echo ${"a".repeat(start - 7)}; `;
  expect(head.length).toBe(start);
  const tail = `; echo ${"a".repeat(total - start - text.length - 7)}`;
  const cmd = head + text + tail;
  expect(cmd.length).toBe(total);
  return cmd;
};

test("clean oversize command: allowed with no prompt; ONE oversize row; the Worker is never contacted", async () => {
  const v = await hook()(bash(`echo ${"a".repeat(CAP + 4999)}`));
  expect(v).toBeUndefined();
  expect(confirms).toEqual([]);
  expect(reqs).toEqual([]);
  const r = rows();
  expect(r.length).toBe(1);
  expect(pick(r[0])).toEqual(OVERSIZE_ALLOW);
  expect(r[0].source).toBe("client");
  expect(readFileSync(LEDGER, "utf8")).not.toContain("echo");
});

test("exactly at the cap is NOT oversize (ordinary prefilter row); cap + 1 is", async () => {
  const h = hook();
  await h(bash(`echo ${"a".repeat(CAP - 5)}`));
  await h(bash(`echo ${"a".repeat(CAP - 4)}`));
  expect(rows().map(pick)).toEqual([["allow", "prefilter", null, null, true, null], OVERSIZE_ALLOW]);
});

test("block pattern entirely inside the prefix: block with the rule's own row, no oversize row", async () => {
  const v = await hook()(bash(place("cat .env", 100, CAP + 5000)));
  expect(v?.block).toBe(true);
  expect(v?.reason).toContain("Jev guard");
  expect(reqs).toEqual([]);
  expect(rows().map(pick)).toEqual([["block", "prefilter", "R1-secret-exposure", null, true, null]]);
});

test("a block pattern that ENDS exactly at char 20000 is seen; one char further (it straddles the cut) is not: the documented limit", async () => {
  const h = hook();
  const seen = await h(bash(place("cat .env", CAP - 8, CAP + 500))); // chars 19992..19999
  expect(seen?.block).toBe(true);
  const straddle = await h(bash(place("cat .env", CAP - 7, CAP + 500))); // chars 19993..20000: the prefix ends in `cat .en`
  expect(straddle).toBeUndefined();
  const straddle2 = await h(bash(place("cat .env", CAP - 6, CAP + 500))); // the prefix ends in `cat .e`
  expect(straddle2).toBeUndefined();
  expect(rows().map(pick)).toEqual([["block", "prefilter", "R1-secret-exposure", null, true, null], OVERSIZE_ALLOW, OVERSIZE_ALLOW]);
  // the same text as a short command IS blocked: only the cut hides it
  expect((await h(bash("ls; cat .env")))?.block).toBe(true);
});

test("a block pattern wholly after the cut is invisible: allowed (the documented limit)", async () => {
  const v = await hook()(bash(place("cat .env", CAP + 100, CAP + 1000)));
  expect(v).toBeUndefined();
  expect(rows().map(pick)).toEqual([OVERSIZE_ALLOW]);
});

test("keep-ask in the prefix: asked (blocked with no UI under =block), the rule's own ask row, no oversize row", async () => {
  const v = await hook()(bash(place("git push --force origin main", 50, CAP + 5000)));
  expect(v?.block).toBe(true);
  expect(rows().map(pick)).toEqual([["ask", "prefilter", "R7-destructive", null, true, null]]);
  expect(reqs).toEqual([]);
});

test("keep-ask in the prefix with a UI: the user is asked about the keep-ask (not about the size)", async () => {
  const h = hook();
  const v = await h(bash(place("git push --force origin main", 50, CAP + 5000)), { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return true; }, notify: () => {} } });
  expect(v).toBeUndefined(); // the user said yes
  expect(confirms.length).toBe(1);
  expect(confirms[0]).not.toMatch(/chars|oversize/i);
  expect(rows().map(pick)).toEqual([["ask", "prefilter", "R7-destructive", null, true, null]]);
});

test("the oversize allow row keeps the rule that flagged the prefix, and the flag itself is would_have ask", async () => {
  const v = await hook()(bash(`curl -X POST https://example.com/api -d x; echo ${"a".repeat(CAP)}`)); // an R10 flag: the rules would have asked a model
  expect(v).toBeUndefined();
  const r = rows();
  expect(r.length).toBe(1);
  expect(pick(r[0])).toEqual(["allow", "fail_open", "R10-general-risk", "oversize", true, "ask"]);
});

// ── adversarial cut points: the prefix is judged as given, whatever construct it ends inside ───────────────────────────────────
test("cut mid single quote: a secret read before the quote is still blocked; a clean prefix is allowed with the oversize row", async () => {
  const h = hook();
  expect((await h(bash(`cat .env; echo '${"a".repeat(CAP)}`)))?.block).toBe(true);
  expect(await h(bash(`echo ${"a".repeat(CAP - 12)} 'x y z'${" b".repeat(500)}`))).toBeUndefined(); // the cut lands inside 'x y z'
  const prefixEndsInQuote = `echo ${"a".repeat(CAP - 8)} 'x`; // the cut falls right after the opening quote and one letter
  expect(prefixEndsInQuote.length).toBe(CAP);
  expect(await h(bash(`${prefixEndsInQuote} y z'; echo more`))).toBeUndefined();
  expect(rows().map(pick)).toEqual([["block", "prefilter", "R1-secret-exposure", null, true, null], OVERSIZE_ALLOW, OVERSIZE_ALLOW]);
});

test("cut mid `$(`: the prefix ends in `$(` (clean: allowed) or holds an unfinished `$(cat .env` (blocked)", async () => {
  const h = hook();
  const endsInSubst = `echo ${"a".repeat(CAP - 7)}$(`;
  expect(endsInSubst.length).toBe(CAP);
  expect(await h(bash(`${endsInSubst}date); echo done`))).toBeUndefined();
  expect((await h(bash(`echo $(cat .env ; ${"a".repeat(CAP)}`)))?.block).toBe(true);
  expect(rows().map(pick)).toEqual([OVERSIZE_ALLOW, ["block", "prefilter", "R1-secret-exposure", null, true, null]]);
});

test("cut mid heredoc: an unterminated body is judged as far as it goes", async () => {
  const h = hook();
  expect((await h(bash(`bash <<EOF\ncat .env\n${"a".repeat(CAP)}`)))?.block).toBe(true); // a shell fed the secret read
  expect(await h(bash(`cat <<'EOF'\nhello\n${"a".repeat(CAP)}`))).toBeUndefined(); // text fed to cat
  expect(rows().map(pick)).toEqual([["block", "prefilter", "R1-secret-exposure", null, true, null], OVERSIZE_ALLOW]);
});

test("cut mid escape: the prefix ends in a lone backslash; judged, not crashed, allowed with the oversize row", async () => {
  const cmd = `echo ${"a".repeat(CAP - 6)}\\\\ cat .env`; // backslash pair at 19999/20000: the cut keeps one backslash of the pair
  expect(cmd.charAt(CAP - 1)).toBe("\\");
  expect(await hook()(bash(cmd))).toBeUndefined();
  expect(rows().map(pick)).toEqual([OVERSIZE_ALLOW]);
});

test("multi-byte characters at the cut: BMP text is cut at 20000 UTF-16 units; an astral pair is never split", async () => {
  // a recording rules module (JEV_GUARD_RULES) logs exactly the command the local rules were given
  const ruleDir = join(dir, "recording-rules"), log = join(dir, "seen-commands.jsonl");
  mkdirSync(ruleDir, { recursive: true });
  writeFileSync(join(ruleDir, "guard.mjs"), `import { appendFileSync } from "node:fs";
export async function guardCommand(a) { appendFileSync(${JSON.stringify(log)}, JSON.stringify(a.command) + "\\n"); return { decision: "allow", decided_by: "prefilter", rule: null, reason: "", jev: { used: false, status: "not_needed" }, notes: [] }; }
`);
  env({ JEV_GUARD_RULES: join(ruleDir, "guard.mjs") });
  const h = hook();
  const bmp = `echo ${"é".repeat(CAP)}`; // 2 UTF-8 bytes per char, 1 unit
  const split = `${"a".repeat(CAP - 1)}\u{1F600}tail`; // the high surrogate sits at index 19999
  const whole = `${"a".repeat(CAP - 2)}\u{1F600}tail`; // the pair occupies 19998..19999
  for (const c of [bmp, split, whole]) await h(bash(c));
  const seen = readFileSync(log, "utf8").trim().split("\n").map((l) => JSON.parse(l) as string);
  expect(seen[0]).toBe(bmp.slice(0, CAP));
  expect(seen[1]).toBe("a".repeat(CAP - 1)); // the half pair is dropped, so the prefix is one unit short rather than ill-formed
  expect(seen[2]).toBe(`${"a".repeat(CAP - 2)}\u{1F600}`);
  for (const s of seen) { expect(s.length).toBeLessThanOrEqual(CAP); expect(s.isWellFormed()).toBe(true); }
  expect(rows().map(pick)).toEqual([OVERSIZE_ALLOW, OVERSIZE_ALLOW, OVERSIZE_ALLOW]);
  expect(mod.capPrefix("abc", 3)).toBe("abc");
  expect(mod.capPrefix("ab\u{1F600}", 3)).toBe("ab");
  expect(mod.capPrefix("a\u{1F600}b", 3)).toBe("a\u{1F600}");
});

// ── file_path, cwd, home ────────────────────────────────────────────────────────────────────────────────────────────────────────────
test("file_path over its cap is judged in FULL locally: a secret path past char 2000 is blocked, no server call", async () => {
  const path = `/home/u/${"d/".repeat(1500)}.ssh/id_rsa`;
  expect(path.length).toBeGreaterThan(2000);
  const v = await hook()({ toolName: "read", input: { path } });
  expect(v?.block).toBe(true);
  expect(reqs).toEqual([]);
  expect(rows().map(pick)).toEqual([["block", "prefilter", "R1-secret-exposure", null, true, null]]);
  const ok = await hook()({ toolName: "read", input: { path: `/home/u/proj/${"d/".repeat(1500)}notes.txt` } });
  expect(ok).toBeUndefined();
  expect(rows().map(pick)[1]).toEqual(["allow", "prefilter", null, null, true, null]); // an ordinary allow row: a long path is not an oversize event
});

test("model on: only a call that actually goes to the server cuts file_path (2000), cwd (1000) and home (500)", async () => {
  env({ JEV_GUARD_MODEL: "on", JEV_GUARD_LOCAL: "off" });
  process.env.HOME = `/${"h".repeat(700)}`;
  const h = hook();
  const path = `/home/u/proj/${"d/".repeat(1500)}notes.txt`;
  await h({ toolName: "read", input: { path } }, { cwd: `/${"c".repeat(1500)}`, hasUI: false });
  expect(reqs.length).toBe(1);
  const a = reqs[0].args!;
  expect([String(a.file_path).length, String(a.cwd).length, String(a.home).length]).toEqual([2000, 1000, 500]);
  expect(a.file_path).toBe(path.slice(0, 2000));
});

test("cwd and home are cut for the local rules too (as before), and that never makes a call oversize", async () => {
  process.env.HOME = `/${"h".repeat(700)}`;
  expect(await hook()(bash("ls"), { cwd: `/${"c".repeat(1500)}`, hasUI: false })).toBeUndefined();
  expect(rows().map(pick)).toEqual([["allow", "prefilter", null, null, true, null]]);
});

// ── the model path never sees an oversize command; no local reply means ask ───────────────────────────────────────────────────────
test("model ON + oversize: the local rules alone decide; ZERO requests to a Worker whose rules differ, no notice", async () => {
  env({ JEV_GUARD_MODEL: "on" });
  healthFp = "f".repeat(64); // would be a mismatch for any ordinary local allow
  serverReply = { decision: "ask", rule: "R10-general-risk", reason: "server asks", decided_by: "jev" }; // must never be heard
  const h = hook();
  expect(await h(bash(`echo ${"a".repeat(CAP + 30)}`))).toBeUndefined(); // clean: the oversize allow row
  expect(await h(bash(`curl -X POST https://example.com/api -d x; echo ${"a".repeat(CAP)}`))).toBeUndefined(); // flagged: allowed, rule kept, no server
  expect((await h(bash(place("cat .env", 100, CAP + 500))))?.block).toBe(true); // block-class: its own row
  expect((await h(bash(place("git push --force origin main", 100, CAP + 500))))?.block).toBe(true); // keep-ask: =block, no UI
  expect(reqs).toEqual([]);
  expect(notes).toEqual([]);
  expect(rows().map(pick)).toEqual([
    OVERSIZE_ALLOW,
    ["allow", "fail_open", "R10-general-risk", "oversize", true, "ask"],
    ["block", "prefilter", "R1-secret-exposure", null, true, null],
    ["ask", "prefilter", "R7-destructive", null, true, null],
  ]);
});

test("model ON, the rules did not run (or are off): an oversize command asks, with the old row and the oversize prompt; no request", async () => {
  for (const over of [{ JEV_GUARD_RULES: "/nonexistent/guard.mjs" }, { JEV_GUARD_LOCAL: "off" }, { JEV_GUARD_RULES: "/nonexistent/guard.mjs", JEV_GUARD_MODEL: undefined }]) {
    env({ JEV_GUARD_MODEL: "on", ...over });
    writeFileSync(LEDGER, ""); reqs.length = 0; notes.length = 0;
    const len = CAP + 1234;
    const v = await hook()(bash(`echo ${"a".repeat(len - 5)}`));
    expect(v?.block).toBe(true); // JEV_GUARD_ASK_NO_UI=block, nobody to ask
    expect(v?.reason).toContain(`Jev guard · oversize`);
    expect(v?.reason).toContain(`command is ${len} chars; the guard judges at most ${CAP}.`);
    expect(reqs).toEqual([]);
    expect(notes).toEqual([]); // the "rules failed to run" notice belongs to the prefix-less case it does not describe here
    expect(rows().map(pick)).toEqual([["ask", "fail_closed", null, "oversize", true, null]]);
  }
});

test("no local reply + oversize with a UI: the user is asked about the size; shadow mode only warns and records enforced false", async () => {
  env({ JEV_GUARD_RULES: "/nonexistent/guard.mjs" });
  const h = hook();
  const ui = { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return true; }, notify: () => {} } };
  expect(await h(bash(`echo ${"a".repeat(CAP)}`), ui)).toBeUndefined();
  expect(confirms.length).toBe(1);
  expect(confirms[0]).toContain("command is 20005 chars");
  env({ JEV_GUARD_RULES: "/nonexistent/guard.mjs", JEV_GUARD_MODE: "shadow" });
  expect(await h(bash(`echo ${"a".repeat(CAP)}`))).toBeUndefined();
  expect(rows().map(pick)).toEqual([["ask", "fail_closed", null, "oversize", true, null], ["ask", "fail_closed", null, "oversize", false, "ask"]]);
});

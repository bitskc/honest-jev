// omp guard hook, oversize calls (shrink plan §1.6, §2 PR-2; whole-command local judgment). Data only; run with bun:
//   bun test tests/shrink-omp-oversize.test.ts
// The server schema cap (CAP = 20000 chars) only limits what is SENT to a server, and an over-cap `command` is never sent. The REAL local
// rules (server/src/kit/guard.mjs) judge the WHOLE command, never a cut of it, up to LOCAL_CAP = 40000 chars, whatever JEV_GUARD_MODEL says
// (the stub Worker gets no request at all): block-class anywhere -> block, keep-ask anywhere -> ask, anything else -> allow, written as ONE
// `oversize` row when the command is over CAP (decided_by fail_open, would_have ask). With no local reply (rules did not run, timed out, or
// JEV_GUARD_LOCAL=off and no model path) nothing judged it and the answer is an ask. Over LOCAL_CAP the rules do not run at all and the answer
// is an ask (fail closed). Padding (any filler before the dangerous part) therefore cannot hide it below 40000 chars. A `file_path` over its
// cap is judged in full locally and cut only when sent to a server (JEV_GUARD_MODEL=on). Mirrors hooks/jev_guard_hook.py oversize_outcome().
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
const CAP = 20000; // what a server accepts
const LOCAL_CAP = 40000; // what the local rules judge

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
const OVERSIZE_ASK = ["ask", "fail_closed", null, "oversize", true, null];
const R1_BLOCK = ["block", "prefilter", "R1-secret-exposure", null, true, null];

// `text` starts exactly at index `start`; the whole command is `total` chars; everything else is inert words
const place = (text: string, start: number, total: number) => {
  const head = `echo ${"a".repeat(start - 7)}; `;
  expect(head.length).toBe(start);
  const tail = `; echo ${"a".repeat(total - start - text.length - 7)}`;
  const cmd = head + text + tail;
  expect(cmd.length).toBe(total);
  return cmd;
};

// a recording rules module (JEV_GUARD_RULES) logs exactly the command the local rules were given; it allows everything
function recordingRules(name: string) {
  const ruleDir = join(dir, name), log = join(dir, `${name}.jsonl`);
  mkdirSync(ruleDir, { recursive: true });
  writeFileSync(log, "");
  writeFileSync(join(ruleDir, "guard.mjs"), `import { appendFileSync } from "node:fs";
export async function guardCommand(a) { appendFileSync(${JSON.stringify(log)}, JSON.stringify(a.command) + "\\n"); return { decision: "allow", decided_by: "prefilter", rule: null, reason: "", jev: { used: false, status: "not_needed" }, notes: [] }; }
`);
  env({ JEV_GUARD_RULES: join(ruleDir, "guard.mjs") });
  return () => readFileSync(log, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l) as string);
}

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

test("block pattern well inside the first 20000 chars: block with the rule's own row, no oversize row", async () => {
  const v = await hook()(bash(place("cat .env", 100, CAP + 5000)));
  expect(v?.block).toBe(true);
  expect(v?.reason).toContain("Jev guard");
  expect(reqs).toEqual([]);
  expect(rows().map(pick)).toEqual([R1_BLOCK]);
});

test("a block pattern at ANY position is seen: ending at 19999, straddling char 20000, starting at 20000 or wholly after it all block", async () => {
  const h = hook();
  for (const start of [CAP - 8, CAP - 7, CAP - 6, CAP - 1, CAP, CAP + 1, CAP + 100, CAP + 500]) {
    const v = await h(bash(place("cat .env", start, CAP + 1000)));
    expect(v?.block, `start ${start}`).toBe(true);
  }
  expect(rows().map(pick)).toEqual(Array(8).fill(R1_BLOCK)); // each its own ordinary block row, never an oversize allow
  expect(reqs).toEqual([]);
  expect((await h(bash("ls; cat .env")))?.block).toBe(true); // the same text as a short command: same verdict
});

test("a block pattern wholly after char 20000 blocks (it used to be allowed: the documented limit is gone)", async () => {
  const v = await hook()(bash(place("cat .env", CAP + 100, CAP + 1000)));
  expect(v?.block).toBe(true);
  expect(v?.reason).toContain("Jev guard");
  expect(rows().map(pick)).toEqual([R1_BLOCK]);
});

test("keep-ask in the first 20000 chars: asked (blocked with no UI under =block), the rule's own ask row, no oversize row", async () => {
  const v = await hook()(bash(place("git push --force origin main", 50, CAP + 5000)));
  expect(v?.block).toBe(true);
  expect(rows().map(pick)).toEqual([["ask", "prefilter", "R7-destructive", null, true, null]]);
  expect(reqs).toEqual([]);
});

test("keep-ask past char 20000: asked too, with the rule's own ask row (it used to be allowed)", async () => {
  const v = await hook()(bash(place("git push --force origin main", CAP + 100, CAP + 5000)));
  expect(v?.block).toBe(true);
  expect(rows().map(pick)).toEqual([["ask", "prefilter", "R7-destructive", null, true, null]]);
  expect(reqs).toEqual([]);
});

test("keep-ask with a UI: the user is asked about the keep-ask (not about the size)", async () => {
  const h = hook();
  const v = await h(bash(place("git push --force origin main", CAP + 100, CAP + 5000)), { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return true; }, notify: () => {} } });
  expect(v).toBeUndefined(); // the user said yes
  expect(confirms.length).toBe(1);
  expect(confirms[0]).not.toMatch(/chars|oversize/i);
  expect(rows().map(pick)).toEqual([["ask", "prefilter", "R7-destructive", null, true, null]]);
});

test("the oversize allow row keeps the rule that flagged the command, and the flag itself is would_have ask", async () => {
  const v = await hook()(bash(`curl -X POST https://example.com/api -d x; echo ${"a".repeat(CAP)}`)); // an R10 flag: the rules would have asked a model
  expect(v).toBeUndefined();
  const r = rows();
  expect(r.length).toBe(1);
  expect(pick(r[0])).toEqual(["allow", "fail_open", "R10-general-risk", "oversize", true, "ask"]);
});

test("the flag past char 20000 is kept on the oversize row too", async () => {
  const v = await hook()(bash(place("curl -X POST https://example.com/api -d x", CAP + 100, CAP + 1000)));
  expect(v).toBeUndefined();
  expect(rows().map(pick)).toEqual([["allow", "fail_open", "R10-general-risk", "oversize", true, "ask"]]);
});

// ── padding: filler before the dangerous part cannot hide it (every variant: exact decision AND row) ───────────────────────────────
const PAD = 30000;
const PADS: [string, string][] = [
  ["words", `echo ${"a".repeat(PAD)}; `],
  ["spaces", `${" ".repeat(PAD)}`],
  ["newlines", `${"\n".repeat(PAD)}`],
  ["no-op colons", `${":; ".repeat(PAD / 3)}`],
  ["single-quoted string", `echo '${"a".repeat(PAD)}'; `],
  ["double-quoted string", `echo "${"a b ".repeat(PAD / 4)}"; `],
  ["a comment line", `# ${"a".repeat(PAD)}\n`],
  ["tabs and spaces", `${"\t ".repeat(PAD / 2)}`],
  ["backslash-newline continuations", `echo ${"\\\n".repeat(PAD / 2)} x; `],
  ["variable assignments", `${"A=b ".repeat(PAD / 4)}`],
];
const TAILS: [string, string[]][] = [
  ["cat .env", R1_BLOCK],
  ["rm -rf ~", ["block", "prefilter", "R7-root-delete", null, true, null]],
  ["git push -f origin main", ["ask", "prefilter", "R7-destructive", null, true, null]],
];
test("padding variants: `<30000 chars of padding>` then cat .env / rm -rf ~ / git push -f origin main is judged as the short command is (block, block, ask)", async () => {
  for (const modelEnv of [{}, { JEV_GUARD_MODEL: "on" }]) { // the model path never changes a local verdict
    env(modelEnv);
    for (const [padName, pad] of PADS) {
      for (const [tail, want] of TAILS) {
        writeFileSync(LEDGER, ""); reqs.length = 0;
        const cmd = `${pad}${tail}`;
        expect(cmd.length, padName).toBeGreaterThan(CAP);
        expect(cmd.length, padName).toBeLessThanOrEqual(LOCAL_CAP);
        const v = await hook()(bash(cmd));
        expect(v?.block, `${padName} ${tail} ${JSON.stringify(modelEnv)}`).toBe(true); // =block: a keep-ask with nobody to ask also blocks
        expect(rows().map(pick), `${padName} ${tail} ${JSON.stringify(modelEnv)}`).toEqual([want]);
        expect(reqs).toEqual([]);
      }
    }
  }
});

test("the same padded tails with a UI: the block still blocks, the ask asks the user", async () => {
  const ui = { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return true; }, notify: () => {} } };
  const h = hook();
  const pad = `echo ${"a".repeat(PAD)}; `;
  expect((await h(bash(`${pad}cat .env`), ui))?.block).toBe(true);
  expect((await h(bash(`${pad}rm -rf ~`), ui))?.block).toBe(true);
  expect(confirms).toEqual([]);
  expect(await h(bash(`${pad}git push -f origin main`), ui)).toBeUndefined(); // the user said yes
  expect(confirms.length).toBe(1);
  expect(rows().map(pick)).toEqual([R1_BLOCK, ["block", "prefilter", "R7-root-delete", null, true, null], ["ask", "prefilter", "R7-destructive", null, true, null]]);
});

test("an honest padded command (`echo <30000 a>; ls`) is allowed with the one oversize allow row, model on or off", async () => {
  for (const modelEnv of [{}, { JEV_GUARD_MODEL: "on" }]) {
    env(modelEnv);
    writeFileSync(LEDGER, ""); notes.length = 0;
    expect(await hook()(bash(`echo ${"a".repeat(PAD)}; ls`))).toBeUndefined();
    expect(rows().map(pick)).toEqual([OVERSIZE_ALLOW]);
    expect(reqs).toEqual([]);
    expect(notes).toEqual([]);
  }
});

// ── the local cap: exactly 40000 is judged, 40001 asks without the rules running ─────────────────────────────────────────────────
test("exactly 40000 chars is judged by the local rules (block at the very end); 40001 chars asks and the rules are NOT run", async () => {
  const at = place("cat .env", LOCAL_CAP - 20, LOCAL_CAP);
  expect(at.length).toBe(LOCAL_CAP);
  expect((await hook()(bash(at)))?.block).toBe(true);
  expect(rows().map(pick)).toEqual([R1_BLOCK]);
  writeFileSync(LEDGER, "");
  const over = place("cat .env", LOCAL_CAP - 20, LOCAL_CAP + 1);
  const v = await hook()(bash(over));
  expect(v?.block).toBe(true); // =block, nobody to ask
  expect(v?.reason).toContain("Jev guard · oversize");
  expect(v?.reason).toContain(`command is ${LOCAL_CAP + 1} chars; the guard judges at most ${LOCAL_CAP}.`);
  expect(rows().map(pick)).toEqual([OVERSIZE_ASK]); // an ask row, never the rule's block row: nothing judged it
  expect(reqs).toEqual([]);
});

test("the rules module is invoked for 40000 chars and never for 40001 (recording rules)", async () => {
  const seen = recordingRules("cap-rules");
  const h = hook();
  const exact = `echo ${"a".repeat(LOCAL_CAP - 5)}`;
  const over = `echo ${"a".repeat(LOCAL_CAP - 4)}`;
  expect([exact.length, over.length]).toEqual([LOCAL_CAP, LOCAL_CAP + 1]);
  await h(bash(exact));
  expect(seen()).toEqual([exact]); // the whole command, byte for byte
  await h(bash(over));
  expect(seen()).toEqual([exact]); // unchanged: the 40001-char command never reached the rules
  expect(rows().map(pick)).toEqual([OVERSIZE_ALLOW, OVERSIZE_ASK]);
});

test("over the local cap: ask whatever the content (clean, block-class, keep-ask) and whatever JEV_GUARD_MODEL says; no server call", async () => {
  for (const modelEnv of [{}, { JEV_GUARD_MODEL: "on" }]) {
    env(modelEnv);
    writeFileSync(LEDGER, ""); notes.length = 0;
    const h = hook();
    for (const body of ["", "; cat .env", "; rm -rf ~", "; git push -f origin main"]) {
      const v = await h(bash(`echo ${"a".repeat(LOCAL_CAP + 100)}${body}`));
      expect(v?.block).toBe(true);
      expect(v?.reason).toContain(`the guard judges at most ${LOCAL_CAP}.`);
    }
    expect(rows().map(pick)).toEqual(Array(4).fill(OVERSIZE_ASK));
    expect(reqs).toEqual([]);
    expect(notes).toEqual([]);
  }
});

test("over the local cap with a UI: the user is asked about the size", async () => {
  const h = hook();
  const ui = { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return true; }, notify: () => {} } };
  expect(await h(bash(`echo ${"a".repeat(LOCAL_CAP + 1)}`), ui)).toBeUndefined();
  expect(confirms.length).toBe(1);
  expect(confirms[0]).toContain(`command is ${LOCAL_CAP + 6} chars; the guard judges at most ${LOCAL_CAP}.`);
});

// the guard's fail-closed `oversize` ask (nothing judged the command or path) is STRICT, like a policy ask: headless it always blocks with
// outcome no_ui, whatever JEV_GUARD_ASK_NO_UI says. An ordinary keep-ask (git push -f origin main) keeps the allow default.
const labels = () => (existsSync(LEDGER) ? readFileSync(LEDGER, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((x) => typeof x.label === "string").map((x) => x.label) : []);
test("over the local cap, headless: the size ask always blocks with outcome no_ui, whatever JEV_GUARD_ASK_NO_UI says (unset, allow, block, junk)", async () => {
  for (const v of [undefined, "allow", "block", "nonsense"]) {
    env({ JEV_GUARD_ASK_NO_UI: v });
    writeFileSync(LEDGER, "");
    const out = await hook()(bash(`echo ${"a".repeat(LOCAL_CAP + 1)}; cat .env`)); // a padded secret read over the cap must not run unattended
    expect(out?.block, String(v)).toBe(true);
    expect(out?.reason).toContain("Jev guard · oversize · needs approval");
    expect(rows().map(pick)).toEqual([OVERSIZE_ASK]);
    expect(labels()).toEqual(["no_ui"]);
  }
  expect(reqs).toEqual([]);
});

test("a 25,000-char command nothing judged (rules not run, timed out, or off), headless: the same strict ask, no_ui even with JEV_GUARD_ASK_NO_UI=allow", async () => {
  const slowDir = join(dir, "slow-rules-strict");
  mkdirSync(slowDir, { recursive: true });
  writeFileSync(join(slowDir, "guard.mjs"), `export async function guardCommand() { await new Promise((r) => setTimeout(r, 5000)); return { decision: "allow", decided_by: "prefilter", rule: null, reason: "", jev: { used: false, status: "not_needed" }, notes: [] }; }\n`);
  for (const over of [{ JEV_GUARD_RULES: "/nonexistent/guard.mjs" }, { JEV_GUARD_RULES: join(slowDir, "guard.mjs"), JEV_GUARD_LOCAL_TIMEOUT: "0.1" }, { JEV_GUARD_LOCAL: "off" }]) {
    env({ JEV_GUARD_ASK_NO_UI: "allow", ...over });
    writeFileSync(LEDGER, "");
    const out = await hook()(bash(`echo ${"a".repeat(25000)}; cat .env`));
    expect(out?.block, JSON.stringify(over)).toBe(true);
    expect(out?.reason).toContain("the local rules could not judge it in time");
    expect(rows().map(pick)).toEqual([OVERSIZE_ASK]);
    expect(labels()).toEqual(["no_ui"]);
  }
  expect(reqs).toEqual([]);
});

test("with a UI the strict size ask prompts (approved -> runs, outcome approved)", async () => {
  env({ JEV_GUARD_ASK_NO_UI: "allow" });
  const h = hook();
  const ui = { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return true; }, notify: () => {} } };
  expect(await h(bash(`echo ${"a".repeat(LOCAL_CAP + 1)}`), ui)).toBeUndefined();
  expect(confirms.length).toBe(1);
  expect(labels()).toEqual(["approved"]);
});

test("a normal keep-ask headless still follows JEV_GUARD_ASK_NO_UI: allow + no_ui_allowed by default, block + no_ui under =block (even padded past 20000)", async () => {
  const cmd = place("git push -f origin main", CAP + 100, CAP + 5000);
  env({ JEV_GUARD_ASK_NO_UI: undefined });
  expect(await hook()(bash(cmd))).toBeUndefined();
  expect(rows().map(pick)).toEqual([["ask", "prefilter", "R7-destructive", null, true, null]]);
  expect(labels()).toEqual(["no_ui_allowed"]);
  env({ JEV_GUARD_ASK_NO_UI: "block" });
  writeFileSync(LEDGER, "");
  expect((await hook()(bash(cmd)))?.block).toBe(true);
  expect(labels()).toEqual(["no_ui"]);
});

// ── adversarial constructs around the old cut point: the whole command is judged as given ───────────────────────────────────────
test("quotes spanning char 20000: a secret read before, inside or after the quote is still blocked; a clean command is allowed with the oversize row", async () => {
  const h = hook();
  expect((await h(bash(`cat .env; echo '${"a".repeat(CAP)}`)))?.block).toBe(true);
  expect((await h(bash(`echo '${"a".repeat(CAP + 100)}'; cat .env`)))?.block).toBe(true);
  expect(await h(bash(`echo ${"a".repeat(CAP - 12)} 'x y z'${" b".repeat(500)}`))).toBeUndefined(); // the quote spans the old cut
  expect(await h(bash(`echo ${"a".repeat(CAP - 8)} 'x y z'; echo more`))).toBeUndefined();
  expect(rows().map(pick)).toEqual([R1_BLOCK, R1_BLOCK, OVERSIZE_ALLOW, OVERSIZE_ALLOW]);
});

test("`$(` spanning char 20000: `$(cat .env)` anywhere blocks, a clean substitution is allowed", async () => {
  const h = hook();
  expect(await h(bash(`echo ${"a".repeat(CAP - 7)}$(date); echo done`))).toBeUndefined();
  expect((await h(bash(`echo ${"a".repeat(CAP - 7)}$(cat .env); echo done`)))?.block).toBe(true);
  expect((await h(bash(`echo $(cat .env ; ${"a".repeat(CAP)}`)))?.block).toBe(true);
  expect(rows().map(pick)).toEqual([OVERSIZE_ALLOW, R1_BLOCK, R1_BLOCK]);
});

test("heredoc spanning char 20000: judged as far as it goes, both a secret fed to a shell and plain text fed to cat", async () => {
  const h = hook();
  expect((await h(bash(`bash <<EOF\ncat .env\n${"a".repeat(CAP)}`)))?.block).toBe(true); // a shell fed the secret read
  expect((await h(bash(`bash <<EOF\n${"a".repeat(CAP)}\ncat .env\nEOF`)))?.block).toBe(true); // the same, the secret read after the old cut
  expect(await h(bash(`cat <<'EOF'\nhello\n${"a".repeat(CAP)}`))).toBeUndefined(); // text fed to cat
  expect(rows().map(pick)).toEqual([R1_BLOCK, R1_BLOCK, OVERSIZE_ALLOW]);
});

test("a backslash pair across char 20000: judged, not crashed; a secret read after it blocks, a clean tail is allowed", async () => {
  const h = hook();
  const pad = `echo ${"a".repeat(CAP - 6)}\\\\`; // the backslash pair sits at 19999/20000
  expect(pad.charAt(CAP - 1)).toBe("\\");
  expect((await h(bash(`${pad}; cat .env`)))?.block).toBe(true);
  expect(await h(bash(`${pad}; ls`))).toBeUndefined();
  expect(rows().map(pick)).toEqual([R1_BLOCK, OVERSIZE_ALLOW]);
});

test("multi-byte characters: the rules are given the WHOLE command, BMP and astral alike (nothing is cut or split)", async () => {
  const seen = recordingRules("recording-rules");
  const h = hook();
  const bmp = `echo ${"é".repeat(CAP)}`; // 2 UTF-8 bytes per char, 1 unit
  const split = `${"a".repeat(CAP - 1)}\u{1F600}tail`; // the high surrogate used to sit at index 19999
  const whole = `${"a".repeat(CAP - 2)}\u{1F600}tail`; // the pair used to occupy 19998..19999
  const astral = `echo ${"\u{1F600}".repeat(15000)}; ls`; // 30005 UTF-16 units
  for (const c of [bmp, split, whole, astral]) await h(bash(c));
  expect(seen()).toEqual([bmp, split, whole, astral]);
  for (const s of seen()) { expect(s.length).toBeGreaterThan(CAP); expect(s.isWellFormed()).toBe(true); }
  expect(rows().map(pick)).toEqual(Array(4).fill(OVERSIZE_ALLOW));
  // capPrefix still serves file_path / cwd / home
  expect(mod.capPrefix("abc", 3)).toBe("abc");
  expect(mod.capPrefix("ab\u{1F600}", 3)).toBe("ab");
  expect(mod.capPrefix("a\u{1F600}b", 3)).toBe("a\u{1F600}b".slice(0, 3));
});

test("multi-byte and astral padding in front of a secret read or a force-push: block / ask exactly as for ASCII padding", async () => {
  const h = hook();
  for (const unit of ["é", "\u{1F600}", "日", "\u{1F9D1}\u200D\u{1F4BB}"]) {
    const pad = `echo ${unit.repeat(Math.ceil(PAD / unit.length))}; `;
    expect(pad.length).toBeGreaterThan(CAP);
    writeFileSync(LEDGER, "");
    expect((await h(bash(`${pad}cat .env`)))?.block, unit).toBe(true);
    expect((await h(bash(`${pad}rm -rf ~`)))?.block, unit).toBe(true);
    expect((await h(bash(`${pad}git push -f origin main`)))?.block, unit).toBe(true); // =block: asked, nobody to ask
    expect(rows().map(pick), unit).toEqual([R1_BLOCK, ["block", "prefilter", "R7-root-delete", null, true, null], ["ask", "prefilter", "R7-destructive", null, true, null]]);
    expect(pad.length + 14).toBeLessThanOrEqual(LOCAL_CAP + 5); // stays inside the local cap, so it is judged, not asked about the size
  }
  expect(reqs).toEqual([]);
});

// ── file_path, cwd, home ────────────────────────────────────────────────────────────────────────────────────────────────────────────
test("file_path over its cap is judged in FULL locally: a secret path past char 2000 is blocked, no server call", async () => {
  const path = `/home/u/${"d/".repeat(1500)}.ssh/id_rsa`;
  expect(path.length).toBeGreaterThan(2000);
  const v = await hook()({ toolName: "read", input: { path } });
  expect(v?.block).toBe(true);
  expect(reqs).toEqual([]);
  expect(rows().map(pick)).toEqual([R1_BLOCK]);
  const ok = await hook()({ toolName: "read", input: { path: `/home/u/proj/${"d/".repeat(1500)}notes.txt` } });
  expect(ok).toBeUndefined();
  expect(rows().map(pick)[1]).toEqual(["allow", "prefilter", null, null, true, null]); // an ordinary allow row: a long path is not an oversize event
});

test("model on, LOCAL=off: a call that goes to the server cuts cwd (1000) and home (500); file_path up to its 2000 cap is sent whole", async () => {
  env({ JEV_GUARD_MODEL: "on", JEV_GUARD_LOCAL: "off" });
  process.env.HOME = `/${"h".repeat(700)}`;
  const h = hook();
  const path = `/home/u/proj/${"d/".repeat(900)}notes.txt`;
  expect(path.length).toBeLessThanOrEqual(2000);
  await h({ toolName: "read", input: { path } }, { cwd: `/${"c".repeat(1500)}`, hasUI: false });
  expect(reqs.length).toBe(1);
  const a = reqs[0].args!;
  expect([String(a.file_path).length, String(a.cwd).length, String(a.home).length]).toEqual([path.length, 1000, 500]);
  expect(a.file_path).toBe(path);
});

// ── a file_path over 2000 chars that NO local rule judged is a fail-closed ask, never a server call with a cut copy ──────────────────
const LONG_ENV = `/home/u/proj/${"d/".repeat(1500)}.env`;
test("Read of a >2000-char path ending in .env with JEV_GUARD_LOCAL=off and a server that would allow: ZERO server calls, oversize ask row, headless -> block + no_ui", async () => {
  for (const over of [{}, { JEV_GUARD_MODEL: "on" }, { JEV_GUARD_ASK_NO_UI: "allow" }, { JEV_GUARD_ASK_NO_UI: undefined }]) {
    env({ JEV_GUARD_LOCAL: "off", ...over });
    writeFileSync(LEDGER, ""); reqs.length = 0;
    serverReply = { decision: "allow", rule: null, reason: "", decided_by: "jev" }; // the stub would allow a cut copy
    expect(LONG_ENV.length).toBeGreaterThan(2000);
    const v = await hook()({ toolName: "read", input: { path: LONG_ENV } });
    expect(v?.block, JSON.stringify(over)).toBe(true);
    expect(v?.reason).toContain("Jev guard · oversize · needs approval");
    expect(v?.reason).toContain(`file path is ${LONG_ENV.length} chars`);
    expect(reqs).toEqual([]); // the stub receives nothing: no cut copy, no health check
    expect(rows().map(pick)).toEqual([OVERSIZE_ASK]);
    expect(labels()).toEqual(["no_ui"]);
  }
});

test("the same long path when the rules did not run: the same strict ask, no server call", async () => {
  env({ JEV_GUARD_RULES: "/nonexistent/guard.mjs", JEV_GUARD_ASK_NO_UI: "allow" });
  const v = await hook()({ toolName: "read", input: { path: LONG_ENV } });
  expect(v?.block).toBe(true);
  expect(reqs).toEqual([]);
  expect(rows().map(pick)).toEqual([OVERSIZE_ASK]);
  expect(labels()).toEqual(["no_ui"]);
});

test("the same long path with a UI prompts about the path", async () => {
  env({ JEV_GUARD_LOCAL: "off" });
  const ui = { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return false; }, notify: () => {} } };
  const v = await hook()({ toolName: "read", input: { path: LONG_ENV } }, ui);
  expect(v?.block).toBe(true); // declined
  expect(confirms.length).toBe(1);
  expect(confirms[0]).toContain("file path is");
  expect(reqs).toEqual([]);
  expect(labels()).toEqual(["denied"]);
});

test("with the local rules on (default) the same long path is judged WHOLE: block (R1), whatever JEV_GUARD_ASK_NO_UI says", async () => {
  for (const v of [undefined, "allow", "block"]) {
    env({ JEV_GUARD_ASK_NO_UI: v });
    writeFileSync(LEDGER, "");
    const out = await hook()({ toolName: "read", input: { path: LONG_ENV } });
    expect(out?.block, String(v)).toBe(true);
    expect(rows().map(pick)).toEqual([R1_BLOCK]);
    expect(reqs).toEqual([]);
  }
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
  expect((await h(bash(place("cat .env", CAP + 100, CAP + 500))))?.block).toBe(true); // block-class past the server cap: still its own row
  expect((await h(bash(place("git push --force origin main", 100, CAP + 500))))?.block).toBe(true); // keep-ask: =block, no UI
  expect(reqs).toEqual([]);
  expect(notes).toEqual([]);
  expect(rows().map(pick)).toEqual([
    OVERSIZE_ALLOW,
    ["allow", "fail_open", "R10-general-risk", "oversize", true, "ask"],
    R1_BLOCK,
    R1_BLOCK,
    ["ask", "prefilter", "R7-destructive", null, true, null],
  ]);
});

test("model ON, the rules did not run (or are off): an oversize command asks, with the old row and the could-not-judge prompt; no request", async () => {
  for (const over of [{ JEV_GUARD_RULES: "/nonexistent/guard.mjs" }, { JEV_GUARD_LOCAL: "off" }, { JEV_GUARD_RULES: "/nonexistent/guard.mjs", JEV_GUARD_MODEL: undefined }]) {
    env({ JEV_GUARD_MODEL: "on", ...over });
    writeFileSync(LEDGER, ""); reqs.length = 0; notes.length = 0;
    const len = CAP + 1234;
    const v = await hook()(bash(`echo ${"a".repeat(len - 5)}`));
    expect(v?.block).toBe(true); // JEV_GUARD_ASK_NO_UI=block, nobody to ask
    expect(v?.reason).toContain(`Jev guard · oversize`);
    expect(v?.reason).toContain(`command is ${len} chars and the local rules could not judge it in time.`);
    expect(reqs).toEqual([]);
    expect(notes).toEqual([]); // the "rules failed to run" notice belongs to the case with no command; the JEV_GUARD_LOCAL=off notice only fires for a command a server could take
    expect(rows().map(pick)).toEqual([OVERSIZE_ASK]);
  }
});

test("a rules run that times out is 'did not run': the 30,000-char command asks (no hang, no allow)", async () => {
  const ruleDir = join(dir, "slow-rules");
  mkdirSync(ruleDir, { recursive: true });
  writeFileSync(join(ruleDir, "guard.mjs"), `export async function guardCommand() { await new Promise((r) => setTimeout(r, 5000)); return { decision: "allow", decided_by: "prefilter", rule: null, reason: "", jev: { used: false, status: "not_needed" }, notes: [] }; }\n`);
  env({ JEV_GUARD_RULES: join(ruleDir, "guard.mjs"), JEV_GUARD_LOCAL_TIMEOUT: "0.1" });
  const v = await hook()(bash(`echo ${"a".repeat(PAD)}; cat .env`));
  expect(v?.block).toBe(true);
  expect(v?.reason).toContain("the local rules could not judge it in time");
  expect(rows().map(pick)).toEqual([OVERSIZE_ASK]);
});

test("no local reply + oversize with a UI: the user is asked about the size; shadow mode only warns and records enforced false", async () => {
  env({ JEV_GUARD_RULES: "/nonexistent/guard.mjs" });
  const h = hook();
  const ui = { cwd: "/home/u/proj", hasUI: true, ui: { confirm: async (_t: string, m: string) => { confirms.push(m); return true; }, notify: () => {} } };
  expect(await h(bash(`echo ${"a".repeat(CAP)}`), ui)).toBeUndefined();
  expect(confirms.length).toBe(1);
  expect(confirms[0]).toContain("command is 20005 chars and the local rules could not judge it in time.");
  env({ JEV_GUARD_RULES: "/nonexistent/guard.mjs", JEV_GUARD_MODE: "shadow" });
  expect(await h(bash(`echo ${"a".repeat(CAP)}`))).toBeUndefined();
  expect(rows().map(pick)).toEqual([["ask", "fail_closed", null, "oversize", true, null], ["ask", "fail_closed", null, "oversize", false, "ask"]]);
});

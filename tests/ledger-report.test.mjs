// jev-report and jev-outcome (openspec add-decision-ledger). Synthetic, content-free ledgers only.
//   node --test tests/ledger-report.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync, readFileSync, existsSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { buildReport, renderText, readLedgerFiles, ledgerFiles, ledgerEnvError, parseSince, sinceProblem, rotatedAt } from "../scripts/jev-report.mjs";
import { hasDecision } from "../scripts/jev-outcome.mjs";

const REPORT = new URL("../scripts/jev-report.mjs", import.meta.url).pathname;
const OUTCOME = new URL("../scripts/jev-outcome.mjs", import.meta.url).pathname;
const dir = mkdtempSync(join(tmpdir(), "jev-report-test-"));
let n = 0;
const id = () => `00000000-0000-4000-8000-${String(++n).padStart(12, "0")}`;

const row = (o = {}) => ({
  v: 1, decision_id: id(), server_decision_id: null, ts: "2026-11-12T10:00:00Z", tool: "kit_guard_command", decision: "allow", verdict: null, decided_by: "prefilter", rule: null,
  fail_reason: null, latency_ms: 100, jev: { calls: 0, status: "not_needed", model: null, input_tokens: null, output_tokens: null, cost: null, cost_source: null },
  tiers: null, host: "claude-code", correlation_id: null, policy_version: null, source: "server", enforced: true, would_have: null, ...o,
});
const jevRow = (o = {}) => row({ decided_by: "jev", jev: { calls: 1, status: "ok", model: "typesafe-ai/jev", input_tokens: 400, output_tokens: 2, cost: 0.00002, cost_source: "upstream" }, ...o });
const dispatch = (o = {}) => row({ tool: "kit_size_dispatch", decision: "block", verdict: "over_tiered", tiers: { chosen: "workerO", recommended: "scout-find" }, ...o });
const file = (name, rows, raw = "") => { const p = join(dir, name); writeFileSync(p, rows.map((r) => JSON.stringify(r)).join("\n") + (rows.length ? "\n" : "") + raw); return p; };
const outcome = (decision_id, label, subagent_tokens = null, source = "self_reported", ts = "2026-11-12T11:00:00Z") => ({ v: 1, decision_id, label, ts, subagent_tokens, source });
const rep = (rows, outs = [], opts) => buildReport(rows, outs, opts);
const PRICES = { usd_per_mtok: { workerO: 15, "scout-find": 1 } };

test("coverage: a guard-only ledger says verify and dispatch have no ledger writer, and prints no savings figure", () => {
  const r = rep([row(), row()]);
  assert.equal(r.coverage.kit_guard_command.rows, 2);
  assert.match(r.coverage.kit_verify_done.note, /no ledger writer in v1/);
  assert.match(r.coverage.kit_size_dispatch.note, /no ledger writer in v1.*opt-in dispatch shadow hook/);
  const text = renderText(r);
  assert.match(text, /kit_verify_done: 0 row\(s\) \(no ledger writer in v1/);
  assert.match(text, /kit_size_dispatch: 0 row\(s\) \(no ledger writer in v1/);
  assert.doesNotMatch(text, /\$\d/);
});

test("coverage: a tool with rows has no excuse note", () => {
  const r = rep([row(), dispatch()]);
  assert.equal(r.coverage.kit_size_dispatch.note, null);
  assert.match(renderText(r), /kit_size_dispatch: 1 row\(s\)\n/);
});

test("coverage: kit_decide is listed; no rows says why, and a ledger row for it counts and loses the note", () => {
  const none = rep([row()]);
  assert.equal(none.coverage.kit_decide.rows, 0);
  assert.match(none.coverage.kit_decide.note, /^no rows:.*jev\.decision.*only when the call goes through `jev-call`.*native MCP connection/);
  assert.match(renderText(none), /kit_decide: 0 row\(s\) \(no rows: the content-free record/);
  const some = rep([row(), row({ tool: "kit_decide", decision: "ask_user", decided_by: "jev" })]);
  assert.equal(some.coverage.kit_decide.rows, 1);
  assert.equal(some.coverage.kit_decide.note, null);
  assert.deepEqual(Object.keys(some.coverage), ["kit_guard_command", "kit_verify_done", "kit_size_dispatch", "kit_decide"]);
});

test("every report states the two lower bounds (fail-open rate, Jev spend)", () => {
  const text = renderText(rep([row()]));
  assert.match(text, /LOWER BOUND: a missing interpreter, a host-level hook timeout and a crashed hook leave no row/);
  assert.match(text, /LOWER BOUND: upstream usage comes from the final successful response; retried or timed-out attempts are invisible/);
});

test("no outcomes: the Estimated section says not measurable and prints no figure", () => {
  const r = rep(Array.from({ length: 5 }, () => dispatch()));
  const e = r.estimated.dispatch_downshift;
  assert.equal(e.measurable, false); assert.equal(e.note, "not measurable: no outcome reports");
  const text = renderText(r);
  assert.match(text, /cost-equivalent downshift \(estimated\): not measurable: no outcome reports/);
  assert.doesNotMatch(text, /sub-agent tokens|\$\d/);
});

test("estimate: computed only from followed outcomes with integer tokens and both tiers priced; prints n, unpriced, assumptions", () => {
  const d = [dispatch(), dispatch(), dispatch({ tiers: { chosen: "mystery", recommended: "scout-find" } }), dispatch()];
  const outs = [outcome(d[0].decision_id, "followed", 100000), outcome(d[1].decision_id, "overridden"), outcome(d[2].decision_id, "followed", 5000), outcome(d[3].decision_id, "followed", null)];
  const e = rep(d, outs, { priceTable: PRICES }).estimated.dispatch_downshift;
  assert.equal(e.measurable, true); assert.equal(e.name, "cost-equivalent downshift (estimated)"); assert.equal(e.label, "estimated");
  assert.deepEqual([e.n, e.unpriced, e.missing_tokens, e.deduped], [1, 1, 1, 0]);
  assert.equal(e.subagent_tokens, 100000); assert.equal(e.usd, 1.4); // 0.1M tokens x ($15 - $1)
  for (const a of [/self-selected/, /agent's own proposed tier/, /same work at the same token count/, /not a token count/]) assert.match(e.assumptions, a);
  const text = renderText(rep(d, outs, { priceTable: PRICES }));
  assert.match(text, /cost-equivalent downshift \(estimated\) \[n=1, low n, 1 unpriced, 1 without tokens, 0 deduplicated\]/);
  assert.match(text, /assumptions: counts only followed/);
  assert.doesNotMatch(text, /token-equivalents/);
});

test("estimate: repeated advice for one spawn (same correlation_id) counts once", () => {
  const d = [dispatch({ correlation_id: "spawn_1" }), dispatch({ correlation_id: "spawn_1" }), dispatch({ correlation_id: "spawn_2" })];
  const outs = d.map((x) => outcome(x.decision_id, "followed", 1000000));
  const e = rep(d, outs, { priceTable: PRICES }).estimated.dispatch_downshift;
  assert.deepEqual([e.n, e.deduped, e.usd], [2, 1, 28]);
});

test("estimate: followed outcomes without tokens or without a price table stay not measurable", () => {
  const d = [dispatch()];
  assert.match(rep(d, [outcome(d[0].decision_id, "followed")], { priceTable: PRICES }).estimated.dispatch_downshift.note, /^not measurable: of 1 followed outcome\(s\), 1 lack subagent_tokens/);
  assert.match(rep(d, [outcome(d[0].decision_id, "followed", 10)]).estimated.dispatch_downshift.note, /no price table/);
  assert.match(rep([dispatch({ tiers: { chosen: "x", recommended: "y" } })].map((x) => x), []).estimated.dispatch_downshift.note, /no outcome reports/);
  assert.equal(rep(d, [outcome(d[0].decision_id, "followed", 1.5)], { priceTable: PRICES }).estimated.dispatch_downshift.measurable, false); // non-integer tokens rejected
});

test("prefilter share is descriptive: verify rows with nothing judged are excluded and the text says it is not a saving", () => {
  const d = [...Array.from({ length: 6 }, () => row()), ...Array.from({ length: 4 }, () => jevRow()),
    row({ tool: "kit_verify_done", verdict: "not_applicable", decision: "allow" }), row({ tool: "kit_verify_done", verdict: "unknown" })];
  const r = rep(d);
  const s = r.observed.decided_without_model_call;
  assert.deepEqual([s.k, s.n, s.pct, s.excluded_nothing_judged], [6, 10, 60, 2]);
  const text = renderText(r);
  assert.match(text, /decided without a model call: 60% \(6\/10\)/); assert.match(text, /NOT a saving/);
});

test("rates under 30 rows are marked low n; 30 or more are not", () => {
  assert.equal(rep(Array.from({ length: 29 }, () => row())).observed.fail_open.low_n, true);
  assert.equal(rep(Array.from({ length: 30 }, () => row())).observed.fail_open.low_n, false);
  assert.match(renderText(rep([row(), row()])), /low n/);
});

test("cost is summed per source and never merged into one total", () => {
  const d = [jevRow(), jevRow(), jevRow({ jev: { calls: 1, status: "ok", model: "m", input_tokens: 1000, output_tokens: 0, cost: 0.000042, cost_source: "configured" } }),
    jevRow({ jev: { calls: 1, status: "ok", model: "m", input_tokens: 10, output_tokens: 1, cost: null, cost_source: "unknown" } })];
  const j = rep(d).observed.jev;
  assert.deepEqual(Object.keys(j.cost_by_source).sort(), ["configured", "upstream"]);
  assert.ok(Math.abs(j.cost_by_source.upstream - 0.00004) < 1e-12); assert.ok(Math.abs(j.cost_by_source.configured - 0.000042) < 1e-12);
  assert.equal(j.calls_without_cost, 1); assert.equal(j.calls, 4);
  const text = renderText(rep(d));
  assert.match(text, /upstream=\$0\.000040, configured=\$0\.000042/); assert.match(text, /1 call\(s\) with unknown cost/);
});

test("fail-open and fail-closed are counted with their closed reason codes; not-enforced rows show would_have", () => {
  const d = [row({ decided_by: "fail_open", fail_reason: "client_timeout" }), row({ decided_by: "fail_open", fail_reason: "client_timeout" }), row({ decided_by: "fail_open", fail_reason: "client_config" }),
    row({ decided_by: "fail_closed", fail_reason: "client_rejected", decision: "ask" }), row({ decision: "block", enforced: false, would_have: "block", rule: "R1-secret-exposure" })];
  const o = rep(d).observed;
  assert.deepEqual(o.fail_open.reasons, { client_timeout: 2, client_config: 1 }); assert.equal(o.fail_open.k, 3); assert.equal(o.fail_open.lower_bound, true);
  assert.deepEqual(o.fail_closed.reasons, { client_rejected: 1 });
  assert.deepEqual(o.not_enforced, { count: 1, would_have: { block: 1 } });
  assert.deepEqual(o.by_rule, { "R1-secret-exposure": 1 });
});

test("latest outcome wins; orphan outcomes are counted, not joined; sources are labelled", () => {
  const a = row({ decision: "ask", rule: "R10-general-risk" });
  const r = rep([a], [outcome(a.decision_id, "denied", null, "self_reported", "2026-11-12T11:00:00Z"), outcome(a.decision_id, "approved", null, "host_observed", "2026-11-12T12:00:00Z"), outcome(id(), "approved")]);
  assert.equal(r.outcome_linked.ask.labels.approved, 1); assert.equal(r.outcome_linked.ask.labels.denied, undefined);
  assert.deepEqual(r.outcome_linked.ask.sources, { "host-observed": 1 });
  assert.equal(r.outcome_linked.orphan_outcome_rows, 1);
  assert.deepEqual(r.outcome_linked.ask.by_rule, { "R10-general-risk": { n: 1, approved: 1 } });
  const text = renderText(r);
  assert.match(text, /sources: host-observed=1/); assert.match(text, /self-reported labels come from jev-outcome/);
});

test("ask outcomes: no_ui is shown but excluded from the approved rate", () => {
  const asks = [row({ decision: "ask" }), row({ decision: "ask" }), row({ decision: "ask" })];
  const r = rep(asks, [outcome(asks[0].decision_id, "approved", null, "host_observed"), outcome(asks[1].decision_id, "denied", null, "host_observed"), outcome(asks[2].decision_id, "no_ui", null, "host_observed")]);
  assert.deepEqual([r.outcome_linked.ask.approved.k, r.outcome_linked.ask.approved.n, r.outcome_linked.ask.labels.no_ui], [1, 2, 1]);
});

test("ask outcomes are unavailable unless a host wrote them", () => {
  const r = rep([row({ decision: "ask" }), row({ decision: "ask" })]);
  assert.equal(r.outcome_linked.ask.available, false);
  assert.match(renderText(r), /unavailable \(no Pre\/Post correlation\) \(2 ask decision/);
});

test("a ledger is parsed tolerantly: malformed lines skipped and counted; rotated generations and the current file are all read, oldest first", () => {
  const base = join(dir, "rot.jsonl");
  const old1 = file("rot.jsonl.20261112T100000000001Z-1", [row()]), old2 = file("rot.jsonl.20261112T100000000002Z-2", [row(), row()]);
  file("rot.jsonl.unrelated", [row()]); // not a rotated generation: ignored
  const cur = file("rot.jsonl", [row(), jevRow()], "not json\n{\"no\":\"id\"}\n");
  assert.deepEqual(ledgerFiles(base), [old1, old2, cur]);
  const { decisions, skipped } = readLedgerFiles(ledgerFiles(base));
  assert.equal(decisions.length, 5); assert.equal(skipped, 2);
});

test("CLI: jev-report reads a ledger file and its rotated generations, --json parses, a missing file exits non-zero", () => {
  const f = file("cli.jsonl", [row(), jevRow(), row({ decided_by: "fail_open", fail_reason: "client_timeout" })]);
  file("cli.jsonl.20261112T100000000001Z-9", [row()]);
  const out = spawnSync("node", [REPORT, ...ledgerFiles(f)], { encoding: "utf8" });
  assert.equal(out.status, 0); assert.match(out.stdout, /4 decision\(s\)/); assert.match(out.stdout, /COVERAGE/);
  const env = { PATH: process.env.PATH, HOME: dir, JEV_LEDGER: f };
  assert.match(spawnSync("node", [REPORT], { encoding: "utf8", env }).stdout, /4 decision\(s\) from 2 file\(s\)/); // default path picks up the rotated file
  const js = JSON.parse(spawnSync("node", [REPORT, "--json", f], { encoding: "utf8" }).stdout);
  assert.equal(js.observed.decisions, 3); assert.ok(js.coverage.kit_verify_done);
  assert.notEqual(spawnSync("node", [REPORT, join(dir, "absent.jsonl")], { encoding: "utf8" }).status, 0);
  assert.notEqual(spawnSync("node", [REPORT], { encoding: "utf8", env: { PATH: process.env.PATH, HOME: dir, JEV_LEDGER: "off" } }).status, 0);
});

test("jev-outcome: allow-listed self_reported row keyed by decision_id; unknown id exits non-zero and appends nothing", () => {
  const a = row({ decision: "ask" });
  const f = file("o.jsonl", [a]);
  const before = readFileSync(f, "utf8");
  const bad = spawnSync("node", [OUTCOME, "00000000-0000-4000-8000-ffffffffffff", "approved", "--ledger", f], { encoding: "utf8" });
  assert.equal(bad.status, 1); assert.equal(readFileSync(f, "utf8"), before);
  const ok = spawnSync("node", [OUTCOME, a.decision_id, "approved", "--ledger", f], { encoding: "utf8" });
  assert.equal(ok.status, 0); assert.match(ok.stdout, /self-reported/);
  const last = JSON.parse(readFileSync(f, "utf8").trim().split("\n").at(-1));
  assert.deepEqual(Object.keys(last), ["v", "decision_id", "label", "ts", "subagent_tokens", "source"]);
  assert.deepEqual([last.decision_id, last.label, last.subagent_tokens, last.source, last.v], [a.decision_id, "approved", null, "self_reported", 1]);
  spawnSync("node", [OUTCOME, a.decision_id, "denied", "--ledger", f], { encoding: "utf8" }); // relabel: the later row wins
  const { decisions, outcomes } = readLedgerFiles([f]);
  assert.equal(rep(decisions, outcomes).outcome_linked.ask.labels.denied, 1);
});

test("jev-outcome rejects bad input without writing: non-uuid, bad label, bad --tokens; accepts integer tokens", () => {
  const a = row();
  const f = file("o2.jsonl", [a]);
  const before = readFileSync(f, "utf8");
  for (const args of [["not-a-uuid", "approved"], [a.decision_id, "Has Space"], [a.decision_id, "followed", "--tokens", "-3"], [a.decision_id, "followed", "--tokens", "1.5"], [a.decision_id]]) {
    assert.equal(spawnSync("node", [OUTCOME, ...args, "--ledger", f], { encoding: "utf8" }).status, 2, args.join(" "));
  }
  assert.equal(readFileSync(f, "utf8"), before);
  assert.equal(spawnSync("node", [OUTCOME, a.decision_id, "followed", "--tokens", "123", "--ledger", f], { encoding: "utf8" }).status, 0);
  assert.equal(JSON.parse(readFileSync(f, "utf8").trim().split("\n").at(-1)).subagent_tokens, 123);
  assert.equal(hasDecision(f, a.decision_id), true);
});

test("jev-outcome finds a decision that was rotated into an older generation", () => {
  const a = row({ decision: "ask" });
  const f = file("o3.jsonl", [row()]);
  file("o3.jsonl.20261112T100000000001Z-1", [a]);
  assert.equal(spawnSync("node", [OUTCOME, a.decision_id, "approved", "--ledger", f], { encoding: "utf8" }).status, 0);
});

test("jev-outcome never writes through a symlink and never creates a file for an unknown id", () => {
  const home = mkdtempSync(join(tmpdir(), "jev-home-"));
  const r = spawnSync("node", [OUTCOME, "00000000-0000-4000-8000-000000000999", "approved"], { encoding: "utf8", env: { PATH: process.env.PATH, HOME: home } });
  assert.equal(r.status, 1);
  assert.ok(!existsSync(join(home, ".local", "state", "jev", "ledger.jsonl")));
  const a = row({ decision: "ask" });
  const real = file("real-target.jsonl", [a]);
  const before = readFileSync(real, "utf8");
  const link = join(dir, "linked.jsonl");
  symlinkSync(real, link);
  assert.equal(spawnSync("node", [OUTCOME, a.decision_id, "approved", "--ledger", link], { encoding: "utf8" }).status, 1);
  assert.equal(readFileSync(real, "utf8"), before);
});

test("jev-outcome refuses a relative JEV_LEDGER: exit 2, nothing created under the working directory", () => {
  const cwd = mkdtempSync(join(tmpdir(), "jev-outcome-cwd-"));
  const r = spawnSync("node", [OUTCOME, "00000000-0000-4000-8000-000000000999", "approved"], { encoding: "utf8", cwd, env: { PATH: process.env.PATH, HOME: dir, JEV_LEDGER: "rel/ledger.jsonl" } });
  assert.equal(r.status, 2); assert.match(r.stderr, /must be an absolute path/);
  assert.ok(!existsSync(join(cwd, "rel")));
});

test("sanitize: control characters and ANSI escapes in row-derived strings never reach the terminal", () => {
  const text = renderText(rep([row({ rule: "evil\x1b[2J\x07name" })]));
  assert.doesNotMatch(text, /\x1b|\x07/);
  assert.match(text, /evilname=1/);
});

for (const ch of ["\u0080", "\u0085", "\u009b", "\u009f", "\u202a", "\u202b", "\u202c", "\u202d", "\u202e", "\u2066", "\u2067", "\u2068", "\u2069", "\u2028", "\u2029"]) {
  test(`sanitize: U+${ch.codePointAt(0).toString(16).toUpperCase().padStart(4, "0")} is stripped from row-derived strings`, () => {
    const text = renderText(rep([row({ rule: `evil${ch}name` })]));
    assert.equal(text.includes(ch), false);
    assert.match(text, /evilname=1/);
  });
}

test("estimate: a non-positive figure prints 'no saving', never a negative dollar amount", () => {
  const d = [dispatch({ tiers: { chosen: "scout-find", recommended: "workerO" } })];
  const text = renderText(rep(d, [outcome(d[0].decision_id, "followed", 1000000)], { priceTable: PRICES }));
  assert.match(text, /no saving \(estimate ≤ 0\)/);
  assert.doesNotMatch(text, /\$-/);
});

test("ESTIMATED header says the inputs are self-reported", () => {
  assert.match(renderText(rep([row()])), /^ESTIMATED \(inputs are self-reported/m);
});

test("a relative JEV_LEDGER is refused with a message and exit 2; absolute, off, unset and explicit files are not", () => {
  const env = { PATH: process.env.PATH, HOME: dir, JEV_LEDGER: "rel/ledger.jsonl" };
  const refused = spawnSync("node", [REPORT], { encoding: "utf8", env });
  assert.equal(refused.status, 2); assert.match(refused.stderr, /must be an absolute path/);
  const f = file("rel-ok.jsonl", [row()]);
  assert.equal(spawnSync("node", [REPORT, f], { encoding: "utf8", env }).status, 0);
  assert.notEqual(ledgerEnvError({ JEV_LEDGER: "rel/ledger.jsonl" }), null);
  assert.equal(ledgerEnvError({ JEV_LEDGER: "/abs/ledger.jsonl" }), null);
  assert.equal(ledgerEnvError({ JEV_LEDGER: "OFF" }), null);
  assert.equal(ledgerEnvError({}), null);
});

// ── PR-2 (shrink plan §1.9): would_have over all rows, the new ask labels, --since, real catches ───────────────────────────────────────────────────

test("would_have is tallied over ALL decision rows: an enforced converted allow counts, and the shadow section keeps its own filter", () => {
  const d = [
    row({ would_have: "ask", rule: "R7-destructive" }), row({ would_have: "ask", rule: "R10-general-risk", decided_by: "fail_open", fail_reason: "no_upstream" }),
    row({ would_have: "ask", fail_reason: "oversize", decided_by: "fail_open" }), row({ decision: "block", enforced: false, would_have: "block", rule: "R1-secret-exposure" }), row(),
  ];
  const o = rep(d).observed;
  assert.deepEqual(o.would_have, { count: 4, by_value: { ask: 3, block: 1 }, by_rule: { "R7-destructive": 1, "R10-general-risk": 1, none: 1, "R1-secret-exposure": 1 }, enforced: 3 });
  assert.deepEqual(o.not_enforced, { count: 1, would_have: { block: 1 } }); // the shadow section is unchanged: only enforced:false rows
  const text = renderText(rep(d));
  assert.match(text, /^  not enforced:   1 \(would have: block=1\)$/m);
  assert.match(text, /^  would have asked, all rows: 4 \(ask=3, block=1; 3 of them enforced allows; by rule: .*R7-destructive=1.*\)$/m);
});

test("ask outcomes: no_ui_allowed never counts as answered; asked_ran does, as answered by running", () => {
  const asks = Array.from({ length: 5 }, () => row({ decision: "ask", rule: "R7-destructive" }));
  const r = rep(asks, [
    outcome(asks[0].decision_id, "approved", null, "host_observed"), outcome(asks[1].decision_id, "denied", null, "host_observed"),
    outcome(asks[2].decision_id, "no_ui_allowed", null, "host_observed"), outcome(asks[3].decision_id, "no_ui", null, "host_observed"),
    outcome(asks[4].decision_id, "asked_ran", null, "host_observed"),
  ]);
  const a = r.outcome_linked.ask;
  assert.equal(a.n, 5);
  assert.deepEqual(a.labels, { approved: 1, denied: 1, no_ui_allowed: 1, no_ui: 1, asked_ran: 1 });
  assert.deepEqual([a.approved.k, a.approved.n], [2, 3]); // answered = approved, denied, asked_ran; the two machine answers are out
  assert.deepEqual(a.by_rule, { "R7-destructive": { n: 3, approved: 2 } });
  const text = renderText(r);
  assert.match(text, /approved or ran 66\.7% \(2\/3\) low n of answered \(no_ui and no_ui_allowed excluded; asked_ran counts as answered\)/);
  assert.match(text, /a declined Claude Code ask fires no event/);
  // machine-allowed asks alone must not inflate the approved rate (the §1.9 P2-1 bug): with only no_ui_allowed there is no answered row
  const only = rep(asks.slice(0, 2), asks.slice(0, 2).map((x) => outcome(x.decision_id, "no_ui_allowed", null, "host_observed"))).outcome_linked.ask;
  assert.deepEqual([only.approved.k, only.approved.n], [0, 0]);
});

test("a caught/noise review label never hides the ask outcome, and the ask outcome never hides the review", () => {
  const a = row({ decision: "ask", host: "claude-code", rule: "R7-destructive" });
  const r = rep([a], [outcome(a.decision_id, "asked_ran", null, "host_observed", "2026-11-12T11:00:00Z"), outcome(a.decision_id, "caught", null, "self_reported", "2026-11-12T12:00:00Z"), outcome(a.decision_id, "noise", null, "self_reported", "2026-11-12T13:00:00Z")]);
  assert.deepEqual(r.outcome_linked.ask.labels, { asked_ran: 1 }); // still the ask outcome
  assert.equal(r.outcome_linked.outcome_rows, 1);
  assert.equal(r.outcome_linked.orphan_outcome_rows, 0);
});

const T = (day, hh = "10") => `2026-11-${day}T${hh}:00:00Z`;
test("--since keeps rows at or after the date; a date alone is 00:00 UTC; an unreadable ts is dropped; outcomes of dropped rows are not orphans", () => {
  const old = row({ ts: T("19", "23"), decision: "ask" }), edge = row({ ts: T("20", "00") }), late = row({ ts: T("21") }), nots = row({ ts: null });
  const r = rep([old, edge, late, nots], [outcome(old.decision_id, "approved", null, "host_observed")], { since: parseSince("2026-11-20") });
  assert.equal(r.observed.decisions, 2);
  assert.equal(r.outcome_linked.orphan_outcome_rows, 0);
  assert.equal(r.outcome_linked.outcome_rows, 0);
  assert.equal(r.real_catches.rows_dropped_by_since, 2);
  assert.equal(r.real_catches.since, "2026-11-20T00:00:00.000Z");
  assert.equal(rep([old]).real_catches, undefined); // no --since: no section, nothing dropped
  assert.equal(parseSince("2026-11-20T10:30:00Z"), Date.parse("2026-11-20T10:30:00Z"));
  assert.equal(parseSince("2026-11-20T10:30"), Date.parse("2026-11-20T10:30:00Z")); // no zone: UTC
  for (const bad of ["", "yesterday", "2026-13-40x", "11/20/2026", "2026-11-20 10:00", undefined]) assert.equal(parseSince(bad), null, String(bad));
});

test("real catches: enforced blocks and approved/ran asks per host/rule, a content-free review list, caught/noise tallies", () => {
  const b1 = row({ ts: T("21"), decision: "block", rule: "R1-secret-exposure", host: "claude-code" });
  const b2 = row({ ts: T("22"), decision: "block", rule: "R5-sudo", host: "omp" });
  const shadow = row({ ts: T("22", "11"), decision: "block", enforced: false, would_have: "block", rule: "R5-sudo", host: "omp" }); // not a catch: it ran
  const a1 = row({ ts: T("23"), decision: "ask", rule: "R7-destructive", host: "omp" }), a2 = row({ ts: T("24"), decision: "ask", rule: "R7-destructive", host: "claude-code" });
  const a3 = row({ ts: T("25"), decision: "ask", rule: "R7-destructive", host: "omp" }), a4 = row({ ts: T("26"), decision: "ask", rule: "R7-destructive", host: "omp" });
  const old = row({ ts: T("10"), decision: "block", rule: "R1-secret-exposure", host: "omp" });
  const plain = row({ ts: T("27") });
  const outs = [outcome(a1.decision_id, "approved", null, "host_observed"), outcome(a2.decision_id, "asked_ran", null, "host_observed"), outcome(a3.decision_id, "denied", null, "host_observed"), // a3 denied, a4 no outcome: neither is a catch
    outcome(b1.decision_id, "caught"), outcome(a1.decision_id, "noise"), outcome(b2.decision_id, "noise", null, "self_reported", "2026-11-22T10:00:00Z"), outcome(b2.decision_id, "caught", null, "self_reported", "2026-11-22T12:00:00Z")];
  const rc = rep([b1, b2, shadow, a1, a2, a3, a4, old, plain], outs, { since: parseSince("2026-11-20") }).real_catches;
  assert.deepEqual(rc.blocks, { n: 2, by_host_rule: { "claude-code/R1-secret-exposure": 1, "omp/R5-sudo": 1 } });
  assert.deepEqual(rc.approved_asks, { n: 2, by_host_rule: { "omp/R7-destructive": 1, "claude-code/R7-destructive": 1 } });
  assert.deepEqual(rc.labels, { caught: 2, noise: 1, unlabelled: 1 }); // b1 caught, b2 latest caught, a1 noise, a2 unlabelled
  assert.deepEqual(rc.review.map((x) => [x.ts, x.host, x.rule, x.decision_id, x.kind, x.label]), [
    [T("21"), "claude-code", "R1-secret-exposure", b1.decision_id, "block", "caught"], [T("22"), "omp", "R5-sudo", b2.decision_id, "block", "caught"],
    [T("23"), "omp", "R7-destructive", a1.decision_id, "ask", "noise"], [T("24"), "claude-code", "R7-destructive", a2.decision_id, "ask", null]]);
  for (const x of rc.review) assert.deepEqual(Object.keys(x), ["ts", "host", "rule", "decision_id", "kind", "label"]); // ids and words only, never a command
  const text = renderText(rep([b1, b2, a1, a2], outs, { since: parseSince("2026-11-20") }));
  assert.match(text, /^REAL CATCHES since 2026-11-20T00:00:00\.000Z /m);
  assert.match(text, /^  reviewed:         caught=2 noise=1 unlabelled=1 /m);
  assert.ok(text.includes(`    ${T("21")} claude-code R1-secret-exposure ${b1.decision_id} block [caught]`));
  assert.ok(text.includes(`    ${T("24")} claude-code R7-destructive ${a2.decision_id} ask\n`) || text.endsWith(`${a2.decision_id} ask`));
  assert.doesNotMatch(renderText(rep([b1])), /REAL CATCHES/);
});

test("CLI: --since filters rows and skips a rotated generation closed before the date; a bad --since exits 2", () => {
  const cur = file("since.jsonl", [row({ ts: T("21"), decision: "block", rule: "R5-sudo", host: "omp" })]);
  file("since.jsonl.20261105T100000000001Z-1", [row({ ts: T("05"), decision: "block", rule: "R1-secret-exposure", host: "omp" })]); // closed 2026-11-05
  file("since.jsonl.20261125T100000000001Z-2", [row({ ts: T("24"), decision: "block", rule: "R1-secret-exposure", host: "omp" })]); // closed 2026-11-25
  const env = { PATH: process.env.PATH, HOME: dir, JEV_LEDGER: cur };
  const all = spawnSync("node", [REPORT], { encoding: "utf8", env });
  assert.match(all.stdout, /3 decision\(s\) from 3 file\(s\)/);
  assert.doesNotMatch(all.stdout, /REAL CATCHES/);
  const out = spawnSync("node", [REPORT, "--since", "2026-11-20"], { encoding: "utf8", env });
  assert.equal(out.status, 0);
  assert.match(out.stdout, /2 decision\(s\) from 2 file\(s\)/); // the generation closed 11-05 is not read
  assert.match(out.stdout, /enforced blocks:  2 /);
  const js = JSON.parse(spawnSync("node", [REPORT, "--json", "--since", "2026-11-22"], { encoding: "utf8", env }).stdout);
  assert.equal(js.observed.decisions, 1); assert.equal(js.real_catches.blocks.n, 1);
  for (const bad of [["--since", "soon"], ["--since"]]) {
    const r = spawnSync("node", [REPORT, ...bad], { encoding: "utf8", env });
    assert.equal(r.status, 2, bad.join(" ")); assert.match(r.stderr, /--since must be an ISO date/);
  }
  assert.equal(rotatedAt("x.jsonl.20261105T100000000001Z-1"), Date.UTC(2026, 10, 5, 10, 0, 0));
  assert.equal(rotatedAt("x.jsonl"), null);
});

test("jev-outcome accepts the new labels (no_ui_allowed, asked_ran, caught, noise) and the report reads them", () => {
  const a = row({ decision: "ask" });
  const f = file("o4.jsonl", [a]);
  for (const label of ["no_ui_allowed", "asked_ran", "caught", "noise"]) assert.equal(spawnSync("node", [OUTCOME, a.decision_id, label, "--ledger", f], { encoding: "utf8" }).status, 0, label);
  const { decisions, outcomes } = readLedgerFiles([f]);
  assert.equal(outcomes.length, 4);
  assert.deepEqual(rep(decisions, outcomes).outcome_linked.ask.labels, { asked_ran: 1 }); // the latest ask outcome; caught/noise are the review
});

// ── shrink hardening: linear --since, real calendar dates, unmatched outcomes, policy asks, sanitized review list ──────────────────────────────

test("--since is one linear pass: 200k rows with a mid-range cut finish well under the bound (the quadratic keep.includes() took ~2.7 s here)", () => {
  const N = 200000, t0 = Date.UTC(2026, 0, 1);
  const rows = Array.from({ length: N }, (_, i) => ({ v: 1, decision_id: `d-${i}`, tool: "kit_guard_command", decision: "allow", ts: new Date(t0 + i * 60000).toISOString() }));
  const outs = [outcome("d-5", "approved"), outcome("d-199999", "approved")];
  const start = performance.now();
  const r = rep(rows, outs, { since: t0 + (N >> 1) * 60000 });
  const ms = performance.now() - start;
  assert.equal(r.observed.decisions, N >> 1);
  assert.equal(r.real_catches.rows_dropped_by_since, N >> 1);
  assert.equal(r.outcome_linked.orphan_outcome_rows, 0); // d-5 left with its dropped row; d-199999 was kept
  assert.ok(ms < 1500, `--since over ${N} rows took ${Math.round(ms)} ms`);
});

test("--since refuses an impossible calendar date instead of rolling it over; real dates and leap days still parse", () => {
  for (const bad of ["2026-02-30", "2026-02-29", "2026-13-01", "2026-00-10", "2026-04-31", "2026-11-00", "2026-11-31", "1900-02-29", "2026-02-30T10:00:00Z", "2026-04-31T00:00", "2026-13-01T10:00:00+02:00"]) {
    assert.equal(parseSince(bad), null, bad);
    assert.equal(sinceProblem(bad), "calendar", bad);
  }
  assert.equal(sinceProblem("11/20/2026"), "format");
  assert.equal(parseSince("2028-02-29"), Date.UTC(2028, 1, 29));
  assert.equal(parseSince("2000-02-29"), Date.UTC(2000, 1, 29));
  assert.equal(parseSince("2026-12-31"), Date.UTC(2026, 11, 31));
  assert.equal(parseSince("2026-04-30T23:59:59Z"), Date.UTC(2026, 3, 30, 23, 59, 59));
  assert.equal(parseSince("2026-11-20T10:30"), Date.parse("2026-11-20T10:30:00Z"));
  const f = file("cal.jsonl", [row()]);
  for (const bad of ["2026-02-30", "2026-13-01", "2026-04-31", "2026-02-30T10:00:00Z"]) {
    const r = spawnSync("node", [REPORT, "--since", bad, f], { encoding: "utf8" });
    assert.equal(r.status, 2, bad);
    assert.equal(r.stderr.trim(), `jev-report: --since ${bad} is not a real calendar date`);
    assert.equal(r.stdout, "");
  }
  assert.equal(spawnSync("node", [REPORT, "--since", "2026-02-28", f], { encoding: "utf8" }).status, 0);
  assert.equal(spawnSync("node", [REPORT, "--since", "2028-02-29T00:00:00Z", f], { encoding: "utf8" }).status, 0);
});

test("CLI: an outcome whose decision is in a generation --since skipped is 'unmatched', not orphaned; with nothing skipped it is orphaned as before", () => {
  const rotatedDecision = row({ ts: T("05"), decision: "ask", rule: "R7-destructive", host: "omp" });
  const cur = file("unm.jsonl", [row({ ts: T("21"), decision: "block", rule: "R5-sudo", host: "omp" }), outcome(rotatedDecision.decision_id, "approved", null, "host_observed", T("21", "11"))]);
  file("unm.jsonl.20261105T100000000001Z-1", [rotatedDecision]); // closed 2026-11-05: skipped by --since 2026-11-20
  const env = { PATH: process.env.PATH, HOME: dir, JEV_LEDGER: cur };
  const run = (...a) => spawnSync("node", [REPORT, ...a], { encoding: "utf8", env });

  const skippedJs = JSON.parse(run("--json", "--since", "2026-11-20").stdout).outcome_linked;
  assert.equal(skippedJs.orphan_outcome_rows, 0);
  assert.equal(skippedJs.unmatched_outcome_rows, 1);
  assert.equal(skippedJs.outcome_rows, 0);
  const skippedText = run("--since", "2026-11-20").stdout;
  assert.match(skippedText, /^  1 outcome row\(s\) match no decision in the files read \(older generations were skipped by --since\)$/m);
  assert.doesNotMatch(skippedText, /orphaned/);

  const allJs = JSON.parse(run("--json").stdout).outcome_linked; // nothing skipped: the rotated decision is read and the outcome joins it
  assert.deepEqual([allJs.orphan_outcome_rows, allJs.unmatched_outcome_rows, allJs.outcome_rows], [0, 0, 1]);

  // a genuine orphan with --since but no skipped generation, and with no --since at all, is still an orphan
  const cur2 = file("unm2.jsonl", [row({ ts: T("21") }), outcome(id(), "approved", null, "host_observed", T("21", "11"))]);
  for (const args of [["--since", "2026-11-20"], []]) {
    const r = spawnSync("node", [REPORT, "--json", ...args, cur2], { encoding: "utf8" });
    const ol = JSON.parse(r.stdout).outcome_linked;
    assert.deepEqual([ol.orphan_outcome_rows, ol.unmatched_outcome_rows], [1, 0], args.join(" "));
    assert.match(spawnSync("node", [REPORT, ...args, cur2], { encoding: "utf8" }).stdout, /1 orphaned/);
    assert.doesNotMatch(spawnSync("node", [REPORT, ...args, cur2], { encoding: "utf8" }).stdout, /match no decision in the files read/);
  }
  // buildReport directly: the option is what switches the bucket
  const lost = outcome(id(), "approved");
  assert.deepEqual([rep([row()], [lost]).outcome_linked.orphan_outcome_rows, rep([row()], [lost]).outcome_linked.unmatched_outcome_rows], [1, 0]);
  const o2 = rep([row()], [lost], { skippedGenerations: 2 }).outcome_linked;
  assert.deepEqual([o2.orphan_outcome_rows, o2.unmatched_outcome_rows], [0, 1]);
});

const policyAsk = (o = {}) => row({ tool: "kit_decide", decision: "ask", rule: "P1-no-deploy", host: "omp", ...o });
test("policy-gate (kit_decide) asks are counted with their outcomes: n, labels, machine answers excluded, asked_ran answered; a policy-only ledger is not 'unavailable'", () => {
  const p = [policyAsk(), policyAsk(), policyAsk()];
  const r = rep(p, [outcome(p[0].decision_id, "no_ui_allowed", null, "host_observed"), outcome(p[1].decision_id, "no_ui", null, "host_observed"), outcome(p[2].decision_id, "asked_ran", null, "host_observed")]);
  const a = r.outcome_linked.ask;
  assert.equal(a.available, true);
  assert.equal(a.n, 3);
  assert.deepEqual(a.labels, { no_ui_allowed: 1, no_ui: 1, asked_ran: 1 });
  assert.deepEqual(a.by_tool, { kit_guard_command: 0, kit_decide: 3 });
  assert.deepEqual(a.policy_labels, { no_ui_allowed: 1, no_ui: 1, asked_ran: 1 });
  assert.deepEqual([a.approved.k, a.approved.n], [1, 1]); // only asked_ran is an answer; the two machine answers are out
  assert.deepEqual(a.by_rule, { "P1-no-deploy": { n: 1, approved: 1 } });
  const text = renderText(r);
  assert.match(text, /^  guard ask outcomes \(n=3; /m);
  assert.match(text, /^    of which policy-gate asks: 3 \(no_ui_allowed=1, no_ui=1, asked_ran=1\)$/m);
  assert.match(text, /^    P1-no-deploy: approved 1\/1$/m);
  assert.doesNotMatch(text, /unavailable \(no Pre\/Post correlation\)/);

  // mixed: the guard's own ask and a policy ask each keep their own tally
  const g = row({ decision: "ask", rule: "R7-destructive" }), q = policyAsk({ rule: "P2-prod-db" });
  const m = rep([g, q], [outcome(g.decision_id, "approved", null, "host_observed"), outcome(q.decision_id, "denied", null, "host_observed")]).outcome_linked.ask;
  assert.deepEqual(m.by_tool, { kit_guard_command: 1, kit_decide: 1 });
  assert.deepEqual(m.policy_labels, { denied: 1 });
  assert.deepEqual([m.approved.k, m.approved.n], [1, 2]);
  assert.deepEqual(Object.keys(m.by_rule).sort(), ["P2-prod-db", "R7-destructive"]);

  // no policy ask: no policy line
  const only = rep([g], [outcome(g.decision_id, "approved", null, "host_observed")]);
  assert.deepEqual(only.outcome_linked.ask.by_tool, { kit_guard_command: 1, kit_decide: 0 });
  assert.doesNotMatch(renderText(only), /policy-gate asks/);

  // asks without any outcome: unavailable, and the note counts the ask rows of both tools
  const none = rep([g, q]).outcome_linked.ask;
  assert.equal(none.available, false);
  assert.equal(none.ask_decisions, 2);
  assert.match(renderText(rep([q])), /unavailable \(no Pre\/Post correlation\) \(1 ask decision/);

  // policy rows are not Real catches, however they ended
  const rc = rep([q, g], [outcome(q.decision_id, "asked_ran", null, "host_observed"), outcome(g.decision_id, "asked_ran", null, "host_observed")], { since: parseSince("2026-11-01") }).real_catches;
  assert.deepEqual([rc.approved_asks.n, rc.review.length], [1, 1]);
  assert.equal(rc.review[0].decision_id, g.decision_id);
});

test("Real catches review list: ESC, BEL, bidi overrides and C1 controls in host, rule and ts never reach the text; JSON keeps them escaped and round-trips", () => {
  // Date.parse ignores a parenthesised comment in the legacy date form, so a hostile ts can still pass --since and reach the review list
  const hostileTs = "Nov 21 2026 10:00:00 UTC (\x1b[2J\x1b]0;pwn\x07\u202e\u0085)";
  const hostile = row({ ts: hostileTs, decision: "block", host: "om\x1b[31mp\u202e\x07\u009b", rule: "R1-\x1b[2Jsecret\x1b]0;x\x07\u202d-exposure\u0001" });
  const asked = row({ ts: T("22"), decision: "ask", host: "claude-\u202ecode", rule: "R7-\x07destr\x1b[0mu\u0085ctive" });
  const outs = [outcome(asked.decision_id, "asked_ran", null, "host_observed")];
  const report = rep([hostile, asked], outs, { since: parseSince("2026-11-20") });
  assert.equal(report.real_catches.review.length, 2); // both made it into the review list
  const text = renderText(report);
  const after = text.slice(text.indexOf("  review list ("));
  const reviewLines = after.split("\n").slice(1);
  assert.equal(reviewLines.length, 2);
  assert.doesNotMatch(text, /[\x00-\x09\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/); // every character in the text but the newlines
  assert.ok(!text.includes("\x1b") && !text.includes("\x07") && !text.includes("\u202e"));
  const askedLine = reviewLines.find((l) => l.includes(asked.decision_id));
  assert.equal(askedLine, `    ${T("22")} claude-code R7-destructive ${asked.decision_id} ask`);
  const hostileLine = reviewLines.find((l) => l.includes(hostile.decision_id));
  assert.match(hostileLine, new RegExp(`^ {4}Nov 21 2026 10:00:00 UTC \\(\\]0;pwn\\) om.?p`)); // control characters are gone, the printable rest stays
  assert.ok(hostileLine.endsWith(`${hostile.decision_id} block`));

  const f = file("hostile.jsonl", [hostile, asked, outcome(asked.decision_id, "asked_ran", null, "host_observed")]);
  const out = spawnSync("node", [REPORT, "--json", "--since", "2026-11-20", f], { encoding: "utf8" }).stdout;
  assert.doesNotMatch(out, /[\x00-\x09\x0b-\x1f]/); // JSON escapes every C0 control (the pretty-printer's own newlines aside)
  assert.match(out, /\\u001b/);
  const rev = JSON.parse(out).real_catches.review.find((x) => x.decision_id === hostile.decision_id);
  assert.equal(rev.ts, hostileTs);
  assert.equal(rev.host, hostile.host);
  assert.equal(rev.rule, hostile.rule);
  const cliText = spawnSync("node", [REPORT, "--since", "2026-11-20", f], { encoding: "utf8" }).stdout;
  assert.doesNotMatch(cliText, /[\x00-\x09\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/);
});

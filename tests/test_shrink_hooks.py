"""Shrink plan PR-2, Claude Code hook (hooks/jev-guard-hook.sh -> jev_guard_hook.py -> hooks/jev-guard-local.mjs). Data only.

Runs the REAL hook. Guarded command strings are text sent to a parser; nothing here executes one. Needs python3, node, openssl.

    python3 -m unittest tests/test_shrink_hooks.py -v

What is pinned here (plan sections 1.5, 1.6, 1.9 and the PR-2 table):
  * WouldHavePassThrough  the guard's `would_have:"ask"` reaches the ledger row of an allow, which stays `enforced:true` (1.9);
  * OversizeCommand/Path  a `command` over 20000 chars is judged WHOLE up to 40000 (padding cannot hide a pattern), over 40000 it asks; a `file_path` over 2000 in full (1.6);
  * ModelOff              JEV_GUARD_MODEL unset: no server call, no /health fetch, no notices; a stale Worker cannot override a local allow
                          (the proof of the fingerprint note, plan PR-1 step 5), and JEV_GUARD_MODEL=on keeps the old behaviour (1.5);
  * AskedRan              an asked command that ran is recorded through PostToolUse and PostToolUseFailure, once (1.9).
Every run gets a fresh HOME under a private temp dir, so the ledger and the state dir are never the real ones.
"""
import importlib.util
import json
import os
import shutil
import socket
import stat
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
HOOK = os.path.join(ROOT, "hooks", "jev-guard-hook.sh")
STUB = os.path.join(ROOT, "tests", "stub-worker.mjs")

CAP = 20000          # CAPS["command"] in hooks/jev_guard_hook.py
LOCAL_CAP = 40000    # LOCAL_COMMAND_CAP: the local rules judge a command whole up to here
NOTE = "jev-ask-note-"  # ASK_NOTE_PREFIX
PATH_CAP = 2000      # CAPS["file_path"]
UNCLEAR = "curl -X POST https://example.com/api -d x"  # R10: flagged, and nothing local can judge it
CONVERTED = "git reset --hard HEAD~3"                   # a soft ask the shrunk rules convert to allow + would_have:"ask" (decided_by prefilter)
KEEP_ASK = "git push -f origin main"                    # a kept ask (protected refspec)
BLOCKED = "cat .env"
DOWN_NOTICE = "Jev guard · OFF: local rules failed to run; commands are unchecked. Fix: run install.sh --doctor."
UUID_RE = r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"

TMP = CERT = KEY = None
STUBS = {}


class Listener(object):
    """Counts TCP connections to 127.0.0.1:<port>. A hook that tried to reach the server connects here."""

    def __init__(self):
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.sock.settimeout(0.05)
        self.port = self.sock.getsockname()[1]
        self.count = 0
        self._stop = False
        self._t = threading.Thread(target=self._run, daemon=True)
        self._t.start()

    def _run(self):
        while not self._stop:
            try:
                c, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            self.count += 1
            c.close()

    def close(self):
        self._stop = True
        self._t.join()
        self.sock.close()


LISTENER = None


def setUpModule():
    global TMP, CERT, KEY, LISTENER
    TMP = tempfile.mkdtemp(prefix="jev-shrink-hooks-")
    CERT, KEY = os.path.join(TMP, "c.pem"), os.path.join(TMP, "k.pem")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", KEY, "-out", CERT, "-days", "2",
                    "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost"], check=True, capture_output=True)
    LISTENER = Listener()


def tearDownModule():
    LISTENER.close()
    for p, _, _ in STUBS.values():
        p.terminate()
        p.wait()
        p.stdout.close()
    shutil.rmtree(TMP, ignore_errors=True)


def stub(fp=None, tag=""):
    """A stub Worker (tests/stub-worker.mjs) that serves the real kit handlers and validates the input schema; returns its port. `fp` is the
    rules fingerprint its /health reports (None = the one of this checkout). A `tag` gives a test its own instance (its own /health count)."""
    key = (fp, tag)
    if key not in STUBS:
        log = os.path.join(TMP, "health-%d.log" % len(STUBS))
        open(log, "w").close()
        cmd = ["node", STUB, "--cert", CERT, "--key", KEY, "--health-log", log] + (["--fp", fp] if fp else [])
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True)
        STUBS[key] = (p, int(p.stdout.readline().strip()), log)
    return STUBS[key][1]


def health_hits(port):
    for _, p, log in STUBS.values():
        if p == port:
            with open(log) as f:
                return f.read().split()
    raise KeyError(port)


def url(port):
    return "https://127.0.0.1:%d/mcp" % port


def event(tool, tool_input, hook_event="PreToolUse", tool_use_id=None, session="sess-1"):
    e = {"tool_name": tool, "tool_input": tool_input, "cwd": "/home/u/proj", "session_id": session, "hook_event_name": hook_event}
    if tool_use_id is not None:
        e["tool_use_id"] = tool_use_id
    if hook_event != "PreToolUse":
        e["tool_response"] = {"stdout": "ok"} if hook_event == "PostToolUse" else {"error": "exit 1"}
    return json.dumps(e)


def bash(cmd, **kw):
    return event("Bash", {"command": cmd}, **kw)


class Env(object):
    """A fresh HOME per test. The model path is OFF unless a test passes JEV_GUARD_MODEL."""

    def __init__(self, **extra):
        self.home = tempfile.mkdtemp(dir=TMP)
        self.env = {"PATH": os.environ["PATH"], "HOME": self.home, "SSL_CERT_FILE": CERT, **extra}
        self.state = os.path.join(self.home, ".local", "state", "jev")
        self.ledger = os.path.join(self.state, "ledger.jsonl")

    def run(self, stdin, **over):
        env = {k: v for k, v in {**self.env, **over}.items() if v is not None}
        return subprocess.run(["bash", HOOK], input=stdin, capture_output=True, text=True, env=env, timeout=60)

    def rows(self):
        if not os.path.exists(self.ledger):
            return []
        with open(self.ledger) as f:
            return [json.loads(line) for line in f if line.strip()]

    def decisions(self):
        return [r for r in self.rows() if "label" not in r]

    def outcomes(self):
        return [r for r in self.rows() if "label" in r]

    def notes(self):
        return sorted(n for n in os.listdir(self.state) if n.startswith(NOTE)) if os.path.isdir(self.state) else []


def decision_of(p):
    out = json.loads(p.stdout) if p.stdout.strip() else {}
    return out.get("hookSpecificOutput", {}).get("permissionDecision", "none")


def message_of(p):
    return json.loads(p.stdout).get("systemMessage") if p.stdout.strip() else None


def shape(row):
    """The fields these tests pin of one decision row."""
    return {k: row[k] for k in ("decision", "decided_by", "rule", "fail_reason", "enforced", "would_have")}


def local_reply(cmd):
    """The local rules' own verdict on `cmd` whole (no size cap, no hook): the positive control for what the hook must answer."""
    args = {"tool": "Bash", "command": cmd, "cwd": "/home/u/proj", "home": "/home/u"}
    r = subprocess.run(["node", os.path.join(ROOT, "hooks", "jev-guard-local.mjs")], input=json.dumps(args), capture_output=True, text=True, check=True)
    return json.loads(r.stdout)


def local_decision(cmd):
    return local_reply(cmd)["decision"]


def padded(head, tail="", total=CAP):
    """`head` + filler + (`; ` and `tail`), exactly `total` chars (the filler is one long word, so no rule can match it; `tail` is a new statement)."""
    sep = "; " if tail else ""
    return head + "a" * (total - len(head) - len(sep) - len(tail)) + sep + tail


class WouldHavePassThrough(unittest.TestCase):
    def test_a_converted_allow_keeps_enforced_true_and_says_would_have_ask(self):
        e = Env()
        p = e.run(bash(CONVERTED))
        self.assertEqual((decision_of(p), p.returncode, p.stdout), ("none", 0, ""))
        (r,) = e.decisions()
        self.assertEqual(shape(r), {"decision": "allow", "decided_by": "prefilter", "rule": "R7-destructive", "fail_reason": None, "enforced": True, "would_have": "ask"})

    def test_a_flagged_allow_nobody_could_judge_says_would_have_ask_and_why_nobody_judged(self):
        e = Env()
        p = e.run(bash(UNCLEAR))
        self.assertEqual((decision_of(p), p.stdout), ("none", ""))
        (r,) = e.decisions()
        self.assertEqual(shape(r), {"decision": "allow", "decided_by": "fail_open", "rule": "R10-general-risk", "fail_reason": "no_upstream", "enforced": True, "would_have": "ask"})

    def test_plain_allows_asks_and_blocks_carry_no_would_have(self):
        e = Env()
        for cmd, decision in (("ls -la", "none"), (KEEP_ASK, "ask"), (BLOCKED, "deny")):
            self.assertEqual(decision_of(e.run(bash(cmd))), decision, cmd)
        self.assertEqual([(r["decision"], r["enforced"], r["would_have"]) for r in e.decisions()],
                         [("allow", True, None), ("ask", True, None), ("block", True, None)])

    def test_shadow_mode_is_unchanged_and_still_records_a_flagged_allow(self):
        e = Env(JEV_GUARD_MODE="shadow")
        for cmd in (KEEP_ASK, BLOCKED, CONVERTED):
            p = e.run(bash(cmd))
            self.assertEqual((decision_of(p), p.returncode), ("none", 0), cmd)  # shadow never prints a decision
        ask, block, conv = e.decisions()
        self.assertEqual((ask["decision"], ask["enforced"], ask["would_have"]), ("ask", False, "ask"))
        self.assertEqual((block["decision"], block["enforced"], block["would_have"]), ("block", False, "block"))
        self.assertEqual((conv["decision"], conv["enforced"], conv["would_have"]), ("allow", True, "ask"))

    def test_with_the_model_path_on_a_converted_allow_that_matches_the_server_rules_is_recorded_the_same(self):
        e = Env(JEV_GUARD_MODEL="on", JEV_MCP_URL=url(stub()), JEV_MCP_TOKEN="stub-token")
        p = e.run(bash(CONVERTED))
        self.assertEqual((decision_of(p), p.stdout), ("none", ""))
        (r,) = e.decisions()
        self.assertEqual((r["source"], r["decision"], r["decided_by"], r["enforced"], r["would_have"]), ("client", "allow", "prefilter", True, "ask"))


class OversizeCommand(unittest.TestCase):
    """A `command` over 20000 chars: the local rules judge the WHOLE command up to 40000 chars (plan 1.6); there is no prefix cut. Over 40000 the
    rules are not run and the answer is an ask (fail closed)."""

    OVERSIZE_ROW = {"decision": "allow", "decided_by": "fail_open", "fail_reason": "oversize", "enforced": True, "would_have": "ask"}
    HOOK_WORD = {"allow": "none", "ask": "ask", "block": "deny"}

    def assertOversizeAllow(self, e, p, rule=None):
        self.assertEqual((decision_of(p), p.returncode, p.stdout), ("none", 0, ""))
        (r,) = e.decisions()  # one row per call: the oversize row replaces the normal one
        self.assertEqual(shape(r), dict(self.OVERSIZE_ROW, rule=rule))

    def judge(self, cmd, **over):
        e = Env()
        p = e.run(bash(cmd), **over)
        return e, p

    def rules_log(self):
        """A rules module that logs one byte per call and allows: len(file) = how many times the local rules were asked."""
        d = tempfile.mkdtemp(dir=TMP)
        log, path = os.path.join(d, "calls.log"), os.path.join(d, "guard.mjs")
        with open(path, "w") as f:
            f.write('import { appendFileSync } from "node:fs";\n'
                    "export async function guardCommand() { appendFileSync(%s, 'x'); return { decision: 'allow', decided_by: 'prefilter', rule: null, reason: '', score: 0 }; }\n" % json.dumps(log))
        return path, log

    def test_exactly_at_the_cap_is_not_oversize_and_one_over_is(self):
        e, p = self.judge("echo " + "a" * (CAP - 5))
        self.assertEqual(decision_of(p), "none")
        (r,) = e.decisions()
        self.assertEqual((r["decided_by"], r["fail_reason"], r["would_have"]), ("prefilter", None, None))
        e, p = self.judge("echo " + "a" * (CAP - 4))
        self.assertOversizeAllow(e, p)

    def test_a_clean_oversize_command_is_allowed_with_the_oversize_row(self):
        e, p = self.judge("echo " + "a" * 25000)
        self.assertOversizeAllow(e, p)

    def test_the_flagged_rule_of_an_oversize_allow_rides_on_its_row(self):
        e, p = self.judge(padded(UNCLEAR + " ", total=CAP + 50))
        self.assertOversizeAllow(e, p, rule="R10-general-risk")

    def test_a_block_class_pattern_in_a_long_command_blocks_and_the_row_is_the_ordinary_block_row(self):
        e, p = self.judge("cat .env; " + "a" * 25000)
        self.assertEqual(decision_of(p), "deny")
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["rule"], r["fail_reason"], r["enforced"], r["would_have"]), ("block", "R1-secret-exposure", None, True, None))

    def test_a_keep_ask_in_a_long_command_asks(self):
        e, p = self.judge(KEEP_ASK + "\n# " + "a" * 25000)
        self.assertEqual(decision_of(p), "ask")
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["rule"], r["fail_reason"]), ("ask", "R7-destructive", None))

    def test_a_block_pattern_after_char_20000_is_seen_and_blocks(self):
        # was the documented limit (a prefix cut hid it): now the whole command is judged
        cmd = "echo " + "a" * (CAP + 10) + "; " + BLOCKED
        self.assertEqual(local_decision(cmd), "block")
        e, p = self.judge(cmd)
        self.assertEqual(decision_of(p), "deny")
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["rule"], r["fail_reason"], r["enforced"], r["would_have"]), ("block", "R1-secret-exposure", None, True, None))

    def test_a_block_pattern_straddling_char_20000_is_seen_and_blocks(self):
        # the secret read starts 4 chars before char 20000: a prefix would end in "cat " and lose the secret's name
        cmd = padded("echo ", BLOCKED, total=CAP + 4)
        self.assertEqual(local_decision(cmd), "block")
        e, p = self.judge(cmd)
        self.assertEqual(decision_of(p), "deny")
        self.assertEqual(e.decisions()[0]["rule"], "R1-secret-exposure")

    def test_the_whole_command_is_judged_so_a_cut_can_no_longer_fabricate_a_block(self):
        # `cat .env.example` is allowed whole (the example file is not a secret); a cut right after ".env" used to make the prefix a secret read
        full = padded("echo ", BLOCKED + ".example", total=CAP + 8)
        self.assertEqual(local_decision(full), "allow")
        self.assertEqual(local_decision(full[:CAP]), "block")
        e, p = self.judge(full)
        self.assertEqual(decision_of(p), "none")
        self.assertEqual(shape(e.decisions()[0]), dict(self.OVERSIZE_ROW, rule=local_reply(full).get("rule")))

    def test_the_whole_command_is_judged_so_a_cut_can_no_longer_fabricate_an_ask(self):
        head = "echo " + "a" * (CAP - 23 - 7) + "; "
        full = head + "git push -f origin main-feature"
        self.assertEqual(len(head) + len(KEEP_ASK), CAP)
        self.assertEqual(local_decision(full), "allow")  # whole, a feature branch name: a converted allow
        self.assertEqual(local_decision(full[:CAP]), "ask")
        e, p = self.judge(full)
        self.assertEqual(decision_of(p), "none")
        self.assertEqual(shape(e.decisions()[0]), dict(self.OVERSIZE_ROW, rule=local_reply(full).get("rule")))

    def test_every_adversarial_shape_is_judged_exactly_like_the_whole_command_judged_alone(self):
        cases = {
            "mid-quote": padded("echo '") + "' and more'",
            "mid-double-quote": padded('echo "') + '" tail',
            "mid-command-substitution": padded("echo $(") + ") tail",
            "mid-backtick": padded("echo `") + "` tail",
            "mid-heredoc": padded("cat <<EOF\n") + "\nEOF\necho done",
            "mid-heredoc-delimiter": padded("cat <<'EOF'\n", "EO") + "F\n",
            "mid-escape": padded("echo ", "\\") + "x tail",
            "mid-line-continuation": padded("echo ", " \\") + "\nls",
            "mid-comment": padded("# a comment ") + "\ncat .env",
            "two-byte-chars": "echo " + "é" * 25000,
            "astral-chars": "echo " + "😀" * 25000,
            "combining-marks": "echo " + "e\u0301" * 19000,
        }
        for name, cmd in cases.items():
            with self.subTest(case=name):
                self.assertGreater(len(cmd), CAP)
                self.assertLessEqual(len(cmd), LOCAL_CAP)
                whole = local_reply(cmd)
                e, p = self.judge(cmd)
                self.assertEqual(decision_of(p), self.HOOK_WORD[whole["decision"]])
                (r,) = e.decisions()
                self.assertEqual(r["rule"], whole.get("rule"))
                if whole["decision"] == "allow":  # an allow of an oversize command is the oversize row, never a quiet plain allow
                    self.assertEqual(shape(r), dict(self.OVERSIZE_ROW, rule=whole.get("rule")))
                else:
                    self.assertEqual((r["decision"], r["fail_reason"]), (whole["decision"], None))

    def test_the_length_is_counted_in_characters_not_bytes(self):
        # 40000 chars of 2-, 3- and 4-byte characters are 120+ KB of bytes and still judged; one more char is over the local cap
        for n, cap_hit in ((LOCAL_CAP, False), (LOCAL_CAP + 1, True)):
            with self.subTest(chars=n):
                cmd = "echo " + "é" * ((n - 5) // 3) + "€" * ((n - 5) // 3) + "😀" * ((n - 5) - 2 * ((n - 5) // 3))
                self.assertEqual(len(cmd), n)
                e, p = self.judge(cmd)
                if cap_hit:
                    self.assertEqual(decision_of(p), "ask")
                else:
                    self.assertOversizeAllow(e, p)

    def test_exactly_40000_chars_is_judged_and_40001_asks_without_running_the_local_rules(self):
        rules, log = self.rules_log()
        e, p = self.judge("echo " + "a" * (LOCAL_CAP - 5), JEV_GUARD_RULES=rules)
        self.assertOversizeAllow(e, p)
        self.assertEqual(os.path.getsize(log), 1)  # the rules ran on the full command
        e, p = self.judge("echo " + "a" * (LOCAL_CAP - 4), JEV_GUARD_RULES=rules)
        self.assertEqual(decision_of(p), "ask")
        self.assertEqual(os.path.getsize(log), 1)  # and did not run again: the runner is never invoked above the cap
        (r,) = e.decisions()
        self.assertEqual(shape(r), {"decision": "ask", "decided_by": "fail_closed", "rule": None, "fail_reason": "oversize", "enforced": True, "would_have": None})
        reason = json.loads(p.stdout)["hookSpecificOutput"]["permissionDecisionReason"]
        self.assertIn("command is %d chars; the guard judges at most %d." % (LOCAL_CAP + 1, LOCAL_CAP), reason)

    def test_over_the_local_cap_a_pattern_the_rules_would_block_still_asks_never_allows(self):
        for cmd in ("echo " + "a" * (LOCAL_CAP + 10) + "; " + BLOCKED, "echo " + "a" * (LOCAL_CAP + 10) + "; rm -rf ~", "echo " + "a" * (LOCAL_CAP + 10)):
            with self.subTest(tail=cmd[-12:]):
                e, p = self.judge(cmd)
                self.assertEqual(decision_of(p), "ask")
                (r,) = e.decisions()
                self.assertEqual((r["decision"], r["decided_by"], r["fail_reason"]), ("ask", "fail_closed", "oversize"))

    def test_shadow_mode_records_what_the_whole_command_would_have_done_and_prints_nothing(self):
        e = Env(JEV_GUARD_MODE="shadow")
        p = e.run(bash("cat .env; " + "a" * 25000))
        self.assertEqual((decision_of(p), p.returncode), ("none", 0))
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["rule"], r["enforced"], r["would_have"]), ("block", "R1-secret-exposure", False, "block"))
        e = Env(JEV_GUARD_MODE="shadow")
        e.run(bash("echo " + "a" * 25000))
        self.assertEqual(shape(e.decisions()[0]), dict(self.OVERSIZE_ROW, rule=None))
        e = Env(JEV_GUARD_MODE="shadow")  # over the local cap: not judged, recorded as the ask it would be
        p = e.run(bash("echo " + "a" * (LOCAL_CAP + 1)))
        self.assertEqual((decision_of(p), p.returncode), ("none", 0))
        self.assertEqual(shape(e.decisions()[0]), {"decision": "ask", "decided_by": "fail_closed", "rule": None, "fail_reason": "oversize", "enforced": False, "would_have": "ask"})

    def test_no_local_rules_means_nothing_judged_the_command_and_it_asks_as_before(self):
        e = Env(JEV_GUARD_RULES=os.path.join(TMP, "no-such", "guard.mjs"))
        p = e.run(bash("echo " + "a" * 25000))
        self.assertEqual(decision_of(p), "ask")
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["decided_by"], r["fail_reason"]), ("ask", "fail_closed", "oversize"))
        reason = json.loads(p.stdout)["hookSpecificOutput"]["permissionDecisionReason"]
        self.assertIn("command is 25005 chars and the local rules could not judge it in time.", reason)  # true for a command within the cap
        self.assertNotIn("guard judges at most", reason)
        e = Env(JEV_GUARD_LOCAL="off", JEV_GUARD_MODEL="on", JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
        before = LISTENER.count
        self.assertEqual(decision_of(e.run(bash("echo " + "a" * 25000))), "ask")
        self.assertEqual(LISTENER.count, before)  # an oversize command is never sent to the server
        e = Env(JEV_GUARD_LOCAL="off", JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")  # off + a server, model path flipped on: still an ask
        self.assertEqual(decision_of(e.run(bash("echo " + "a" * 25000))), "ask")
        self.assertEqual(LISTENER.count, before)
        self.assertEqual(message_of(e.run(bash("echo " + "a" * 25000))), None)  # nothing went to the server: no LOCAL=off notice either

    def test_the_model_path_on_does_not_send_an_oversize_command_to_the_server_either(self):
        e = Env(JEV_GUARD_MODEL="on", JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
        before = LISTENER.count
        p = e.run(bash("echo " + "a" * 25000))
        self.assertOversizeAllow(e, p)
        self.assertEqual(LISTENER.count, before)

    def test_a_cwd_over_its_cap_is_cut_not_asked(self):
        e = Env()
        ev = json.loads(bash("ls"))
        ev["cwd"] = "/" + "d" * 1500
        p = e.run(json.dumps(ev))
        self.assertEqual((decision_of(p), p.returncode), ("none", 0))
        self.assertEqual(e.decisions()[0]["fail_reason"], None)


class PaddingBypass(unittest.TestCase):
    """The padding bypass of the old prefix rule: `echo <20k+ padding>; <dangerous>` must be judged as the dangerous command it is, whatever the
    padding is made of, with the model path off (default) or on."""

    PADDINGS = {
        "word": lambda n: "echo " + "a" * n,
        "spaces": lambda n: "echo" + " " * n,
        "newlines": lambda n: "echo\n" * (n // 5),
        "single-quoted": lambda n: "echo '" + "a" * n + "'",
        "double-quoted": lambda n: 'echo "' + "a" * n + '"',
        "comment-line": lambda n: "# " + "a" * n,
        "two-byte": lambda n: "echo " + "é" * n,
        "astral": lambda n: "echo " + "😀" * n,
    }
    TAILS = (
        ("cat .env", "deny", {"decision": "block", "rule": "R1-secret-exposure"}),
        ("rm -rf ~", "deny", {"decision": "block", "rule": None}),
        ("git push -f origin main", "ask", {"decision": "ask", "rule": "R7-destructive"}),
    )

    def sep(self, name):
        return "\n" if name in ("newlines", "comment-line") else "; "

    def run_cases(self, **env):
        for pname, make in self.PADDINGS.items():
            for tail, word, want in self.TAILS:
                with self.subTest(padding=pname, tail=tail, env=sorted(env)):
                    cmd = make(30000) + self.sep(pname) + tail
                    self.assertGreater(len(cmd), CAP)
                    self.assertLessEqual(len(cmd), LOCAL_CAP)
                    e = Env(**env)
                    p = e.run(bash(cmd))
                    self.assertEqual(decision_of(p), word)
                    (r,) = e.decisions()
                    self.assertEqual((r["decision"], r["decided_by"], r["fail_reason"], r["enforced"], r["would_have"]), (want["decision"], "prefilter", None, True, None))
                    if want["rule"]:
                        self.assertEqual(r["rule"], want["rule"])

    def test_a_dangerous_tail_behind_padding_blocks_or_asks_with_the_ordinary_row(self):
        self.run_cases()

    def test_the_model_path_on_changes_nothing_and_never_calls_the_server(self):
        before = LISTENER.count
        self.run_cases(JEV_GUARD_MODEL="on", JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
        self.assertEqual(LISTENER.count, before)  # a local block or ask stands with no server call

    def test_an_honest_padded_command_is_allowed_with_the_one_oversize_row(self):
        for env in ({}, {"JEV_GUARD_MODEL": "on", "JEV_MCP_URL": url(LISTENER.port), "JEV_MCP_TOKEN": "t"}):
            with self.subTest(env=sorted(env)):
                before = LISTENER.count
                e = Env(**env)
                p = e.run(bash("echo " + "a" * 30000 + "; ls"))
                self.assertEqual((decision_of(p), p.returncode, p.stdout), ("none", 0, ""))
                (r,) = e.decisions()
                self.assertEqual(shape(r), {"decision": "allow", "decided_by": "fail_open", "rule": None, "fail_reason": "oversize", "enforced": True, "would_have": "ask"})
                self.assertEqual(LISTENER.count, before)


class OversizePath(unittest.TestCase):
    """A `file_path` over 2000 chars is judged in full locally and capped only when it is sent to a server (plan 1.6)."""

    def read(self, path):
        return event("Read", {"file_path": path})

    def test_a_secret_name_at_the_end_of_a_long_path_is_seen_and_blocks(self):
        path = "/x/" + "a" * (PATH_CAP + 600) + "/.env"
        e = Env()
        p = e.run(self.read(path))
        self.assertEqual(decision_of(p), "deny")
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["rule"], r["fail_reason"]), ("block", "R1-secret-exposure", None))

    def test_a_long_harmless_path_is_an_ordinary_allow_not_an_oversize_row(self):
        e = Env()
        p = e.run(self.read("/x/" + "a" * (PATH_CAP + 600) + "/notes.txt"))
        self.assertEqual((decision_of(p), p.stdout), ("none", ""))
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["decided_by"], r["fail_reason"], r["would_have"]), ("allow", "prefilter", None, None))

    def test_the_cap_is_applied_only_to_a_server_call(self):
        # a Worker whose rules differ sends every local allow to it (model path on): the server schema rejects a path over 2000, so a call that
        # arrives and is answered proves the path was cut for the call (a rejection would be an ask)
        e = Env(JEV_GUARD_MODEL="on", JEV_MCP_URL=url(stub(fp="a" * 64)), JEV_MCP_TOKEN="stub-token")
        p = e.run(self.read("/x/" + "a" * (PATH_CAP + 600) + "/notes.txt"))
        self.assertEqual((decision_of(p), p.returncode), ("none", 0))
        (r,) = e.decisions()
        self.assertEqual((r["source"], r["decision"], r["fail_reason"]), ("server", "allow", None))

    LONG_ENV = "/home/u/proj/" + "d/" * 1500 + ".env"  # over 2000 chars; cut to 2000 a server sees no secret name at all

    def assertLongPathAsk(self, e, p):
        self.assertEqual((decision_of(p), p.returncode), ("ask", 0))
        (r,) = e.decisions()
        self.assertEqual((r["decision"], r["decided_by"], r["fail_reason"], r["source"], r["enforced"]), ("ask", "fail_closed", "oversize", "client", True))
        self.assertIn("file path is %d chars and the local rules did not judge it" % len(self.LONG_ENV), json.loads(p.stdout)["hookSpecificOutput"]["permissionDecisionReason"])

    def test_a_long_secret_path_is_judged_whole_by_the_local_rules_and_denied(self):
        self.assertGreater(len(self.LONG_ENV), PATH_CAP)
        for env in ({}, {"JEV_GUARD_MODEL": "on", "JEV_MCP_URL": url(LISTENER.port), "JEV_MCP_TOKEN": "t"}):
            with self.subTest(env=sorted(env)):
                e = Env(**env)
                before = LISTENER.count
                p = e.run(self.read(self.LONG_ENV))
                self.assertEqual(decision_of(p), "deny")
                (r,) = e.decisions()
                self.assertEqual((r["decision"], r["rule"], r["fail_reason"], r["enforced"]), ("block", "R1-secret-exposure", None, True))
                self.assertEqual(LISTENER.count, before)

    def test_with_the_off_switch_a_long_path_asks_and_the_server_gets_no_cut_copy_of_it(self):
        for env in ({"JEV_GUARD_LOCAL": "off"}, {"JEV_GUARD_LOCAL": "off", "JEV_GUARD_MODEL": "on"}):
            with self.subTest(env=sorted(env.items())):
                e = Env(JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t", **env)
                before = LISTENER.count
                p = e.run(self.read(self.LONG_ENV))
                self.assertLongPathAsk(e, p)
                self.assertEqual(LISTENER.count, before)  # no server call at all
                self.assertIsNone(message_of(p))  # and no LOCAL=off notice: nothing went to the server

    def test_the_same_with_a_stub_worker_that_would_allow_the_cut_copy(self):
        port = stub(tag="long-path")
        for env in ({"JEV_GUARD_LOCAL": "off"}, {"JEV_GUARD_LOCAL": "off", "JEV_GUARD_MODEL": "on"}, {"JEV_GUARD_MODEL": "on", "JEV_GUARD_RULES": "/nonexistent/guard.mjs"}):
            with self.subTest(env=sorted(env.items())):
                e = Env(JEV_MCP_URL=url(port), JEV_MCP_TOKEN="stub-token", **env)
                p = e.run(self.read(self.LONG_ENV))
                self.assertLongPathAsk(e, p)
        # positive control: a path within the cap does go to that stub with the off switch, so the zero above is not a broken setup
        e = Env(JEV_MCP_URL=url(port), JEV_MCP_TOKEN="stub-token", JEV_GUARD_LOCAL="off")
        p = e.run(self.read("/home/u/proj/notes.txt"))
        self.assertEqual((decision_of(p), e.decisions()[0]["source"]), ("none", "server"))

    def test_rules_that_did_not_run_and_the_model_path_off_still_ask_for_a_long_path(self):
        e = Env(JEV_GUARD_RULES="/nonexistent/guard.mjs")
        p = e.run(self.read(self.LONG_ENV))
        self.assertLongPathAsk(e, p)

    def test_shadow_mode_records_the_long_path_ask_as_not_enforced(self):
        e = Env(JEV_GUARD_MODE="shadow", JEV_GUARD_LOCAL="off", JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
        before = LISTENER.count
        p = e.run(self.read(self.LONG_ENV))
        self.assertEqual((decision_of(p), p.returncode, p.stdout), ("none", 0, ""))
        self.assertEqual(shape(e.decisions()[0]), {"decision": "ask", "decided_by": "fail_closed", "rule": None, "fail_reason": "oversize", "enforced": False, "would_have": "ask"})
        self.assertEqual(LISTENER.count, before)


class ModelOff(unittest.TestCase):
    """JEV_GUARD_MODEL unset (the default) or anything but `on`: the local rules are the whole decision."""

    def test_an_unclear_command_with_a_server_configured_never_touches_it_and_says_nothing(self):
        e = Env(JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
        before = LISTENER.count
        p = e.run(bash(UNCLEAR))
        self.assertEqual((decision_of(p), p.returncode, p.stdout), ("none", 0, ""))  # no systemMessage either
        self.assertEqual(LISTENER.count, before)
        (r,) = e.decisions()
        self.assertEqual((r["decided_by"], r["fail_reason"], r["would_have"]), ("fail_open", "no_upstream", "ask"))

    def test_no_server_configured_says_nothing_about_a_missing_model_check(self):
        e = Env()
        p = e.run(bash(UNCLEAR))
        self.assertEqual((decision_of(p), p.stdout), ("none", ""))
        self.assertEqual(e.decisions()[0]["fail_reason"], "no_upstream")  # not client_config: Jev was never asked, whatever the config
        self.assertEqual([n for n in os.listdir(e.state) if n.startswith("notice-")], [])

    def test_a_stale_worker_can_no_longer_override_a_local_allow(self):
        # The proof test for the fingerprint note: a Worker whose rules fingerprint differs sends every local allow to itself when the model path is on.
        # With it off (the default) the local allow stands, no /health fetch is made and no notice is printed.
        port = stub(fp="b" * 64, tag="stale-off")
        e = Env(JEV_MCP_URL=url(port), JEV_MCP_TOKEN="stub-token")
        for _ in range(2):
            p = e.run(bash("ls -la"))
            self.assertEqual((decision_of(p), p.returncode, p.stdout), ("none", 0, ""))
        self.assertEqual(health_hits(port), [])
        self.assertEqual([(r["source"], r["decided_by"], r["fail_reason"]) for r in e.decisions()], [("client", "prefilter", None)] * 2)
        self.assertEqual([n for n in os.listdir(e.state) if n.startswith(("notice-", "rules-fp-", "server-down-"))], [])

    def test_the_same_stale_worker_with_the_model_path_on_still_is_asked_and_the_notice_is_printed(self):
        port = stub(fp="c" * 64, tag="stale-on")
        e = Env(JEV_GUARD_MODEL="on", JEV_MCP_URL=url(port), JEV_MCP_TOKEN="stub-token")
        p = e.run(bash("ls -la"))
        self.assertEqual(decision_of(p), "none")
        self.assertTrue(message_of(p).startswith("Jev guard · rules differ"))
        self.assertEqual(health_hits(port), ["auth"])
        self.assertEqual(e.decisions()[0]["source"], "server")  # the local allow went to the Worker

    def test_a_local_ask_and_block_stand_whatever_a_server_would_say(self):
        port = stub(fp="d" * 64, tag="stale-ask")
        e = Env(JEV_MCP_URL=url(port), JEV_MCP_TOKEN="stub-token")
        self.assertEqual(decision_of(e.run(bash(KEEP_ASK))), "ask")
        self.assertEqual(decision_of(e.run(bash(BLOCKED))), "deny")
        self.assertEqual(health_hits(port), [])

    def test_only_exactly_on_turns_the_model_path_on(self):
        for value, on in (("on", True), (" ON ", True), ("On", True), ("", False), ("off", False), ("true", False), ("1", False), ("yes", False), ("onn", False), ("o n", False)):
            with self.subTest(value=value):
                e = Env(JEV_GUARD_MODEL=value, JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
                before = LISTENER.count
                e.run(bash(UNCLEAR))
                self.assertEqual(LISTENER.count - before > 0, on)

    def test_local_rules_that_did_not_run_allow_unchecked_and_say_so_once_with_the_new_wording(self):
        e = Env(JEV_GUARD_RULES=os.path.join(TMP, "no-such", "guard.mjs"), JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
        before = LISTENER.count
        p = e.run(bash("ls"))
        self.assertEqual((decision_of(p), message_of(p)), ("none", DOWN_NOTICE))
        self.assertEqual(shape(e.decisions()[0]), {"decision": "allow", "decided_by": "fail_open", "rule": None, "fail_reason": "local_rules_unavailable", "enforced": True, "would_have": None})
        self.assertIsNone(message_of(e.run(bash("ls"))))  # once per session
        self.assertEqual(LISTENER.count, before)
        self.assertNotIn("no server is set", DOWN_NOTICE)

    def test_the_off_switch_with_no_model_path_is_the_users_choice_and_says_nothing(self):
        e = Env(JEV_GUARD_LOCAL="off")
        p = e.run(bash("ls"))
        self.assertEqual((decision_of(p), p.stdout), ("none", ""))
        self.assertEqual((e.decisions()[0]["fail_reason"], e.decisions()[0]["decided_by"]), ("client_config", "fail_open"))

    def test_model_on_keeps_todays_behaviour_for_an_unclear_command(self):
        e = Env(JEV_GUARD_MODEL="on", JEV_MCP_URL=url(LISTENER.port), JEV_MCP_TOKEN="t")
        before = LISTENER.count
        e.run(bash(UNCLEAR))
        self.assertGreater(LISTENER.count, before)
        (r,) = e.decisions()
        self.assertEqual(r["fail_reason"], "client_network")  # the listener closed the connection: an outage, allowed

    def test_model_on_with_no_server_keeps_the_no_server_notice(self):
        e = Env(JEV_GUARD_MODEL="on")
        p = e.run(bash(UNCLEAR))
        self.assertTrue(message_of(p).startswith("Jev guard · no server"))
        self.assertEqual(e.decisions()[0]["fail_reason"], "client_config")


class AskedRan(unittest.TestCase):
    """plan 1.9: PreToolUse stashes the ask's row id by tool_use_id; PostToolUse / PostToolUseFailure append `asked_ran` once and clear it."""

    TID = "toolu_01AbCdEf-123_x"

    def ask(self, e, tid=None, cmd=KEEP_ASK, **over):
        p = e.run(bash(cmd, tool_use_id=self.TID if tid is None else tid), **over)
        self.assertEqual(decision_of(p), "ask")
        return p

    def post(self, e, hook_event="PostToolUse", tid=None):
        p = e.run(event("Bash", {"command": KEEP_ASK}, hook_event=hook_event, tool_use_id=self.TID if tid is None else tid))
        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, "", ""), hook_event)  # prints nothing, whatever it did
        return p

    def assertAskedRan(self, e, n=1):
        ask = e.decisions()[0]
        outs = e.outcomes()
        self.assertEqual(len(outs), n)
        for o in outs:
            self.assertEqual(set(o), {"v", "decision_id", "label", "ts", "subagent_tokens", "source"})
            self.assertEqual((o["v"], o["decision_id"], o["label"], o["subagent_tokens"], o["source"]), (1, ask["decision_id"], "asked_ran", None, "host_observed"))
            self.assertRegex(o["ts"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")

    def test_ask_then_post_tool_use_writes_exactly_one_asked_ran_and_clears_the_note(self):
        e = Env()
        self.ask(e)
        self.assertEqual(e.notes(), [NOTE + self.TID])
        self.post(e)
        self.assertAskedRan(e)
        self.assertEqual(e.notes(), [])
        self.assertEqual(len(e.decisions()), 1)  # the event writes no decision row

    def test_the_failure_event_counts_the_same_way(self):
        e = Env()
        self.ask(e)
        self.post(e, "PostToolUseFailure")
        self.assertAskedRan(e)
        self.assertEqual(e.notes(), [])

    def test_a_second_event_for_the_same_call_finds_nothing_no_duplicate(self):
        for first, second in (("PostToolUse", "PostToolUse"), ("PostToolUse", "PostToolUseFailure"), ("PostToolUseFailure", "PostToolUse")):
            with self.subTest(first=first, second=second):
                e = Env()
                self.ask(e)
                self.post(e, first)
                self.post(e, second)
                self.assertAskedRan(e)

    def test_two_events_racing_write_one_row(self):
        e = Env()
        self.ask(e)
        procs = [subprocess.Popen(["bash", HOOK], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                  env={k: v for k, v in e.env.items() if v is not None}) for _ in range(6)]
        stdin = event("Bash", {"command": KEEP_ASK}, hook_event="PostToolUse", tool_use_id=self.TID)
        for p in procs:
            p.stdin.write(stdin)
            p.stdin.close()
        for p in procs:
            self.assertEqual(p.wait(timeout=30), 0)
            p.stdout.close()
            p.stderr.close()
        self.assertAskedRan(e)

    def test_an_ask_that_was_declined_fires_neither_event_and_stays_unknown(self):
        e = Env()
        self.ask(e)
        self.assertEqual(e.outcomes(), [])
        self.assertEqual(e.notes(), [NOTE + self.TID])  # waits, content-free, until it is pruned

    def test_a_call_that_was_not_asked_leaves_no_note_and_a_late_event_writes_nothing(self):
        e = Env()
        for cmd, decision in (("ls", "none"), (BLOCKED, "deny"), (CONVERTED, "none")):
            self.assertEqual(decision_of(e.run(bash(cmd, tool_use_id=self.TID))), decision, cmd)
        self.assertEqual(e.notes(), [])
        self.post(e)
        self.assertEqual(e.outcomes(), [])

    def test_shadow_mode_never_asks_so_it_stashes_nothing(self):
        e = Env(JEV_GUARD_MODE="shadow")
        e.run(bash(KEEP_ASK, tool_use_id=self.TID))
        self.assertEqual(e.notes(), [])

    def test_an_event_with_no_note_or_no_tool_use_id_writes_no_row(self):
        e = Env()
        self.post(e, tid="toolu_never_asked")
        p = e.run(event("Bash", {"command": KEEP_ASK}, hook_event="PostToolUse"))  # no tool_use_id at all
        self.assertEqual((p.returncode, p.stdout), (0, ""))
        self.assertEqual(e.rows(), [])

    def test_an_ask_without_a_tool_use_id_stashes_nothing_and_still_asks(self):
        e = Env()
        p = e.run(bash(KEEP_ASK))
        self.assertEqual(decision_of(p), "ask")
        self.assertEqual(e.notes(), [])
        self.assertEqual(len(e.decisions()), 1)

    def test_a_hostile_tool_use_id_is_ignored_and_never_becomes_a_path(self):
        hostile = ["../x", "../../etc/passwd", "a/b", "a\\b", "x.y", "a" * 65, "", " ", "id\n", "id with space", "é", "/abs", ".", "..", "a\x00b", 123, ["x"], {"a": 1}, None]
        for tid in hostile:
            with self.subTest(tid=tid if not isinstance(tid, str) else tid[:20]):
                e = Env()
                ev = json.loads(bash(KEEP_ASK))
                ev["tool_use_id"] = tid
                p = e.run(json.dumps(ev))
                self.assertEqual(decision_of(p), "ask")  # the decision is untouched
                self.assertEqual(e.notes(), [])
                walked = [os.path.join(d, n) for d, ds, fs in os.walk(e.home) for n in ds + fs]
                self.assertEqual([w for w in walked if NOTE in os.path.basename(w)], [])
                ev["hook_event_name"] = "PostToolUse"
                q = e.run(json.dumps(ev))
                self.assertEqual((q.returncode, q.stdout), (0, ""))
                self.assertEqual(e.outcomes(), [])

    def test_the_longest_plain_id_works_and_one_more_char_does_not(self):
        for n, ok in ((64, True), (65, False)):
            e = Env()
            tid = "t" * n
            self.ask(e, tid=tid)
            self.assertEqual(e.notes(), [NOTE + tid] if ok else [])
            self.post(e, tid=tid)
            self.assertEqual(len(e.outcomes()), 1 if ok else 0)

    def test_the_note_is_private_small_and_holds_only_the_row_id(self):
        e = Env()
        self.ask(e, cmd=KEEP_ASK + " # ZXQ-MARKER")
        (name,) = e.notes()
        path = os.path.join(e.state, name)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertTrue(stat.S_ISREG(os.lstat(path).st_mode))
        with open(path) as f:
            note = json.load(f)
        self.assertEqual(note, {"v": 1, "ids": [e.decisions()[0]["decision_id"]]})
        self.assertRegex(note["ids"][0], UUID_RE)
        for forbidden in ("push", "main", "ZXQ", "git"):
            self.assertNotIn(forbidden, json.dumps(note))
        self.assertEqual([n for n in os.listdir(e.state) if n.endswith((".tmp", ".claim"))], [])  # nothing half-written is left

    def test_a_note_the_stash_cannot_write_never_changes_the_decision(self):
        e = Env()
        os.makedirs(os.path.join(e.state, NOTE + self.TID, "keep"), mode=0o700)  # a non-empty directory sits where the note goes
        p = e.run(bash(KEEP_ASK, tool_use_id=self.TID))
        self.assertEqual((decision_of(p), p.returncode), ("ask", 0))
        self.assertEqual(len(e.decisions()), 1)
        self.post(e)  # and the event on that directory writes nothing and is silent
        self.assertEqual(e.outcomes(), [])

    def test_a_planted_symlink_fifo_or_garbage_is_never_followed_or_believed(self):
        secret = os.path.join(TMP, "outside-note.json")
        with open(secret, "w") as f:
            json.dump({"v": 1, "ids": ["11111111-1111-1111-1111-111111111111"]}, f)
        for kind in ("symlink", "fifo", "garbage", "bad-ids", "too-many", "huge"):
            with self.subTest(kind=kind):
                e = Env()
                os.makedirs(e.state, mode=0o700)
                path = os.path.join(e.state, NOTE + self.TID)
                if kind == "symlink":
                    os.symlink(secret, path)
                elif kind == "fifo":
                    os.mkfifo(path)
                else:
                    body = {"garbage": "{not json", "bad-ids": json.dumps({"v": 1, "ids": ["../../x"]}),
                            "too-many": json.dumps({"v": 1, "ids": ["11111111-1111-1111-1111-111111111111"] * 3}), "huge": " " * 5000}[kind]
                    with open(path, "w") as f:
                        f.write(body)
                self.post(e)
                self.assertEqual(e.outcomes(), [])
                self.assertEqual(e.notes(), [])  # claimed and removed either way
                self.assertTrue(os.path.exists(secret))  # the link's target was never touched

    def test_a_stale_note_is_pruned_when_a_new_one_is_made_and_a_fresh_one_is_not(self):
        e = Env()
        os.makedirs(e.state, mode=0o700)
        old, fresh = os.path.join(e.state, NOTE + "old-call"), os.path.join(e.state, NOTE + "fresh-call")
        for p in (old, fresh):
            with open(p, "w") as f:
                f.write("{}")
        stale = time.time() - 15 * 24 * 3600
        os.utime(old, (stale, stale))
        self.ask(e)
        self.assertEqual(e.notes(), sorted([NOTE + self.TID, NOTE + "fresh-call"]))

    def test_the_prune_touches_only_our_own_notes_never_a_users_files_in_a_custom_ledger_dir(self):
        d = tempfile.mkdtemp(dir=TMP)
        ledger = os.path.join(d, "asked-reviews.jsonl")  # a user's own ledger name that starts with the OLD note prefix
        stale = time.time() - 15 * 24 * 3600
        user_files = ["asked-reviews.jsonl.20261112T100000000Z-1", "asked-old-call", "notes.txt", NOTE + "old-call.tmp", NOTE + "old-call.123.claim",
                      NOTE + "has.dot", NOTE, NOTE + "a" * 65, "x" + NOTE + "old-call"]
        for n in user_files:
            with open(os.path.join(d, n), "w") as f:
                f.write("user data")
            os.utime(os.path.join(d, n), (stale, stale))
        old, fresh = os.path.join(d, NOTE + "old-call"), os.path.join(d, NOTE + "fresh-call")
        for p in (old, fresh):
            with open(p, "w") as f:
                f.write("{}")
        os.utime(old, (stale, stale))
        outside = os.path.join(d, "outside-target")  # a symlink with a matching old name is neither followed nor removed
        with open(outside, "w") as f:
            f.write("keep")
        link, subdir = os.path.join(d, NOTE + "old-link"), os.path.join(d, NOTE + "old-dir")
        os.symlink(outside, link)
        os.mkdir(subdir)
        os.utime(subdir, (stale, stale))
        os.utime(link, (stale, stale), follow_symlinks=False)
        os.utime(outside, (stale, stale))
        before_user = {n: os.lstat(os.path.join(d, n)).st_mtime for n in user_files + ["asked-reviews.jsonl"] if os.path.exists(os.path.join(d, n))}
        e = Env(JEV_LEDGER=ledger)
        p = e.run(bash(KEEP_ASK, tool_use_id=self.TID))
        self.assertEqual(decision_of(p), "ask")
        names = set(os.listdir(d))
        self.assertTrue(set(user_files) <= names, set(user_files) - names)  # every user file is still there
        self.assertEqual({n: os.lstat(os.path.join(d, n)).st_mtime for n in before_user}, before_user)
        self.assertNotIn(NOTE + "old-call", names)  # our own old note is pruned
        self.assertIn(NOTE + "fresh-call", names)  # a fresh one is kept
        self.assertIn(NOTE + self.TID, names)  # and the one just stashed
        self.assertTrue(os.path.islink(link) and os.path.isdir(subdir) and os.path.exists(outside))
        self.assertEqual(open(outside).read(), "keep")

    def test_the_ledger_off_means_no_note_and_no_crash(self):
        e = Env(JEV_LEDGER="off")
        p = e.run(bash(KEEP_ASK, tool_use_id=self.TID))
        self.assertEqual((decision_of(p), p.returncode), ("ask", 0))
        self.assertEqual(e.notes(), [])
        self.post(e)


class AskNoteUnits(unittest.TestCase):
    """The note helpers of jev_guard_hook, in-process, against a private state dir."""

    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location("jev_guard_hook_units", os.path.join(ROOT, "hooks", "jev_guard_hook.py"))
        cls.hook = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.hook)

    def setUp(self):
        self.dir = tempfile.mkdtemp(dir=TMP)
        patcher = mock.patch.dict(os.environ, {"JEV_LEDGER": os.path.join(self.dir, "ledger.jsonl")})
        patcher.start()
        self.addCleanup(patcher.stop)

    A, B = "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"

    def test_one_or_two_row_ids_round_trip_once(self):
        for ids in ([self.A], [self.A, self.B]):
            self.hook.stash_ask("call_1", ids)
            self.assertEqual(self.hook.take_ask_note("call_1"), ids)
            self.assertEqual(self.hook.take_ask_note("call_1"), [])

    def test_nothing_is_stashed_without_a_usable_id_or_row(self):
        for tid, ids in (("../x", [self.A]), ("", [self.A]), (None, [self.A]), ("call_1", []), ("call_1", [None]), ("call_1", [None, None])):
            self.hook.stash_ask(tid, ids)
        self.assertEqual(os.listdir(self.dir), [])

    def test_the_path_comes_from_the_sanitized_id_alone(self):
        self.assertEqual(os.path.basename(self.hook.ask_note_path("call_1-A")), NOTE + "call_1-A")
        for bad in ("../x", "a/b", "a.b", "a" * 65, "", "a b", 5, None):
            self.assertIsNone(self.hook.ask_note_path(bad), bad)

    def conclude(self, guard, tid="call_both"):
        """hook.conclude(guard, a policy that asks) against the private ledger; returns the rows it wrote."""
        hook = self.hook

        class FakePolicy(object):  # what conclude() takes from the policy thread
            deadline = time.monotonic() + 5
            outcome = hook.Outcome("ask", "policy asks", row=dict(decision="ask", enforced=True), tool="kit_decide")

            def join(self, _timeout):
                pass

        with mock.patch.dict(hook._CTX, {"on": True, "t0": time.monotonic(), "tool_use_id": tid}), mock.patch("sys.stdout"):
            with self.assertRaises(SystemExit):
                hook.conclude(guard, FakePolicy())
        with open(os.environ["JEV_LEDGER"]) as f:
            return [json.loads(line) for line in f]

    def test_a_guard_ask_and_a_policy_ask_on_one_call_both_get_the_outcome(self):
        guard = self.hook.Outcome("ask", "guard asks", row=dict(decision="ask", enforced=True), msg=self.hook.hook_msg("check", "guard asks"))
        rows = self.conclude(guard)
        self.assertEqual(len(rows), 2)
        self.assertEqual(sorted(self.hook.take_ask_note("call_both")), sorted(r["decision_id"] for r in rows))

    def test_only_the_party_that_asked_is_in_the_note(self):
        rows = self.conclude(self.hook.Outcome("allow", row=dict(decision="allow", enforced=True)))  # the guard allowed, the policy asked
        self.assertEqual(len(rows), 2)
        (policy_row,) = [r for r in rows if r["tool"] == "kit_decide"]
        self.assertEqual(self.hook.take_ask_note("call_both"), [policy_row["decision_id"]])

    def test_notes_are_one_per_call(self):
        self.hook.stash_ask("call_a", [self.A])
        self.hook.stash_ask("call_b", [self.B])
        self.assertEqual(self.hook.take_ask_note("call_b"), [self.B])
        self.assertEqual(self.hook.take_ask_note("call_a"), [self.A])


if __name__ == "__main__":
    unittest.main()

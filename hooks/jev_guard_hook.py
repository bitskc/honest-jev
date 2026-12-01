#!/usr/bin/env python3
"""Claude Code hook for the guard: PreToolUse decides (and, for an ask, remembers it); PostToolUse and PostToolUseFailure only record
that an asked command then ran (see "Outcome of an ask" below).

Reads the hook JSON on stdin. The deterministic rules run LOCALLY first (hooks/jev-guard-local.mjs, one node process). A command the
rules block or ask on is answered from the local result and never touches the network (being stricter than the server is safe).
The local rules are the decision. The model path (JEV_GUARD_MODEL=on, off by default; the shrink plan's section 1.9) adds a server:
a command the rules cannot settle without a model ("unclear") goes on to the jev-mcp server's `kit_guard_command` tool (MCP tools/call
over streamable HTTP), and a command the rules ALLOW is trusted only when the rules on this machine are the rules the server runs: the
rules fingerprint (hooks/jev-rules-fingerprint.mjs) is compared with the one the server reports on GET /health, cached for a few
minutes in the state dir. When they differ, or the server's cannot be read (an older Worker, no network), the local allow is not final:
the command goes to the server like any unclear one, and a notice says so once per session. With no server there is nothing to compare
against: the local rules decide alone and are unverified. When the lookup or the verification call fails with a network-class error the
server is called down for 60 s: local allows then stand locally with no server call (see SERVER_DOWN_WINDOW).
With the model path OFF none of that runs: no /health fetch, no kit_guard_command, no trust notices. A command the rules flag but cannot
judge (decided_by fail_open: an R10 flag, an ambiguous secret path) is allowed and its row says so (`would_have:"ask"`,
fail_reason `no_upstream`: nobody was asked); an ask the shrunk rules convert to an allow carries the same `would_have:"ask"`.
Oversize (shrink plan 1.6, whole-command): the local rules judge the WHOLE `command` up to LOCAL_COMMAND_CAP = 40000 chars (no prefix cut:
padding cannot hide a pattern). Over the server schema cap (CAPS["command"] = 20000) the command is never sent to a server; block and ask stand,
anything else is allowed with the row `fail_open` / `oversize` / `would_have:"ask"`. Over 40000 chars the rules are not run and the answer is
an ask (fail closed): a block-class pattern is invisible only there. With no local reply (the rules could not run or ran out of time) an
oversize command also asks. A `file_path` over 2000 chars is judged in full locally (it is an identifier; no server is involved when the
model path is off) and is cut only for a server call.
Prints Claude Code's PreToolUse decision JSON:

    allow -> no output, exit 0 (the normal permission flow continues)
    ask   -> {"hookSpecificOutput": {"permissionDecision": "ask",  ...}}
    block -> {"hookSpecificOutput": {"permissionDecision": "deny", ...}}

Fails OPEN: any error, timeout (default 2 s hard cap), missing token, non-200, or malformed reply
exits 0 with no output. Set JEV_GUARD_DEBUG=1 to see why on stderr. If the local rules cannot run (no node, the rules
not found, a crash, the time budget) and the model path is on, the call falls through to the server path exactly as before; with it off
the command is allowed unchecked and a one-line `systemMessage` says so once per session.
With the model path on, the first unclear command allowed because no server is configured prints a one-line `systemMessage` once per
session. The same hook file can be edited by anything running as the same user, so none of this is a sandbox (README: "What it protects against").

Outcome of an ask (shrink plan 1.9): when the printed decision is `ask` and the event carries a `tool_use_id`, the ask's ledger row ids
are kept (content-free, 0600, in the ledger's state dir, named from the sanitized id only) after the decision is out. The same script,
wired on PostToolUse and PostToolUseFailure with the same matcher, finds that note by `tool_use_id`, deletes it (one event wins; a second
finds nothing: no duplicate) and appends one `asked_ran` outcome row per id: the asked command ran, whether or not it succeeded. A
declined ask fires neither event, so its outcome stays unknown. Those events print nothing and exit 0 whatever happens.

Env:
  JEV_GUARD_MODEL      on = the model path (kit_guard_command for unclear commands, the Worker fingerprint check of local allows, their
                       notices); exactly `on` (trimmed, any case) turns it on, anything else or unset = off. Read on every call.
  JEV_MCP_TOKEN        bearer token; never hardcoded, never logged. Process environment, else ~/.config/jev/env.
  JEV_MCP_URL          deployed endpoint, e.g. https://<your-worker>.workers.dev/mcp. Same fallback.
  JEV_GUARD_TIMEOUT    seconds, default 2
  JEV_GUARD_MODE       enforce (default) | shadow (never blocks; logs what it would do to stderr)
  JEV_GUARD_ASK_AT     risk threshold sent as ask_at (server default 0.65)
  JEV_GUARD_HOME       the user's home dir to send as `home` (default $HOME)
  JEV_GUARD_DEBUG      1 = explain on stderr
  JEV_GUARD_LOCAL      off = skip the local rules and send every call to the server (the pre-local-first behaviour). With a server configured
                       (https URL + token) this turns the model path on by itself, with a one-line notice once per session; with no server
                       nothing judges the command (allowed, fail_open / client_config). Default: on.
  JEV_GUARD_LOCAL_TIMEOUT  seconds for the local rules process, default 1.5 (clamped to 0.1..1.5)
  JEV_GUARD_RULES      absolute path of a guard.mjs to use as the local rules (tests); default: the rules of this hook's own release
  JEV_POLICY_USER      user policy layer file (default $XDG_CONFIG_HOME/jev/policy.json). Only when it contains a `trigger` does the
                       hook run the policy path (hooks/../jev-policy/scripts/jev-policy-hook.mjs, or $JEV_POLICY_HOOK).
  JEV_POLICY_TIMEOUT   seconds for the whole policy path, default 3 (clamped to 1..4); it runs beside the guard call
  JEV_LEDGER           path of the local decision ledger (default $XDG_STATE_HOME/jev/ledger.jsonl); "off" disables.
                       One content-free JSONL record per decision; a ledger failure never changes the decision.
"""
import json
import math
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time

def env_file_value(key):
    """The quoted value of one key in ``~/.config/jev/env``, or "". Never executes the file.

    Same acceptance rule as ``env_get`` in install.sh: only a single-quoted value counts, and an
    unquoted ``$(...)`` is ignored rather than run. A value already in the process environment wins
    (see ``mcp_setting``)."""
    home = os.environ.get("HOME") or ""
    if not home or not os.path.isabs(home) or not isinstance(key, str):
        return ""
    path = os.path.join(home, ".config", "jev", "env")
    try:
        st = os.stat(path)
        if not stat.S_ISREG(st.st_mode) or st.st_size > 65536:
            return ""
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            text = f.read(65536)
    except Exception:
        return ""
    found = ""
    prefix = key + "="
    for line in text.splitlines():
        if line.startswith(prefix):
            found = line[len(prefix):]
    if len(found) < 2 or found[0] != "'" or found[-1] != "'":
        return ""
    return found[1:-1].replace("'\\''", "'")


def mcp_setting(key):
    """One of the two server settings. The process environment wins only as a pair: if it has both, the file is
    ignored; if it has neither, both come from the file; if it has exactly one, the file is not used to fill the
    other (#61: a process token must not be sent to a URL taken from a file the agent can write). Never raises."""
    def proc(name):
        raw = os.environ.get(name, "")
        return raw.strip() if isinstance(raw, str) else ""
    url, tok = proc("JEV_MCP_URL"), proc("JEV_MCP_TOKEN")
    if not url and not tok:
        url, tok = env_file_value("JEV_MCP_URL").strip(), env_file_value("JEV_MCP_TOKEN").strip()
    return url if key == "JEV_MCP_URL" else tok


TIMEOUT = float(os.environ.get("JEV_GUARD_TIMEOUT", "2"))
MODE = os.environ.get("JEV_GUARD_MODE", "enforce")
DEBUG = os.environ.get("JEV_GUARD_DEBUG") == "1"

# Plain decimal literal only (no hex, underscores, or words), the same accepted set as parseAskAt in hooks/omp/jev-guard.ts.
ASK_AT_RE = re.compile(r"[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?")

def parse_ask_at(raw):
    """JEV_GUARD_ASK_AT as a float in [0, 1], or None (server default). Blank, non-decimal text, NaN, Infinity and
    anything outside [0, 1] all fall back to the default. Same rule as parseAskAt in hooks/omp/jev-guard.ts."""
    if raw is None:
        return None
    s = raw.strip()
    if not ASK_AT_RE.fullmatch(s):
        return None
    n = float(s)
    return n if math.isfinite(n) and 0.0 <= n <= 1.0 else None

# Local decision ledger (hooks/jev_ledger.py). Optional by construction: if the module is missing or broken, the hook
# behaves exactly as before.
try:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import jev_ledger as _ledger
except Exception:
    _ledger = None
_CTX = {"on": False, "t0": 0.0, "tool": "kit_guard_command", "host": "claude-code"}


LEDGER_BUDGET = 0.5  # seconds: a stalled ledger write may never hold the decision for longer than this


class _LedgerStalled(BaseException):  # BaseException, not Exception: jev_ledger.record's own `except Exception` must not swallow it
    pass


def _ledger_alarm(_signum, _frame):
    raise _LedgerStalled()


def _under_budget(fn):
    """fn() under the LEDGER_BUDGET alarm: its result, or None when it raised or stalled. Never raises."""
    result = None
    try:
        signal.signal(signal.SIGALRM, _ledger_alarm)
        signal.setitimer(signal.ITIMER_REAL, LEDGER_BUDGET)
        result = fn()
    except (_LedgerStalled, Exception):
        pass
    finally:
        # disarm and ignore: the process exits right after this, and a late SIGALRM must not escape anywhere
        try:
            signal.signal(signal.SIGALRM, signal.SIG_IGN)
            signal.setitimer(signal.ITIMER_REAL, 0)
        except Exception:
            pass
    return result


def led(reply=None, **kw):
    """Append one ledger record and return its decision_id (None when nothing was written). Never raises, never changes the
    decision. Runs under its own LEDGER_BUDGET alarm (it replaces the guard's hard-timeout alarm) so a stalled write cannot hold
    the process. Callers emit the decision before calling this (see emit), so a stall here cannot cost the decision."""
    if _ledger is None or not _CTX["on"]:
        return None
    kw.setdefault("latency_ms", (time.monotonic() - _CTX["t0"]) * 1000)
    return _under_budget(lambda: _ledger.record_row(kw.pop("tool", _CTX["tool"]), _CTX["host"], reply, **kw))


def note(msg):
    if DEBUG:
        sys.stderr.write("jev-guard: %s\n" % msg)


def fail_open(why, code=None):
    note("fail-open: %s" % why)
    if code:
        led(decision="allow", decided_by="fail_open", fail_reason=code, enforced=_CTX.get("enforced", True))
    sys.exit(0)


def _alarm(_signum, _frame):
    raise TimeoutError("hard timeout")


class RedirectRefused(Exception):
    """The endpoint tried to redirect the call: the server answered (just not sanely), so this is not an
    outage to fail open on — same class as ServerRejected, never a silent allow."""


_http_state = None


def _http():
    """(urllib.request, urllib.error, opener), imported on first use: a call the local rules settle never reaches the network,
    so it must not pay for urllib/http.client/ssl either."""
    global _http_state
    if _http_state is None:
        import urllib.error
        import urllib.request

        class _NoRedirect(urllib.request.HTTPRedirectHandler):
            # A redirect would re-send the bearer to whatever host/scheme the 3xx names. Never follow one.
            def redirect_request(self, req, fp, code, msg, headers, newurl):
                raise RedirectRefused("redirect refused (%s -> %s)" % (code, newurl[:80]))

        _http_state = (urllib.request, urllib.error, urllib.request.build_opener(_NoRedirect))
    return _http_state

# Server-side input caps (server/src/kit/tools.mjs). The server would reject anything longer, and a rejection must not turn into a silent allow, so
# guard_outcome cuts or judges over-long input itself (see there): cwd, home and description are cut, a `file_path` is judged whole locally and cut only
# for a server call, and a `command` is never cut: the local rules judge it whole up to LOCAL_COMMAND_CAP, and a server never sees one over CAPS["command"].
CAPS = {"command": 20000, "file_path": 2000, "cwd": 1000, "home": 500, "description": 1000}
# The local rules judge a command whole up to this many chars; above it they are not run and the answer is an ask. Measured: the worst adversarial
# shape at 40k chars takes ~0.64 s end to end through the runner against the 1.5 s local budget; real corpus: 28 of 94,448 commands exceed 20k, max 55k.
LOCAL_COMMAND_CAP = 40000


class ServerRejected(Exception):
    """The server answered but refused the call: the server is up, so this is not an outage to fail open on."""


class GuardFailOpen(Exception):
    """The call cannot be made at all (no URL, no token): an outage, so the caller applies its own failure rule."""

    def __init__(self, why, code):
        Exception.__init__(self, why)
        self.why, self.code = why, code


def call_guard(args, tool="kit_guard_command", timeout=None):
    token = mcp_setting("JEV_MCP_TOKEN")
    url = mcp_setting("JEV_MCP_URL")
    if not url:
        raise GuardFailOpen("JEV_MCP_URL is not set", "client_config")
    if not url.startswith("https://"):
        raise GuardFailOpen("JEV_MCP_URL must be https:// (got %r)" % url[:40], "client_config")
    if not token:
        raise GuardFailOpen("JEV_MCP_TOKEN is not set", "client_config")
    request, error, opener = _http()
    body = json.dumps({
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": {"name": tool, "arguments": args},
    }).encode()
    req = request.Request(url, data=body, method="POST", headers={
        "content-type": "application/json",
        "accept": "application/json, text/event-stream",
        "authorization": "Bearer " + token,
        "user-agent": "jev-guard-hook/1.0",  # Cloudflare 403s the default Python-urllib UA
    })
    try:
        with opener.open(req, timeout=timeout or TIMEOUT) as resp:
            raw = resp.read().decode("utf-8", "replace")
    except error.HTTPError as e:
        # 4xx (bad/revoked token, Cloudflare block, bad request): the server answered and refused the call,
        # same class as a JSON-RPC error -- ask, never a silent allow. 5xx/network stays an outage: fail open.
        if 400 <= e.code < 500:
            raise ServerRejected("HTTP %d from the guard endpoint" % e.code)
        raise
    # The server answers JSON or a single SSE `data:` frame.
    payload = None
    for line in raw.splitlines():
        line = line.strip()
        if line.startswith("data:"):
            line = line[5:].strip()
        if line.startswith("{"):
            try:
                payload = json.loads(line)
                break
            except ValueError:
                continue
    if not payload:
        raise ValueError("no JSON-RPC payload")
    if "error" in payload:  # JSON-RPC error: the server is up and refused this call (bad input, unknown tool)
        raise ServerRejected(str(payload["error"].get("message", payload["error"]))[:200])
    result = payload.get("result") or {}
    if result.get("isError"):
        raise ServerRejected(str((result.get("content") or [{}])[0].get("text", "tool error"))[:200])
    out = json.loads(result["content"][0]["text"])
    clear_server_down()  # the server answered: a window opened by an earlier failure is over
    return out


RANK = {"allow": 0, "ask": 1, "deny": 2}
POLICY_TRIGGER = '"trigger"'
POLICY_LAYER_MAX = 16384
MESSAGE_CAP = 700  # chars of a prompt (title, Why, Safer, a policy's reason): a prompt is a few lines, never a page


# One shape for every guard prompt (hooks/omp/jev-guard.ts has the same code and tests/fixtures/guard-format.json pins the text):
#   Jev guard · <label> · <ask|block|declined|needs approval>
#   Why: <one sentence>
#   Safer: <one step>            (only when the guard gave one)
#   Next: ...                    (agent only: after a block or a refused ask)
# `label` is the guard's plain name for the rule (an older reply has none: the rule id stands in).
NEXT_SAFER = "Next: don't retry as-is; use Safer or ask the user."
NEXT_ASK = "Next: don't retry as-is; ask the user."


def _one_line(s):
    return " ".join(str(s if s is not None else "").split())


def make_msg(head, body, safer=False):
    return {"head": head, "body": list(body), "safer": safer}


def guard_msg(r):
    """A guard reply (ask or block) as a message."""
    label = _one_line(r.get("label")) or _one_line(r.get("rule")) or "check"
    safer = _one_line(r.get("suggestion"))
    return make_msg("Jev guard · " + label, ["Why: " + _one_line(r.get("reason"))] + (["Safer: " + safer] if safer else []), bool(safer))


def hook_msg(label, why):
    """A line the hook itself says (not a rule's reply)."""
    return make_msg("Jev guard · " + label, ["Why: " + _one_line(why)])


def policy_msg(reason):
    """A policy gate's own reason, untouched."""
    return make_msg("Jev policy", [reason])


def join_msgs(msgs):
    """Several parties' messages as one: the first one's head, a blank line between the bodies."""
    body = []
    for m in msgs:
        body += ([""] if body else []) + m["body"]
    return make_msg(msgs[0]["head"], body, any(m["safer"] for m in msgs))


def render_msg(m, action, nxt=False, inline_why=False):
    """The whole text. `nxt` adds the Next line, which is never cut: an over-long body ends in "…" instead. `inline_why` puts the Why on line 1
    after a colon (`Jev guard · secret · block: <Why>`): interactive Claude Code shows only line 1 of a deny reason in its transcript row."""
    body = list(m["body"])
    title = "%s · %s" % (m["head"], action)
    if inline_why and body and body[0].startswith("Why: "):
        title += ": " + body.pop(0)[5:]
    text = "\n".join([title] + body)
    next_line = (NEXT_SAFER if m["safer"] else NEXT_ASK) if nxt else None
    budget = MESSAGE_CAP - (len(next_line) + 1 if next_line else 0)
    if len(text) > budget:
        text = text[:budget - 1].rstrip() + "…"
    return text + ("\n" + next_line if next_line else "")


class Outcome(object):
    """One party's result: its effect (allow|ask|deny), the reason shown if it asks or denies, and the ledger row to write.
    `msg` is the guard's message (guard_msg / hook_msg); a policy outcome has only `reason`, which stays untouched.
    Writing the row is deferred until the decision has been printed (a stalled ledger can never cost the decision); `row_id` is the
    written row's decision_id (None until written, or when nothing was)."""

    def __init__(self, effect="allow", reason="", reply=None, row=None, stderr=None, tool=None, notice=None, msg=None):
        self.effect, self.reason, self.reply, self.row, self.stderr, self.tool, self.notice, self.msg = effect, reason, reply, row, stderr, tool, notice, msg
        self.row_id = None

    def write(self):
        if self.row is None:
            return
        kw = dict(self.row)
        if self.tool:
            kw["tool"] = self.tool
        self.row_id = led(self.reply, **kw)


LOCAL_SETTLED = ("prefilter", "fail_closed")
LOCAL_NOTICE = "Jev guard · no server: JEV_MCP_URL / JEV_MCP_TOKEN unset; an unclear command was allowed with no model check. Fix: run install.sh --doctor."
LOCAL_OFF_NOTICE = "Jev guard · JEV_GUARD_LOCAL=off: every command goes to the server to be judged (model path on)."


def model_on():
    """The model path (kit_guard_command for judging, the Worker fingerprint check of local allows, and the notices about both) is on only
    when JEV_GUARD_MODEL, trimmed and lower-cased, is exactly `on`. Read on every call; unset or anything else = off (the default)."""
    return os.environ.get("JEV_GUARD_MODEL", "").strip().lower() == "on"


def local_enabled():
    return os.environ.get("JEV_GUARD_LOCAL", "").strip().lower() != "off"


def local_off_model():
    """JEV_GUARD_LOCAL=off with a server configured: the user chose server-only judging, so the model path is on without JEV_GUARD_MODEL=on."""
    return not local_enabled() and server_configured()


def local_timeout():
    """JEV_GUARD_LOCAL_TIMEOUT seconds, default 1.5, clamped to 0.1..1.5: with the server call's own 2.5 s alarm the guard path stays
    under the 5 s the shipped hook config allows."""
    try:
        v = float(os.environ.get("JEV_GUARD_LOCAL_TIMEOUT", "1.5"))
    except ValueError:
        return 1.5
    return min(1.5, max(0.1, v)) if v == v else 1.5


def run_local(args):
    """Run the deterministic rules in one node process (hooks/jev-guard-local.mjs; the args travel on its stdin only).
    Returns guardCommand's reply (a dict, with `unclear`), or None when the rules did not run: switched off, no JavaScript runtime,
    the runner or the rules not found, a crash, the time budget, output that is not a reply. None means: take the server path."""
    _CTX["local_why"] = None  # None = the rules ran, or were switched off (the user chose server-only)
    if not local_enabled():
        return None
    _CTX["local_why"] = "failed"  # until proven otherwise below: "timeout" for the time budget, None once a usable reply is in hand
    runtime = policy_runtime()
    runner = os.path.join(os.path.dirname(os.path.abspath(__file__)), "jev-guard-local.mjs")
    if not runtime or not os.path.isfile(runner):
        note("local rules: no runtime or runner")
        return None
    try:
        r = subprocess.run([runtime, runner], input=json.dumps(args).encode(), capture_output=True, timeout=local_timeout())
    except subprocess.TimeoutExpired:
        _CTX["local_why"] = "timeout"
        note("local rules: out of time")
        return None
    except Exception as e:
        note("local rules: %s" % type(e).__name__)
        return None
    if r.returncode != 0:
        note("local rules: runner exited %d" % r.returncode)
        return None
    try:
        reply = json.loads(r.stdout.decode("utf-8", "replace"))
    except ValueError:
        note("local rules: unusable output")
        return None
    if not isinstance(reply, dict) or reply.get("decision") not in ("allow", "ask", "block") or reply.get("decided_by") not in ("prefilter", "fail_closed", "fail_open"):
        note("local rules: unusable reply")
        return None
    _CTX["local_why"] = None
    return reply


def local_unclear(local):
    """The rules would have asked a model (nothing local can settle this command)."""
    return local is not None and (local.get("unclear") is True or local.get("decided_by") == "fail_open")


def _session_key():
    return re.sub(r"[^A-Za-z0-9_-]", "", str(_CTX.get("session") or ""))[:64] or ("ppid%d" % os.getppid())


def first_unclear_in_session():
    """True once per session (marker in the ledger's private state dir, keyed by the hook's session_id)."""
    try:
        sid = _session_key()
        return bool(_ledger is not None and _ledger.mark_once("notice-" + sid))
    except Exception:
        return False


LOCAL_DOWN_NOTICE = "Jev guard · OFF: local rules failed to run; commands are unchecked. Fix: run install.sh --doctor."

# The model path only (JEV_GUARD_MODEL=on): the local rules' fingerprint against the server's (hooks/jev-rules-fingerprint.mjs; the server reports
# its own on GET /health, see server/src/health.mjs). Only a local ALLOW needs it: a local ask or block is honoured whatever the server's rules
# are. With the model path off none of this runs: no /health fetch, and the three TRUST_NOTICES below, which describe that path, never fire.
FP_RE = re.compile(r"[0-9a-f]{64}")
FP_TTL = 300           # seconds a fingerprint read from the server is trusted (the hot path reads one tiny file and makes no network call)
FP_TTL_DOWN = 60       # seconds the fact "the server gave none" is remembered, so an offline or older server costs one fetch a minute, not one per command
FP_FETCH_BUDGET = 0.8  # seconds for the whole GET /health; with the local runner's 1.5 and the server call's 2.5 the path stays under the hook's 5
FP_HEADER = "x-jev-rules-fingerprint"
TRUST_NOTICES = {
    "mismatch": "Jev guard · rules differ: local rules differ from the server's; local allows now go to the server. Fix: run jev-update (or deploy the Worker if this machine is newer), restart; install.sh --doctor shows which.",
    "unverified": "Jev guard · rules unchecked: can't confirm local rules match the server's (no answer, an older Worker, or incomplete/symlinked rule files); local allows go to the server. Fix: run install.sh --doctor.",
    "down": "Jev guard · server down: no server answer; for the next minute local allows stand unverified. Fix: run install.sh --doctor.",
}


def server_configured():
    """A server the hook can call: an https URL and a token, from the process environment or ~/.config/jev/env."""
    return mcp_setting("JEV_MCP_URL").startswith("https://") and bool(mcp_setting("JEV_MCP_TOKEN"))


def _state_path(prefix):
    """(state dir, file) of a per-server state file kept next to the ledger (`<prefix>-<hash of the URL>.json`), or None when there is no ledger
    module to give the private state dir."""
    if _ledger is None:
        return None
    import hashlib
    d = _ledger.state_dir()
    return d, os.path.join(d, "%s-%s.json" % (prefix, hashlib.sha256(mcp_setting("JEV_MCP_URL").encode()).hexdigest()[:16]))


def _state_read(prefix):
    """The JSON object in a state file, or None. Only a small regular file we own is read; a symlink, a FIFO, another owner's file, garbage
    and a non-object are all None."""
    try:
        where = _state_path(prefix)
        if where is None:
            return None
        import stat as _s
        fd = os.open(where[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            st = os.fstat(fd)
            if not _s.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_size > 1024:
                return None
            data = json.loads(os.read(fd, 1024).decode("utf-8", "replace"))
        finally:
            os.close(fd)
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def _state_write(prefix, obj):
    """Atomic: a private temp file renamed into place, 0600, in the ledger's own state dir. Never raises."""
    tmp = None
    try:
        where = _state_path(prefix)
        if where is None or not _ledger._owned_dir(where[0]):
            return
        tmp = "%s.%d.tmp" % (where[1], os.getpid())
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            os.write(fd, json.dumps(obj).encode())
        finally:
            os.close(fd)
        os.replace(tmp, where[1])
    except Exception:
        try:
            if tmp:
                os.unlink(tmp)
        except Exception:
            pass


def _fp_cache_read():
    """A fresh cached answer as a 1-tuple (fingerprint or None), or None when there is none."""
    data = _state_read("rules-fp")
    if data is None:
        return None
    fp, t = data.get("fp"), data.get("t")
    if isinstance(t, bool) or not isinstance(t, (int, float)) or not (fp is None or (isinstance(fp, str) and FP_RE.fullmatch(fp))):
        return None
    age = time.time() - t
    return (fp,) if 0 <= age <= (FP_TTL if fp else FP_TTL_DOWN) else None


def _fp_cache_write(fp):
    """Remember the server's answer (even 'none')."""
    _state_write("rules-fp", {"v": 1, "fp": fp, "t": time.time()})


# The remembered "server down" window. A local ALLOW that cannot be verified normally goes to the Worker; when that attempt (or the /health
# fingerprint fetch) fails with a NETWORK-class error, the server is called down for SERVER_DOWN_WINDOW seconds and local allows stand locally,
# unverified, with no server call. Any successful Worker call clears it. A 4xx/5xx with a body, a JSON-RPC error and a 401 never open it: the
# server answered, and a bad token must stay visible. Unclear commands do not open it and are not skipped by it.
SERVER_DOWN_WINDOW = 60
DOWN_CODES = ("client_timeout", "client_network")


def is_network_error(e):
    """Timeout, connection refused or reset, DNS, TLS: an OSError (TimeoutError, socket.timeout, ConnectionError, URLError and ssl.SSLError
    are all OSErrors) that is not an HTTPError (an HTTPError means the server answered). A JSON, JSON-RPC or other parse problem is not one."""
    try:
        import urllib.error
        if isinstance(e, urllib.error.HTTPError):
            return False
    except Exception:
        pass
    return isinstance(e, OSError)


def server_down():
    """The closed fail_reason (client_timeout | client_network) of the failure that opened the window, while it is open; else None."""
    data = _state_read("server-down")
    if data is None:
        return None
    t, code = data.get("t"), data.get("code")
    if isinstance(t, bool) or not isinstance(t, (int, float)) or code not in DOWN_CODES:
        return None
    return code if 0 <= time.time() - t < SERVER_DOWN_WINDOW else None


def open_server_down(e):
    """Open the window for a failed attempt `e` if it is a network-class error. Never raises."""
    try:
        if is_network_error(e):
            code = _ledger.fail_reason_for(e) if _ledger else "client_network"
            _state_write("server-down", {"v": 1, "t": time.time(), "code": code if code in DOWN_CODES else "client_network"})
    except Exception:
        pass


def clear_server_down():
    """A Worker call succeeded: the server is up. Never raises."""
    try:
        where = _state_path("server-down")
        if where is not None:
            os.unlink(where[1])
    except Exception:
        pass


def fetch_server_fp():
    """The fingerprint the server reports (GET <server>/health with the bearer token), or None: an older Worker that sends no header, a
    refused token, no network, a redirect, a slow answer. Never raises; bounded by FP_FETCH_BUDGET."""
    try:
        from urllib.parse import urlsplit
        request, _error, opener = _http()
        u = urlsplit(mcp_setting("JEV_MCP_URL"))
        path = u.path[:-4] if u.path.endswith("/mcp") else u.path
        req = request.Request("%s://%s%s/health" % (u.scheme, u.netloc, path.rstrip("/")), method="GET", headers={
            "authorization": "Bearer " + mcp_setting("JEV_MCP_TOKEN"),
            "user-agent": "jev-guard-hook/1.0",  # Cloudflare 403s the default Python-urllib UA
        })
        signal.signal(signal.SIGALRM, _alarm)
        signal.setitimer(signal.ITIMER_REAL, FP_FETCH_BUDGET)
        with opener.open(req, timeout=FP_FETCH_BUDGET - 0.1) as resp:
            got = (resp.headers.get(FP_HEADER) or "").strip().lower()
        return got if FP_RE.fullmatch(got) else None
    except Exception as e:
        open_server_down(e)
        return None
    finally:
        try:
            signal.setitimer(signal.ITIMER_REAL, 0)
        except Exception:
            pass


def server_rules_fp():
    """The server's rules fingerprint: the cached one while it is fresh; else None while the server is called down (no fetch); else one GET /health
    (and the answer, even 'none', is cached)."""
    cached = _fp_cache_read()
    if cached is not None:
        return cached[0]
    if server_down():
        return None
    fp = fetch_server_fp()
    _fp_cache_write(fp)
    return fp


def rules_trust(local):
    """Only called when the model path is on (JEV_GUARD_MODEL=on; with it off a local allow stands with no check against any server).
    Whether a local allow may stand: "match" (the rules here are byte-identical to the server's), "mismatch" (both known, different),
    "unverified" (this machine's rules are not the whole release, or the server's fingerprint is unavailable) or "down" (it could not be
    verified AND the server is called down for the next minute: the allow stands locally, unverified, with no server call). "mismatch" and
    "unverified" mean the server decides."""
    mine = local.get("rules_fp")
    if not (isinstance(mine, str) and FP_RE.fullmatch(mine)):
        return "down" if server_down() else "unverified"
    theirs = server_rules_fp()
    if theirs == mine:
        return "match"
    if server_down():  # checked after the lookup: a /health fetch that just failed opens the window
        return "down"
    return "unverified" if theirs is None else "mismatch"


def trust_notice(trust):
    """The one-time-per-session notice for a local allow that went to the server because its rules could not be matched to the server's."""
    try:
        if trust in TRUST_NOTICES and _ledger is not None and _ledger.mark_once("notice-rules-%s-%s" % (trust, _session_key())):
            return TRUST_NOTICES[trust]
    except Exception:
        pass
    return None


def local_down_notice(why):
    """Whether to say, now, that the local rules could not run (once per session, its own marker). A hard failure (no runtime, no runner
    or rules, a crash, output that is not a reply) is said at once. A time-budget miss alone is one slow command, and the next command is
    checked again, so it only counts: the notice goes out on the SECOND miss in a session (a host too slow for the budget misses every time)."""
    try:
        if why == "timeout" and _ledger is not None and _ledger.mark_once("notice-slow-" + _session_key()):
            return False
        return bool(_ledger is not None and _ledger.mark_once("notice-down-" + _session_key()))
    except Exception:
        return False


def server_args(args):
    """`args` as the server's schema takes them. Only `file_path` can still be over its cap here: the local rules judge a path in full (it is an
    identifier), so it is cut only now, when it is actually sent to a server."""
    cap = CAPS["file_path"]
    if len(args.get("file_path", "")) <= cap:
        return args
    return dict(args, file_path=args["file_path"][:cap])


def local_down_outcome():
    """The local rules were on and did not run, and nothing else judges the command: allowed unchecked, and (once per session; a time-budget miss
    counts first) the user is told."""
    notice = LOCAL_DOWN_NOTICE if local_down_notice(_CTX["local_why"]) else None
    return Outcome("allow", row=dict(decision="allow", decided_by="fail_open", fail_reason="local_rules_unavailable", enforced=True), notice=notice)


def local_outcome(local):
    """The decision with the model path off (the default): the local reply stands as it is. No server call, no /health fetch, no trust or
    no-server notice. A reply the rules flagged but could not judge (decided_by fail_open) is an allow whose row says nobody was asked."""
    if local is None:
        if _CTX.get("local_why"):
            return local_down_outcome()
        # JEV_GUARD_LOCAL=off and no model path: the user switched off the only judge there is
        return Outcome("allow", row=dict(decision="allow", decided_by="fail_open", fail_reason="client_config", enforced=True))
    out = reply_outcome(local)
    if local.get("decided_by") == "fail_open":
        out.row["fail_reason"] = "no_upstream"
    return out


def oversize_outcome(local, length, what="command"):
    """A `command` over CAPS["command"] (never sent to a server), judged whole by the local rules up to LOCAL_COMMAND_CAP (shrink plan 1.6; above
    it the rules were not run: `local` is None). The local rules' block or ask stands. Anything else is an allow whose row says it was flagged
    only for its size. With no local result nothing judged the command, and the answer is an ask (fail closed). `what` is "file_path" for a path over
    its cap that no local rule judged: a server would see only a cut copy of it, so it is an ask too, never a server call."""
    if local is None:
        if what == "file_path":
            why = "file path is %d chars and the local rules did not judge it; a server takes at most %d." % (length, CAPS["file_path"])
            if MODE == "shadow":
                return Outcome("allow", row=dict(decision="ask", decided_by="fail_closed", fail_reason="oversize", enforced=False, would_have="ask"),
                               stderr="jev-guard (shadow): would ask: file path exceeds %d chars\n" % CAPS["file_path"])
            msg = hook_msg("oversize", why)
            return Outcome("ask", render_msg(msg, "ask"), row=dict(decision="ask", decided_by="fail_closed", fail_reason="oversize"), msg=msg)
        if MODE == "shadow":
            return Outcome("allow", row=dict(decision="ask", decided_by="fail_closed", fail_reason="oversize", enforced=False, would_have="ask"),
                           stderr="jev-guard (shadow): would ask: command exceeds %d chars\n" % (LOCAL_COMMAND_CAP if length > LOCAL_COMMAND_CAP else CAPS["command"]))
        if length > LOCAL_COMMAND_CAP:
            why = "command is %d chars; the guard judges at most %d." % (length, LOCAL_COMMAND_CAP)
        else:
            why = "command is %d chars and the local rules could not judge it in time." % length
        msg = hook_msg("oversize", why)
        return Outcome("ask", render_msg(msg, "ask"), row=dict(decision="ask", decided_by="fail_closed", fail_reason="oversize"), msg=msg)
    if local.get("decision") != "allow":
        return reply_outcome(local)
    rule = local.get("rule")
    return Outcome("allow", reply={"rule": rule} if isinstance(rule, str) else None,
                   row=dict(decision="allow", decided_by="fail_open", fail_reason="oversize", enforced=True, would_have="ask"))


def guard_outcome(args):
    """The guard path: the local rules decide; with the model path on (JEV_GUARD_MODEL=on) what they cannot settle goes on to
    kit_guard_command, and a local allow is checked against the server's rules. Returned as an Outcome."""
    # Over-long input (shrink plan 1.6) is no longer asked about. cwd, home and description are cut to the server schema's caps; a `command` over
    # CAPS["command"] is never cut: up to LOCAL_COMMAND_CAP the local rules judge it whole (oversize_outcome), above it they are not run and the
    # answer is an ask; `file_path` stays whole for the local rules and is cut only for a server call (server_args).
    oversize = None
    for key, cap in CAPS.items():
        if key not in ("command", "file_path") and key in args and len(args[key]) > cap:
            args[key] = args[key][:cap]
    if "command" in args and len(args["command"]) > CAPS["command"]:
        oversize = len(args["command"])
    local = None
    if oversize is None or oversize <= LOCAL_COMMAND_CAP:
        local = run_local(args)
    if oversize is not None:
        return oversize_outcome(local, oversize)
    if local is None and len(args.get("file_path", "")) > CAPS["file_path"]:
        return oversize_outcome(None, len(args["file_path"]), "file_path")
    flipped = not model_on() and local_off_model()
    if not model_on() and not flipped:
        return local_outcome(local)
    out = _model_outcome(args, local)
    if flipped and out.notice is None and local_off_notice():
        out.notice = LOCAL_OFF_NOTICE
    return out


def local_off_notice():
    """True once per session (its own marker): say that JEV_GUARD_LOCAL=off sent the command to the server."""
    try:
        return bool(_ledger is not None and _ledger.mark_once("notice-local-off-" + _session_key()))
    except Exception:
        return False


def _model_outcome(args, local):
    unclear = local_unclear(local)
    trust = None  # set only when a local ALLOW needs the server's rules fingerprint before it can stand
    if local is not None and not unclear and local.get("decided_by") in LOCAL_SETTLED:
        # A local ask or block stands whatever the server's rules are (stricter than the server is safe). A local allow stands when there is
        # no server to ask, or when the rules on this machine are the ones the server runs.
        if local.get("decision") == "allow" and server_configured():
            trust = rules_trust(local)
        if trust is None or trust == "match":
            note("settled by the local rules; no server call")
            return reply_outcome(local)
        if trust == "down":
            # The server is called down: the local allow stands, unverified, with no server call. The row says what is true: the local rules
            # allowed it and the server was not consulted (fail_open, with the closed code of the failure that opened the window).
            note("local allow stands: the server is called down for the next minute")
            hint, would = flag_of(local, unclear)
            return Outcome("allow", reply=hint, row=dict(decision="allow", decided_by="fail_open", fail_reason=server_down() or "client_network", enforced=True, would_have=would),
                           notice=trust_notice("down"))
        note("local allow not final: the local rules %s the server's; asking the server" % ("differ from" if trust == "mismatch" else "could not be verified against"))
    out = server_outcome(args, local, unclear, verifying=trust is not None)
    if trust is not None and out.notice is None:
        out.notice = trust_notice(trust)
    return out


def flag_of(local, unclear):
    """What the ledger row of an allow that went on without a server decision can still say: (the rule that flagged it as {"rule": id}, or None;
    `would_have`). A local allow that converted or flagged an ask (would_have "ask") keeps saying so, like the omp hook; the rule id is kept when the
    command was flagged or unclear (a rule id, never text)."""
    would = "ask" if local is not None and local.get("decision") == "allow" and local.get("would_have") == "ask" else None
    hint = {"rule": local.get("rule")} if (unclear or would) and isinstance(local.get("rule"), str) else None
    return hint, would


def server_outcome(args, local, unclear, verifying=False):
    """The server half of the guard path: send the command to kit_guard_command, and say what stands when it cannot be consulted. `verifying` =
    the call is made only because a local allow could not be verified (it may open the server-down window; an unclear command never does)."""
    hint, would = flag_of(local, unclear)
    # `unclear` can hold while the local reply is already an ask (a rule asked on one reading, the model question came from the other):
    # if the server then cannot be consulted, that ask is the decision. Never an allow only because nobody answered the model question.
    stands = local if unclear and local.get("decision") in ("ask", "block") else None
    try:
        signal.signal(signal.SIGALRM, _alarm)
        signal.setitimer(signal.ITIMER_REAL, TIMEOUT + 0.5)
        r = call_guard(server_args(args))
    except GuardFailOpen as e:
        note("fail-open: %s" % e.why)
        if stands is not None:
            return reply_outcome(stands)
        if local is None and _CTX.get("local_why") and e.code == "client_config":
            # the local step was on and did not run, and there is no server either: nothing checked this command. Its own closed reason, so the
            # log tells it from "unclear, no server" (those rows have a reply from the rules; these have none).
            return local_down_outcome()
        notice = LOCAL_NOTICE if unclear and e.code == "client_config" and first_unclear_in_session() else None
        return Outcome("allow", reply=hint, row=dict(decision="allow", decided_by="fail_open", fail_reason=e.code, enforced=True, would_have=would), notice=notice)
    except (ServerRejected, RedirectRefused) as e:  # server reachable but refused/redirected the call: ask, never allow silently
        if MODE == "shadow":
            return Outcome("allow", row=dict(decision="ask", decided_by="fail_closed", fail_reason="client_rejected", enforced=False, would_have="ask"),
                           stderr="jev-guard (shadow): would ask: server rejected call: %s\n" % str(e)[:200])
        msg = hook_msg("error", "server rejected the call (%s)." % str(e)[:80])
        return Outcome("ask", render_msg(msg, "ask"), row=dict(decision="ask", decided_by="fail_closed", fail_reason="client_rejected"), msg=msg)
    except Exception as e:  # timeout, DNS, HTTP error, bad JSON ... all fail open
        note("fail-open: %s: %s" % (type(e).__name__, str(e)[:120]))
        if verifying:
            open_server_down(e)  # a network-class failure of an allow's verification call: the server is down for the next minute
        if stands is not None:
            return reply_outcome(stands)
        return Outcome("allow", reply=hint, row=dict(decision="allow", decided_by="fail_open", fail_reason=_ledger.fail_reason_for(e) if _ledger else "client_network", enforced=True, would_have=would))
    finally:
        try:
            signal.setitimer(signal.ITIMER_REAL, 0)
        except Exception:
            pass
    return reply_outcome(r)


def reply_outcome(r):
    """A guard reply (the server's, or the local rules' own) as an Outcome: the one place a reply becomes an effect and a ledger row."""
    decision = r.get("decision")
    would = decision if MODE == "shadow" and decision in ("ask", "block") else None
    # an allow the rules flagged (a shrunk ask converted to an allow, or a flag nothing could judge) says so: allow + would_have:"ask", still enforced
    flagged = "ask" if decision == "allow" and r.get("would_have") == "ask" else None
    row = {"decision": decision, "enforced": would is None, "would_have": would or flagged}
    if r.get("decided_by") == "fail_closed" and r.get("fail_reason") == "rule_error":
        row["fail_reason"] = "rule_error"  # a server reply carries this in its record; a local reply has none
    msg = guard_msg(r)
    note("%s score=%s rule=%s decided_by=%s" % (decision, r.get("score"), r.get("rule"), r.get("decided_by")))
    if decision not in ("ask", "block"):
        return Outcome("allow", reply=r, row=row)  # allow (including the server's own fail-open)
    if MODE == "shadow":
        return Outcome("allow", reply=r, row=row, stderr="jev-guard (shadow): would %s: %s\n" % (decision, render_msg(msg, decision).replace("\n", " ")[:300]))
    # what the user sees (ask) or the agent reads (deny) is built where the result is printed (emit): it may be joined with the policy's
    return Outcome("deny" if decision == "block" else "ask", render_msg(msg, decision, decision == "block", decision == "block"), reply=r, row=row, msg=msg)


# ── policy path (openspec add-policy-hook-adapter) ──────────────────────────────────────────────────────────────────
def policy_user_layer_path():
    p = os.environ.get("JEV_POLICY_USER", "").strip()
    if p:
        return p
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    return os.path.join(xdg if xdg and os.path.isabs(xdg) else os.path.join(os.environ.get("HOME") or os.path.expanduser("~"), ".config"), "jev", "policy.json")


def policy_has_trigger():
    """True when the user layer is a small regular file (not a symlink) whose text mentions a trigger. Cheap, no process
    started: with no trigger the hook behaves exactly as before. A policy-path failure after this is recorded."""
    try:
        path = policy_user_layer_path()
        st = os.lstat(path)
        if not stat_is_regular(st) or st.st_size > POLICY_LAYER_MAX:
            return False
        with open(path, "rb") as f:
            return POLICY_TRIGGER in f.read(POLICY_LAYER_MAX + 1).decode("utf-8", "replace")
    except Exception:
        return False


def stat_is_regular(st):
    import stat as _stat
    return _stat.S_ISREG(st.st_mode)


POLICY_NOTICE = ("Jev policy: a policy gate was not evaluated for this command (the helper is unavailable, the policy file is "
                 "unusable, or it ran out of time). The reason is in the decision ledger.")


def policy_gate_may_be_closed():
    """True when a class with a trigger fails closed (its on_unavailable decision is not its baseline), or when the layer cannot be
    read well enough to tell (unknown counts as closed). Used only to decide whether a silent fail-open deserves a notice for the
    user; it never changes a decision. Cheap, never raises."""
    try:
        with open(policy_user_layer_path(), "rb") as f:
            doc = json.loads(f.read(POLICY_LAYER_MAX + 1).decode("utf-8", "replace"))
        decisions = doc["decisions"]
        if not isinstance(decisions, list):
            return True
        closed = False
        for d in decisions:
            if isinstance(d, dict) and "trigger" in d:
                un = d.get("on_unavailable")
                if not isinstance(un, dict) or un.get("decision") is None or un.get("decision") != d.get("baseline"):
                    closed = True
        return closed
    except Exception:
        return True


def policy_runtime():
    """The JavaScript runtime that runs the plan helper: node, else bun (the helper uses only node: APIs both provide)."""
    return shutil.which("node") or shutil.which("bun")


def policy_helper_path():
    p = os.environ.get("JEV_POLICY_HOOK", "").strip()
    return p or os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "jev-policy", "scripts", "jev-policy-hook.mjs")


def policy_timeout():
    try:
        v = float(os.environ.get("JEV_POLICY_TIMEOUT", "3"))
    except ValueError:
        v = 3.0
    return min(4.0, max(1.0, v)) if v == v else 3.0


def run_plan(event_input, deadline):
    """Run the plan helper (argv array, no shell). Returns (plan, None) or (None, fail_code)."""
    helper = policy_helper_path()
    node = policy_runtime()
    if not node or not os.path.isfile(helper):
        return None, "client_config"
    budget = max(0.5, deadline - time.monotonic() - 1.0)
    try:
        r = subprocess.run([node, helper, "plan"], input=json.dumps(event_input).encode(), capture_output=True, timeout=budget)
    except subprocess.TimeoutExpired:
        return None, "client_timeout"
    except Exception:
        return None, "client_network"
    try:
        plan = json.loads(r.stdout.decode("utf-8", "replace").strip().splitlines()[-1])
    except Exception:
        return None, "client_parse"
    return (plan, None) if isinstance(plan, dict) and plan.get("ok") is True else (None, "client_config")


def _effect_of(plan, word):
    e = (plan.get("effects") or {}).get(word)
    return e if e in RANK else "ask"


def policy_outcome(event_input, deadline):
    """The whole policy path, run in a thread beside the guard call. Returns an Outcome (allow with no row when nothing fired)."""
    try:
        plan, code = run_plan(event_input, deadline)
        if plan is None:
            note("policy: plan helper failed (%s); policy not enforced" % code)
            return Outcome("allow", row=dict(decision="allow", decided_by="fail_open", fail_reason=code, enforced=True), tool="kit_decide",
                           notice=POLICY_NOTICE if MODE != "shadow" and policy_gate_may_be_closed() else None)
        if not plan.get("triggered"):
            return Outcome("allow")
        cls, pv = str(plan.get("class", ""))[:48], plan.get("policy_version")
        un = plan.get("on_unavailable") or {}
        closed = un.get("mode") == "closed"
        shadow = MODE == "shadow"

        def done(effect, reason, reply=None, **row):
            would = ({"ask": "ask", "deny": "block"}.get(effect) if shadow else None)
            if shadow and effect != "allow":
                row.update(enforced=False, would_have=would)
                return Outcome("allow", reply=reply, row=row, tool="kit_decide", stderr="jev-guard (shadow): policy would %s: %s\n" % (effect, reason[:300]))
            row.setdefault("enforced", True)
            return Outcome(effect, reason, reply=reply, row=row, tool="kit_decide")

        def unavailable(code, why):
            eff = un.get("effect") if un.get("effect") in RANK else "ask"
            return done(eff, "Jev policy [%s]: %s; applying the class's failure rule (%s)." % (cls, why, un.get("decision")),
                        decision=un.get("decision"), decided_by="fail_closed" if closed else "fail_open", fail_reason=code, policy_version=pv)

        if plan.get("extra"):
            return done("ask", "Jev policy: more than one policy gate matches this command; run them one at a time.",
                        decision="ask", decided_by="policy", fail_reason=None, policy_version=pv)
        if plan.get("provider_failure"):
            pf = plan["provider_failure"]
            return unavailable(pf.get("code"), "a fact provider (%s) could not answer" % str(pf.get("name"))[:40])
        remaining = deadline - time.monotonic()
        if remaining < 0.3:
            return unavailable("client_timeout", "no time left for the policy call")
        call = dict(plan["call"])
        call["budget_ms"] = max(300, int(remaining * 1000) - 300)
        try:
            reply = call_guard(call, tool="kit_decide", timeout=max(0.3, remaining))
        except (ServerRejected, RedirectRefused) as e:
            return done("ask", "Jev policy [%s]: the server rejected the policy call (%s); confirm it by hand." % (cls, str(e)[:120]),
                        decision="ask", decided_by="fail_closed", fail_reason="client_rejected", policy_version=pv)
        except GuardFailOpen as e:
            return unavailable(e.code, e.why)
        except Exception as e:
            return unavailable(_ledger.fail_reason_for(e) if _ledger else "client_network", "the policy call failed")
        word = reply.get("decision")
        eff = _effect_of(plan, word)
        rid = reply.get("rule_id")
        why = "Jev policy [%s/%s]: %s" % (cls, rid or "default", reply.get("reason", ""))
        return done(eff, why, reply=reply, decision=word, policy_version=pv)
    except Exception as e:  # never let the policy path break the hook
        note("policy: %s" % type(e).__name__)
        return Outcome("allow", row=dict(decision="allow", decided_by="fail_open", fail_reason="client_network", enforced=True), tool="kit_decide",
                       notice=POLICY_NOTICE if MODE != "shadow" and policy_gate_may_be_closed() else None)


class PolicyRun(threading.Thread):
    def __init__(self, event_input, deadline):
        threading.Thread.__init__(self, daemon=True)
        self.event_input, self.deadline, self.outcome = event_input, deadline, None

    def run(self):
        self.outcome = policy_outcome(self.event_input, self.deadline)


def conclude(g, policy):
    """Print the stricter of the guard's and the policy's decisions, THEN write both ledger rows."""
    p = Outcome("allow")
    if policy is not None:
        policy.join(max(0.0, policy.deadline - time.monotonic()) + 0.3)
        p = policy.outcome if policy.outcome is not None else Outcome(
            "allow", row=dict(decision="allow", decided_by="fail_open", fail_reason="client_timeout", enforced=True), tool="kit_decide",
            notice=POLICY_NOTICE if MODE != "shadow" and policy_gate_may_be_closed() else None)
    for o in (g, p):
        if o.stderr:
            sys.stderr.write(o.stderr)
    final = g.effect if RANK[g.effect] >= RANK[p.effect] else p.effect
    notice = p.notice or g.notice
    out = {}
    if final != "allow":
        msgs = []
        for o in (g, p):  # the guard's lines first, then the policy's own reason, untouched
            if o.effect != final:
                continue
            if o.msg is not None:
                msgs.append(o.msg)
            elif o.reason:
                msgs.append(policy_msg(o.reason))
        guard_said = g.effect == final and g.msg is not None
        hso = {"hookEventName": "PreToolUse", "permissionDecision": final}
        if final == "deny":
            # The reason is what the agent reads, so the text goes there once (no additionalContext copy). A policy's own deny is its reason as written.
            hso["permissionDecisionReason"] = render_msg(join_msgs(msgs), "block", True, True) if guard_said else p.reason[:1500]
        else:
            # Ask: the user reads permissionDecisionReason; the agent gets the same lines plus what to do next via additionalContext
            # (in -p, where nobody can answer, it is also what the agent reads).
            joined = join_msgs(msgs) if msgs else hook_msg("check", "")
            hso["permissionDecisionReason"] = render_msg(joined, "ask")
            hso["additionalContext"] = render_msg(joined, "needs approval", True)
        out["hookSpecificOutput"] = hso
    if notice:
        # for the USER (systemMessage), not the model: fixed text, no command, no path, no instruction
        out["systemMessage"] = notice
        sys.stderr.write(notice + "\n")
    if out:
        print(json.dumps(out), flush=True)
    g.write()
    p.write()
    if final == "ask":
        # After the decision is out and the rows are written: remember the ask's rows so a PostToolUse can say the command ran. Bounded like a
        # ledger write, and it can only ever lose that outcome, never change what was printed.
        _under_budget(lambda: stash_ask(_CTX.get("tool_use_id"), [o.row_id for o in (g, p) if o.effect == "ask"]))
    sys.exit(0)


# ── outcome of an ask: PostToolUse / PostToolUseFailure (shrink plan 1.9) ───────────────────────────────────────────────
OUTCOME_EVENTS = ("PostToolUse", "PostToolUseFailure")
ASKED_LABEL = "asked_ran"
# Only names that are exactly this prefix + a plain id are ever pruned (a user's own file in a custom ledger directory never matches).
ASK_NOTE_PREFIX = "jev-ask-note-"
ASK_NOTE_NAME_RE = re.compile(re.escape(ASK_NOTE_PREFIX) + r"[A-Za-z0-9_-]{1,64}")
TOOL_USE_ID_RE = re.compile(r"[A-Za-z0-9_-]{1,64}")


def ask_note_path(tool_use_id):
    """Where the note for one asked tool call lives (the ledger's state dir; the name comes from the id alone), or None when `tool_use_id`
    is not a plain id of 1-64 letters, digits, `_` or `-`: an id with a separator, a dot or any other character is never turned into a path."""
    if _ledger is None or not isinstance(tool_use_id, str) or not TOOL_USE_ID_RE.fullmatch(tool_use_id):
        return None
    return os.path.join(_ledger.state_dir(), ASK_NOTE_PREFIX + tool_use_id)


def stash_ask(tool_use_id, row_ids):
    """Keep the ledger row ids of an ask (a list of UUIDs, nothing else) under the call's tool_use_id: private 0600 file, written
    atomically, in the ledger's own directory. Notes older than 14 days are removed (only a regular file named exactly `jev-ask-note-<id>`).
    Never raises."""
    ids = [i for i in row_ids if isinstance(i, str)]
    path = ask_note_path(tool_use_id)
    if path is None or not ids:
        return
    d, tmp = os.path.dirname(path), None
    try:
        if not _ledger._owned_dir(d):
            return
        tmp = "%s.%d.tmp" % (path, os.getpid())
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            os.write(fd, json.dumps({"v": 1, "ids": ids}).encode())
        finally:
            os.close(fd)
        os.replace(tmp, path)
        tmp = None
    except Exception:
        if tmp:
            try:
                os.unlink(tmp)
            except Exception:
                pass
        return
    try:
        now = time.time()
        for n in os.listdir(d):
            if ASK_NOTE_NAME_RE.fullmatch(n):
                st = os.lstat(os.path.join(d, n))
                if stat.S_ISREG(st.st_mode) and now - st.st_mtime > _ledger.MARKER_MAX_AGE:
                    os.unlink(os.path.join(d, n))
    except Exception:
        pass


def take_ask_note(tool_use_id):
    """The row ids stashed for `tool_use_id`, and the note is gone: it is renamed to a name only this process uses, so of two events for one
    call exactly one gets the ids (the other's rename finds nothing). [] when there is no note, or it is not a small regular file of ours
    holding at most two UUIDs (a symlink, a FIFO, another owner's file and garbage all give []). Never raises."""
    path = ask_note_path(tool_use_id)
    if path is None:
        return []
    mine = "%s.%d.claim" % (path, os.getpid())
    try:
        os.rename(path, mine)
    except Exception:
        return []
    try:
        fd = os.open(mine, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_size > 1024:
                return []
            data = json.loads(os.read(fd, 1024).decode("utf-8", "replace"))
        finally:
            os.close(fd)
        ids = data.get("ids") if isinstance(data, dict) else None
        if not isinstance(ids, list) or not 1 <= len(ids) <= 2 or not all(isinstance(i, str) and _ledger._UUID.match(i) for i in ids):
            return []
        return ids
    except Exception:
        return []
    finally:
        try:
            os.unlink(mine)
        except Exception:
            pass


def outcome_main(event):
    """PostToolUse / PostToolUseFailure: the tool call ran. If it was an ask (a note exists for its tool_use_id), append one `asked_ran`
    outcome row for each of the ask's ledger rows. Prints nothing, exits 0 whatever happens; an event with no note writes no row."""
    try:
        for decision_id in take_ask_note(event.get("tool_use_id")):
            _under_budget(lambda: _ledger.record_outcome(decision_id, ASKED_LABEL))
    except Exception:
        pass
    sys.exit(0)


def pre_tool_use(event):
    """The decision: judge the tool call the event describes, print the stricter of the guard's and the policy's answers, write the rows."""
    tool = event.get("tool_name", "")
    ti = event.get("tool_input") or {}
    policy_input = None
    if tool == "Bash" and ti.get("command"):
        args = {"tool": "Bash", "command": str(ti["command"])}
        if ti.get("description"):
            args["description"] = str(ti["description"])
        if str(event.get("cwd") or "").startswith("/"):
            policy_input = {"tool": "Bash", "command": str(ti["command"]), "cwd": str(event["cwd"]), "host": _CTX["host"]}
    elif tool in ("Read", "NotebookRead") and (ti.get("file_path") or ti.get("notebook_path")):
        args = {"tool": "Read", "file_path": str(ti.get("file_path") or ti.get("notebook_path"))}
    elif tool == "Grep" and ti.get("pattern") and ti.get("output_mode") == "content":
        # output_mode defaults to files_with_matches (paths only, no content); only "content" mode prints
        # matching lines verbatim, so only that mode is judged as the grep command it is (R1 secret reader).
        args = {"tool": "Bash", "command": "grep -r %s %s" % (json.dumps(str(ti["pattern"])), json.dumps(str(ti.get("path") or ".")))}
    else:
        sys.exit(0)  # not a tool this guard covers
    _CTX["on"], _CTX["t0"], _CTX["session"], _CTX["tool_use_id"] = True, time.monotonic(), event.get("session_id"), event.get("tool_use_id")
    if event.get("cwd"):
        args["cwd"] = str(event["cwd"])
    home = os.environ.get("JEV_GUARD_HOME") or os.path.expanduser("~")
    if home and home != "~":
        args["home"] = home
    ask_at = parse_ask_at(os.environ.get("JEV_GUARD_ASK_AT"))
    if ask_at is not None:
        args["ask_at"] = ask_at

    policy = None
    if policy_input is not None and policy_has_trigger():
        policy = PolicyRun(policy_input, _CTX["t0"] + policy_timeout())
        policy.start()
    conclude(guard_outcome(args), policy)


def main():
    try:
        event = json.load(sys.stdin)
    except Exception:
        _CTX["on"], _CTX["t0"] = True, time.monotonic()  # this hook's own tool: the input was unusable, which is worth a row
        fail_open("stdin was not JSON", "client_input")
    if isinstance(event, dict) and event.get("hook_event_name") in OUTCOME_EVENTS:
        outcome_main(event)
    pre_tool_use(event)


if __name__ == "__main__":
    main()

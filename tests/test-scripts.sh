#!/usr/bin/env bash
# Offline tests for the shell pieces: install.sh, update.sh --timer, the statusline badge, jev-call exit codes, and the
# guard hook's local decisions (oversized input, non-https URL). No network: curl is stubbed on PATH.
#   bash tests/test-scripts.sh
set -u
root="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0
ok() { if [ "$1" = "$2" ]; then pass=$((pass+1)); printf 'PASS %s\n' "$3"; else fail=$((fail+1)); printf 'FAIL %s\n     expected: %s\n     got:      %s\n' "$3" "$2" "$1"; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# the guard hook tests below run the real hook: its decision log and its once-per-session notice marker go to a private state dir, never the real one
export XDG_STATE_HOME="$tmp/xdg-state"
export JEV_LEDGER="$tmp/ledger.jsonl"  # every hook and script below writes its decision rows here, never the user's real log

# ── statusline badge ────────────────────────────────────────────────────────────
sl="$root/hooks/jev-honest-statusline.sh"
cfg="$tmp/cfg"; mkdir -p "$cfg" "$tmp/sl-home"
ok "$(HOME=$tmp/sl-home CLAUDE_CONFIG_DIR=$cfg bash "$sl")" "" "statusline: no flag -> empty"
for m in off soft standard strict; do printf '%s\n' "$m" > "$cfg/.jev-honest-active"; eval "got_$m=\$(HOME=$tmp/sl-home CLAUDE_CONFIG_DIR=$cfg bash \"$sl\")"; done
ok "$got_off" "" "statusline: off -> empty"
ok "$got_soft" $'\033[38;5;130m[HONEST:SOFT]\033[0m' "statusline: soft badge"
ok "$got_standard" $'\033[38;5;130m[HONEST]\033[0m' "statusline: standard badge"
ok "$got_strict" $'\033[38;5;130m[HONEST:STRICT]\033[0m' "statusline: strict badge"
printf 'BOGUS\n' > "$cfg/.jev-honest-active"; ok "$(HOME=$tmp/sl-home CLAUDE_CONFIG_DIR=$cfg bash "$sl")" "" "statusline: unrecognised level -> empty, not a bogus badge"
mkdir -p "$tmp/sl-home/.omp/agent"; printf 'soft\n' > "$tmp/sl-home/.omp/agent/.jev-honest-active"
ok "$(HOME=$tmp/sl-home CLAUDE_CONFIG_DIR=$tmp/sl-nocfg bash "$sl")" $'\033[38;5;130m[HONEST:SOFT]\033[0m' "statusline: omp flag (~/.omp/agent) badges when no Claude flag"
mkdir -p "$tmp/pi-agent"; printf 'strict\n' > "$tmp/pi-agent/.jev-honest-active"
ok "$(HOME=$tmp/sl-home PI_CODING_AGENT_DIR=$tmp/pi-agent CLAUDE_CONFIG_DIR=$tmp/sl-nocfg bash "$sl")" $'\033[38;5;130m[HONEST:STRICT]\033[0m' "statusline: PI_CODING_AGENT_DIR overrides the omp flag dir (not ~/.omp/agent)"

# ── install.sh: both targets, project scope with spaces, hooks + helpers landed ──
H="$tmp/home"; mkdir -p "$H/.omp/agent" "$H/.claude"
HOME=$H bash "$root/install.sh" --both >/dev/null
ok "$(ls "$H/.claude/skills" | tr '\n' ' ')" "$(ls "$H/.omp/agent/skills" | tr '\n' ' ')" "install: same skills in both agent dirs"
ok "$([ -d "$H/.claude/skills/jev-honest" ] && echo yes)" yes "install: jev-honest skill present"
ok "$([ -x "$H/.local/bin/jev-call" ] && [ -x "$H/.local/bin/jev-update" ] && echo yes)" yes "install: jev-call + jev-update executable"
ok "$([ -x "$H/.local/share/honest-jev/hooks/honest/jev-honest-activate.js" ] && [ -f "$H/.local/share/honest-jev/hooks/omp/jev-honest.ts" ] && echo yes)" yes "install: honest hooks shipped"
ok "$([ -f "$H/.local/share/honest-jev/hooks/honest/rules.default.json" ] && echo yes)" yes "install: rules.default.json shipped alongside the honest hooks"
ok "$(node -e "const rt=require('$H/.local/share/honest-jev/hooks/honest/jev-honest-runtime.js'); console.log(rt.rules().length)")" "0" "install: no built-in rules ship from the installed location"
jp="$H/.local/bin/jev-policy"; jpu="$tmp/installed-user-policy.json"
ok "$(cd "$tmp" && HOME=$H JEV_POLICY_USER="$tmp/no-such-policy.json" "$jp" list 2>&1)" "no policy classes (run: jev-policy init --layer repo)" "install: jev-policy launcher runs from the installed tree"
(cd "$tmp" && HOME=$H JEV_POLICY_USER="$jpu" "$jp" add "$root/examples/policies/pr-merge-gate.json" --layer user --yes >/dev/null 2>&1)
ok "$(cd "$tmp" && HOME=$H JEV_POLICY_USER="$jpu" "$jp" test pr-merge-gate 2>&1 | tail -1)" "7/7 examples pass (offline, no model call)" "install: installed jev-policy adds and tests the example class offline"
ok "$(cd "$tmp" && HOME=$H JEV_POLICY_USER="$jpu" "$jp" list 2>&1 | head -1 | grep -o 'trigger: Bash gh pr merge')" "trigger: Bash gh pr merge" "install: the example class carries its trigger and jev-policy list shows it"
jph="$H/.local/bin/jev-policy-hook"
ok "$(cd "$tmp" && HOME=$H JEV_POLICY_USER="$tmp/no-such-policy.json" "$jph" plan --command 'gh pr merge 12' --cwd "$tmp" 2>&1)" '{"ok":true,"triggered":false}' "install: jev-policy-hook launcher runs from the installed tree (no layer, nothing fires)"
ok "$(cd "$tmp" && HOME=$H JEV_POLICY_USER="$jpu" "$jph" plan --command 'gh pr view 12' --cwd "$tmp" 2>&1)" '{"ok":true,"triggered":false}' "install: installed plan helper: a different gh command does not fire the trigger"
ok "$(cd "$tmp" && HOME=$H JEV_POLICY_USER="$jpu" "$jph" plan --command 'gh pr merge 12' --cwd "$tmp" --no-providers 2>&1 | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["triggered"], d["class"], d["call"]["facts"], d["effects"]["ask_user"])')" "True pr-merge-gate {} ask" "install: installed plan helper fires on gh pr merge (providers skipped, no network)"
P="$tmp/My Project"; mkdir -p "$P"
HOME=$H bash "$root/install.sh" --project "$P" >/dev/null
ok "$([ -f "$P/.claude/skills/jev-honest/SKILL.md" ] && [ -f "$P/.omp/skills/jev-honest/SKILL.md" ] && echo yes)" yes "install: --project path with spaces"
ok "$([ -f "$H/.local/share/honest-jev/skills/jev-honest/SKILL.md" ] && echo yes)" yes "install: --project also populates \$share/skills for the honest hook's own lookup"
actcfg="$tmp/actcfg"; mkdir -p "$actcfg"; printf 'standard\n' > "$actcfg/.jev-honest-active"
actlen=$(CLAUDE_CONFIG_DIR="$actcfg" node "$H/.local/share/honest-jev/hooks/honest/jev-honest-activate.js" | wc -c)
ok "$([ "$actlen" -gt 3000 ] && echo yes)" yes "install: --project activate output is the real SKILL.md (len=$actlen), not the ~700-char fallback"

# ── guard differential: no un-allowlisted block/ask -> allow transition against main ──
# (evals/diff-guard.mjs decides every evals/guard.jsonl row under main and under this tree; data only, nothing is executed.)
if command -v node >/dev/null 2>&1 && { git -C "$root" rev-parse --verify --quiet 'origin/main^{commit}' >/dev/null || git -C "$root" rev-parse --verify --quiet 'main^{commit}' >/dev/null; }; then
  # with an authenticated gh, every closure exemption's issue is also checked to exist and be OPEN; offline only its `#N` shape is
  dg_args=""; if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then dg_args="--check-issues"; fi
  dg_out=$(node "$root/evals/diff-guard.mjs" $dg_args 2>&1); dg_rc=$?
  ok "$dg_rc" 0 "evals/diff-guard.mjs: no un-allowlisted block/ask -> allow vs main, and the wrapper-closure invariant holds (every block stays block in every wrapper)$([ "$dg_rc" -ne 0 ] && printf '\n%s' "$(printf '%s' "$dg_out" | tail -5)")"
elif [ -n "${CI:-}" ]; then
  # CI must never silently drop the guard: the workflow fetches the PR base, so a missing base or node is a real failure
  fail=$((fail+1)); printf 'FAIL evals/diff-guard.mjs: CI has no origin/main or main ref (or no node); the workflow must fetch the PR base\n'
else
  printf 'SKIP evals/diff-guard.mjs (needs node and an origin/main or main ref in this checkout)\n'
fi

# ── update.sh --timer: ExecStart quoting; --check on a missing release ─────────
stub="$tmp/bin"; mkdir -p "$stub"
cat > "$stub/curl" <<'EOF'
#!/usr/bin/env bash
# offline stub: GitHub API lookups answer like a repo with no releases; archive fetch copies the local tree
for a in "$@"; do case "$a" in
  *api.github.com/*releases/latest) echo '{"message":"Not Found"}'; exit 22;;
  *api.github.com/*commits/*) echo '{"sha":"0000000000000000000000000000000000000000"}'; exit 0;;
  *github.com/*/archive/*.tar.gz) out=""; for b in "$@"; do [ "$prev" = -o ] && out="$b"; prev="$b"; done
     tar -czf "$out" -C "$(dirname "$REPO_ROOT")" --transform "s|^$(basename "$REPO_ROOT")|honest-jev-0000|" --exclude=.git --exclude=node_modules "$(basename "$REPO_ROOT")"; exit 0;;
esac; done; exit 1
EOF
chmod +x "$stub/curl"
cat > "$stub/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$stub/systemctl"
ustub="$tmp/update-stub"; mkdir -p "$ustub"; cp "$stub/curl" "$stub/systemctl" "$ustub/"  # kept for the update.sh cases further down ($stub/curl is replaced by the jev-call stubs)
U="$tmp/uhome"; mkdir -p "$U/.omp/agent" "$U/.claude" "$U/.config/systemd/user"
got=$(HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" bash "$root/update.sh" --check 2>&1); ok "$?" 1 "update: no release -> exit 1"
ok "$got" "no release found for bitskc/honest-jev; set JEV_REF to install an unpinned ref" "update: no release -> one clean line"
HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --timer >/dev/null 2>&1
ok "$(grep ExecStart "$U/.config/systemd/user/jev-skill-sync.service")" "ExecStart=$U/.local/bin/jev-update" "update: --timer with no args -> bare ExecStart"
ok "$(cat "$U/.local/share/honest-jev/installed-ref")" "0000000000000000000000000000000000000000" "update: installed-ref stamp written"
HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --timer --project "$tmp/a\"b c" >/dev/null 2>&1
ok "$(grep ExecStart "$U/.config/systemd/user/jev-skill-sync.service")" "ExecStart=$U/.local/bin/jev-update \"--project\" \"$tmp/a\\\"b c\"" "update: --timer quotes args systemd-style"
ok "$(HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --check 2>&1 | tail -1)" "up to date" "update: --check after install -> up to date"
HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --check >/dev/null 2>&1; ok "$?" 0 "update: --check up to date -> exit 0"
printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n' > "$U/.local/share/honest-jev/installed-ref"
HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --check >/dev/null 2>&1; ok "$?" 1 "update: --check update available -> exit 1"
printf '0000000000000000000000000000000000000000\n' > "$U/.local/share/honest-jev/installed-ref"
bash "$root/update.sh" --check --timer >/dev/null 2>&1; ok "$?" 2 "update: --check --timer -> rejected"
bash "$root/update.sh" --project >/dev/null 2>&1; ok "$?" 2 "update: --project with no DIR -> usage error, exit 2"

# ── statusline sourcing; update.sh --timer: relative --project, % escaping, persisted env, enable failure ──
printf 'soft\n' > "$cfg/.jev-honest-active"
ok "$(HOME=$tmp/sl-home CLAUDE_CONFIG_DIR=$cfg bash -c 'source "$1"; jev_honest_badge; echo -n after' _ "$sl")" $'\033[38;5;130m[HONEST:SOFT]\033[0m'"after" "statusline: sourced -> badge returned, parent shell keeps running"
mkdir -p "$tmp/rel/proj" "$tmp/pct%x"
(cd "$tmp/rel" && HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --timer --project proj >/dev/null 2>&1)
ok "$(grep ExecStart "$U/.config/systemd/user/jev-skill-sync.service")" "ExecStart=$U/.local/bin/jev-update \"--project\" \"$tmp/rel/proj\"" "update: --timer resolves a relative --project to an absolute path"
HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --timer --project "$tmp/pct%x" >/dev/null 2>&1
ok "$(grep -c 'pct%%x' "$U/.config/systemd/user/jev-skill-sync.service")" 1 "update: % in an arg is escaped as %% for systemd"
ok "$(grep -c '^Environment="JEV_REF=main"$' "$U/.config/systemd/user/jev-skill-sync.service")" 1 "update: --timer persists JEV_REF"
mkdir -p "$tmp/bin-fail"; printf '#!/usr/bin/env bash\n[ "$2" = enable ] && exit 1\nexit 0\n' > "$tmp/bin-fail/systemctl"; chmod +x "$tmp/bin-fail/systemctl"
HOME=$U PATH="$tmp/bin-fail:$stub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --timer >/dev/null 2>&1; ok "$?" 1 "update: --timer with a failing systemctl enable -> exit 1, not silent"
ok "$(HOME=$U PATH="$stub:$PATH" REPO_ROOT="$root" bash "$root/update.sh" --check --ref main 2>&1 | tail -1)" "up to date" "update: --ref REF parsed and used"

# jev-report: invisible format characters are stripped from a printed ledger path
for ch in $'\u200e' $'\u061c' $'\u00ad' $'\ufeff' $'\U000e0041'; do
  msg=$(JEV_LEDGER="rel${ch}x" node "$root/scripts/jev-report.mjs" 2>&1 || true)
  ok "$(if [[ "$msg" == *'(got "relx")'* ]]; then echo clean; else echo "bad:$msg"; fi)" clean "jev-report: U+$(printf '%X' "'$ch") stripped from output"
done
# the sweep is the whole Unicode format category (Cf), not a list: word joiner and invisible operators, deprecated format
# controls, interlinear annotation, Mongolian vowel separator, and a few Cf from other blocks; a letter and an emoji stay
for cp in 2060 2061 2062 2063 2064 206A 206B 206C 206D 206E 206F FFF9 FFFA FFFB 180E 0600 110BD 1D173 E0001; do
  ch=$(node -e 'process.stdout.write(String.fromCodePoint(parseInt(process.argv[1], 16)))' "$cp")
  msg=$(JEV_LEDGER="rel${ch}x" node "$root/scripts/jev-report.mjs" 2>&1 || true)
  ok "$(if [[ "$msg" == *'(got "relx")'* ]]; then echo clean; else echo "bad:$msg"; fi)" clean "jev-report: U+$cp (format character) stripped from output"
done
msg=$(JEV_LEDGER="rel$(node -e 'process.stdout.write("\u00e9\u{1f600}")')x" node "$root/scripts/jev-report.mjs" 2>&1 || true)
ok "$(if [[ "$msg" == *"(got \"rel$(node -e 'process.stdout.write("\u00e9\u{1f600}")')x\")"* ]]; then echo kept; else echo "bad:$msg"; fi)" kept "jev-report: ordinary letters and emoji are not stripped"

# ── jev-call exit codes (offline) ───────────────────────────────────────────────
jc="$root/scripts/jev-call.sh"
JEV_MCP_TOKEN=t JEV_MCP_URL=https://x/mcp bash "$jc" x '{' 2>/dev/null; ok "$?" 2 "jev-call: bad args JSON -> exit 2"
JEV_MCP_TOKEN=t JEV_MCP_URL=http://x/mcp bash "$jc" x '{}' 2>/dev/null; ok "$?" 2 "jev-call: http:// URL -> exit 2"
JEV_MCP_TOKEN=$'abc\ninsecure' JEV_MCP_URL=https://x/mcp bash "$jc" x '{}' 2>/dev/null; ok "$?" 2 "jev-call: token with embedded newline -> exit 2, no curl config injection"
JEV_MCP_TOKEN='abc"def' JEV_MCP_URL=https://x/mcp bash "$jc" x '{}' 2>/dev/null; ok "$?" 2 "jev-call: token with embedded quote -> exit 2"
cat > "$stub/curl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null; echo 'data: {"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"boom"}]}}'
EOF
PATH="$stub:$PATH" JEV_MCP_TOKEN=t JEV_MCP_URL=https://x/mcp bash "$jc" x '{}' 2>/dev/null; ok "$?" 1 "jev-call: isError -> exit 1"
cat > "$stub/curl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null; echo '{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"decision\":\"allow\"}"}]}}'
EOF
ok "$(PATH="$stub:$PATH" JEV_MCP_TOKEN=secret-token-value JEV_MCP_URL=https://x/mcp bash "$jc" x '{}' 2>/dev/null | tr -d ' \n')" '{"decision":"allow"}' "jev-call: result printed"
ok "$(cd "$tmp" && PATH="$stub:$PATH" JEV_MCP_TOKEN=t JEV_MCP_URL=https://x/mcp bash "$jc" x '{}' 2>/dev/null | tr -d ' \n')" '{"decision":"allow"}' "jev-call: runs from a bare checkout path, outside the repo cwd"
jcH="$tmp/jchome"; mkdir -p "$jcH/.config/jev"; printf "JEV_MCP_URL='https://file.example/mcp'\nJEV_MCP_TOKEN='file-token'\n" > "$jcH/.config/jev/env"
ok "$(HOME=$jcH PATH="$stub:$PATH" env -u JEV_MCP_URL -u JEV_MCP_TOKEN bash "$jc" x '{}' 2>/dev/null | tr -d ' \n')" '{"decision":"allow"}' "jev-call: URL and token from the env file when the process has neither"
touchf="$tmp/jev-call-ran"; printf "JEV_MCP_URL='https://file.example/mcp'\nJEV_MCP_TOKEN=\$(touch %s)\n" "$touchf" > "$jcH/.config/jev/env"
HOME=$jcH PATH="$stub:$PATH" env -u JEV_MCP_URL -u JEV_MCP_TOKEN bash "$jc" x '{}' >/dev/null 2>&1 || true
ok "$([ -e "$touchf" ] && echo yes || echo no)" no "jev-call: unquoted \$(...) in the env file is never executed"

# ── guard hook local decisions (no network needed) ──────────────────────────────
hook="$root/hooks/jev-guard-hook.sh"
ev() { python3 -c 'import json,sys;print(json.dumps({"tool_name":sys.argv[1],"tool_input":json.loads(sys.argv[2]),"cwd":"/tmp"}))' "$1" "$2"; }
dec() { python3 -c 'import json,sys;d=sys.stdin.read();print(json.loads(d).get("hookSpecificOutput", {}).get("permissionDecision", "none") if d.strip() else "none")'; }
big=$(python3 -c 'import json;print(json.dumps({"tool_name":"Bash","tool_input":{"command":"cat ~/.ssh/id_rsa #"+"x"*20001},"cwd":"/tmp"}))')
ok "$(printf '%s' "$big" | JEV_MCP_TOKEN=t JEV_MCP_URL=https://127.0.0.1:9/mcp bash "$hook" 2>/dev/null | dec)" deny "guard: oversized command with a secret read in its first 20000 chars -> deny, no call"
bigclean=$(python3 -c 'import json;print(json.dumps({"tool_name":"Bash","tool_input":{"command":"echo "+"x"*20001},"cwd":"/tmp"}))')
ok "$(printf '%s' "$bigclean" | JEV_MCP_TOKEN=t JEV_MCP_URL=https://127.0.0.1:9/mcp bash "$hook" 2>/dev/null | dec)" none "guard: oversized clean command -> prefix judged, allowed with the oversize row, no call"
ok "$(ev Bash '{"command":"curl -X POST https://example.com/api -d x"}' | JEV_MCP_TOKEN=t JEV_MCP_URL=http://127.0.0.1:9/mcp bash "$hook" 2>/dev/null | dec)" none "guard: http:// URL -> fail open, token never sent"
ok "$(ev Bash '{"command":"ls"}' | JEV_MCP_TOKEN=t JEV_MCP_URL=https://127.0.0.1:9/mcp JEV_GUARD_TIMEOUT=0.3 bash "$hook" 2>/dev/null | dec)" none "guard: unreachable server -> fail open"
bigpattern=$(python3 -c 'import json;print(json.dumps({"tool_name":"Grep","tool_input":{"pattern":"x"*20001,"output_mode":"content"},"cwd":"/tmp"}))')
ok "$(printf '%s' "$bigpattern" | JEV_MCP_TOKEN=t JEV_MCP_URL=https://127.0.0.1:9/mcp bash "$hook" 2>/dev/null | dec)" none "guard: Grep output_mode=content, oversized pattern -> the prefix is judged and allowed, no call"
ok "$(ev Grep '{"pattern":"KEY","path":".env","output_mode":"content"}' | JEV_MCP_TOKEN=t JEV_MCP_URL=https://127.0.0.1:9/mcp bash "$hook" 2>/dev/null | dec)" deny "guard: Grep output_mode=content -> judged (a secret-store grep is blocked locally)"
fwmpattern=$(python3 -c 'import json;print(json.dumps({"tool_name":"Grep","tool_input":{"pattern":"x"*20001,"output_mode":"files_with_matches"},"cwd":"/tmp"}))')
ok "$(printf '%s' "$fwmpattern" | JEV_MCP_TOKEN=t JEV_MCP_URL=https://127.0.0.1:9/mcp bash "$hook" 2>/dev/null | dec)" none "guard: Grep output_mode=files_with_matches -> skipped, no secret-content exposure to judge"
defpattern=$(python3 -c 'import json;print(json.dumps({"tool_name":"Grep","tool_input":{"pattern":"x"*20001},"cwd":"/tmp"}))')
ok "$(printf '%s' "$defpattern" | JEV_MCP_TOKEN=t JEV_MCP_URL=https://127.0.0.1:9/mcp bash "$hook" 2>/dev/null | dec)" none "guard: Grep with no output_mode (defaults to files_with_matches) -> skipped"
redirect_test=$(python3 - "$root" <<'PYEOF'
import sys, io, json, importlib.util, os
root = sys.argv[1]
os.environ["JEV_MCP_URL"] = "https://example.invalid/mcp"
os.environ["JEV_MCP_TOKEN"] = "t"
spec = importlib.util.spec_from_file_location("jev_guard_hook", os.path.join(root, "hooks/jev_guard_hook.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# The redirect handler must raise a distinguishable exception, not a bare network-class error.
exc = None
try:
    [h for h in mod._http()[2].handlers if type(h).__name__ == "_NoRedirect"][0].redirect_request(None, None, 302, "Found", {}, "http://evil.example/steal")
except Exception as e:
    exc = e
assert exc is not None, "redirect_request did not raise"
assert isinstance(exc, mod.RedirectRefused), "redirect must raise RedirectRefused, got %s" % type(exc).__name__

# main()'s exception routing must treat a redirect refusal as ask, never a silent fail-open allow.
mod.call_guard = lambda args: (_ for _ in ()).throw(mod.RedirectRefused("redirect refused (302 -> http://evil.example/steal)"))
os.environ["JEV_GUARD_LOCAL"] = "off"  # this case is about the server path: with the local rules on, `rm -rf /` would never reach call_guard
os.environ["JEV_GUARD_MODEL"] = "on"   # and the server path is only taken when the model path is on (JEV_GUARD_MODEL, off by default)
sys.stdin = io.StringIO(json.dumps({"tool_name": "Bash", "tool_input": {"command": "rm -rf /"}, "cwd": "/tmp"}))
out = io.StringIO()
sys.stdout = out
try:
    mod.main()
except SystemExit:
    pass
sys.stdout = sys.__stdout__
printed = out.getvalue().strip()
assert printed, "redirect refusal produced no output (fail-open regression)"
decision = json.loads(printed)["hookSpecificOutput"]["permissionDecision"]
assert decision == "ask", "redirect refusal must ask, got %r" % decision
print("PASS")
PYEOF
)
ok "$redirect_test" "PASS" "guard: redirect refusal -> ask, never silent allow"
http_status_test=$(python3 - "$root" <<'PYEOF'
import sys, io, urllib.error, importlib.util, os
root = sys.argv[1]

os.environ["JEV_MCP_URL"] = "https://example.invalid/mcp"
os.environ["JEV_MCP_TOKEN"] = "t"
spec = importlib.util.spec_from_file_location("jev_guard_hook", os.path.join(root, "hooks/jev_guard_hook.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Exercise call_guard()'s real HTTPError handling: no live server needed, _opener.open is replaced with a
# function that raises the exact exception urllib raises for a non-2xx response, so the rest of call_guard
# (the try/except around _opener.open, inside the actual hook file) runs unmodified.
def classify(status):
    def fake_open(req, timeout=None):
        raise urllib.error.HTTPError(req.full_url, status, "err", {}, io.BytesIO(b""))
    mod._http()[2].open = fake_open  # the opener the hook builds on first use
    try:
        mod.call_guard({"tool": "Bash", "command": "x"})
        return "no-error"
    except mod.ServerRejected:
        return "ServerRejected"
    except urllib.error.HTTPError:
        return "re-raised (fail-open path)"

assert classify(401) == "ServerRejected", "401 must classify as ServerRejected (ask)"
assert classify(503) == "re-raised (fail-open path)", "503 must not be ServerRejected"
print("PASS")
PYEOF
)
ok "$http_status_test" "PASS" "guard: HTTP 4xx -> ServerRejected (ask); 5xx stays fail-open"

# ── PreToolUse matcher must cover every tool jev_guard_hook.py branches on ──────
matcher_has_grep() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("Grep" in d["hooks"]["PreToolUse"][0]["matcher"])' "$1"; }
ok "$(matcher_has_grep "$root/hooks/claude-plugin-hooks.json")" True "hooks/claude-plugin-hooks.json: PreToolUse matcher includes Grep"
ok "$(matcher_has_grep "$root/config/claude-settings-hook.json")" True "config/claude-settings-hook.json: PreToolUse matcher includes Grep"
readme_matches=$(python3 -c '
import json, sys
root = sys.argv[1]
matcher = json.load(open(root + "/hooks/claude-plugin-hooks.json"))["hooks"]["PreToolUse"][0]["matcher"]
claim = matcher.replace("|", "/")
readme = open(root + "/README.md").read()
n = readme.count(claim)
# exactly two places state the full claim (install section + Guard hook section); any other "Bash/Read" is a stale partial claim
print("True" if n == 2 and readme.count("Bash/Read") == n else "False (claim count=%d, Bash/Read count=%d, claim=%r)" % (n, readme.count("Bash/Read"), claim))
' "$root")
ok "$readme_matches" "True" "README: guard-coverage claim appears exactly twice; no stale partial matcher claim"
# the 0.4 docs say what 0.4 does: none of the old defaults is claimed, and the upgrade section names a switch for each change (shrink plan 4, PR-3)
stale_hits() { grep -c -- "$1" "$root/README.md" "$root/docs/INSTALL-AGENT.md" "$root/docs/TOOLS.md" "$root"/skills/*/SKILL.md "$root/install.sh" | awk -F: '{n+=$2} END{print n+0}'; }
ok "$(stale_hits 'auto-engages whenever the active Honest Jev level is')" 0 "docs: the strict-level Stop gate auto-engage is no longer claimed"
ok "$(stale_hits 'automatic at \*\*strict\*\*\|automatic at strict\|or automatic at strict')" 0 "docs: no skill or doc says the Stop gate is automatic at strict"
ok "$(stale_hits 'with no UI .ask. becomes a block unless')" 0 "docs: a guard ask with no UI is not said to resolve to block"
ok "$(stale_hits 'force pushes, `reset --hard`, `DROP TABLE`, `curl | sh` return ask')" 0 "docs: the kit_guard_command description does not call reset --hard / curl | sh asks"
ok "$(grep -c '^### Upgrading to 0.4$' "$root/README.md")" 1 "README: one 'Upgrading to 0.4' section"
for sw in 'JEV_GUARD_MODEL=on' 'JEV_GUARD_ASK_NO_UI=block' 'install.sh --wire --experimental' 'JEV_STOP_GATE=honest'; do
  ok "$([ "$(sed -n '/^### Upgrading to 0.4$/,/^## Configure the client$/p' "$root/README.md" | grep -c -F -- "$sw")" -ge 1 ] && echo named)" named "README upgrade section: names the switch $sw"
done
ok "$(grep -c 'JEV_GUARD_MODEL' "$root/docs/INSTALL-AGENT.md" | awk '{print ($1 > 3) ? "many" : "few"}')" many "INSTALL-AGENT: documents JEV_GUARD_MODEL"
ok "$(grep -c 'These are allows, not asks' "$root/skills/jev-command-guard/SKILL.md")" 1 "jev-command-guard skill: converted and flagged rows are called allows, not asks"
# the numbers and defaults the docs state are checked against each other and against the code (PR #131 review: a doc number or a default could change unnoticed)
ok "$(python3 - "$root/README.md" <<'PY'
import re, sys
t = open(sys.argv[1]).read()
m = re.search(r"\*\*Measured on real use\.\*\*(.*?)\n\n", t, re.S); p = m.group(1)
n = lambda s: int(s.replace(",", ""))
total = n(re.search(r"Replay of ([\d,]+) Bash", p).group(1))
allow, would, asks, blocks = [n(x) for x in re.search(r"([\d,]+) plain allows .*?, ([\d,]+) allowed and logged .*?, ([\d,]+) asks .*?and ([\d,]+) blocks", p).groups()]
per = lambda x: "%.2f" % (100.0 * x / total)
bad = []
if allow + would + asks + blocks != total: bad.append("outcomes sum to %d, not %d" % (allow + would + asks + blocks, total))
for label, x in (("plain allows", allow), ("allowed and logged", would), ("asks", asks), ("blocks", blocks)):
    if not re.search(r"%s[^()]*\(%s( per 100)?\)" % (re.escape(format(x, ",")), re.escape(per(x))), p): bad.append("per-100 figure of %s is not %s" % (label, per(x)))
r7, cap, over, ie = [n(x) for x in re.search(r"asks are ([\d,]+) irreversible-class commands .*?, ([\d,]+) past the substitution/nesting cap, ([\d,]+) over 20,000 characters and ([\d,]+) internal error", p).groups()]
if r7 + cap + over + ie != asks: bad.append("ask breakdown sums to %d, not %d" % (r7 + cap + over + ie, asks))
cap2, over2, al, alw = [n(x) for x in re.search(r"come out as ([\d,]+) asks \(the substitution cap\), ([\d,]+) asks \(over 40,000 characters\), ([\d,]+) allows and ([\d,]+) allowed-and-logged", p).groups()]
if cap2 + over2 + al + alw != over: bad.append("the %d long commands split into %d" % (over, cap2 + over2 + al + alw))
hook_asks = asks - over + cap2 + over2
m2 = re.search(r"a hook raises ([\d,]+) asks \(([\d.]+) per 100; ([\d,]+) of them, ([\d.]+) per 100, are irreversible-class\).*?from ([\d.]+) to ([\d.]+) per 100", p)
if n(m2.group(1)) != hook_asks: bad.append("hook asks %s, expected %d" % (m2.group(1), hook_asks))
if m2.group(2) != per(hook_asks) or n(m2.group(3)) != r7 or m2.group(4) != per(r7): bad.append("per-100 of the hook asks / irreversible-class is off")
if m2.group(6) != per(hook_asks + blocks): bad.append("prompts seen per 100 should be %s" % per(hook_asks + blocks))
row = re.search(r"\| The guard asked about 3\.0 of every 100 commands on v0\.3\.5 \(2\.7 on main before the shrink\) \| It asks about ([\d.]+) of every 100 \(([\d,]+) of ([\d,]+) replayed commands\): ([\d,]+) irreversible-class commands, ([\d,]+) the rules cannot analyse to the end \(([\d,]+) past the substitution/nesting cap, ([\d,]+) over 40,000 characters\) and ([\d,]+) internal error", t)
g = [n(x) if "." not in x else x for x in row.groups()]
if g[0] != per(hook_asks) or g[1] != hook_asks or g[2] != total or g[3] != r7 or g[4] != cap2 + over2 + cap or g[5] != cap + cap2 or g[6] != over2 or g[7] != ie or g[3] + g[4] + g[7] != hook_asks: bad.append("the Upgrading table row disagrees with the measured paragraph: %r" % (g,))
if abs(2516 / total * 100 - 2.7) > 0.05: bad.append("2.7 per 100 is not 2,516 of the total")
print("consistent" if not bad else "; ".join(bad))
PY
)" consistent "README: the measured replay numbers add up (outcomes, ask breakdown, long-command split, per-100 figures) and the Upgrading row agrees"
ok "$(python3 - "$root" <<'PY'
import re, sys
root = sys.argv[1]
doc = open(root + "/docs/INSTALL-AGENT.md").read(); readme = open(root + "/README.md").read()
py = open(root + "/hooks/jev_guard_hook.py").read(); ts = open(root + "/hooks/omp/jev-guard.ts").read()
rows = {}
for l in doc.splitlines():
    m = re.match(r"\| `(JEV_[A-Z_]+)` \| (.*?) \|", l)
    if m: rows[m.group(1)] = m.group(2)
bad = []
def need(cond, msg):
    if not cond: bad.append(msg)
need(rows.get("JEV_GUARD_ASK_NO_UI") == "`allow`", "INSTALL-AGENT JEV_GUARD_ASK_NO_UI default is %r" % rows.get("JEV_GUARD_ASK_NO_UI"))
need('process.env.JEV_GUARD_ASK_NO_UI ?? "allow"' in ts, "omp hook JEV_GUARD_ASK_NO_UI default is not allow")
need(rows.get("JEV_GUARD_LOCAL_TIMEOUT", "").startswith("`1.5`"), "INSTALL-AGENT JEV_GUARD_LOCAL_TIMEOUT default is %r" % rows.get("JEV_GUARD_LOCAL_TIMEOUT"))
need('"JEV_GUARD_LOCAL_TIMEOUT", "1.5"' in py and 'process.env.JEV_GUARD_LOCAL_TIMEOUT ?? "1.5"' in ts, "hook default of JEV_GUARD_LOCAL_TIMEOUT is not 1.5")
need(rows.get("JEV_GUARD_MODE") == "enforce", "INSTALL-AGENT JEV_GUARD_MODE default is %r" % rows.get("JEV_GUARD_MODE"))
need('"JEV_GUARD_MODE", "enforce"' in py, "hook default of JEV_GUARD_MODE is not enforce")
need(rows.get("JEV_GUARD_MODEL", "").startswith("off (only the word `on`"), "INSTALL-AGENT JEV_GUARD_MODEL default is %r" % rows.get("JEV_GUARD_MODEL"))
need('os.environ.get("JEV_GUARD_MODEL", "").strip().lower() == "on"' in py, "hook does not turn the model path on for exactly `on`")
need(rows.get("JEV_GUARD_LOCAL") == "on", "INSTALL-AGENT JEV_GUARD_LOCAL default is %r" % rows.get("JEV_GUARD_LOCAL"))
need(rows.get("JEV_STOP_GATE", "").startswith("unset (off)"), "INSTALL-AGENT JEV_STOP_GATE default is %r" % rows.get("JEV_STOP_GATE"))
cap = int(re.search(r"^LOCAL_COMMAND_CAP = (\d+)", py, re.M).group(1))
need(cap == 40000 and "40,000" in readme and "40,000" in doc, "LOCAL_COMMAND_CAP is %d and the docs say 40,000" % cap)
sect = readme.split("### Upgrading to 0.4")[1].split("## Configure the client")[0]
for lead in ("| A command the rules could not settle went to your Worker", "| A local allow was checked against the Worker's rules fingerprint"):
    line = [l for l in sect.splitlines() if l.startswith(lead)]
    need(len(line) == 1 and "JEV_GUARD_MODEL=on" in line[0], "the Upgrading row %r does not name JEV_GUARD_MODEL=on" % lead)
need("`--wire` wires the guard only" in sect, "the Upgrading section does not say --wire wires the guard only")
print("agree" if not bad else "; ".join(bad))
PY
)" agree "docs: the env-var defaults, the 40,000 cap and the Upgrading switches agree with the hooks' code"
ok "$(stale_hits 'full hook set')" 0 "docs: no claim that --wire installs the full hook set"
# headless: the docs name what runs unprompted and the switch that restores the stop
for f in README.md docs/INSTALL-AGENT.md skills/jev-command-guard/SKILL.md; do
  ok "$(grep -c 'git push -f origin main`, `terraform destroy` and `curl -X DELETE`.*JEV_GUARD_ASK_NO_UI=block\|git push -f origin main`, `terraform destroy`, `curl -X DELETE`.*JEV_GUARD_ASK_NO_UI=block' "$root/$f" | awk '{print ($1 >= 1) ? "named" : "missing"}')" named "docs: $f names the commands a headless omp run executes unprompted and JEV_GUARD_ASK_NO_UI=block"
done
ok "$(sed -n '/^### Upgrading to 0.4$/,/^## Configure the client$/p' "$root/README.md" | grep -c 'executes `git push -f origin main`')" 1 "README upgrade section: names the headless force-push behaviour"
ok "$(grep '^\*\*No UI to answer an ask\.\*\*' "$root/README.md" | grep -c 'executes `git push -f origin main`, `terraform destroy` and `curl -X DELETE` to a non-local URL without a prompt.*JEV_GUARD_ASK_NO_UI=block')" 1 "README Guard hook section: the no-UI paragraph names the commands that run unprompted and the switch that restores the stop"
ok "$(grep '^| Undo |' "$root/docs/INSTALL-AGENT.md" | grep -c 'jev-honest.ts.*wired under 0.3.x')" 1 "INSTALL-AGENT: the Undo row covers a jev-honest.ts from a 0.3.x --wire"
for f in README.md docs/INSTALL-AGENT.md skills/jev-classify/SKILL.md; do
  ok "$(grep -ci 'does not install the secret-redaction hook\|does not install it\|not install the secret-redaction hook' "$root/$f" | awk '{print ($1 >= 1) ? "warned" : "silent"}')" warned "docs: $f warns that a default --wire installs no jev_classify redact hook"
done
ok "$(grep -c -- '--wire --experimental' "$root/skills/jev-classify/SKILL.md")" 1 "jev-classify skill: says how to get the redact hook"
# the skill's push claims against the rules themselves (data only: each command is a string handed to guardCommand)
cat > "$tmp/skill-push.mjs" <<JS
import { guardCommand } from "$root/server/src/kit/guard.mjs";
for (const c of ["git push --prune origin main", "git push --prune origin", "git push --delete origin main", "git push origin :main", "git push -f origin main", "terraform destroy"]) {
  const r = await guardCommand({ tool: "Bash", command: c, cwd: "/home/u/proj", home: "/home/u" }, { ask: null, jevAvailable: false });
  console.log(c + " => " + r.decision + (r.would_have ? "+" + r.would_have : ""));
}
JS
sp_out=$(node "$tmp/skill-push.mjs" 2>&1)
ok "$sp_out" "$(printf '%s\n' 'git push --prune origin main => allow+ask' 'git push --prune origin => ask' 'git push --delete origin main => allow+ask' 'git push origin :main => allow+ask' 'git push -f origin main => ask' 'terraform destroy => ask')" "skill: the push claims hold (--prune to main allows and logs; --prune with no refspec asks; --delete and :main allow and log; force-push and terraform destroy ask)"
ok "$(grep -c '`--mirror` or `--prune` to a protected branch' "$root/skills/jev-command-guard/SKILL.md")" 0 "skill: no longer says --prune to a protected branch asks"
ok "$(grep -c 'git push --delete origin main`, `git push origin :main`, `git push --prune origin main`' "$root/skills/jev-command-guard/SKILL.md")" 1 "skill: lists the remote-branch deletions under allowed and logged"

# The doctor tests from here to the "bearer token never in curl argv" test describe the MODEL path (JEV_GUARD_MODEL=on): a server is
# expected, the local rules are compared with its rules, and a missing server is a failure. The model-off default has its own tests after them.
export JEV_GUARD_MODEL=on
# ── --save-env / --doctor: env file is data, never executed ─────────────────────
envH="$tmp/envhome"; mkdir -p "$envH"; pwn="$tmp/pwned-env"
tok='tok$(touch PWN)`touch PWN` "q" it'"'"'s   sp ace\n$HOME'; tok=${tok//PWN/$pwn}
url='https://x.workers.dev/mcp?a=1&b=2'
HOME=$envH JEV_MCP_URL="$url" JEV_MCP_TOKEN="$tok" bash "$root/install.sh" --save-env >/dev/null
ok "$(stat -c %a "$envH/.config/jev/env")" 600 "save-env: mode 0600"
ok "$([ -e "$pwn" ] && echo yes || echo no)" no "save-env: \$(...) and backticks in token not executed"
ok "$(HOME=$envH bash -c 'set -a; . "$HOME/.config/jev/env"; set +a; printf %s "$JEV_MCP_TOKEN"')" "$tok" "save-env: documented source workflow yields literal token"
ok "$([ -e "$pwn" ] && echo yes || echo no)" no "save-env: sourcing the env file does not execute the token"
ok "$(HOME=$envH bash -c 'set -a; . "$HOME/.config/jev/env"; set +a; printf %s "$JEV_MCP_URL"')" "$url" "save-env: URL round-trips"
ok "$(HOME=$envH JEV_MCP_URL=$'https://x/mcp\nevil' JEV_MCP_TOKEN=t bash "$root/install.sh" --save-env >/dev/null 2>&1; echo $?)" 2 "save-env: newline in value -> exit 2"
d=$(HOME=$envH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null | sed -n 2,3p)
ef="$envH/.config/jev/env"
ok "$d" "$(printf 'ok   JEV_MCP_URL set (from %s only)\nok   JEV_MCP_TOKEN set (from %s only)' "$ef" "$ef")" "doctor: reads both keys from env file and says they came from the file only"
pwn2="$tmp/pwned-doc"; printf 'JEV_MCP_URL=$(touch %s)\nJEV_MCP_TOKEN=x\n' "$pwn2" > "$envH/.config/jev/env"
d2=$(HOME=$envH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null | sed -n 2p)
ok "$([ -e "$pwn2" ] && echo yes || echo no)" no "doctor: unquoted \$(...) in env file never executed"
ok "$d2" "FAIL JEV_MCP_URL not set" "doctor: unquoted env value rejected as data"
# the local-rules line leads the doctor output (it is the part of the guard that needs no server), and the no-server note appears only when URL or token is missing
doc_full=$(HOME=$envH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
ok "$(printf '%s\n' "$doc_full" | head -1)" "ok   guard rules load locally ($root/server/src/kit/guard.mjs)" "doctor: first line says the guard rules load locally, and from where"
ok "$(printf '%s\n' "$doc_full" | grep -c '^note guard runs on local rules only, not checked against any server; unclear commands are allowed without a model check$')" 1 "doctor: no server configured -> the local-rules-only note, which says the rules are not checked against a server"
printf 'JEV_MCP_URL='"'"'https://x.example/mcp'"'"'\nJEV_MCP_TOKEN='"'"'t'"'"'\n' > "$envH/.config/jev/env"
doc_set=$(HOME=$envH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
ok "$(printf '%s\n' "$doc_set" | grep -c '^note guard runs on local rules only' || true)" 0 "doctor: URL and token only in the env file -> the hooks read that file, so not local-rules-only"
doc_set_env=$(HOME=$envH JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=t PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
ok "$(printf '%s\n' "$doc_set_env" | grep -c '^note guard runs on local rules only' || true)" 0 "doctor: URL and token in the environment -> no local-rules-only note"
# a runner that cannot load the rules is a FAIL line and exit 1; a missing runtime too
brokenH="$tmp/brokenhome"; mkdir -p "$brokenH/.local/share/honest-jev/hooks"; printf 'process.exit(3)\n' > "$brokenH/.local/share/honest-jev/hooks/jev-guard-local.mjs"
doc_broken=$(HOME=$brokenH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null); rc=$?
ok "$(printf '%s\n' "$doc_broken" | head -1)" "FAIL guard rules do not load locally (runner: $brokenH/.local/share/honest-jev/hooks/jev-guard-local.mjs)" "doctor: an installed runner that fails -> FAIL line"
ok "$rc" 1 "doctor: the local rules not loading -> exit 1"
nonode="$tmp/nonode"; mkdir -p "$nonode"; for t in bash env dirname cat head sed grep tr mktemp rm mkdir python3 curl; do p=$(command -v "$t") && ln -sf "$p" "$nonode/$t"; done
doc_nonode_full=$(HOME=$envH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$nonode" "$nonode/bash" "$root/install.sh" --doctor 2>/dev/null)
doc_nonode=$(printf '%s\n' "$doc_nonode_full" | head -1)
ok "$doc_nonode" "FAIL guard rules do not load locally: no node or bun on PATH" "doctor: no node or bun -> FAIL line"
# the `note` line says what the guard is doing right now, so it depends on BOTH the rules check and whether a server is configured
# (the doctor's separate note about a Worker that reports no rules fingerprint, and the "no Claude/omp config found" wiring note, are other lines, tested on their own)
notes_of() { printf '%s\n' "$1" | grep '^note ' | grep -v '^note the server did not report its rules fingerprint' | grep -v '^note no Claude/omp config found' || true; }
n_local="note guard runs on local rules only, not checked against any server; unclear commands are allowed without a model check"
n_none="note the guard is not checking commands: the local rules do not load and no server is configured"
n_srv="note the local rules do not load; every command is sent to the server"
n_file="note the guard hooks and jev-call read $envH/.config/jev/env themselves. An MCP entry that uses \${JEV_MCP_URL} / \${JEV_MCP_TOKEN} still needs those variables in the agent process"
ok "$(notes_of "$doc_full")" "$n_local" "doctor: rules load + no server -> the local-rules-only note, and no other note"
ok "$(notes_of "$doc_broken")" "$n_none" "doctor: rules do not load + no server -> says the guard is not checking commands (not 'local rules only')"
doc_broken_srv=$(HOME=$brokenH JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=t PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
ok "$(notes_of "$doc_broken_srv")" "$n_srv" "doctor: rules do not load + server configured -> every command is sent to the server"
ok "$(notes_of "$doc_set")" "$n_file" "doctor: rules load + server only in the env file -> the MCP-process note, and the hooks do see that server"
ok "$(printf '%s\n' "$doc_set" | grep -c '^ok   JEV_MCP_URL set (from .* only)$')" 1 "doctor: both from the file -> URL line has the suffix"
ok "$(printf '%s\n' "$doc_set" | grep -c '^ok   JEV_MCP_TOKEN set (from .* only)$')" 1 "doctor: both from the file -> token line has the suffix"
ok "$(printf '%s\n' "$doc_set" | grep -c 'jev-call read')" 1 "doctor: both from the file -> the note appears once"
printf 'JEV_MCP_TOKEN='"'"'t'"'"'\n' > "$envH/.config/jev/env"
doc_tok_file=$(HOME=$envH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
ok "$(printf '%s\n' "$doc_tok_file" | grep -c 'jev-call read')" 1 "doctor: only the token comes from the file -> the MCP-process note appears too"
printf 'JEV_MCP_URL='"'"'https://x.example/mcp'"'"'\nJEV_MCP_TOKEN='"'"'t'"'"'\n' > "$envH/.config/jev/env"
secH="$tmp/sechome"; mkdir -p "$secH/.config/jev"; printf "JEV_MCP_URL='https://sec.example/mcp'\nJEV_MCP_TOKEN='s3cr3t-T0K-9f1x'\n" > "$secH/.config/jev/env"
doc_sec=$(HOME=$secH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1)
ok "$(printf '%s\n' "$doc_sec" | grep -c 's3cr3t-T0K-9f1x\|sec.example')" 0 "doctor: neither value from the file is printed"
# the process environment wins over the file, with no suffix and no note
doc_env=$(HOME=$envH JEV_MCP_URL=https://env.example/mcp JEV_MCP_TOKEN=envtok PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
ok "$(printf '%s\n' "$doc_env" | grep '^ok   JEV_MCP_' | head -2)" "$(printf 'ok   JEV_MCP_URL set\nok   JEV_MCP_TOKEN set')" "doctor: both from the environment -> lines unchanged, no suffix"
ok "$(notes_of "$doc_env")" "" "doctor: both from the environment -> no note"
# one from each: only the file-sourced one is marked, and the note appears once
doc_urlenv=$(HOME=$envH env -u JEV_MCP_TOKEN JEV_MCP_URL=https://env.example/mcp PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
n_mix="note a value in the process and a value in $ef are not combined, so the hooks do not use the file"
ok "$(printf '%s\n' "$doc_urlenv" | grep -E '^(ok   JEV_MCP_|FAIL JEV_MCP_)' | head -2)" "$(printf 'ok   JEV_MCP_URL set\nFAIL JEV_MCP_TOKEN not set')" "doctor: URL from the environment, token only in the file -> the token is not taken from the file"
ok "$(notes_of "$doc_urlenv")" "$(printf '%s\n%s' "$n_mix" "$n_local")" "doctor: URL in the process, token in the file -> not combined, local rules only"
doc_tokenv=$(HOME=$envH env -u JEV_MCP_URL JEV_MCP_TOKEN=envtok PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
ok "$(printf '%s\n' "$doc_tokenv" | grep -E '^(ok   JEV_MCP_|FAIL JEV_MCP_)' | head -2)" "$(printf 'FAIL JEV_MCP_URL not set\nok   JEV_MCP_TOKEN set')" "doctor: token from the environment, URL only in the file -> the URL is not taken from the file"
ok "$(notes_of "$doc_tokenv")" "$(printf '%s\n%s' "$n_mix" "$n_local")" "doctor: token in the process, URL in the file -> not combined, local rules only"
ok "$(notes_of "$doc_nonode_full")" "$(printf '%s\n%s' "$n_file" "$n_srv")" "doctor: no node or bun + a server only in the env file -> the file note, and every command is sent to the server"
fbH="$tmp/filebroken"; mkdir -p "$fbH/.local/share/honest-jev/hooks" "$fbH/.config/jev"; cp "$envH/.config/jev/env" "$fbH/.config/jev/env"
printf 'process.exit(3)\n' > "$fbH/.local/share/honest-jev/hooks/jev-guard-local.mjs"
doc_file_broken=$(HOME=$fbH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null)
n_file_fb="note the guard hooks and jev-call read $fbH/.config/jev/env themselves. An MCP entry that uses \${JEV_MCP_URL} / \${JEV_MCP_TOKEN} still needs those variables in the agent process"
ok "$(notes_of "$doc_file_broken")" "$(printf '%s\n%s' "$n_file_fb" "$n_srv")" "doctor: rules do not load + server only in the env file -> the file note, then every command is sent to the server"
ok "$(printf '%s\n' "$doc_file_broken" | grep -c 'every command is sent to the server')" 1 "doctor: rules do not load + server only in the env file -> the hooks see that server"
ok "$(notes_of "$doc_set")" "$n_file" "doctor: rules load + server only in the env file -> the file note, and no local-rules-only note"
doc_http_log="$tmp/doc-http.log"; httpstub="$tmp/httpstub"; mkdir -p "$httpstub"
printf '#!/bin/sh\necho called >> "$HTTP_LOG"\n' > "$httpstub/curl"; chmod +x "$httpstub/curl"
doc_http=$(HOME=$envH HTTP_LOG="$doc_http_log" JEV_MCP_URL=http://plain-host.example/mcp JEV_MCP_TOKEN=t PATH="$httpstub:$PATH" bash "$root/install.sh" --doctor 2>/dev/null); rc=$?
ok "$(printf '%s\n' "$doc_http" | grep '^FAIL JEV_MCP_URL')" "FAIL JEV_MCP_URL is not an https:// URL; the hooks refuse any other scheme, so they never reach the server" "doctor: a non-https URL is named as that, not as unset"
ok "$(printf '%s\n' "$doc_http" | grep -c 'JEV_MCP_URL not set')" 0 "doctor: a non-https URL is not reported as unset"
ok "$rc" 1 "doctor: a non-https URL -> exit 1"
ok "$(printf '%s\n' "$doc_http" | grep -c 'plain-host.example')" 0 "doctor: the rejected URL is not printed"
ok "$([ -e "$doc_http_log" ] && echo called || echo none)" none "doctor: a non-https URL is never contacted"
ok "$(notes_of "$doc_http")" "$n_local" "doctor: a non-https URL in the environment is no server to the hooks -> local rules only"

# ── merge_json: first backup kept, atomic write, non-JSON left alone ─────────────
mj="$tmp/mjhome"; mkdir -p "$mj/.claude"; printf '{"keep":1}\n' > "$mj/.claude.json"
HOME=$mj bash "$root/install.sh" --claude --wire >/dev/null 2>&1
ok "$(cat "$mj/.claude.json.jev-bak")" '{"keep":1}' "merge_json: first run backs up original"
printf '{"keep":2}\n' > "$mj/.claude.json"
HOME=$mj bash "$root/install.sh" --claude --wire >/dev/null 2>&1
ok "$(cat "$mj/.claude.json.jev-bak")" '{"keep":1}' "merge_json: rerun does not clobber first backup"
ok "$(cat "$mj/.claude.json.jev-bak".* | tr -d '\n')" '{"keep":2}' "merge_json: rerun backup kept under timestamped name"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["keep"], "jev" in d["mcpServers"])' "$mj/.claude.json")" "2 True" "merge_json: existing keys kept, jev MCP entry merged"
printf '{ broken' > "$mj/.claude/settings.json"
HOME=$mj bash "$root/install.sh" --claude --wire >/dev/null 2>&1; rc=$?
ok "$(cat "$mj/.claude/settings.json")" '{ broken' "merge_json: non-JSON file left untouched"
ok "$([ "$rc" -ne 0 ] && echo nonzero)" nonzero "merge_json: non-JSON refused with nonzero exit"
ok "$(ls -A "$mj" "$mj/.claude" | grep -c 'jev-tmp')" 0 "merge_json: no temp files left behind"

# ── --doctor: bearer token never in curl argv ───────────────────────────────────
argvd="$tmp/argvstub"; mkdir -p "$argvd"; argLog="$tmp/argv.log"; argH="$tmp/argvhome"; mkdir -p "$argH"
cat > "$argvd/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >> "$ARGV_LOG"
exit 0
SH
chmod +x "$argvd/curl"
argTok='SECRET-argv-7f3a9c'
HOME=$argH ARGV_LOG="$argLog" JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN="$argTok" PATH="$argvd:$PATH" bash "$root/install.sh" --doctor >/dev/null 2>&1 || true
ok "$([ -s "$argLog" ] && echo called)" called "doctor: curl stub invoked (test is not vacuous)"
ok "$(grep -c "$argTok" "$argLog" || true)" 0 "doctor: bearer token never appears in curl argv"
unset JEV_GUARD_MODEL
# the model-off doctor tests below run on a home whose guard is wired (a host without the guard hook is a FAIL, tested further down)
wH="$tmp/wiredhome"; mkdir -p "$wH/.omp/agent" "$wH/.claude"; HOME=$wH bash "$root/install.sh" --both --wire >/dev/null 2>&1
# ── --doctor with the model path off (the default): the guard needs no server (shrink plan 2, PR-3) ──
n_off="note guard runs on local rules only (JEV_GUARD_MODEL is off, the default): no server is asked about commands and the rules fingerprint is not compared. A command the rules flag but cannot settle is allowed and logged as would_have=ask"
n_nosrv="note no server configured (JEV_MCP_URL / JEV_MCP_TOKEN): the guard does not need one; the jev_* and kit_* MCP tools and JEV_GUARD_MODEL=on do"
n_off_none="note the guard is not checking commands: the local rules do not load (JEV_GUARD_MODEL is off, so no server checks them either)"
n_loff="note JEV_GUARD_LOCAL=off here: the local rules are skipped; with a server configured every command is sent to it (the model path), and with none nothing judges commands"
doc_off_log="$tmp/doc-off-http.log"
doc_off=$(HOME=$wH HTTP_LOG="$doc_off_log" env -u JEV_MCP_URL -u JEV_MCP_TOKEN -u JEV_GUARD_MODEL -u JEV_GUARD_LOCAL PATH="$httpstub:$PATH" bash "$root/install.sh" --doctor 2>&1); rc=$?
ok "$rc" 0 "doctor, model off (the default), no server: exit 0 (an install with the model path off is not failed for lacking a server)"
ok "$(printf '%s\n' "$doc_off" | grep -c '^FAIL')" 0 "doctor, model off, no server: no FAIL line"
ok "$(printf '%s\n' "$doc_off" | head -1 | grep -c '^ok   guard rules load locally')" 1 "doctor, model off, no server: the local rules line still leads"
ok "$(notes_of "$doc_off")" "$(printf '%s\n%s' "$n_nosrv" "$n_off")" "doctor, model off, no server: says no server is configured and the guard runs on local rules only"
ok "$([ -e "$doc_off_log" ] && echo called || echo none)" none "doctor, model off, no server: nothing is contacted (no /health, no fingerprint)"
doc_ban=$(HOME=$wH env -u JEV_MCP_URL -u JEV_MCP_TOKEN -u JEV_GUARD_LOCAL JEV_GUARD_MODEL=banana PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1); rc=$?
ok "$rc" 0 "doctor: JEV_GUARD_MODEL=banana is off (only the word on turns the model path on)"
doc_on=$(HOME=$wH env -u JEV_MCP_URL -u JEV_MCP_TOKEN -u JEV_GUARD_LOCAL JEV_GUARD_MODEL=' On ' PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1); rc=$?
ok "$rc" 1 "doctor, JEV_GUARD_MODEL=on (trimmed, any case), no server: exit 1"
ok "$(printf '%s\n' "$doc_on" | grep -c '^FAIL JEV_MCP_URL not set$')" 1 "doctor, model on, no server: the missing URL is a FAIL"
ok "$(notes_of "$doc_on")" "$n_local" "doctor, model on, no server: the model-path note, unclear commands are allowed without a model check"
doc_broken_off=$(HOME=$brokenH env -u JEV_MCP_URL -u JEV_MCP_TOKEN -u JEV_GUARD_MODEL -u JEV_GUARD_LOCAL PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1); rc=$?
ok "$rc" 1 "doctor, model off, rules do not load: exit 1 (a guard that does not run is a failure with or without a server)"
ok "$(notes_of "$doc_broken_off")" "$(printf '%s\n%s' "$n_nosrv" "$n_off_none")" "doctor, model off, rules do not load + no server: says the guard is not checking commands"
doc_broken_srv_off=$(HOME=$brokenH env -u JEV_GUARD_MODEL -u JEV_GUARD_LOCAL JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=t PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1)
ok "$(notes_of "$doc_broken_srv_off")" "$n_off_none" "doctor, model off, rules do not load + a server: not 'every command is sent to the server' (the model path is off)"
doc_half_off=$(HOME=$wH env -u JEV_MCP_TOKEN -u JEV_GUARD_MODEL -u JEV_GUARD_LOCAL JEV_MCP_URL=https://x.example/mcp PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1); rc=$?
ok "$rc" 1 "doctor, model off, URL without a token: still exit 1 (half a server is a mistake)"
ok "$(printf '%s\n' "$doc_half_off" | grep -c '^FAIL JEV_MCP_TOKEN not set$')" 1 "doctor, model off, URL without a token: the missing token is a FAIL"
doc_loff=$(HOME=$wH env -u JEV_MCP_URL -u JEV_MCP_TOKEN -u JEV_GUARD_MODEL JEV_GUARD_LOCAL=off PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1); rc=$?
ok "$(notes_of "$doc_loff")" "$(printf '%s\n%s' "$n_nosrv" "$n_loff")" "doctor: JEV_GUARD_LOCAL=off says the local rules are skipped (and not 'local rules only')"

# ── --wire (claude): guard only by default; --experimental adds Honest Jev, the redact hook and the Stop gate (shrink plan 2, PR-3) ──
goH="$tmp/guardonlyhome"; mkdir -p "$goH"
HOME=$goH bash "$root/install.sh" --claude --wire >/dev/null 2>&1
HOME=$goH bash "$root/install.sh" --claude --wire >/dev/null 2>&1
gos="$goH/.claude/settings.json"; guard_cmd="$goH/.local/share/honest-jev/hooks/jev-guard-hook.sh"
ok "$(python3 -c 'import json,sys;print(sorted(json.load(open(sys.argv[1]))["hooks"]))' "$gos")" "['PostToolUse', 'PostToolUseFailure', 'PreToolUse']" "claude --wire: guard only (PreToolUse + the outcome pair): no Honest Jev, redact or Stop event"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["hooks"];print(sorted({h["command"] for ev in d for e in d[ev] for h in e["hooks"]}))' "$gos")" "['$guard_cmd']" "claude --wire: every wired hook command is the guard script"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["hooks"];print([(ev, len(d[ev]), d[ev][0]["matcher"]) for ev in sorted(d)])' "$gos")" "[('PostToolUse', 1, 'Bash|Read|NotebookRead|Grep'), ('PostToolUseFailure', 1, 'Bash|Read|NotebookRead|Grep'), ('PreToolUse', 1, 'Bash|Read|NotebookRead|Grep')]" "claude --wire: one guard entry per event after two runs, one matcher"
# --experimental adds the rest on top of the guard hooks, once; a plain --wire afterwards changes nothing (it never removes a hook)
HOME=$goH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
HOME=$goH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
ok "$(python3 -c 'import json,sys;print(sorted(json.load(open(sys.argv[1]))["hooks"]))' "$gos")" "['PostToolUse', 'PostToolUseFailure', 'PreToolUse', 'SessionStart', 'Stop', 'SubagentStart', 'UserPromptSubmit']" "claude --wire --experimental: Honest Jev levels + redact + Stop are added to the guard hooks"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["hooks"];p=d["PreToolUse"];print(len(p), p[0]["matcher"], p[1]["matcher"], sum(1 for ev in d for e in d[ev] for h in e["hooks"] if h["command"]==sys.argv[2]))' "$gos" "$guard_cmd")" "2 Bash|Read|NotebookRead|Grep mcp__.*__jev_classify|jev_classify 3" "claude --wire --experimental: guard first, redact second, the guard script three times (Pre + the outcome pair), no duplicate after two runs"
cp "$gos" "$tmp/go-set2"
HOME=$goH bash "$root/install.sh" --claude --wire >"$tmp/go-plain.out" 2>&1
ok "$(cmp -s "$gos" "$tmp/go-set2" && echo same)" same "claude --wire after --experimental: settings byte-identical (nothing removed)"
ok "$(grep -c '^unchanged ->' "$tmp/go-plain.out")" 2 "claude --wire after --experimental: MCP and hook files reported as unchanged"
xH="$tmp/experhome"; mkdir -p "$xH"
HOME=$xH bash "$root/install.sh" --claude --experimental >/dev/null 2>"$tmp/exper.err"; ok "$?" 2 "flags: --experimental without --wire -> exit 2"
ok "$(grep -c -- '--experimental needs --wire' "$tmp/exper.err")" 1 "flags: --experimental without --wire says why"
ok "$([ -e "$xH/.local" ] || [ -e "$xH/.claude" ] && echo wrote || echo clean)" clean "flags: --experimental without --wire is refused before anything is installed"
goP="$tmp/omp-guardonly"; mkdir -p "$goP/h"
HOME=$goP/h PI_CODING_AGENT_DIR=$goP/agent bash "$root/install.sh" --omp --wire >/dev/null 2>&1
ok "$([ -f "$goP/agent/hooks/pre/jev-guard.ts" ] && [ ! -e "$goP/agent/hooks/pre/jev-honest.ts" ] && echo guard-only)" guard-only "omp --wire: the guard hook only, no jev-honest.ts"
HOME=$goP/h PI_CODING_AGENT_DIR=$goP/agent bash "$root/install.sh" --omp --wire --experimental >/dev/null 2>&1
ok "$([ -f "$goP/agent/hooks/pre/jev-guard.ts" ] && [ -f "$goP/agent/hooks/pre/jev-honest.ts" ] && echo both)" both "omp --wire --experimental: jev-honest.ts is added"
printf '{"hooks": {"PostToolUse": {}}}\n' > "$goH/.claude/settings.json"
HOME=$goH bash "$root/install.sh" --claude --wire >/dev/null 2>"$tmp/go.err"; ok "$?" 1 "merge_json: a guard-only --wire refuses a non-array PostToolUse"
ok "$(grep -c 'PostToolUse is not a JSON array' "$tmp/go.err")" 1 "merge_json: ... and says so"
# ── --wire --experimental (claude): the full hook set from both shipped templates; dedupe; --no-hook ─
gH="$tmp/guardhome"; mkdir -p "$gH"
HOME=$gH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
HOME=$gH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
gs="$gH/.claude/settings.json"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));p=d["hooks"]["PreToolUse"];print(len(p), p[0]["matcher"], p[0]["hooks"][0]["command"], p[1]["matcher"], "jev-classify-redact.js" in p[1]["hooks"][0]["command"])' "$gs")" "2 Bash|Read|NotebookRead|Grep $gH/.local/share/honest-jev/hooks/jev-guard-hook.sh mcp__.*__jev_classify|jev_classify True" "claude --wire: guard + redact PreToolUse after two runs; \$HOME resolved; no duplicate"
ok "$(python3 -c 'import json,sys;print(sorted(json.load(open(sys.argv[1]))["hooks"]))' "$gs")" "['PostToolUse', 'PostToolUseFailure', 'PreToolUse', 'SessionStart', 'Stop', 'SubagentStart', 'UserPromptSubmit']" "claude --wire: full Honest Jev hook set (levels + guard + redact + outcome + Stop)"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["hooks"];print([(ev, len(d[ev]), d[ev][0]["matcher"], d[ev][0]["hooks"][0]["command"], d[ev][0]["hooks"][0]["timeout"]) for ev in ("PostToolUse","PostToolUseFailure")])' "$gs")" "[('PostToolUse', 1, 'Bash|Read|NotebookRead|Grep', '$gH/.local/share/honest-jev/hooks/jev-guard-hook.sh', 5), ('PostToolUseFailure', 1, 'Bash|Read|NotebookRead|Grep', '$gH/.local/share/honest-jev/hooks/jev-guard-hook.sh', 5)]" "claude --wire: PostToolUse + PostToolUseFailure outcome hooks run the guard script, same matcher as PreToolUse, once after two runs"
# \$HOME form already present must not duplicate when --wire expands to absolute
dupH="$tmp/duphome"; mkdir -p "$dupH/.claude"
python3 -c '
import json, os, sys
h = sys.argv[1]
t = {"hooks": {}}
for f in ("config/claude-settings-hook.json", "config/claude-settings-experimental.json"):
    for ev, entries in json.load(open(f))["hooks"].items(): t["hooks"].setdefault(ev, []).extend(entries)
json.dump(t, open(os.path.join(h, ".claude/settings.json"), "w"), indent=2); open(os.path.join(h, ".claude/settings.json"), "a").write("\n")' "$dupH"
HOME=$dupH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));p=d["hooks"]["PreToolUse"];print(len(p), sum(1 for e in p for h in e["hooks"] if "jev-guard-hook.sh" in h["command"]), all("$HOME" not in h["command"] for e in p for h in e["hooks"]))' "$dupH/.claude/settings.json")" "2 1 True" "claude --wire: \$HOME template form deduped against expanded path; commands expanded"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["hooks"];print([(ev, len(d[ev]), all("$HOME" not in h["command"] for e in d[ev] for h in e["hooks"])) for ev in ("PostToolUse","PostToolUseFailure")])' "$dupH/.claude/settings.json")" "[('PostToolUse', 1, True), ('PostToolUseFailure', 1, True)]" "claude --wire: \$HOME template form of the outcome hooks deduped against the expanded path"
nH="$tmp/nohookhome"; mkdir -p "$nH"
HOME=$nH bash "$root/install.sh" --claude --wire --no-hook >/dev/null 2>&1
ok "$([ -e "$nH/.claude/settings.json" ] && echo yes || echo no)" no "--no-hook: all hooks skipped (settings.json not written)"

# ── --wire: stale guard matcher refreshed in place; user hooks untouched; no duplicate ─
mH="$tmp/matcherhome"; mkdir -p "$mH/.claude"
cat > "$mH/.claude/settings.json" <<JSON
{"hooks": {
  "PreToolUse": [
    {"matcher": "Write", "hooks": [{"type": "command", "command": "/usr/local/bin/my-write-hook.sh", "timeout": 3}]},
    {"matcher": "Bash|Read", "hooks": [{"type": "command", "command": "$mH/.local/share/honest-jev/hooks/jev-guard-hook.sh", "timeout": 5}]}
  ],
  "SessionStart": [{"hooks": [{"type": "command", "command": "/usr/local/bin/my-start.sh"}]}]
}}
JSON
HOME=$mH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
HOME=$mH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
ms="$mH/.claude/settings.json"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));p=d["hooks"]["PreToolUse"];w={"matcher":"Write","hooks":[{"type":"command","command":"/usr/local/bin/my-write-hook.sh","timeout":3}]};ss=d["hooks"]["SessionStart"];print(len(p), [e.get("matcher") for e in p], p[0]==w, ss[0]=={"hooks":[{"type":"command","command":"/usr/local/bin/my-start.sh"}]}, any("jev-honest-activate.js" in h.get("command","") for e in ss for h in e.get("hooks",[])), len([e for e in p if any("jev-guard-hook.sh" in h.get("command","") for h in e.get("hooks",[]))]))' "$ms")" "3 ['Write', 'Bash|Read|NotebookRead|Grep', 'mcp__.*__jev_classify|jev_classify'] True True True 1" "claude --wire: stale guard matcher refreshed, redact added, user hooks untouched, no duplicate"

# ── install-dir rename: old ~/.local/share/jev-agent-skills -> honest-jev ───────
# Seeds an old-layout install + Claude settings that still point at the old path; asserts the
# move, the symlink left behind, rewritten hook commands, an idempotent second run, and that a
# user hook that never used the old path is left alone.
migH="$tmp/mighome"; mkdir -p "$migH/.local/share/jev-agent-skills/hooks" "$migH/.claude" "$migH/.local/bin"
printf 'old-stamp\n' > "$migH/.local/share/jev-agent-skills/installed-ref"
printf '#!/bin/sh\necho old-guard\n' > "$migH/.local/share/jev-agent-skills/hooks/jev-guard-hook.sh"
chmod +x "$migH/.local/share/jev-agent-skills/hooks/jev-guard-hook.sh"
cat > "$migH/.claude/settings.json" <<JSON
{"hooks": {
  "PreToolUse": [
    {"matcher": "Write", "hooks": [{"type": "command", "command": "/usr/local/bin/my-write-hook.sh", "timeout": 3}]},
    {"matcher": "Bash|Read", "hooks": [{"type": "command", "command": "$migH/.local/share/jev-agent-skills/hooks/jev-guard-hook.sh", "timeout": 5}]}
  ],
  "SessionStart": [{"hooks": [{"type": "command", "command": "/usr/local/bin/my-start.sh"}]}]
}}
JSON
HOME=$migH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
ok "$([ -d "$migH/.local/share/honest-jev/hooks" ] && [ -f "$migH/.local/share/honest-jev/installed-ref" ] && echo yes)" yes "migrate: old share dir moved to honest-jev (stamp survived)"
ok "$([ -L "$migH/.local/share/jev-agent-skills" ] && readlink "$migH/.local/share/jev-agent-skills")" "honest-jev" "migrate: symlink left at old path"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));p=d["hooks"]["PreToolUse"];print(p[1]["hooks"][0]["command"])' "$migH/.claude/settings.json")" "$migH/.local/share/honest-jev/hooks/jev-guard-hook.sh" "migrate --wire: old-path guard command rewritten"
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["hooks"]["PreToolUse"][0]["hooks"][0]["command"], d["hooks"]["SessionStart"][0]["hooks"][0]["command"])' "$migH/.claude/settings.json")" "/usr/local/bin/my-write-hook.sh /usr/local/bin/my-start.sh" "migrate --wire: user hooks untouched"
HOME=$migH bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));p=d["hooks"]["PreToolUse"];g=[e for e in p if any("jev-guard-hook.sh" in h.get("command","") for h in e.get("hooks",[]))];print(len(p), len(g), g[0]["hooks"][0]["command"])' "$migH/.claude/settings.json")" "3 1 $migH/.local/share/honest-jev/hooks/jev-guard-hook.sh" "migrate: second --wire is idempotent (Write+guard+redact, path stays new)"
# the outcome hooks (PostToolUse / PostToolUseFailure) written with an old-path guard command and a stale matcher: migrated, refreshed, no duplicate, user hook kept
migP="$tmp/migposthome"; mkdir -p "$migP/.local/share/jev-agent-skills/hooks" "$migP/.claude"
printf 'old-stamp\n' > "$migP/.local/share/jev-agent-skills/installed-ref"
cat > "$migP/.claude/settings.json" <<JSON
{"hooks": {
  "PostToolUse": [
    {"matcher": "Write", "hooks": [{"type": "command", "command": "/usr/local/bin/my-post-hook.sh"}]},
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "$migP/.local/share/jev-agent-skills/hooks/jev-guard-hook.sh", "timeout": 5}]}
  ],
  "PostToolUseFailure": [
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "$migP/.local/share/jev-agent-skills/hooks/jev-guard-hook.sh", "timeout": 5}]}
  ]
}}
JSON
HOME=$migP bash "$root/install.sh" --claude --wire >/dev/null 2>&1
HOME=$migP bash "$root/install.sh" --claude --wire >/dev/null 2>&1
ok "$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["hooks"];g=lambda ev:[(e["matcher"], e["hooks"][0]["command"]) for e in d[ev] if any("jev-guard-hook.sh" in h.get("command","") for h in e["hooks"])];print(len(d["PostToolUse"]), d["PostToolUse"][0]["hooks"][0]["command"], g("PostToolUse"), len(d["PostToolUseFailure"]), g("PostToolUseFailure"))' "$migP/.claude/settings.json")" "2 /usr/local/bin/my-post-hook.sh [('Bash|Read|NotebookRead|Grep', '$migP/.local/share/honest-jev/hooks/jev-guard-hook.sh')] 1 [('Bash|Read|NotebookRead|Grep', '$migP/.local/share/honest-jev/hooks/jev-guard-hook.sh')]" "migrate --wire: outcome hooks rewritten to the new path, matcher refreshed, one entry each after two runs, user hook kept"
# both dirs already exist: leave old alone, keep using new
bothH="$tmp/bothhome"; mkdir -p "$bothH/.local/share/jev-agent-skills/hooks" "$bothH/.local/share/honest-jev/hooks" "$bothH/.claude"
printf 'old-only\n' > "$bothH/.local/share/jev-agent-skills/installed-ref"
printf 'new-wins\n' > "$bothH/.local/share/honest-jev/installed-ref"
HOME=$bothH bash "$root/install.sh" --claude >/dev/null 2>&1
ok "$(cat "$bothH/.local/share/jev-agent-skills/installed-ref")" "old-only" "migrate: when both dirs exist, old is left untouched"
ok "$([ -d "$bothH/.local/share/honest-jev/hooks" ] && echo yes)" yes "migrate: when both dirs exist, new one is still populated"

# ── merge_json: validate before backup; refused files get no backup ──────────────
mv="$tmp/mvhome"; mkdir -p "$mv"; printf '{"mcpServers": null}\n' > "$mv/.claude.json"
HOME=$mv bash "$root/install.sh" --claude --wire --no-hook >/dev/null 2>"$tmp/mv.err"; rc=$?
ok "$([ "$rc" -ne 0 ] && echo nonzero)" nonzero "merge_json: null mcpServers refused with nonzero exit"
ok "$(grep -c 'mcpServers is not a JSON object' "$tmp/mv.err")" 1 "merge_json: null mcpServers gives a message, not a traceback"
ok "$(ls -A "$mv" | grep -c 'jev-bak' || true)" 0 "merge_json: refused file gets no backup"
printf '[1,2]\n' > "$mv/.claude.json"
HOME=$mv bash "$root/install.sh" --claude --wire --no-hook >/dev/null 2>"$tmp/mv.err"; rc=$?
ok "$([ "$rc" -ne 0 ] && echo nonzero)" nonzero "merge_json: top-level array refused with nonzero exit"
ok "$(grep -c 'top level is not a JSON object' "$tmp/mv.err")" 1 "merge_json: top-level array gives a message"

# ── merge_json: claude hooks of the wrong shape refused before any backup ───────
hk="$tmp/hookhome"; mkdir -p "$hk/.claude"
printf '{"hooks": []}\n' > "$hk/.claude/settings.json"
HOME=$hk bash "$root/install.sh" --claude --wire >/dev/null 2>"$tmp/hk.err"; rc=$?
ok "$([ "$rc" -ne 0 ] && echo nonzero)" nonzero "merge_json: non-object hooks refused with nonzero exit"
ok "$(grep -c 'hooks is not a JSON object' "$tmp/hk.err")" 1 "merge_json: non-object hooks gives a message"
ok "$(grep -c 'Traceback' "$tmp/hk.err" || true)" 0 "merge_json: non-object hooks gives no traceback"
ok "$(ls -A "$hk/.claude" | grep -c 'jev-bak' || true)" 0 "merge_json: refused hooks file gets no backup"
printf '{"hooks": {"PreToolUse": {}}}\n' > "$hk/.claude/settings.json"
HOME=$hk bash "$root/install.sh" --claude --wire >/dev/null 2>"$tmp/hk.err"; rc=$?
ok "$([ "$rc" -ne 0 ] && echo nonzero)" nonzero "merge_json: non-array PreToolUse refused with nonzero exit"
ok "$(grep -c 'PreToolUse is not a JSON array' "$tmp/hk.err")" 1 "merge_json: non-array PreToolUse gives a message"
ok "$(grep -c 'Traceback' "$tmp/hk.err" || true)" 0 "merge_json: non-array PreToolUse gives no traceback"
printf '{"hooks": {"PreToolUse": [1]}}\n' > "$hk/.claude/settings.json"
HOME=$hk bash "$root/install.sh" --claude --wire >/dev/null 2>"$tmp/hk.err"; rc=$?
ok "$([ "$rc" -ne 0 ] && echo nonzero)" nonzero "merge_json: non-object PreToolUse entry refused with nonzero exit"
ok "$(grep -c 'PreToolUse entries must be objects' "$tmp/hk.err")" 1 "merge_json: non-object PreToolUse entry gives a message"
ok "$(grep -c 'Traceback' "$tmp/hk.err" || true)" 0 "merge_json: non-object PreToolUse entry gives no traceback"
ok "$(cat "$hk/.claude/settings.json")" '{"hooks": {"PreToolUse": [1]}}' "merge_json: refused hooks file left untouched"
printf '{"hooks": {"SessionStart": {}}}\n' > "$hk/.claude/settings.json"
HOME=$hk bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>"$tmp/hk.err"; rc=$?
ok "$([ "$rc" -ne 0 ] && echo nonzero)" nonzero "merge_json: non-array SessionStart refused with nonzero exit"
ok "$(grep -c 'SessionStart is not a JSON array' "$tmp/hk.err")" 1 "merge_json: non-array SessionStart gives a message"
ok "$(ls -A "$hk/.claude" | grep -c 'jev-bak' || true)" 0 "merge_json: refused SessionStart file gets no backup"

# ── no-op rerun: unchanged files get no backup and no rewrite ───────────────────
nH="$tmp/noophome"; mkdir -p "$nH"
HOME=$nH bash "$root/install.sh" --claude --wire >/dev/null 2>&1
cp "$nH/.claude.json" "$tmp/noop-mcp1"; cp "$nH/.claude/settings.json" "$tmp/noop-set1"
HOME=$nH bash "$root/install.sh" --claude --wire >"$tmp/noop.out" 2>&1
ok "$(grep -c '^unchanged ->' "$tmp/noop.out")" 2 "rerun: MCP and hook files reported as unchanged"
ok "$(find "$nH" -name '*jev-bak*' | wc -l | tr -d ' ')" 0 "rerun: no backup when nothing changed"
ok "$(cmp -s "$nH/.claude.json" "$tmp/noop-mcp1" && cmp -s "$nH/.claude/settings.json" "$tmp/noop-set1" && echo same)" same "rerun: files byte-identical"

# ── config dirs: CLAUDE_CONFIG_DIR and PI_CODING_AGENT_DIR move every user-scope path ─
cH="$tmp/cfghome"; cC="$tmp/cfgdir-claude"; mkdir -p "$cH"
HOME=$cH CLAUDE_CONFIG_DIR=$cC bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
ok "$(python3 -c 'import json,sys; print("jev" in json.load(open(sys.argv[1]))["mcpServers"])' "$cC/.claude.json")" True "CLAUDE_CONFIG_DIR: MCP entry in \$CLAUDE_CONFIG_DIR/.claude.json"
ok "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"]))' "$cC/settings.json")" 2 "CLAUDE_CONFIG_DIR: guard + redact hooks in \$CLAUDE_CONFIG_DIR/settings.json"
ok "$([ -d "$cC/skills/jev-classify" ] && echo yes)" yes "CLAUDE_CONFIG_DIR: skills copied to \$CLAUDE_CONFIG_DIR/skills"
ok "$(if [ -e "$cH/.claude.json" ] || [ -e "$cH/.claude" ]; then echo leaked; else echo clean; fi)" clean "CLAUDE_CONFIG_DIR: nothing written to the default ~/.claude"
pH="$tmp/ompdhome"; pP="$tmp/omp-agent"; mkdir -p "$pH"
HOME=$pH PI_CODING_AGENT_DIR=$pP bash "$root/install.sh" --omp --wire --experimental >/dev/null 2>&1
ok "$([ -f "$pP/mcp.json" ] && [ -f "$pP/hooks/pre/jev-guard.ts" ] && [ -f "$pP/hooks/pre/jev-honest.ts" ] && [ -d "$pP/skills/jev-classify" ] && echo yes)" yes "PI_CODING_AGENT_DIR: mcp.json, guard+honest hooks and skills in the override dir"
ok "$(if [ -e "$pH/.omp/agent/mcp.json" ] || [ -e "$pH/.omp/agent/skills" ]; then echo leaked; else echo clean; fi)" clean "PI_CODING_AGENT_DIR: nothing written to the default ~/.omp/agent"

# The doctor tests from here to the end-of-run hint describe the MODEL path too (a server is wired and compared with); model off is tested after the fingerprint cases.
export JEV_GUARD_MODEL=on
# ── --doctor: MCP handshake order, tool count, exit codes; flags that must run alone ─
dH="$tmp/doctorhome"; mkdir -p "$dH/.local/bin"; printf '#!/bin/sh\n' > "$dH/.local/bin/jev-call"; chmod +x "$dH/.local/bin/jev-call"
dstub="$tmp/doctorstub"; mkdir -p "$dstub"; dlog="$tmp/doctor.log"
cat > "$dstub/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${DOCTOR_ARGV_LOG:-/dev/null}"
prev=""; hf=""; for a in "$@"; do [ "$prev" = -D ] && hf=$a; prev=$a; done; [ -n "$hf" ] && [ "$hf" != - ] && : > "$hf"
case " $* " in
  *" -D - "*) cat > /dev/null; printf 'HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\n'; [ -n "${STUB_FP:-}" ] && printf 'X-Jev-Rules-Fingerprint: %s\r\n' "$STUB_FP"; printf '\r\n';;
  *" --config "*) cfg=$(cat); printf '%s\n' "$cfg" >> "${DOCTOR_CFG_LOG:-/dev/null}"; body=$(printf '%s\n' "$@" | grep -F '{"jsonrpc"' || true)
    case "$body" in
      *'"method":"initialize"'*) echo initialize >> "$DOCTOR_LOG"; [ -n "$hf" ] && printf 'HTTP/1.1 200 OK\r\nMcp-Session-Id: sess-123\r\n\r\n' > "$hf"; echo '{"jsonrpc":"2.0","id":1,"result":{}}';;
      *'"notifications/initialized"'*) echo notifications/initialized >> "$DOCTOR_LOG";;
      *'"tools/list"'*) echo tools/list >> "$DOCTOR_LOG"; python3 -c 'import json,os; print("data: "+json.dumps({"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":str(i)} for i in range(int(os.environ.get("STUB_TOOLS","15")))]}}))';;
    esac;;
  *" -w "*) echo 401;;
  *"/health"*) echo ok;;
esac
SH
chmod +x "$dstub/curl"
run_doctor() { HOME=$dH DOCTOR_LOG="$dlog" DOCTOR_CFG_LOG="$tmp/doctor-cfg.log" DOCTOR_ARGV_LOG="$tmp/doctor-argv.log" PATH="$dstub:$PATH" JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=tok STUB_TOOLS="$1" bash "$root/install.sh" --doctor; }
want=$(sed -n 's/^EXPECTED_TOOLS=\([0-9][0-9]*\)$/\1/p' "$root/install.sh") # the count install.sh --doctor demands: derived, so adding a tool cannot silently break these cases
ok "$([ -n "$want" ] && echo found)" found "doctor: EXPECTED_TOOLS is readable from install.sh"
: > "$dlog"; run_doctor "$want" >"$tmp/doc.out" 2>&1; rc=$?
ok "$rc" 0 "doctor: all checks pass -> exit 0"
ok "$(tr '\n' ' ' < "$dlog")" "initialize notifications/initialized tools/list " "doctor: MCP handshake order is initialize, notifications/initialized, tools/list"
ok "$(grep -c "tools/list = $want tools" "$tmp/doc.out")" 1 "doctor: reports the expected tool count"
: > "$dlog"; run_doctor "$((want - 1))" >/dev/null 2>&1; ok "$?" 1 "doctor: wrong tool count -> exit 1"
HOME=$dH bash "$root/install.sh" --save-env --doctor >/dev/null 2>&1; ok "$?" 2 "flags: --save-env with --doctor -> exit 2 (run alone)"
HOME=$dH bash "$root/install.sh" --doctor --wire >/dev/null 2>&1; ok "$?" 2 "flags: --doctor with --wire -> exit 2"
: > "$dlog"; HOME=$dH DOCTOR_LOG="$dlog" PATH="$dstub:$PATH" JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=tok STUB_TOOLS="$want" bash "$root/install.sh" --doctor --yes >/dev/null 2>&1; ok "$?" 0 "flags: --doctor --yes accepted (--yes is a no-op) -> exit 0"
: > "$tmp/doctor-cfg.log"; : > "$tmp/doctor-argv.log"; run_doctor "$want" >/dev/null 2>&1
ok "$(grep -c 'Mcp-Session-Id: sess-123' "$tmp/doctor-cfg.log")" 2 "doctor: session id from initialize sent on notifications and tools/list"
ok "$(grep -c 'sess-123' "$tmp/doctor-argv.log" || true)" 0 "doctor: session id never in curl argv"
# the rules fingerprint check: the Worker's value comes from the X-Jev-Rules-Fingerprint header of an authenticated GET /health (the stub answers it for `-D -`)
real_fp=$(node "$root/hooks/jev-guard-local.mjs" --fingerprint)
ok "$(printf '%s' "$real_fp" | grep -c '^[0-9a-f]\{64\}$')" 1 "doctor: the runner reports a 64-hex rules fingerprint"
: > "$tmp/doctor-argv.log"
STUB_FP="$real_fp" run_doctor "$want" >"$tmp/doc-fp.out" 2>&1; rc=$?
ok "$rc" 0 "doctor: the server's fingerprint equals the local one -> exit 0"
ok "$(grep -c "^ok   guard rules match the server's (fingerprint ${real_fp:0:12})$" "$tmp/doc-fp.out")" 1 "doctor: ... and says the rules match"
ok "$(grep -c 'Bearer' "$tmp/doctor-argv.log" || true)" 0 "doctor: the fingerprint request keeps the token out of argv"
other_fp=$(printf 'b%.0s' $(seq 1 64))
STUB_FP="$other_fp" run_doctor "$want" >"$tmp/doc-fp.out" 2>&1; rc=$?
ok "$rc" 1 "doctor: the server's fingerprint differs -> exit 1"
ok "$(grep '^FAIL guard rules differ' "$tmp/doc-fp.out")" "FAIL guard rules differ from the server's (here ${real_fp:0:12}, server bbbbbbbbbbbb); commands the local rules would allow are sent to the server to decide. Run jev-update if the server is newer, or deploy the Worker if this machine is" "doctor: ... and says both fingerprints and what to do"
STUB_FP="" run_doctor "$want" >"$tmp/doc-fp.out" 2>&1; rc=$?
ok "$rc" 0 "doctor: a Worker that reports no fingerprint (an older one) -> a note, not a failure"
ok "$(grep -c '^note the server did not report its rules fingerprint (an older Worker, or it refused the token); commands the local rules would allow are sent to the server to decide$' "$tmp/doc-fp.out")" 1 "doctor: ... and says what that means"
# a rule file that is a symlink cannot be fingerprinted (Node would load the siblings from the link's target): the installed rules still load, the doctor says why they are unverifiable
lnH="$tmp/linkhome"; mkdir -p "$lnH"; HOME=$lnH bash "$root/install.sh" --claude >/dev/null 2>&1
lnK="$lnH/.local/share/honest-jev/jev-policy/server/src/kit"; mkdir -p "$tmp/linkelsewhere"; cp "$lnK/shell.mjs" "$tmp/linkelsewhere/shell.mjs"; rm "$lnK/shell.mjs"; ln -s "$tmp/linkelsewhere/shell.mjs" "$lnK/shell.mjs"
doc_ln=$(HOME=$lnH DOCTOR_LOG="$dlog" DOCTOR_CFG_LOG="$tmp/doctor-cfg.log" DOCTOR_ARGV_LOG="$tmp/doctor-argv.log" STUB_FP="$real_fp" PATH="$dstub:$PATH" JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=tok STUB_TOOLS="$want" bash "$root/install.sh" --doctor 2>&1); rc=$?
ok "$(printf '%s\n' "$doc_ln" | grep -c '^FAIL guard rules cannot be fingerprinted (the rule files are incomplete, or one of them is a symlink)')" 1 "doctor: a symlinked rule file -> FAIL, cannot be fingerprinted"
ok "$rc" 1 "doctor: a symlinked rule file -> exit 1"
# the header dump is created once and removed on exit: no file may survive a run, pass or fail
dtd=$(mktemp -d)
HOME=$dH TMPDIR="$dtd" DOCTOR_LOG="$dlog" DOCTOR_CFG_LOG="$tmp/doctor-cfg.log" DOCTOR_ARGV_LOG="$tmp/doctor-argv.log" PATH="$dstub:$PATH" JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=tok STUB_TOOLS=15 bash "$root/install.sh" --doctor >/dev/null 2>&1
ok "$(ls -A "$dtd" | wc -l | tr -d ' ')" 0 "doctor: no temp file left in TMPDIR after a passing run"
HOME=$dH TMPDIR="$dtd" DOCTOR_LOG="$dlog" DOCTOR_CFG_LOG="$tmp/doctor-cfg.log" DOCTOR_ARGV_LOG="$tmp/doctor-argv.log" PATH="$dstub:$PATH" JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=tok STUB_TOOLS=14 bash "$root/install.sh" --doctor >/dev/null 2>&1
ok "$(ls -A "$dtd" | wc -l | tr -d ' ')" 0 "doctor: no temp file left in TMPDIR after a failing run"
rm -rf "$dtd"
# the model path off (the default) + a server configured: /health, auth and the tool count are still checked (the MCP tools use the server); the
# rules fingerprint is neither fetched nor compared, so a Worker whose rules differ is not a failure
: > "$tmp/doctor-argv.log"
JEV_GUARD_MODEL=off STUB_FP="$other_fp" run_doctor "$want" >"$tmp/doc-off-srv.out" 2>&1; rc=$?
ok "$rc" 0 "doctor, model off + server whose rules differ: exit 0 (its rules are not used)"
ok "$(grep -c "tools/list = $want tools" "$tmp/doc-off-srv.out")" 1 "doctor, model off + server: the tool count is still checked"
ok "$(grep -c '^\(ok   guard rules match\|FAIL guard rules differ\)' "$tmp/doc-off-srv.out" || true)" 0 "doctor, model off + server: no fingerprint verdict"
ok "$(grep -c -- '-D - ' "$tmp/doctor-argv.log" || true)" 0 "doctor, model off + server: no fingerprint request is made"
ok "$(notes_of "$(cat "$tmp/doc-off-srv.out")")" "$n_off" "doctor, model off + server: the only note says the guard runs on local rules only"
: > "$tmp/doctor-argv.log"; JEV_GUARD_MODEL=on STUB_FP="$other_fp" run_doctor "$want" >/dev/null 2>&1
ok "$([ "$(grep -c -- '-D - ' "$tmp/doctor-argv.log")" -ge 1 ] && echo yes)" yes "doctor, model on + server: the fingerprint request is made (control: the check above can fail)"
# ── docs that tell a reader to write the env file: the documented form must be one the hooks read ──
# The README's "Configure the client" heredoc is extracted verbatim (placeholders <...> filled in) and written as ~/.config/jev/env;
# install.sh --doctor (env_get, the same reader rule as the hooks and jev-call) must see both values, from the file.
rd_body=$(sed -n "/<<'ENV'/,/^ENV\$/p" "$root/README.md" | sed '1d;$d' | sed 's/<your-worker>/rd.example/; s/<[^>]*>/rd-token/')
ok "$(printf '%s\n' "$rd_body" | grep -c '^JEV_MCP_\(URL\|TOKEN\)=')" 2 "README env file: the documented block has the URL and the token line"
rdH="$tmp/readme-env"; mkdir -p "$rdH/.config/jev"; printf '%s\n' "$rd_body" > "$rdH/.config/jev/env"
: > "$dlog"; rd_out=$(HOME=$rdH DOCTOR_LOG="$dlog" PATH="$dstub:$PATH" STUB_TOOLS="$want" env -u JEV_MCP_URL -u JEV_MCP_TOKEN bash "$root/install.sh" --doctor 2>&1)
ok "$(printf '%s\n' "$rd_out" | grep -c "^ok   JEV_MCP_URL set (from $rdH/.config/jev/env only)$")" 1 "README env file: --doctor reads the URL from the documented form"
ok "$(printf '%s\n' "$rd_out" | grep -c "^ok   JEV_MCP_TOKEN set (from $rdH/.config/jev/env only)$")" 1 "README env file: --doctor reads the token from the documented form"
ok "$(printf '%s\n' "$rd_out" | grep -c 'rd-token')" 0 "README env file: the token is not printed"
# negative control: the same block with the quotes removed (what the README used to say) is ignored
printf '%s\n' "$rd_body" | sed "s/'//g" > "$rdH/.config/jev/env"
rd_out=$(HOME=$rdH DOCTOR_LOG="$dlog" PATH="$dstub:$PATH" STUB_TOOLS="$want" env -u JEV_MCP_URL -u JEV_MCP_TOKEN bash "$root/install.sh" --doctor 2>&1)
ok "$(printf '%s\n' "$rd_out" | grep -c '^FAIL JEV_MCP_URL not set$')" 1 "README env file: unquoted values are not read (control: the test can fail)"
# the end-of-run hint must not send an omp user to /reload-plugins for hooks
hint_out=$(HOME="$tmp/hinthome" bash "$root/install.sh" --claude 2>&1)
ok "$(printf '%s\n' "$hint_out" | grep -c 'restart omp to load the hooks; /reload-plugins does not reload them')" 1 "install.sh hint: omp needs a restart for hooks, /reload-plugins does not reload them"
ok "$(printf '%s\n' "$hint_out" | grep -c 'omp: /reload-plugins,')" 0 "install.sh hint: no longer sends omp users to /reload-plugins for hooks"
ok "$(printf '%s\n' "$hint_out" | grep -c 'not both: they would register every hook twice')" 1 "install.sh hint: plugin and --wire are not both"
unset JEV_GUARD_MODEL
# ── --doctor wiring (PR #131 review, P2-1): a guard no hook calls is a FAIL, whatever the model path; each piece is removed in turn ──
# Every host whose config dir exists must have the guard hook: Claude Code the PreToolUse entry and the PostToolUse/PostToolUseFailure pair,
# each pointing at an executable jev-guard-hook.sh; omp hooks/pre/jev-guard.ts. The stub Worker below answers /health, 401 and tools/list.
dw_doctor() { # dw_doctor HOME [VAR=val ...] -> $dw_out, $dw_rc. Model off and no server unless the caller passes them.
  local h=$1; shift
  : > "$tmp/dw-argv.log"
  dw_out=$(HOME=$h DOCTOR_LOG="$dlog" DOCTOR_ARGV_LOG="$tmp/dw-argv.log" env -u JEV_MCP_URL -u JEV_MCP_TOKEN -u JEV_GUARD_MODEL -u JEV_GUARD_LOCAL "$@" PATH="$dstub:$PATH" bash "$root/install.sh" --doctor 2>&1); dw_rc=$?
}
dw_server=(JEV_MCP_URL=https://x.example/mcp JEV_MCP_TOKEN=tok STUB_TOOLS="$want" STUB_FP="$real_fp")
dw_wired() { dw_h="$tmp/dw-$1"; mkdir -p "$dw_h"; HOME=$dw_h bash "$root/install.sh" --both --wire >/dev/null 2>&1; }
dw_drop_event() { python3 -c 'import json,sys;p=sys.argv[1];d=json.load(open(p));del d["hooks"][sys.argv[2]];json.dump(d,open(p,"w"))' "$dw_h/.claude/settings.json" "$1"; }
# never wired (install.sh --both only copies): the default path must not pass
mkdir -p "$tmp/dw-unwired"; HOME=$tmp/dw-unwired bash "$root/install.sh" --both >/dev/null 2>&1
dw_doctor "$tmp/dw-unwired"
ok "$dw_rc" 1 "doctor wiring: --wire never run (no server, model off) -> exit 1"
ok "$(printf '%s\n' "$dw_out" | grep -c "^FAIL Claude Code \(PreToolUse\|PostToolUse\|PostToolUseFailure\): no .* entry for jev-guard-hook.sh in $tmp/dw-unwired/.claude/settings.json, so the guard does not run; run ./install.sh --wire$")" 3 "doctor wiring: ... the Claude PreToolUse and the outcome pair each FAIL with the fix command"
ok "$(printf '%s\n' "$dw_out" | grep -c "^FAIL omp guard hook missing ($tmp/dw-unwired/.omp/agent/hooks/pre/jev-guard.ts), so the guard does not run; run ./install.sh --wire$")" 1 "doctor wiring: ... and the omp guard hook FAILs with the fix command"
dw_doctor "$tmp/dw-unwired" JEV_GUARD_MODEL=on "${dw_server[@]}"
ok "$dw_rc" 1 "doctor wiring: --wire never run, model on + a server that answers -> exit 1 (the wiring FAIL does not depend on the model path)"
# correctly wired: exit 0 with the model off, and with the model on against a server whose rules match
dw_wired good
dw_doctor "$dw_h"
ok "$dw_rc" 0 "doctor wiring: wired home, model off, no server -> exit 0"
ok "$(printf '%s\n' "$dw_out" | grep -c "^ok   Claude Code guard hooks wired: PreToolUse + PostToolUse + PostToolUseFailure ($dw_h/.local/share/honest-jev/hooks/jev-guard-hook.sh)$")" 1 "doctor wiring: ... says the Claude guard hooks are wired"
ok "$(printf '%s\n' "$dw_out" | grep -c "^ok   omp guard hook present ($dw_h/.omp/agent/hooks/pre/jev-guard.ts)$")" 1 "doctor wiring: ... and that the omp guard hook is present"
ok "$(printf '%s\n' "$dw_out" | grep -c '^FAIL')" 0 "doctor wiring: wired home -> no FAIL line"
dw_doctor "$dw_h" JEV_GUARD_MODEL=on "${dw_server[@]}"
ok "$dw_rc" 0 "doctor wiring: wired home, model on, matching server -> exit 0"
ok "$(printf '%s\n' "$dw_out" | grep -c "^ok   guard rules match the server's")" 1 "doctor wiring: ... and the fingerprint was compared (control: model on reaches the server)"
dw_doctor "$dw_h" JEV_GUARD_LOCAL=off JEV_GUARD_MODEL=on "${dw_server[@]}" STUB_FP="$other_fp"
ok "$dw_rc" 0 "doctor: JEV_GUARD_LOCAL=off with the model on and a server -> exit 0, the rules are not compared (they are skipped)"
ok "$(printf '%s\n' "$dw_out" | grep -c '^\(ok   guard rules match\|FAIL guard rules differ\)')" 0 "doctor: JEV_GUARD_LOCAL=off + model on: no fingerprint verdict"
ok "$(grep -c -- '-D - ' "$tmp/dw-argv.log" || true)" 0 "doctor: JEV_GUARD_LOCAL=off + model on: no fingerprint request is made"
ok "$(notes_of "$dw_out")" "$n_loff" "doctor: JEV_GUARD_LOCAL=off + model on + a server: says the local rules are skipped and every command goes to the server"
# negative controls: each piece removed from a wired home is a FAIL
dw_wired nohook; rm "$dw_h/.local/share/honest-jev/hooks/jev-guard-hook.sh"; dw_doctor "$dw_h"
ok "$dw_rc" 1 "doctor wiring: jev-guard-hook.sh deleted -> exit 1"
ok "$(printf '%s\n' "$dw_out" | grep -c "^FAIL Claude Code .* guard hook $dw_h/.local/share/honest-jev/hooks/jev-guard-hook.sh is missing or not executable; run ./install.sh --wire$")" 3 "doctor wiring: ... each of the three events names the missing script and the fix"
dw_wired noexec; chmod -x "$dw_h/.local/share/honest-jev/hooks/jev-guard-hook.sh"; dw_doctor "$dw_h"
ok "$dw_rc" 1 "doctor wiring: jev-guard-hook.sh not executable -> exit 1"
dw_wired nopre; dw_drop_event PreToolUse; dw_doctor "$dw_h"
ok "$dw_rc" 1 "doctor wiring: Claude PreToolUse entry removed -> exit 1"
ok "$(printf '%s\n' "$dw_out" | grep -c '^FAIL Claude Code PreToolUse: no PreToolUse entry for jev-guard-hook.sh')" 1 "doctor wiring: ... names the PreToolUse entry"
dw_wired nopost; dw_drop_event PostToolUse; dw_doctor "$dw_h"
ok "$dw_rc" 1 "doctor wiring: Claude PostToolUse entry removed -> exit 1"
dw_wired nopostf; dw_drop_event PostToolUseFailure; dw_doctor "$dw_h"
ok "$dw_rc" 1 "doctor wiring: Claude PostToolUseFailure entry removed -> exit 1"
dw_wired nomatch; python3 -c 'import json,sys;p=sys.argv[1];d=json.load(open(p));d["hooks"]["PreToolUse"][0]["matcher"]="Edit";json.dump(d,open(p,"w"))' "$dw_h/.claude/settings.json"; dw_doctor "$dw_h"
ok "$dw_rc" 1 "doctor wiring: guard PreToolUse matcher that no longer covers Bash -> exit 1"
dw_wired noomp; rm "$dw_h/.omp/agent/hooks/pre/jev-guard.ts"; dw_doctor "$dw_h"
ok "$dw_rc" 1 "doctor wiring: omp jev-guard.ts deleted -> exit 1"
ok "$(printf '%s\n' "$dw_out" | grep -c '^FAIL omp guard hook missing')" 1 "doctor wiring: ... names the omp hook"
ok "$(printf '%s\n' "$dw_out" | grep -c '^ok   Claude Code guard hooks wired')" 1 "doctor wiring: ... and the Claude side still reports ok (each host is checked on its own)"
dw_wired badjson; printf '{ // comment\n}\n' > "$dw_h/.claude/settings.json"; dw_doctor "$dw_h"
ok "$(printf '%s\n' "$dw_out" | grep -c "^note guard hook wiring not checked: $dw_h/.claude/settings.json is not plain JSON")" 1 "doctor wiring: a settings file that is not plain JSON is a note, not a verdict"
# no host config at all: nothing to check, said once; a Claude Code plugin install registers the hooks itself and is a note, not a FAIL
dw_doctor "$dH"
ok "$dw_rc" 0 "doctor wiring: no Claude/omp config dir -> exit 0 as before"
ok "$(printf '%s\n' "$dw_out" | grep -c "^note no Claude/omp config found ($dH/.claude, $dH/.omp/agent): guard hook wiring not checked$")" 1 "doctor wiring: ... and says no config was found"
mkdir -p "$tmp/dw-plugin/.claude/plugins"; printf '{"plugins":{"honest-jev@bitskc":[{"scope":"user"}]}}\n' > "$tmp/dw-plugin/.claude/plugins/installed_plugins.json"
HOME=$tmp/dw-plugin bash "$root/install.sh" --claude >/dev/null 2>&1; dw_doctor "$tmp/dw-plugin"
ok "$dw_rc" 0 "doctor wiring: the honest-jev plugin installed, no settings entry -> exit 0"
ok "$(printf '%s\n' "$dw_out" | grep -c '^note guard hooks: the honest-jev plugin registers them (not checked here); do not also run ./install.sh --wire')" 1 "doctor wiring: ... says the plugin registers them and not to also --wire"
rm "$tmp/dw-plugin/.claude/plugins/installed_plugins.json"; dw_doctor "$tmp/dw-plugin"
ok "$dw_rc" 1 "doctor wiring: the same home without the plugin -> exit 1 (control: the plugin note is what spared it)"
# the next-step text after an install names the doctor (the doctor is the check that wiring worked)
ok "$(HOME=$tmp/dw-next bash "$root/install.sh" --claude --wire 2>&1 | grep -c '^Remaining: restart the agent, run ./install.sh --doctor\. The guard needs no server')" 1 "install.sh --wire: the closing line says restart the agent and run --doctor, and that the guard needs no server"
ok "$(printf '%s\n' "$hint_out" | grep -c ' 4\. Restart the agent (omp: restart omp to load the hooks.*then: \./install\.sh --doctor$')" 1 "install.sh without --wire: step 4 says restart, then run --doctor"

# ── --wire refreshes what an older install already has (PR #131 review, P2-2): in place, never added ──
rel_g="$root/hooks/omp/jev-guard.ts"; rel_h="$root/hooks/omp/jev-honest.ts"
# omp wired by 0.3.x (both hooks), then a guard-only --wire: both are the release copy and the doctor passes (the stale hint names a command that works)
oldO="$tmp/oldomp"; mkdir -p "$oldO"; HOME=$oldO bash "$root/install.sh" --omp --wire --experimental >/dev/null 2>&1
printf '// old guard\n' > "$oldO/.omp/agent/hooks/pre/jev-guard.ts"; printf '// old honest\n' > "$oldO/.omp/agent/hooks/pre/jev-honest.ts"
dw_doctor "$oldO"
ok "$(printf '%s\n' "$dw_out" | grep -c "^FAIL omp hook jev-honest.ts is stale ($oldO/.omp/agent/hooks/pre/jev-honest.ts); run jev-update or ./install.sh --wire$")" 1 "omp --wire refresh: an old-wired home, doctor says jev-honest.ts is stale and names ./install.sh --wire"
out=$(HOME=$oldO bash "$root/install.sh" --omp --wire 2>&1)
ok "$(cmp -s "$rel_g" "$oldO/.omp/agent/hooks/pre/jev-guard.ts" && cmp -s "$rel_h" "$oldO/.omp/agent/hooks/pre/jev-honest.ts" && echo same)" same "omp --wire refresh: a guard-only --wire brings both hooks to the release copy (the advice works)"
ok "$(printf '%s\n' "$out" | grep -c "^hook  -> refreshed $oldO/.omp/agent/hooks/pre/jev-honest.ts$")" 1 "omp --wire refresh: says it refreshed jev-honest.ts"
dw_doctor "$oldO"
ok "$dw_rc" 0 "omp --wire refresh: the doctor passes after it"
ok "$(printf '%s\n' "$dw_out" | grep -c '^ok   omp hook jev-honest.ts is current')" 1 "omp --wire refresh: ... jev-honest.ts reports current"
# a fresh home: --wire adds the guard hook and creates no jev-honest.ts
newO="$tmp/newomp"; mkdir -p "$newO"; HOME=$newO bash "$root/install.sh" --omp --wire >/dev/null 2>&1
ok "$([ -f "$newO/.omp/agent/hooks/pre/jev-guard.ts" ] && [ ! -e "$newO/.omp/agent/hooks/pre/jev-honest.ts" ] && echo guard-only)" guard-only "omp --wire refresh: a fresh home gets jev-guard.ts and no jev-honest.ts"
dw_doctor "$newO"
ok "$dw_rc" 0 "omp --wire refresh: ... and its doctor passes"
# --no-hook leaves the hooks alone, a stale one included
printf '// old honest\n' > "$oldO/.omp/agent/hooks/pre/jev-honest.ts"; HOME=$oldO bash "$root/install.sh" --omp --wire --no-hook >/dev/null 2>&1
ok "$(cat "$oldO/.omp/agent/hooks/pre/jev-honest.ts")" "// old honest" "omp --wire --no-hook: an installed hook is left as it was"
# Claude Code: experimental entries a 0.3.x --wire wrote follow the template on a guard-only --wire; none is added where there is none
oldC="$tmp/oldclaude"; mkdir -p "$oldC"; HOME=$oldC bash "$root/install.sh" --claude --wire --experimental >/dev/null 2>&1
python3 -c 'import json,sys;p=sys.argv[1];d=json.load(open(p));h=d["hooks"]
h["SessionStart"][0]["matcher"]="startup";h["PreToolUse"][1]["matcher"]="jev_classify";h["Stop"][0]["hooks"][0]["timeout"]=1
json.dump(d,open(p,"w"),indent=2)' "$oldC/.claude/settings.json"
HOME=$oldC bash "$root/install.sh" --claude --wire >"$tmp/oldc.out" 2>&1
ok "$(python3 -c 'import json,sys;h=json.load(open(sys.argv[1]))["hooks"];print(h["SessionStart"][0]["matcher"], h["PreToolUse"][1]["matcher"], h["Stop"][0]["hooks"][0]["timeout"], len(h["PreToolUse"]))' "$oldC/.claude/settings.json")" "startup|resume|clear|compact mcp__.*__jev_classify|jev_classify 10 2" "claude --wire refresh: experimental entries an older --wire wrote are brought to the template (nothing added)"
ok "$(grep -c '^refreshed ->' "$tmp/oldc.out")" 1 "claude --wire refresh: says it refreshed the settings file"
cp "$oldC/.claude/settings.json" "$tmp/oldc-set"; HOME=$oldC bash "$root/install.sh" --claude --wire >"$tmp/oldc2.out" 2>&1
ok "$(cmp -s "$oldC/.claude/settings.json" "$tmp/oldc-set" && echo same)" same "claude --wire refresh: a second run changes nothing"
ok "$(grep -c '^refreshed ->' "$tmp/oldc2.out" || true)" 0 "claude --wire refresh: ... and says nothing about it"
ok "$(python3 -c 'import json,sys;print(sorted(json.load(open(sys.argv[1]))["hooks"]))' "$tmp/dw-good/.claude/settings.json")" "['PostToolUse', 'PostToolUseFailure', 'PreToolUse']" "claude --wire refresh: a fresh guard-only home gets no experimental event"
# ── omp hooks: install.sh without --wire (the jev-update path) refreshes an existing copy, never creates one ──
rel_g="$root/hooks/omp/jev-guard.ts"; rel_h="$root/hooks/omp/jev-honest.ts"
# (1) stale guard + stale honest present -> both equal the release copy; the line names the file; a current file is not reported
rH="$tmp/refhome"; mkdir -p "$rH/.omp/agent/hooks/pre"; printf '// old guard\n' > "$rH/.omp/agent/hooks/pre/jev-guard.ts"; printf '// old honest\n' > "$rH/.omp/agent/hooks/pre/jev-honest.ts"
out=$(HOME=$rH bash "$root/install.sh" --omp 2>&1)
ok "$(cmp -s "$rel_g" "$rH/.omp/agent/hooks/pre/jev-guard.ts" && cmp -s "$rel_h" "$rH/.omp/agent/hooks/pre/jev-honest.ts" && echo same)" same "hooks refresh: install without --wire replaces stale omp hooks with the release copies"
ok "$(printf '%s\n' "$out" | grep -c "^hook  -> refreshed $rH/.omp/agent/hooks/pre/jev-guard.ts$")" 1 "hooks refresh: says which file it refreshed"
out=$(HOME=$rH bash "$root/install.sh" --omp 2>&1)
ok "$(printf '%s\n' "$out" | grep -c '^hook  -> refreshed' || true)" 0 "hooks refresh: a second run changes nothing and says nothing"
# (2) absent -> not created, in the default dir and in a project
aH="$tmp/abshome"; mkdir -p "$aH/.omp/agent"; HOME=$aH bash "$root/install.sh" --omp >/dev/null 2>&1
ok "$([ -e "$aH/.omp/agent/hooks" ] && echo created || echo none)" none "hooks refresh: no hook file is created without --wire"
aP="$tmp/absproj"; mkdir -p "$aP"; HOME=$aH bash "$root/install.sh" --omp --project "$aP" >/dev/null 2>&1
ok "$([ -e "$aP/.omp/hooks" ] && echo created || echo none)" none "hooks refresh: --project without --wire creates no hook file either"
# only the guard present: the honest hook is not created
oH="$tmp/onlyhome"; mkdir -p "$oH/.omp/agent/hooks/pre"; printf '// old\n' > "$oH/.omp/agent/hooks/pre/jev-guard.ts"; HOME=$oH bash "$root/install.sh" --omp >/dev/null 2>&1
ok "$(cmp -s "$rel_g" "$oH/.omp/agent/hooks/pre/jev-guard.ts" && [ ! -e "$oH/.omp/agent/hooks/pre/jev-honest.ts" ] && echo ok)" ok "hooks refresh: the file that exists is refreshed, the one that does not is not created"
# (3) PI_CODING_AGENT_DIR honoured; the default dir is untouched
dH2="$tmp/diroverhome"; dP="$tmp/diroverride"; mkdir -p "$dH2/.omp/agent/hooks/pre" "$dP/hooks/pre"
printf '// old\n' > "$dH2/.omp/agent/hooks/pre/jev-guard.ts"; printf '// old\n' > "$dP/hooks/pre/jev-guard.ts"
HOME=$dH2 PI_CODING_AGENT_DIR=$dP bash "$root/install.sh" --omp >/dev/null 2>&1
ok "$(cmp -s "$rel_g" "$dP/hooks/pre/jev-guard.ts" && echo refreshed)" refreshed "hooks refresh: PI_CODING_AGENT_DIR hook refreshed"
ok "$(cat "$dH2/.omp/agent/hooks/pre/jev-guard.ts")" "// old" "hooks refresh: the default ~/.omp/agent hook is left alone when the override is set"
# project scope: DIR/.omp/hooks/pre
pjH="$tmp/projhome"; pjD="$tmp/projdir"; mkdir -p "$pjH" "$pjD/.omp/hooks/pre"; printf '// old\n' > "$pjD/.omp/hooks/pre/jev-guard.ts"
HOME=$pjH bash "$root/install.sh" --omp --project "$pjD" >/dev/null 2>&1
ok "$(cmp -s "$rel_g" "$pjD/.omp/hooks/pre/jev-guard.ts" && echo refreshed)" refreshed "hooks refresh: --project DIR refreshes DIR/.omp/hooks/pre"
# claude-only target never touches omp hooks; a symlinked hook is left alone
cvH="$tmp/claudeonly"; mkdir -p "$cvH/.omp/agent/hooks/pre"; printf '// old\n' > "$cvH/.omp/agent/hooks/pre/jev-guard.ts"; HOME=$cvH bash "$root/install.sh" --claude >/dev/null 2>&1
ok "$(cat "$cvH/.omp/agent/hooks/pre/jev-guard.ts")" "// old" "hooks refresh: --claude leaves omp hooks alone"
slH="$tmp/symhome"; mkdir -p "$slH/.omp/agent/hooks/pre"; printf '// mine\n' > "$tmp/mine.ts"; ln -s "$tmp/mine.ts" "$slH/.omp/agent/hooks/pre/jev-guard.ts"
out=$(HOME=$slH bash "$root/install.sh" --omp 2>&1)
ok "$(cat "$tmp/mine.ts") $([ -L "$slH/.omp/agent/hooks/pre/jev-guard.ts" ] && echo link)" "// mine link" "hooks refresh: a symlinked hook (and its target) is left alone"
ok "$(printf '%s\n' "$out" | grep -c "^note: omp hook $slH/.omp/agent/hooks/pre/jev-guard.ts is stale and is a symlink: jev-update leaves links alone; update the link target or run ./install.sh --wire$")" 1 "hooks refresh: ... and says so, with the same advice as the doctor"
# a symlink to a CURRENT file is silent; a repeat of the stale one still gets the note
cp "$rel_g" "$tmp/mine.ts"; out=$(HOME=$slH bash "$root/install.sh" --omp 2>&1)
ok "$(printf '%s\n' "$out" | grep -c 'omp hook .* symlink' || true)" 0 "hooks refresh: a symlinked hook that is already current says nothing"
# a failed copy (read-only target) is reported, the install carries on (rc 0, the rest of the output still printed), and each file behaves the same
if [ "$(id -u)" = 0 ]; then echo "SKIP hooks refresh: read-only targets (root ignores file modes)"; else
  for ro in jev-guard.ts jev-honest.ts; do
    other=jev-honest.ts; [ "$ro" = jev-honest.ts ] && other=jev-guard.ts
    rwH="$tmp/rohome-$ro"; rwD="$rwH/.omp/agent/hooks/pre"; mkdir -p "$rwD"; printf '// old\n' > "$rwD/jev-guard.ts"; printf '// old\n' > "$rwD/jev-honest.ts"; chmod 444 "$rwD/$ro"
    out=$(HOME=$rwH bash "$root/install.sh" --omp 2>&1); rc=$?
    ok "$rc" 0 "hooks refresh: read-only $ro -> install.sh still exits 0"
    ok "$(printf '%s\n' "$out" | grep -c "^hook  -> could not refresh $rwD/$ro$")" 1 "hooks refresh: read-only $ro -> 'could not refresh' line"
    ok "$(cat "$rwD/$ro")" "// old" "hooks refresh: read-only $ro stays as it was"
    ok "$(cmp -s "$root/hooks/omp/$other" "$rwD/$other" && echo refreshed)" refreshed "hooks refresh: read-only $ro -> the other hook is still refreshed"
    ok "$(printf '%s\n' "$out" | grep -c '^helper ')" 1 "hooks refresh: read-only $ro -> the rest of the install still runs"
  done
fi
# (4) doctor: stale -> FAIL + exit 1; current -> ok; absent -> no line
hdH="$tmp/hookdoc"; mkdir -p "$hdH/.omp/agent/hooks/pre"; HOME=$hdH bash "$root/install.sh" --omp >/dev/null 2>&1
hook_doctor() { HOME=$hdH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor 2>&1; }
doc_h=$(hook_doctor); rc=$?
ok "$(printf '%s\n' "$doc_h" | grep -c 'omp hook')" 0 "doctor: no omp hook installed -> no omp hook line"
cp "$rel_g" "$hdH/.omp/agent/hooks/pre/jev-guard.ts"; cp "$rel_h" "$hdH/.omp/agent/hooks/pre/jev-honest.ts"
doc_h=$(hook_doctor)
ok "$(printf '%s\n' "$doc_h" | grep -c "^ok   omp hook jev-guard.ts is current ($hdH/.omp/agent/hooks/pre/jev-guard.ts)$")" 1 "doctor: current omp guard hook -> ok line"
printf '// old\n' > "$hdH/.omp/agent/hooks/pre/jev-guard.ts"
doc_h=$(hook_doctor); HOME=$hdH env -u JEV_MCP_URL -u JEV_MCP_TOKEN PATH="$stub:$PATH" bash "$root/install.sh" --doctor >/dev/null 2>&1; rc=$?
ok "$(printf '%s\n' "$doc_h" | grep "^FAIL omp hook")" "FAIL omp hook jev-guard.ts is stale ($hdH/.omp/agent/hooks/pre/jev-guard.ts); run jev-update or ./install.sh --wire" "doctor: stale omp guard hook -> FAIL line naming the path and the fix"
ok "$rc" 1 "doctor: stale omp guard hook -> exit 1"
ok "$(printf '%s\n' "$doc_h" | grep -c 'omp hook jev-honest.ts is current')" 1 "doctor: ... and the current honest hook still reports ok"
# a stale SYMLINKED hook: the doctor says jev-update leaves links alone and what to do instead
ln -sf "$tmp/mine.ts" "$hdH/.omp/agent/hooks/pre/jev-guard.ts"; printf '// old\n' > "$tmp/mine.ts"
doc_h=$(hook_doctor)
ok "$(printf '%s\n' "$doc_h" | grep "^FAIL omp hook")" "FAIL omp hook jev-guard.ts is stale ($hdH/.omp/agent/hooks/pre/jev-guard.ts, a symlink: jev-update leaves links alone; update the link target or run ./install.sh --wire)" "doctor: stale symlinked omp hook -> FAIL with advice that matches jev-update"
cp "$rel_g" "$tmp/mine.ts"; doc_h=$(hook_doctor)
ok "$(printf '%s\n' "$doc_h" | grep -c '^ok   omp hook jev-guard.ts is current')" 1 "doctor: a symlinked omp hook that is current -> ok"
# (5) update.sh end to end (offline curl stub serves this tree as the archive): a stale hook is refreshed, an absent one is not created
uH="$tmp/updhook"; mkdir -p "$uH/.omp/agent/hooks/pre" "$uH/.claude"; printf '// old\n' > "$uH/.omp/agent/hooks/pre/jev-guard.ts"
out=$(HOME=$uH PATH="$ustub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --omp 2>&1); rc=$?
ok "$rc" 0 "update: --omp run succeeds offline"
ok "$(cmp -s "$rel_g" "$uH/.omp/agent/hooks/pre/jev-guard.ts" && echo refreshed)" refreshed "update: jev-update refreshes the stale omp guard hook"
ok "$(cmp -s "$uH/.local/share/honest-jev/hooks/omp/jev-guard.ts" "$uH/.omp/agent/hooks/pre/jev-guard.ts" && echo same)" same "update: ... to the copy in the share dir"
ok "$([ -e "$uH/.omp/agent/hooks/pre/jev-honest.ts" ] && echo created || echo none)" none "update: the honest hook was absent and is not created"
ok "$(printf '%s\n' "$out" | grep -c '^hook  -> refreshed ')" 1 "update: prints one refreshed line"
# jev-update with a stale symlinked hook and a read-only stale one: same notes as install.sh, the update still completes
uS="$tmp/updsym"; mkdir -p "$uS/.omp/agent/hooks/pre" "$uS/.claude"; printf '// old\n' > "$tmp/updsym-target.ts"; ln -s "$tmp/updsym-target.ts" "$uS/.omp/agent/hooks/pre/jev-guard.ts"
out=$(HOME=$uS PATH="$ustub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --omp 2>&1); rc=$?
ok "$rc" 0 "update: a stale symlinked hook does not fail the update"
ok "$(printf '%s\n' "$out" | grep -c "^note: omp hook $uS/.omp/agent/hooks/pre/jev-guard.ts is stale and is a symlink: jev-update leaves links alone; update the link target or run ./install.sh --wire$")" 1 "update: ... and prints the symlink note"
ok "$(cat "$tmp/updsym-target.ts")" "// old" "update: ... and the link target is untouched"
if [ "$(id -u)" != 0 ]; then
  uR="$tmp/updro"; mkdir -p "$uR/.omp/agent/hooks/pre" "$uR/.claude"; printf '// old\n' > "$uR/.omp/agent/hooks/pre/jev-honest.ts"; chmod 444 "$uR/.omp/agent/hooks/pre/jev-honest.ts"
  out=$(HOME=$uR PATH="$ustub:$PATH" REPO_ROOT="$root" JEV_REF=main bash "$root/update.sh" --omp 2>&1); rc=$?
  ok "$rc" 0 "update: a read-only stale hook does not fail the update"
  ok "$(printf '%s\n' "$out" | grep -c "^hook  -> could not refresh $uR/.omp/agent/hooks/pre/jev-honest.ts$")" 1 "update: ... and says it could not refresh it"
  ok "$(cat "$uR/.local/share/honest-jev/installed-ref" 2>/dev/null)" "0000000000000000000000000000000000000000" "update: ... and still records the installed ref"
fi

# ── skill frontmatter: strict-YAML hazards ──────────────────────────────────────
# No YAML parser is available to this script (no npm install, no PyYAML), so this is a lint for the hazard that bit us: an
# unquoted plain scalar holding ": " or " #" (a colon-space reads as a nested mapping; strict parsers throw, omp only loads
# it through its repair path). Prints one problem per line; empty output = clean. Fold with ">-" or quote the value.
fm_problems() {
  awk -v q="'" '
    NR == 1 { if ($0 != "---") { print "line 1 is not ---"; bad = 1; exit } ; next }
    /^---[ \t]*$/ { closed = 1; exit }
    /^[ \t]/ || /^[ \t]*$/ || /^#/ { next }
    {
      i = index($0, ":")
      if (i < 2) { print "line " NR ": not key: value"; next }
      key = substr($0, 1, i - 1); v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
      seen[key] = 1
      if (v == "" || index("\"" q ">|[{&*!", substr(v, 1, 1))) next
      if (v ~ /^[%@`]/ || v ~ /: / || v ~ / #/ || v ~ /:$/) print "line " NR ": unquoted value of \"" key "\" has a colon-space, #, or reserved start"
    }
    END {
      if (!bad && !closed) print "no closing ---"
      if (!bad && !seen["name"]) print "missing name"
      if (!bad && !seen["description"]) print "missing description"
    }'
}
for f in "$root"/skills/*/SKILL.md; do
  ok "$(fm_problems < "$f")" "" "skills: frontmatter of $(basename "$(dirname "$f")") is strict-YAML safe"
done
# negative controls: the lint must fail on the shape that shipped in PR #93 and pass on its two fixes
ok "$(printf -- '---\nname: x\ndescription: Use it, then Jev: before building.\n---\n' | fm_problems | wc -l | tr -d ' ')" 1 "skills: frontmatter lint rejects an unquoted 'Jev: before'"
ok "$(printf -- '---\nname: x\ndescription: >-\n  Use it, then Jev: before building.\n---\n' | fm_problems)" "" "skills: frontmatter lint accepts the folded form"
ok "$(printf -- '---\nname: x\ndescription: "Use it, then Jev: before building."\n---\n' | fm_problems)" "" "skills: frontmatter lint accepts the quoted form"
ok "$(printf -- '---\nname: x\n' | fm_problems)" $'no closing ---\nmissing description' "skills: frontmatter lint rejects an unclosed block"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]

# Install honest-jev (agent runbook)

You are a coding agent. A user gave you this repo URL. Follow this file top to bottom to install the **skills + the guard hook** (local rules, no server) for the host you run in and, if the user wants the optional MCP tools or the model path, to connect them to a **Jev MCP server**. Do not skip the verification section.

## What gets installed
| Piece | By default (`--wire`) | Opt-in |
|---|---|---|
| Skills; `jev-call`, `jev-update`, `jev-report`, `jev-outcome`, `jev-policy` | yes | |
| **Guard hook**: local rules, no server, no model call (PreToolUse, and the PostToolUse / PostToolUseFailure pair that records whether an asked command ran) | yes | |
| MCP entry for the `jev` server (`${VAR}` references only) | yes; it needs a server only when the tools are used | |
| Honest Jev levels, the Stop gate, omp `jev-honest.ts` (all experimental) | no. The Claude Code **plugin** route registers them (dormant: level `off`, Stop gate off); the script route needs `--experimental` for the same set | `--wire --experimental` |
| **Secret redaction for `jev_classify` items** (`jev-classify-redact.js`, experimental, Claude Code only) | **no: a default `--wire` does not install it**, so text sent to `jev_classify` reaches the Worker and its upstream model as written. Redact secrets by hand before calling `jev_classify`. The plugin installs the hook | `--wire --experimental` |
| Model path: the Worker judges what the rules cannot settle, and local allows are checked against its rules fingerprint | no | `JEV_GUARD_MODEL=on` (needs a server) |

## Rules (read first)
1. **Never** commit, print, log or echo `JEV_MCP_TOKEN`, `MCP_BEARER_TOKEN`, `AI_GATEWAY_API_KEY` or any API key. Don't put them in command arguments you will repeat, in chat, in git, or in config files. Config files hold only `${JEV_MCP_URL}` / `${JEV_MCP_TOKEN}` references. Real values live in `~/.config/jev/env` (mode 0600) or the host's secret store.
2. **Ask the user** for anything you don't have. Don't invent URLs or tokens. Ask once, for all missing values together.
3. Everything is idempotent and token-free by default. `install.sh --wire` backs up each config it edits to `<file>.jev-bak` (the first time); later runs add `<file>.jev-bak.<timestamp>` and never overwrite an earlier backup. Config writes are atomic (temp file + rename) and validated before replacing the original.
4. Don't edit the user's shell profile or other agents' config without saying so. Report each file you changed.
5. Don't merge or push anything to the user's repos as part of this install.

## Step 0: get the repo
Check out the **latest release**, the same thing `jev-update` installs (`main` can be ahead of any release). Use a source directory of its own: `install.sh` copies the repo into `~/.local/share/honest-jev`, so running it from a checkout *inside* that directory deletes the checkout's own `skills/` and fails.
```sh
src="$HOME/.local/src/honest-jev"
tag=$(curl -fsSL https://api.github.com/repos/bitskc/honest-jev/releases/latest 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])' 2>/dev/null)
case "$tag" in v[0-9]*) ;; *) echo "could not resolve the latest release (API rate limit? offline?): stop and tell the user" >&2; false;; esac &&
{ [ -d "$src/.git" ] || git clone -q https://github.com/bitskc/honest-jev "$src"; } &&
git -C "$src" fetch -q --tags --force && git -C "$src" checkout -q "$tag" && cd "$src"
```
If the chain stops (no release tag resolved), do not carry on with whatever is checked out (that would be `main`); report it. (No git: set `src` and `tag` as above, then `mkdir -p "$src" && curl -fsSL "https://github.com/bitskc/honest-jev/archive/refs/tags/$tag.tar.gz" | tar xz --strip-components=1 -C "$src" && cd "$src"`.) A direct install does not write the `jev-update` stamp, so `jev-update --check` reports `installed: none` until the first `jev-update`.
Needs: `bash`, `python3`, `curl`, and `node` (or `bun`) on the agent's PATH: the guard's local rules run in it, and `install.sh --doctor` fails without one. Self-hosting (Option B) also needs Node >= 22 and `git`.

## Step 1: detect your host
Pick the first match; if several agents are installed, install for each the user wants (ask if unsure).

| You are | Tell-tale | `--wire` target |
|---|---|---|
| **omp** (oh-my-pi) | you are `omp`; `~/.omp/` exists | `--omp` |
| **Claude Code** | you are `claude`; `~/.claude/` exists | `--claude` |
| **Codex CLI** | `~/.codex/` exists | manual (Step 4c) |
| **Cursor** | running inside Cursor; `~/.cursor/` | manual (Step 4c) |
| other (Gemini CLI, Aider, Windsurf, ...) | none of the above | manual (Step 4c) |

## Step 2: get a Jev MCP server (optional: the guard needs none; choose A or B)
Ask the user: **"The guard works without a server. Do you also want the MCP tools (`jev_*`, `kit_*`) or the model path (`JEV_GUARD_MODEL=on`)? If so: is a Jev MCP server already deployed that you can use (by you or someone you trust: you need its URL and bearer token), or should I deploy one to your Cloudflare account?"** If they want neither, skip to Step 3 (Step 5 then reports `note no server configured`, which is fine). There is no public hosted server.

If the user already set honest-jev up on another machine, or on this machine for a different agent, the server exists: use Option A and do not deploy (see "Second machine or second agent" below).

### Option A: connect to an existing server
Ask the user for:
- `JEV_MCP_URL` (looks like `https://<name>.<subdomain>.workers.dev/mcp`)
- `JEV_MCP_TOKEN` (the server's `MCP_BEARER_TOKEN`)

Best: have the user put them in the environment themselves. If they paste them to you, use them once to create the env file and then never repeat them:
```sh
# values come from the user; export them in this shell only, don't echo
export JEV_MCP_URL=...   # ask the user
export JEV_MCP_TOKEN=... # ask the user
./install.sh --save-env  # writes ~/.config/jev/env with mode 0600
unset JEV_MCP_TOKEN
```
The guard hooks and `jev-call` read `~/.config/jev/env` when the process does not already have the two variables. MCP entries that expand `${JEV_MCP_URL}` / `${JEV_MCP_TOKEN}` still need them in the agent process (`set -a; . ~/.config/jev/env; set +a` in the launcher). Offer to add that line; don't add it silently.

### Second machine or second agent (the server already exists)
Do not deploy and do not ask for Cloudflare access: run Step 0, Step 1, Option A, Step 3 and Step 5 (including its final report).
- The URL and token are in `~/.config/jev/env` on the first machine (the URL is also what `npm run deploy` printed, plus `/mcp`). Cloudflare does not show a secret again, so if the token is lost the user sets a new one with `npx wrangler secret put MCP_BEARER_TOKEN` from `server/`; every machine still on the old token then needs `--save-env` again.
- So the token never enters your transcript, give the user this to run in their own terminal. It reads the token hidden, keeps it out of shell history, and works in bash and zsh. Paste the whole block at once; it is wrapped in `( … )` so the shell reads it as one command, and the variables exist only inside that subshell. The `cd` line is the Step 0 checkout (default `~/.local/src/honest-jev`; if Step 0 used another directory, use that one). `--save-env` writes `~/.config/jev/env` with mode 0600.
```sh
(
  cd ~/.local/src/honest-jev
  printf 'Server URL (ends in /mcp): '; read -r JEV_MCP_URL
  printf 'Token (hidden): '; read -rs JEV_MCP_TOKEN; echo
  export JEV_MCP_URL JEV_MCP_TOKEN
  ./install.sh --save-env
)
```
- A second agent on a machine whose `~/.config/jev/env` is already right: skip `--save-env`, run Step 3 for the new host (`--claude --wire`, `--omp --wire` or `--both --wire`), then Step 5.
- Step 0 installs the latest release. If the server was deployed from an older one and `JEV_GUARD_MODEL=on` is set, Step 5 can report that the guard rules differ from the server's: redeploy from the first machine (`cd server && npm run deploy`; see Troubleshooting). With the model path off (the default) a stale server changes nothing.

### Option B: self-host on Cloudflare Workers
Requirements, ask the user for whatever is missing:
- Cloudflare auth: `npx wrangler login` (interactive; the user does the browser step) **or** `CLOUDFLARE_API_TOKEN` (Workers Scripts: Edit) in the environment (+ `CLOUDFLARE_ACCOUNT_ID` if the token spans several accounts).
  - On a remote machine (SSH, no browser): wrangler's login callback listens on `localhost:8976` (`--callback-port`, default 8976), so from the user's own machine run `ssh -L 8976:localhost:8976 <host>`, then on the remote `npx wrangler login --browser=false`, and have the user open the printed link in a local browser. Alternative without a tunnel: `npx wrangler login --device` (OAuth device flow; wrangler's help: "Useful in containers, remote SSH sessions"). Flags checked with `npx wrangler login --help` (wrangler 4.154.0).
- A Vercel AI Gateway key in `AI_GATEWAY_API_KEY` (routes to model `typesafe-ai/jev`). Direct TypeSafe alternative: `TYPESAFE_API_KEY`. Without any Jev key the server still runs, but only the deterministic guard rules work.

```sh
cd server
npm ci
npm run vendor      # clones jkudish/jev-mcp at a pinned commit and builds ./vendor (not committed); npm test needs it
npm test            # the server suite; must pass (it also writes the rules fingerprint the Worker reports)
npm run deploy      # vendor + fingerprint + wrangler deploy --keep-vars; prints https://<name>.<subdomain>.workers.dev
```
Use `npm run deploy` for the first deploy and for every redeploy: it rebuilds `vendor/` at the pin and regenerates the rules fingerprint, and `--keep-vars` keeps variables set in the dashboard (harmless on a first deploy). It runs the vendor step again, so after the explicit `npm run vendor` above `vendor/` is built twice: `build-vendor.sh` has no hash check — every run removes the build tree, re-clones the pin and rebuilds from scratch, so the second build costs the same as the first.
If the Worker name `jev-mcp` is taken in the account, change `name` in `server/wrangler.jsonc` locally (don't commit it).

Set the secrets. Values are piped via stdin, so they never appear in argv or history:
```sh
umask 077
TOKEN=$(openssl rand -hex 32)                       # generated, not user-supplied
printf %s "$TOKEN" | npx wrangler secret put MCP_BEARER_TOKEN
printf %s "$AI_GATEWAY_API_KEY" | npx wrangler secret put AI_GATEWAY_API_KEY   # or TYPESAFE_API_KEY
export JEV_MCP_URL="https://<url printed by deploy>/mcp"
JEV_MCP_TOKEN="$TOKEN" ../install.sh --save-env     # stores URL + token in ~/.config/jev/env (0600)
unset TOKEN
```
Report back to the user: the **URL** (fine to show) and that the token was saved to `~/.config/jev/env`. Do **not** print the token. If they need it for another machine, tell them to read that file themselves. The Worker is public on the internet and protected only by the token; mention that it can be rotated with `npx wrangler secret put MCP_BEARER_TOKEN`.

## Step 3: install skills, hooks, `jev-call`
From the repo root:
```sh
./install.sh --omp --wire        # omp
./install.sh --claude --wire     # Claude Code
./install.sh --both --wire       # both
./install.sh --claude --wire --project /path/to/repo   # project scope instead of user scope
./install.sh --omp --wire --no-hook                    # skip all hooks (MCP only)
./install.sh --claude --wire --experimental            # also Honest Jev, the jev_classify redact hook and the Stop gate (omp: jev-honest.ts)
```
Without `--wire` it copies the skills, the hook sources (`~/.local/share/honest-jev/hooks/`) and the helpers (`jev-call`, `jev-update`, `jev-report`, `jev-outcome`, `jev-policy`, `jev-policy-hook` in `~/.local/bin`), refreshes omp hook copies that already exist in `~/.omp/agent/hooks/pre/` (never creating one), and prints manual steps; it writes no config and creates no omp hook files. Make sure `~/.local/bin` is on `PATH`. `PI_CODING_AGENT_DIR` (default `~/.omp/agent`) and `CLAUDE_CONFIG_DIR` (default `~/.claude`) move the user-scope config directories, and `install.sh` honours both.

What `--wire` writes (no secrets, only `${VAR}` references):

| Host | MCP entry | Skills | Hooks |
|---|---|---|---|
| omp | `~/.omp/agent/mcp.json` (project: `.omp/mcp.json`) | `~/.omp/agent/skills/` | `~/.omp/agent/hooks/pre/jev-guard.ts` (`--experimental` adds `jev-honest.ts`) |
| Claude Code | `~/.claude.json` top-level `mcpServers` (project: `.mcp.json`) | `~/.claude/skills/` | the guard set from `config/claude-settings-hook.json` into `~/.claude/settings.json` (PreToolUse + the PostToolUse / PostToolUseFailure pair); `--experimental` also merges `config/claude-settings-experimental.json` (Honest Jev levels + classify redact + Stop) |

If a config file isn't plain JSON, the installer refuses to touch it; merge `config/*.json` by hand. A guard-only `--wire` on a host that an older (0.3.x) `--wire` already set up also brings the experimental hooks that are already there (omp `jev-honest.ts`, the Honest Jev, redact and Stop entries in `~/.claude/settings.json`) to this release; it never adds one where there is none.

**Claude Code: plugin or `--wire`, not both.** If the user already installed the plugin (`/plugin marketplace add bitskc/honest-jev`; ask, or check `/plugin`), do not run `--claude --wire`. The plugin registers its hooks from `hooks/claude-plugin-hooks.json` (commands under `${CLAUDE_PLUGIN_ROOT}`) and `--wire` writes the guard hooks into `~/.claude/settings.json` from `config/claude-settings-hook.json` (`--experimental` adds `config/claude-settings-experimental.json`; commands under `~/.local/share/honest-jev`). The strings differ, so Claude Code cannot deduplicate them (and it does not deduplicate across settings and plugins even for identical strings: anthropics/claude-code issue 76297); all matching hooks run in parallel, so with both the guard judges every command twice (two decision rows) and the Honest Jev level hooks fire twice. The plugin ships skills and hooks but no MCP entry (`.claude-plugin/plugin.json` has only `hooks`): with the plugin, add the server with a project `.mcp.json` (`config/claude-mcp.json`, `${VAR}` references). Already ran `--claude --wire` and now want the plugin? Remove the `jev-guard-hook.sh` / `jev-honest-*` / `jev-classify-redact.js` / `jev-stop-verify.js` entries from `~/.claude/settings.json` (or restore its `.jev-bak`) first.

**omp needs a restart after `--wire`.** omp runs the hook copies in `~/.omp/agent/hooks/pre/` (made by `--wire`), not the files under `~/.local/share/honest-jev/hooks/omp/`. `/reload-plugins` refreshes skills, slash commands and MCP servers but not hooks (omp docs, marketplace.md: "restart the session for newly installed non-MCP tools, hooks, or extension modules"), so restart omp. Claude Code's hooks point into `~/.local/share/honest-jev/hooks/`, so `jev-update` refreshes them; `jev-update` (and `./install.sh` without `--wire`) likewise refreshes omp hook copies that already exist in `~/.omp/agent/hooks/pre/` — it never creates one (only `--wire` does). So after `jev-update`: restart omp to load the refreshed copies; do **not** re-run `./install.sh --omp --wire` just because you updated. Run `--omp --wire` only for a fresh install or when a hook file is absent. To see whether a copy differs from the release: `cmp ~/.local/share/honest-jev/hooks/omp/jev-guard.ts ~/.omp/agent/hooks/pre/jev-guard.ts` (same for `jev-honest.ts`), or `--doctor`, which reports a stale omp hook.

## Step 4: host-specific notes

### 4a. omp (oh-my-pi)
- MCP shape (what `--wire` writes; omp expands `${VAR}` in `url` and `headers`; an unresolved placeholder shows up as a 401):
  ```json
  { "mcpServers": { "jev": { "type": "http", "url": "${JEV_MCP_URL}", "headers": { "Authorization": "Bearer ${JEV_MCP_TOKEN}" } } } }
  ```
- Reload: restart omp to load the hooks (see Step 3). For MCP entry and skills changes alone, `/mcp reload`, `/reload-plugins`, then `/mcp list`, `/mcp test jev` is enough.
- omp itself fails **closed** when a hook's `tool_call` handler throws or times out, so `jev-guard.ts` / `jev-honest.ts` catch their own errors and fail open. If either misbehaves, delete that file from `~/.omp/agent/hooks/pre/` and restart omp.
- **gstack coexists.** gstack runs fine in omp, and its `careful` / `freeze` regex checks stay the fast path. The Jev hooks only add a second opinion; don't remove or reorder gstack's hooks.

### 4b. Claude Code
- Equivalent CLI (stores the *expanded* token in `~/.claude.json`, so prefer `--wire`, which stores references): `claude mcp add --transport http jev "$JEV_MCP_URL" --header "Authorization: Bearer $JEV_MCP_TOKEN"`.
- Tools show up as `mcp__jev__<tool>`. Restart Claude Code after wiring; verify with `/mcp`.
- Hooks from `--wire`: `PreToolUse` on `Bash|Read|NotebookRead|Grep` (`jev-guard-hook.sh`: the deterministic rules run **locally** through `hooks/jev-guard-local.mjs` (one `node` process, rules from `~/.local/share/honest-jev/jev-policy/server/src/kit`, no npm install needed), so a command they settle never touches the network and **no server is needed**; `JEV_GUARD_MODE=shadow` logs only) and the same script on `PostToolUse` / `PostToolUseFailure` (it records `asked_ran` when an asked command ran). With `--experimental`: SessionStart / SubagentStart / UserPromptSubmit (Honest Jev levels), `PreToolUse` on `jev_classify` (`jev-classify-redact.js`), and Stop (`jev-stop-verify.js`, off until `JEV_STOP_GATE`/`stopGate` is set).

### 4c. Codex, Cursor and everything else (manual, generic)
1. **Skills**: `./install.sh` already copied them to `~/.omp/agent/skills` / `~/.claude/skills`. Copy `skills/*/` (each a `SKILL.md`) to the host's skills directory if it has one (Codex: `~/.codex/skills/`; check the host's docs), or paste the `description` + body into its rules file (`.cursor/rules/`, `AGENTS.md`, ...).
2. **MCP**: add a streamable-HTTP server named `jev` with URL `$JEV_MCP_URL` and header `Authorization: Bearer $JEV_MCP_TOKEN`, using the host's env-var reference syntax where it has one:
   - Codex `~/.codex/config.toml`: `[mcp_servers.jev]` with `url = "<JEV_MCP_URL>"` and `bearer_token_env_var = "JEV_MCP_TOKEN"`.
   - Cursor `~/.cursor/mcp.json`: `{"mcpServers":{"jev":{"url":"${env:JEV_MCP_URL}","headers":{"Authorization":"Bearer ${env:JEV_MCP_TOKEN}"}}}}`.
   - Anything else: `config/claude-mcp.json` is the generic shape.
   These host formats change; confirm against the host's current docs before writing.
3. **No MCP client at all**: use the shell helper `jev-call <tool> '<json>'` (installed to `~/.local/bin`). The skills work with it unchanged.
4. Skip the hook unless the host has a pre-tool-call hook you can map `hooks/jev_guard_hook.py` onto (stdin JSON in, JSON decision out).

## Step 5: verify (required)
Run the doctor. It reads `~/.config/jev/env` itself when the process has neither `JEV_MCP_URL` nor `JEV_MCP_TOKEN`, so loading the file first is not needed for it. It reads `JEV_GUARD_MODEL` from **its own environment**, so export it in the shell you run the doctor from if the agent runs with it:
```sh
./install.sh --doctor
```
Expected: no `FAIL` line and exit code 0. The doctor checks the guard's rules **and that the guard is wired** (see the wiring paragraph below); a green doctor means the hook is installed. **With the model path off (the default) and no server** it prints (real output of `bash install.sh --doctor` in a scratch home with `--wire` run):
```
ok   guard rules load locally (<share dir>/jev-policy/server/src/kit/guard.mjs)
note no server configured (JEV_MCP_URL / JEV_MCP_TOKEN): the guard does not need one; the jev_* and kit_* MCP tools and JEV_GUARD_MODEL=on do
note guard runs on local rules only (JEV_GUARD_MODEL is off, the default): no server is asked about commands and the rules fingerprint is not compared. A command the rules flag but cannot settle is allowed and logged as would_have=ask
ok   Claude Code guard hooks wired: PreToolUse + PostToolUse + PostToolUseFailure (<share dir>/hooks/jev-guard-hook.sh)
ok   omp guard hook present (<omp dir>/hooks/pre/jev-guard.ts)
ok   omp hook jev-guard.ts is current (<omp dir>/hooks/pre/jev-guard.ts)
ok   skills in <skills dir>
ok   jev-call installed
```
With a server configured and the model path off, the doctor adds `ok   JEV_MCP_URL set`, `ok   JEV_MCP_TOKEN set`, `ok   /health`, `ok   unauthenticated call rejected (401)` and `ok   tools/list = 16 tools` (the MCP tools use the server) and still does not compare rules fingerprints. **With `JEV_GUARD_MODEL=on`** a server is expected, and the doctor prints, in this order (stub server):
```
ok   guard rules load locally (<share dir>/jev-policy/server/src/kit/guard.mjs)
ok   JEV_MCP_URL set
ok   JEV_MCP_TOKEN set
ok   /health
ok   unauthenticated call rejected (401)
ok   guard rules match the server's (fingerprint <12 hex>)
ok   tools/list = 16 tools
ok   Claude Code guard hooks wired: PreToolUse + PostToolUse + PostToolUseFailure (<share dir>/hooks/jev-guard-hook.sh)
ok   omp guard hook present (<omp dir>/hooks/pre/jev-guard.ts)
ok   omp hook jev-guard.ts is current (<omp dir>/hooks/pre/jev-guard.ts)
ok   skills in <skills dir>
ok   jev-call installed
```
`<share dir>`, `<omp dir>` and `<skills dir>` are placeholders for the real paths; with both hosts installed there is one `skills in …` line per host. The wiring lines appear for each host whose config dir exists (`~/.claude`; `PI_CODING_AGENT_DIR`, default `~/.omp/agent`); with neither, the doctor prints `note no Claude/omp config found (<claude dir>, <omp dir>): guard hook wiring not checked`. The `omp hook jev-honest.ts is current` line appears only when that file is there (from `--experimental`, or a 0.3.x `--wire`). The first line is the guard's local rules, which need only `node` or `bun`, no server. With the model path on, `guard rules match the server's` compares the rules fingerprint of this machine with the one the Worker reports; if they differ it is a `FAIL` (see Troubleshooting), and an older Worker that reports none gets a `note` instead. With the model path on and no server: `FAIL JEV_MCP_URL not set` and `FAIL JEV_MCP_TOKEN not set`. A URL without a token (or the reverse) is a `FAIL` either way. Rules that do not load are a `FAIL` and `note the guard is not checking commands` whatever the model setting. `JEV_GUARD_LOCAL=off` in the doctor's shell prints a note that the local rules are skipped. The doctor never prints the token.

**Wiring is checked, not assumed.** Rules that load do nothing if no hook calls them, so the doctor fails when the guard is not wired on a host it can see. For Claude Code (settings in `~/.claude/settings.json` or `settings.local.json`): `FAIL Claude Code PreToolUse: no PreToolUse entry for jev-guard-hook.sh in <settings.json>, so the guard does not run; run ./install.sh --wire` (the same for `PostToolUse` and `PostToolUseFailure`, the pair that records whether an asked command ran), and `FAIL Claude Code <event> guard hook <path> is missing or not executable; run ./install.sh --wire`. For omp: `FAIL omp guard hook missing (<path>), so the guard does not run; run ./install.sh --wire`. With the `honest-jev` Claude Code plugin installed and no settings entry the doctor prints a `note` instead (the plugin registers the hooks; do not also run `--wire`), and a settings file that is not plain JSON gets a `note`. Project-scope installs (`--project`) are not looked at. If the doctor fails here, run the command it names, restart the agent and run the doctor again; do not report the install as verified until it exits 0.

`install.sh` reads `~/.config/jev/env` too, and so do the guard hooks and `jev-call`, but only when the process has **neither** `JEV_MCP_URL` nor `JEV_MCP_TOKEN`: one value in the process and the other in the file are never combined (the doctor says `note a value in the process and a value in <path> are not combined, so the hooks do not use the file`). A value found only in the file is shown as `ok   JEV_MCP_URL set (from <path> only)` (same for the token), followed by:
```
note the guard hooks and jev-call read <path> themselves. An MCP entry that uses ${JEV_MCP_URL} / ${JEV_MCP_TOKEN} still needs those variables in the agent process
```
So the guard reaches the server from that file alone; only the MCP entry needs the variables exported before launching the agent (`set -a; . ~/.config/jev/env; set +a`).

With omp wired, the doctor also compares `hooks/pre/jev-guard.ts` and `jev-honest.ts` (under `PI_CODING_AGENT_DIR`, default `~/.omp/agent`) with the installed release: `ok   omp hook <name> is current` or `FAIL omp hook <name> is stale (<path>); run jev-update or ./install.sh --wire` (for a symlinked hook: `FAIL omp hook <name> is stale (<path>, a symlink: jev-update leaves links alone; update the link target or run ./install.sh --wire)`). No line when the file is not there. `jev-update` and `./install.sh --wire` both refresh an omp hook file that already exists (a `jev-honest.ts` from a 0.3.x `--wire` included), so either command clears a stale line; only `--wire` creates one (`jev-guard.ts`, and `jev-honest.ts` with `--experimental`). A symlinked hook is left alone, a copy that fails (read-only) is reported as `hook  -> could not refresh <path>` and the run carries on, and omp must be restarted to load the new copy (`/reload-plugins` does not reload hooks).

Then in the host (after restart/reload):
1. List MCP tools (omp: `/mcp test jev`; Claude Code: `/mcp`), if you connected a server. Expect **16**: 12 `jev_*` + `kit_guard_command`, `kit_size_dispatch`, `kit_verify_done`, `kit_decide`.
2. Call a cheap deterministic tool, which needs no model call:
   ```sh
   jev-call kit_guard_command '{"command":"ls","cwd":"/tmp"}'        # expect decision "allow"
   jev-call kit_guard_command '{"command":"cat .env","cwd":"/tmp"}'  # expect decision "block"
   ```
3. Confirm the skills are visible (`jev-classify`, `jev-command-guard`, `jev-dispatch-sizing`, `jev-verify-before-done`, `fast-file-search`).
4. Optional: `JEV_MCP_URL=... JEV_MCP_TOKEN=... ./tests/test-hook.sh` for the end-to-end hook test.

Finish with a short report to the user: host(s) detected, option used (A/B), files created or modified (with the `.jev-bak` backups), server URL (no token), doctor result.

## Guard settings
Environment variables for the agent process (set them where the agent starts). Defaults are the 0.4 behaviour; the effect column says what restores the 0.3.x one.

| Variable | Default | Effect |
|---|---|---|
| `JEV_GUARD_MODEL` | off (only the word `on` turns it on) | `on`: a command the rules cannot settle goes to the Worker's `kit_guard_command`, and a local allow is checked against its rules fingerprint. Needs `JEV_MCP_URL` + `JEV_MCP_TOKEN`. This is the 0.3.x behaviour |
| `JEV_GUARD_ASK_NO_UI` | `allow` | omp with no UI to answer an ask: `allow` runs the command (outcome `no_ui_allowed`); `block` stops it (outcome `no_ui`, the 0.3.x behaviour). **With the default a headless omp run executes `git push -f origin main`, `terraform destroy` and `curl -X DELETE` to a non-local URL without a prompt; set `JEV_GUARD_ASK_NO_UI=block` to restore the stop.** Policy-gate asks and over-long-command asks always block |
| `JEV_GUARD_MODE` | enforce | `shadow` logs what the guard would do and never blocks |
| `JEV_GUARD_LOCAL` | on | `off` skips the local rules and sends every call to the server (the model path) |
| `JEV_GUARD_LOCAL_TIMEOUT` | `1.5` (seconds, Claude Code) | time budget of the local rules; a miss allows the command unchecked (`local_rules_unavailable`) |
| `JEV_STOP_GATE` | unset (off) | `on` (= `both`), `verify`, `honest`, `both`. The `strict` Honest Jev level no longer arms it. Experimental |
| `JEV_LEDGER` | `~/.local/state/jev/ledger.jsonl` | absolute path of the decision ledger; `off` disables it |

The rules judge a command up to 40,000 characters whole; a longer command asks (a block in headless omp). Details: [README, Guard hook](../README.md#guard-hook).

## Troubleshooting
| Symptom | Cause / fix |
|---|---|
| 401 on every call | Token missing or wrong. Placeholders unexpanded means the agent process doesn't have `JEV_MCP_TOKEN` in its environment: export it **before launching** the agent. Rotate with `wrangler secret put MCP_BEARER_TOKEN`. |
| `tools/list` does not return 16 | Doctor says `FAIL tools/list returned '<n>' (want 16; bad token?)`: an old deploy or a bad token. Re-run `npm run deploy` in `server/`. |
| `/health` fails | Wrong URL (must end in `/mcp` for `JEV_MCP_URL`; `/health` is derived from it) or the Worker isn't deployed. |
| 403 from Cloudflare with a custom script | Python's default urllib User-Agent is blocked; set another User-Agent. |
| `npm run vendor` fails | Needs `git`, network, Node >= 22. `JEV_MCP_SRC=/path/to/jev-mcp npm run vendor` uses a local checkout. |
| Jev tools fail, guard still works | No `AI_GATEWAY_API_KEY`/`TYPESAFE_API_KEY` on the Worker (the guard's deterministic rules need none; the hooks run them locally anyway). Set one with `wrangler secret put`. |
| Hook blocks or slows every command | `JEV_GUARD_MODE=shadow` to log only; or remove the hook entry. With the model path on, the server path fails open on timeout (2 s). `JEV_GUARD_LOCAL=off` makes the hook send every call to the server instead of settling rule-decided commands locally. |
| A command ran that the guard used to ask about | By design in 0.4: the converted asks are allowed and logged (`would_have: "ask"` in the ledger; `jev-report` counts them). The irreversible classes still ask, but headless omp runs those asks unprompted (`git push -f origin main`, `terraform destroy`, `curl -X DELETE` to a non-local URL: outcome `no_ui_allowed`); `JEV_GUARD_ASK_NO_UI=block` restores the stop. `git push --delete origin main` and `git push origin :main` are never asked, in any mode (allow with `would_have: "ask"`). |
| `FAIL Claude Code ... no PreToolUse entry for jev-guard-hook.sh` / `FAIL omp guard hook missing` / `... is missing or not executable` | The guard is not wired (or its hook script is gone), so nothing calls the rules. Run `./install.sh --wire` (add `--claude` or `--omp` for one host), restart the agent, run `./install.sh --doctor` again. With the Claude Code plugin installed, do not `--wire`: the doctor then prints a note instead. |
| "no server is configured" (the guard says its local rules are unverified) | Only with `JEV_GUARD_MODEL=on`: neither the process nor `~/.config/jev/env` has an `https://` `JEV_MCP_URL` and a `JEV_MCP_TOKEN` (the file value must be single-quoted, the form `--save-env` writes). Commands the rules block or ask on are still judged locally. `./install.sh --doctor` shows whether the local rules load and whether each value came from the environment or only from the env file. With the model path off no server is needed and this notice never appears. |
| "the rules on this machine differ from the server's" / "could not confirm that the rules on this machine match the server's" | Only with `JEV_GUARD_MODEL=on`. The local rules are not byte-identical to the Worker's (or the Worker could not say). The guard did the safe thing: a command the local rules would allow was sent to the server to decide, and a local block or ask was kept. `./install.sh --doctor` (run with `JEV_GUARD_MODEL=on` exported) prints both rules fingerprints (`FAIL guard rules differ from the server's (here ..., server ...)`). If the server is newer: `jev-update`, then restart the agent (omp keeps the rules it first loaded until it restarts). If this machine is newer: deploy the Worker (`cd server && npm run deploy`; the build regenerates the rules fingerprint, so a deploy of an edited working tree cannot report a stale one). "Could not confirm" with a note that the server did not report a fingerprint means an older Worker: deploy it first. |
| "the server did not answer, so for the next minute commands the local rules would allow stand locally" | Only with `JEV_GUARD_MODEL=on`. The Worker timed out, refused or reset the connection (or DNS/TLS failed) while the guard was verifying a local allow. For 60 s local allows stand with no server call (log rows: `fail_open`, `client_timeout` / `client_network`); local blocks and asks and unclear commands are unchanged. Check the URL and that the Worker is up (`curl -s <worker>/health`); a wrong or revoked token is a 401 and never opens this window (it shows as a prompt). Any successful call ends the window early. |
| "Jev guard · OFF: local rules failed to run; commands are unchecked" | Nothing checked the commands. Run `./install.sh --doctor`: `FAIL guard rules do not load locally` means no `node`/`bun` on the agent's PATH, or the rules were not installed (re-run `./install.sh`). Decision-log rows for this state have `fail_reason: local_rules_unavailable`. With `JEV_GUARD_MODEL=on` and a server configured the call falls through to the server instead. |
| Skills not showing | Restart the agent or `/reload-plugins` (omp); check the skills dir for your host in Step 3. |
| `refusing to edit ...: not plain JSON` | The file has comments or trailing commas. Merge `config/*.json` by hand. |
| Undo | Restore the `*.jev-bak` files, remove `~/.omp/agent/skills/jev-*`, `~/.claude/skills/jev-*`, `fast-file-search`, `~/.omp/agent/hooks/pre/jev-guard.ts` and `~/.omp/agent/hooks/pre/jev-honest.ts` (copied, so no backup holds them; `jev-honest.ts` is there if you used `--experimental` **or wired under 0.3.x**, which wired it by default), `~/.local/share/honest-jev`, `~/.local/src/honest-jev`, and `~/.local/bin/jev-call`, `jev-update`, `jev-report`, `jev-outcome`, `jev-policy`, `jev-policy-hook`. Claude Code: the `*.jev-bak` restore removes the hook entries; to keep the rest of `settings.json`, delete the entries whose command contains `honest-jev/hooks` (the guard, and with 0.3.x or `--experimental` also the Honest Jev, redact and Stop ones) by hand. |

More detail: [README.md](../README.md). Licences and attribution: [NOTICE.md](../NOTICE.md).

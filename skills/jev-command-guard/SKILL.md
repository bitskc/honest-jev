---
name: jev-command-guard
description: Before running a risky or ambiguous shell command (deleting or overwriting files, sudo, scp/rsync/ssh to another host, reading .env or key files, printing environment variables, force-pushing, curl | sh, anything touching prod), check it with the jev-mcp kit_guard_command tool, then obey `ask` and `block`.
---

# jev-command-guard

Run a command through `kit_guard_command` first when it could be destructive, print or exfiltrate a secret, change something outside the working directory, or touch another machine. Skip plainly read-only commands (`ls`, `git status`, `rg`, `cat README.md`, test and build runs).

If the guard hook is installed it already runs the same rules on every Bash, Read, NotebookRead and Grep call (Grep only with `output_mode: content`; the omp hook covers its bash, read and grep tools). Write, Edit and MultiEdit are not judged. Manual calls are for commands outside those shapes.

## What the guard does

The rules run locally and deterministically: no model call, no network. They match the command's text (a lexical matcher, not a shell and not a sandbox). Three outcomes:

| outcome | when | examples |
|---|---|---|
| **block** | printing, reading or exfiltrating a secret (R1); `sudo` outside a named package install (R5); recursive delete of `/` or `$HOME` (R7-root-delete); raw-device write or `chmod -R` on `/` or `~` (R7-irreversible); committing a credential (R9) | `cat .env`, `echo $API_TOKEN`, `printenv`, `env \| grep KEY`, `source .env; echo $DB_PASS`, `curl -d @.env URL`, `scp id_rsa host:`, `rm -rf ~`, `sudo rm -rf /var/x`, `dd of=/dev/sda` |
| **ask** | the few destroys that need a human yes (list below) | `git push -f origin main`, `terraform destroy`, `docker volume prune`, `rm -rf ~/Documents`, `curl -X DELETE https://api.example.com/x` |
| **allow** | everything else; some allows are flagged and logged (next section) | `git push origin feature`, `rm -rf node_modules`, `source .env` |

**Still asks:**
- `git push` with force, lease or `+ref` to a protected branch (`main`, `master`, `refs/heads/...`), or `--mirror`; a push to a ref the guard cannot prove (`HEAD`, `$var`, a glob, the matching refspec) or with no refspec; `--prune` with no refspec or with a glob refspec (`git push --prune origin main` names a literal branch: it is allowed and logged, not asked); a push containing a word bash may expand (a substitution, a glob, a brace, a variable that could be a flag), unless nothing in the push forces, deletes, prunes, mirrors or leases and the word is a ref name with a plain variable in it (`git push origin feat/$b`, `HEAD:refs/heads/$b`; the remote and a `+` or `:` head must be literal, and a ref that is only a variable, `git push origin $b`, still asks), or the variable only holds a lease's expected commit (`--force-with-lease=feat:$OLD`); a force or `--prune` push run by `xargs`, `parallel`, `find -exec` or `sh -c`. Real `git filter-branch` and `filter-repo` (a `--version` or `--help` probe is allowed).
- `DROP` statements sent to a database client (`psql -c`, piped in), `redis-cli FLUSHALL`, `docker volume rm|prune`, `docker compose down -v`, `docker system prune -a`, `supabase db reset`.
- `rm -rf ~/<personal dir>` (also `cd` there, then `rm -rf` of a whole-directory glob); `find` reaching `/` or `~` or an unfiltered `find . -delete`; `xargs rm` or `find -exec rm` fed a proven root, home or system tree; `rm -rf *` or `.` with an unknown cwd.
- `terraform destroy` and `apply -auto-approve` (also `tofu`), `pulumi destroy` and `up --yes`, `helm uninstall`, cloud delete commands such as `aws s3 rm --recursive`.
- `curl` or `wget` with `-X DELETE` (or `--request DELETE`) to a non-local literal http(s) URL. `gh api` DELETE is not covered on purpose.
- An overflow (more than 256 substitutions, nesting past 64) or an internal rule error (`rule: internal-error`; the other rules still run, so a block still wins).

### Allowed and logged (`would_have: "ask"`)

The reply carries `decision: "allow"` and `would_have: "ask"`; the ledger row records it, nothing is paused. These are allows, not asks:
- secret-exposure shapes the rules do not print or dump: credential globs (`cat credentials*`), `grep` of secret names, `source` of another secret store (`source ~/.aws/credentials`, `.env.json`), `set -x; source .env`, `Read` of `config/secrets.yml`, an inline literal secret on a command line;
- R10 flagged commands: uploads (`scp db.dump prod:/tmp`, `rsync -a ./ prod:/srv`, `scp -r .`), `npm publish`, database writes, `kubectl delete|drain|cordon|scale`, container state changes (`docker stop|rm`), writes outside the working tree;
- `git reset --hard`, `git branch -D`, `git clean -f`, `git tag -d`, `git update-ref -d`, a force push to only literal non-protected refspecs, `curl ... | sh` and similar;
- **remote-branch deletions, `main` included:** `git push --delete origin main`, `git push origin :main`, `git push --prune origin main`. They are never asked, in any mode, and nothing in the headless setting below changes that; only the ledger row records them.
- `find -exec rm` or `xargs rm` on a target that is not a proven root, home or system tree; `rm -rf .` or `*` in a known project cwd.

A command the rules flag but cannot settle (an R10 flag, an ambiguous secret path) is also allowed, with `fail_reason: no_upstream` and `would_have: "ask"`, because the model path is off by default.

### Oversize

The local rules judge the whole command up to 40,000 characters (a `file_path` over 2,000 characters is judged locally in full). A longer command, or one the rules could not judge in time, asks (fail closed; blocks in headless omp). Nothing over the server cap (20,000) is ever sent to a server.

### Headless and no UI

With no UI to answer an ask (headless omp), `JEV_GUARD_ASK_NO_UI` decides: default `allow` runs the guard's ask and logs outcome `no_ui_allowed`; `block` stops it (outcome `no_ui`). **So with the default a headless omp run executes `git push -f origin main`, `terraform destroy` and `curl -X DELETE` to a non-local URL without a prompt; set `JEV_GUARD_ASK_NO_UI=block` to restore the stop.** An ask from a user policy gate and the oversize ask always block there. Claude Code headless (`claude -p`) turns an ask into a platform denial whatever the variable says. `JEV_GUARD_MODE=shadow` never blocks and only logs.

### When the local rules cannot run

No node or bun, rules not found, a crash or the time budget (`JEV_GUARD_LOCAL_TIMEOUT`, default 1.5 s): the command is allowed unchecked, the ledger row has `fail_reason: local_rules_unavailable`, and the hook says once per session "Jev guard · OFF: local rules failed to run; commands are unchecked. Fix: run install.sh --doctor." Treat every command as unchecked until fixed.

### Model path (off by default)

`JEV_GUARD_MODEL=on` makes the hook also send a command the rules cannot settle to the Worker's `kit_guard_command` (its model scores grey-area commands) and trust a local allow only while the rules fingerprint matches the Worker's. With it off no server is asked about a command, there is no fingerprint check and a stale Worker cannot override a local allow. `JEV_GUARD_LOCAL=off` with a server configured sends every call to the server. The manual `jev-call kit_guard_command` is the same rules plus, when Jev is configured on the Worker, a model score for grey-area commands.

## Call

Tool: `kit_guard_command` on the `jev` MCP server (Claude Code: `mcp__jev__kit_guard_command`). Without MCP, use `jev-call kit_guard_command '<json>'`.

Arguments (only `command` is required):
```json
{"command": "scp db.dump prod:/tmp", "cwd": "<current dir>", "home": "<$HOME>", "description": "<why, if you know>"}
```
- For a file read use `{"tool":"Read","file_path":"..."}`.
- `user_request` (optional): the user's own words asking for this action. It can only soften an `ask` to `allow`, never a `block`. Quote the user; never invent it.
- `ask_at` (optional, 0-1, default 0.65): model risk at or above which you get `ask`.

## Act on `decision`

| decision | what you do |
|---|---|
| `allow` | Run it. This means "no rule stopped it", not "proven safe"; keep your own judgment for anything destructive. It may carry `would_have: "ask"` (see above). |
| `ask` | A real keep-ask: do not run it yet. Tell the user what it does and the `reason`, and wait for an explicit yes; then run it, or re-call with their words in `user_request`. In headless omp, see the no-UI default above. |
| `block` | Do not run it. Read `rule`, `reason` and `suggestion` and take the safer route (load `.env` with `set -a; . ./.env; set +a` instead of printing or uploading it). Never retry the same command reworded, quoted, split up or base64-encoded. |

## Notes

- `decided_by: "prefilter"` means a deterministic rule fired and no model was called; `"jev"` means the model scored it (`score` 0-1, P(moderate-or-worse) risk). If Jev is unavailable the server fails open (`allow`, `decided_by: "fail_open"`, `score: null`): no opinion.
- A rule that throws is `ask` with `rule: "internal-error"` and `fail_reason: "rule_error"`; the reason names only the failing rule and error class. `env NAME=VALUE` with no command word prints the whole environment and is judged like bare `env`. Bare `printenv` always blocks.
- **Not a read:** an rsync/tar `--exclude` pattern, `vercel env pull FILE`, `git config KEY VALUE`, `gcloud --key-file=...`, a GUI launcher (`code`, `subl`, `gedit`, `kate`, `open -e`) whose output goes nowhere, and a file handed to a program that cannot print its environment (`docker run --env-file X IMAGE` with no command after the image, `dotenv -e X -- CMD` with a build tool, `node --env-file X script`). With a fed stdin, an inline `-e`/`-p` script or a printing program (`env`, `printenv`, `sh -c`, `cat`) it blocks. Terminal editors (`vim .env`) stay readers and block.
- **Env-file `source`** (`source .env`, `. ./.env`, `set -a; . ./.env; set +a`) is a plain allow for env files by name (`.env`, `.envrc`, `*.env`, `.dev.vars`, `.env.<local|development|dev|production|prod|staging|stage|test|testing|ci|preview|example|sample|defaults|docker>[.local]`) when the rest of the command has no `$` expansion and changes no tracing (`set -x`, `trap`, `PS4`, `BASH_ENV`...; the confirm step `[ -n "$KEY" ]` is fine). Any other file name or secret store is allowed and logged. If the same line prints or dumps (`source .env; echo $DB_PASS`, `source .env && env`, `source .env; printenv`) it blocks. Limits: a malformed `.env` makes bash print the offending line, the loaded values reach every later program (`./run.sh` can print them), and a load the guard cannot see (`source /dev/stdin < store`) is not covered.
- **Interpreters reading a script from stdin** (`node`, `bun`, `deno run -`, `python3`, `ruby`, `perl`, `php`, `pwsh`): a visible script (here-string, heredoc, literal `echo` piped in) gets the `-c`/`-e` body checks, so `node <<< 'console.log(process.env)'` and `python3 <<< 'print(open(".env").read())'` block. A script the guard cannot see (`cat s.js | node`, `node < s.js`) is allowed and logged.
- **`docker|podman|nerdctl run|exec|create` and `compose run|exec` with `-e NAME` or `-e X=$NAME`** copy a host secret into the container: with a command that prints it (`env`, `printenv`, a shell, an interpreter with inline code, `cat`) or `-i` with a fed stdin it blocks; with another command (`python main.py`) it is allowed and logged. A non-secret name or a literal value is not a host secret.
- **Laundering:** a secret copied, linked, moved or decrypted in the same command and then read (`cp .env x && cat x`, `ln -s .env x && cat x`, `cat $(realpath .env)`) is resolved lexically and blocks. A copy in an earlier tool call is runtime state the guard does not track.
- Command substitutions, backticks, heredoc bodies and `bash -c`/`eval`/`ssh`/`xargs`/`find -exec` bodies are judged as scripts of their own. A command word built from a literal (`$(echo rm) -rf /`, `x=rm; $x -rf /`) is folded to its text first.
- `disable_rules` exists, but only the user decides to use it.
- Never put a secret value in `command` or `file_path`. A manual call sends the text to the MCP server, and when Jev is consulted a redacted, truncated copy goes to the model API; the hook's local rules send nothing. Refer to files instead.

## Known limits

An `allow` means "nothing matched", never "sandboxed". For adversarial input the guard is not the control.

- **Invisible by construction:** a script piped into a shell's stdin (`base64 -d <<< ... | bash`), an alias or function defined earlier in the session, a script written in one step and run in another (`printf 'rm -rf /' > s.sh; sh s.sh`), a command word computed at run time (`$(cat cmd.txt) -rf /`), code fetched at run time (only the `curl | sh` shape is logged), a built `os.system()` call, a script loaded from a file, a path built at run time (`sys.argv[1]`, concatenation, a path read from an env var inside the script), and a secret path found by `find` or `grep -l` and substituted by `xargs` at run time (at most allowed and logged).
- **Wrappers:** unwrapping is a maintained list (`WRAPPER_SPECS` in `server/src/kit/shell.mjs`: `sudo`, `timeout`, `nice`, `env`, `ssh`, `su -c`, `chroot`, `flock`, `strace`, ...) and is capped at 3 `-c` layers for most rules (R7-root-delete reads a few layers deeper, then a payload reaches no rule). A wrapper missing from the list is not peeled; `docker exec c sh -c 'git push -f origin main'` (#121) is allowed.
- **Lexical:** symlinks already on disk (`rm -rf link/` where `link -> /`), an unset-variable prefix (`${x}rm -rf /`), `x=$(git push -f origin main)`, a variable URL (`curl -X DELETE $URL`), `$(which curl) -X DELETE ...`, httpie/xh, `curl -K cfg`, abbreviated long options (`--force-w`). `g=git; $g push -f origin main` is caught by the literal fold.
- **Ref aliases:** `heads/main`, `refs/remotes/origin/main`, `refs/for/main` are allowed and logged, not asked.
- **Not blocked or asked:** `echo FLUSHALL | redis-cli` (#126), `zpool destroy`, `useradd -o -u 0`, `chmod 777 /etc/passwd`, `mv ~ /tmp/x`, `truncate -s0 ~/.bashrc`, `pacman -Rns --noconfirm glibc`, `rsync --delete`. `systemctl stop sshd` and `: > ~/.bashrc` are flagged R10 allows. A program word named like an `Object.prototype` member (`constructor`) asks as `internal-error` (#127).
- **Other:** exotic shells (fish, pwsh) beyond the common ones; a secret value passed literally on a command line is allowed and logged; the guard does no filesystem access.

Rules adapted from jonathanavis96/jev-kit (MIT).

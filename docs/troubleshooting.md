# Troubleshooting

Quick reference for when something doesn't work. Symptoms first — search this page for what you see on screen, then read the fix.

If you can't find your symptom here, the most recent entries in `HISTORY.md` and the dogfood-test logs in `docs/dogfood-guide.md` cover many real failures with their fixes.

---

## Always first: run the doctor

```bash
atelier-doctor               # from any shell
atelier-doctor --fix         # apply auto-fixable repairs in one pass
```

Inside a Claude session the same checks live at `/atelier:doctor` (with `--fix` as an arg). Each `✗` line in the doctor's report carries the fix command — `--fix` applies the ones it can resolve on its own (templates symlink, stale shellrc block, marketplace not registered, missing helper symlinks). Re-run plain `atelier-doctor` afterward to confirm.

If the doctor flags a version mismatch between the installed atelier and the latest released tag, run `atelier-update` and re-check.

For checks the doctor cannot perform (it can't reach the network, your shell hasn't loaded the hooks yet, etc.), see the sections below.

---

## Managed vs clone install — which do you have?

Since the repo-less installer (#39), atelier can be installed two ways, and a few recovery steps differ between them:

- **Managed** (the default since the bootstrap one-liner): there is no atelier source folder on your machine. The `atelier-*` commands live in a versioned runtime dir at `~/.local/share/atelier/<version>/` behind a `current` symlink, sourced from Claude Code's plugin cache. Re-installing means re-running the bootstrap one-liner:

  ```bash
  curl -fsSL https://raw.githubusercontent.com/AkaLab-Tech/atelier/main/bootstrap.sh | bash
  ```

- **Clone** (pre-#39 installs, maintainers, contributors): you ran `git clone` once and `./install.sh` from the checkout. Still fully supported. Re-installing means re-running `./install.sh` from that clone — which also migrates the helper symlinks onto the managed runtime dir automatically.

**How to tell:** `atelier-doctor` reports it — look for the `install mode: managed` / `install mode: clone` line under Host checks (a `mixed` or `broken` verdict comes with its own fix). Where a fix below says "re-run the installer", that means the bootstrap one-liner on a managed install, or `./install.sh` from your checkout on a clone install.

---

## Setup-time problems

Issues that come up while running `install.sh` or right after.

### `task: command not found` after install

**Symptom:** Install finished cleanly. Running `task` in a new terminal gives `command not found`.

**Cause:** The shell hasn't loaded atelier's shell functions yet.

**Fix:** Run `source ~/.zshrc` (or `~/.bashrc` on bash). Alternative: open a fresh terminal — same effect.

### `install.sh` fails on Phase A (system tools)

**Symptom:** Install stops with a Homebrew (Mac) or apt (Linux) error before reaching the "Phase B" output.

**Cause:** A base dependency (`git`, `gh`, `fnm`, `pnpm`, `jq`, `fzf`) couldn't install.

**Fix:** Install the failing tool by hand using your package manager, then re-run the installer (the bootstrap one-liner, or `./install.sh` from your clone). The installer is idempotent: it picks up where it left off (M7.1.F6).

### `install.sh` keeps prompting to log in with the same GitHub account

**Symptom:** During Phase B, after logging in to GitHub for the "author" identity, the install rejects the same identity for the "reviewer" with a "same as 5a" error.

**Cause:** Your browser remained logged in to one GitHub account between the two prompts. atelier needs **two separate** GitHub accounts: one for the agent that writes code, one for the agent that approves it. Same-identity approvals get downgraded to comments by GitHub itself (see "Auto-merge skipped my PR" below).

**Fix:** Open https://github.com/logout in the browser, then sign in with your second account when the next prompt fires. If you don't have a second account, [create one](https://github.com/signup) — it's free.

### `install.sh` finishes but Claude still loads the wrong config

**Symptom:** `claude` in a new terminal doesn't show atelier's slash commands like `/atelier:doctor`.

**Cause:** Bare `claude` loads your personal Claude config, not atelier's isolated one. atelier ships the `atelier` shell function that pins `CLAUDE_CONFIG_DIR=$ATELIER_CONFIG_DIR` before invoking `claude`.

**Fix:** Always launch atelier sessions with `atelier ...` (not `claude ...`). The slash commands (`/atelier:doctor`, `/atelier:setup-project`, etc.) only appear when the atelier-isolated config is loaded.

---

## Runtime problems

Issues that come up while running a task.

### `task` opens but immediately exits / picker doesn't fire

**Symptom:** Running `task` returns to the shell prompt without launching Claude.

**Cause:** `atelier-task-resolve` is missing from `PATH`, or `~/.local/bin` isn't on `PATH` yet.

**Fix:** Run `atelier-update` (it re-links any missing helper through the runtime dir's `current/scripts/`), or re-run the installer — either refreshes the symlinks at `~/.local/bin/atelier-*`. Then `source ~/.zshrc`.

### `atelier-task-resolve` says "no projects registered" but you have set up a project

**Symptom:** Running `task` from anywhere prints `atelier: no projects registered yet. Run /atelier:setup-project <path> first.`

**Cause:** `$ATELIER_CONFIG_DIR/projects.json` is missing or unreadable. This happens if `atelier-uninstall --purge` was run and then a project was set up without re-registering it.

**Fix:** Run `atelier-list-projects` to confirm the registry is empty. Then `cd` into each project that should be registered and run `atelier /atelier:setup-project .` — it's idempotent and only writes the registry entry if it doesn't exist.

### `task` / `/next-task` says there's nothing to do, but `ROADMAP.md` has open items

**Symptom:** the task picker reports no eligible task even though your `ROADMAP.md` clearly lists unchecked items.

**Cause:** `/next-task` reads the roadmap from **`origin/<base>`** (your base branch on GitHub, not your local file) and only claims items that parse in the atelier format **and** carry the `[ready]` marker from an approved plan. Any of these makes an item invisible or ineligible:

1. **The roadmap (or your latest edit) was never pushed/merged to the base branch.** Local-only edits don't exist as far as task selection is concerned — this includes the onboarding PR from `/atelier:setup-project`, which must be merged first.
2. **The item isn't in the atelier format** (no backtick type tag, no `` `#id` ``, sections not `P0`/`P1`/`P2`) — common on projects with a pre-existing roadmap. Normalize it with **`/adopt-roadmap --format atelier`** (from the `claude-roadmap-tools` plugin; `claude plugin install claude-roadmap-tools@akalab-tech` if missing). Nothing is dropped; legacy ids are preserved.
3. **The item was never planned.** Unplanned tasks (no `[ready]` marker / no `.plan/<id>.md`) are silently skipped by design — run `/atelier:plan-task <id>`, approve the plan, and land the commit on the base branch. (Under `planStorage: "local"` the `.plan/<id>.md` is a gitignored file read from your main checkout, so it does **not** need to land on the base — but the `[ready]` flip in `ROADMAP.md` still does. If `task` refuses with "not planned" under local mode, check that `.plan/<id>.md` actually exists in your main checkout and that `.plan/` is gitignored so the write wasn't blocked.)
4. **The concurrency limit is reached.** atelier counts its open `task/...` PRs against `.atelier.json → taskConcurrency.max`; close or merge one, or raise the limit.
5. **The item is blocked** (`blocked_by:#id` or `blocked_by:<repo>#id` not yet merged). The picker's report names exactly what it's waiting for.

**Fix:** the picker's "no eligible task" report lists what it saw and why each candidate was skipped — read it bottom-up and address the first reason that applies, in the order above.

### `task` refuses: "marked `[ready]` but its plan is not on `origin/<base>`"

**Symptom:** you planned and approved a task, but `task` / `/next-task` refuses to claim it, saying the plan (or decomposition) was committed locally by `/atelier:plan-task` but never landed on the base branch.

**Cause:** this is the default `planStorage: "committed"` contract. The task worktree is cut from `origin/<base>`, so the approved `.plan/<id>.md` has to be on `origin/<base>` for the worker to see it — a plan committed only in your local checkout is invisible.

**Fix — pick one:**

1. **Land the plan commit** (the default path): push or open a small PR to get the `/atelier:plan-task` commit onto your base branch, then re-run `task`. This keeps the plan in the task PR as an audit trail.
2. **Switch to local plans** if you'd rather not commit/push plans at all: set `"planStorage": "local"` in `.atelier.json` and gitignore `.plan/`. Then the plan is read from your main checkout and carried to the worker inline — nothing to push for the plan itself. Trade-off: the plan won't appear in the task PR (see the operator guide, "keep plans local"). Note that for the file-backed layout the `[ready]` flip in `ROADMAP.md` still has to reach `origin/<base>`.

### `atelier-housekeeping --project <path>` dies with "`<path>` is not registered"

Housekeeping only works on registered projects. Register the path with `/atelier:setup-project --backend github-project` (or whichever backend the project uses). If the doctor instead reports the same remote registered at two paths, retire the stale one with `atelier-remove-project <stale-path> --unregister-only` (keeps the files on disk).

### Project moved to a new path

When a project is moved or re-cloned elsewhere, the old path can linger in the workspace groupings and in your user-level `settings.json`. The doctor flags both (`workspace ... not a registered project`, `user settings ... names <old>, a checkout of <remote> that is registered at <new>`). Clean up in this order:

1. Retire the old registration: `atelier-remove-project <old> --unregister-only`. Besides the registry key it now also drops the workspace memberships that point at `<old>` (listed before you confirm). A workspace left with 0 members is kept; remove it with `atelier-remove-workspace <slug>` or re-add the new path with `/atelier:setup-workspace`.
2. A membership left behind by a removal done before this fix: run `/atelier:remove-workspace <slug>`, or re-run `/atelier:setup-workspace` with the corrected `--members` (the new path), the current `--root` and `--force`. `atelier-setup-project <new>` prints the exact command when it spots such a member.
3. Rewrite the old path in the user-level settings: `atelier-automode-sync --replace-path <old>=<new>` previews a before/after diff and writes nothing (exit 1 means changes are pending). Re-run it with `--apply` once you have checked the diff. It only touches whole-path occurrences in `autoMode.allow|soft_deny|environment` and `permissions.allow|deny|ask`.
4. Relative mentions (for example an `atelier-dev/ prefix` in an entry) cannot be detected or rewritten; edit those by hand in `$ATELIER_CONFIG_DIR/settings.json`.

### `atelier --help` prints nothing / "atelier-help.txt: No such file"

**Symptom:** Running `atelier --help` shows an empty output or a "file not found" error pointing at `$ATELIER_CONFIG_DIR/atelier-help.txt`.

**Cause:** The help file was introduced in **M7.1.F34** (v0.7.1) and is written by `install.sh` Phase C.1. Older installs never had it, and `atelier-update` will refresh it the next time it runs.

**Fix:** Run `atelier-update`. If it still fails, re-run the installer — phase `phase_c_1_atelier_help_file` writes the file unconditionally.

### `atelier-update` says "already up to date" but the doctor still warns about a stale version

**Symptom:** `atelier-update` exits with "already up to date — no template refresh needed", but `atelier-doctor` keeps flagging a plugin-version mismatch.

**Cause:** The source of the install (the plugin cache on a managed install, the git clone on a clone install) is at the latest version but one of the installed artifacts — `$ATELIER_CONFIG_DIR/templates/`, the runtime dir, a helper symlink — lags behind. This was the dogfood-5 finding behind **M7.1.F31**: a no-op update skipped the template refresh.

**Fix:** Re-run `atelier-update` — the "already up to date" path now checks each artifact for drift and resyncs whatever lags (templates, runtime dir, symlinks). If it still reports clean while the doctor disagrees, delete `$ATELIER_CONFIG_DIR/templates/` and re-run `atelier-update`. Then re-launch any open Claude sessions so they pick up the refreshed settings template.

### `atelier-update` fails with `Permission denied (publickey)`

**Symptom:** `atelier-update` prints `claude plugin update atelier@akalab-tech failed` with `git@github.com: Permission denied (publickey)` and exits 1; the plugin cache stays on the old version.

**Cause:** the marketplace declares plugins as `github` sources, and `claude plugin update` clones those over SSH unless `CLAUDE_CODE_PLUGIN_PREFER_HTTPS=1` is set. atelier hosts are HTTPS-only (no SSH keys), so the clone fails. `claude plugin install` falls back to HTTPS by itself, which is why the first install works and updates don't.

**Fix:** from v0.46.1 on, atelier sets that variable on every plugin call and in `$ATELIER_CONFIG_DIR/settings.json`; `atelier-doctor --fix` applies the setting. If your installed `atelier-update` predates the fix it cannot fetch it, so bootstrap once by hand:

```bash
CLAUDE_CODE_PLUGIN_PREFER_HTTPS=1 CLAUDE_CONFIG_DIR=~/.claude-work claude plugin update atelier@akalab-tech
atelier-update
```

atelier deliberately does not add a global git `insteadOf` rewrite: that would change git behaviour for all your repos, not just atelier's.

### `claude plugin install` fails with "marketplace not registered"

**Symptom:** `install.sh` or `atelier-update` fails on the `claude plugin install atelier@akalab-tech` step with a message about the `akalab-tech` marketplace not being registered.

**Cause:** The marketplace was removed (e.g. by `atelier-uninstall --purge` or a manual `/plugin marketplace remove`) and never re-added. `claude plugin install` cannot fetch a plugin from a marketplace that isn't in `$ATELIER_CONFIG_DIR/`'s config.

**Fix:** `atelier-doctor --fix` auto-repairs this (it re-adds `AkaLab-Tech/claude-plugins` under the atelier config root). Or run it manually:
```bash
CLAUDE_CONFIG_DIR="$ATELIER_CONFIG_DIR" claude plugin marketplace add AkaLab-Tech/claude-plugins
```

### `atelier` warns about "running from inside another atelier session" (fork-bomb guard)

**Symptom:** Inside an existing `atelier` Claude session, you run `atelier` again from a `Bash` tool call and see a warning about a recursive launch.

**Cause:** This is the **M7.1.F28** fork-bomb guard. atelier nests Claude sessions one level deep at most; a second nested `atelier` would create an unbounded prompt-cache cascade.

**Fix:** Don't nest. Run the inner command (`atelier-doctor`, `atelier-update`, `atelier-list-projects`, etc.) as a plain shell call without the `atelier` prefix — the `atelier-*` helpers already pin `CLAUDE_CONFIG_DIR` correctly on their own.

### Auto-mode classifier still prompts for an unexpected command

**Symptom:** Even though atelier sessions run under auto-mode (M2.8, v0.8.0+), a Bash command you expected to be auto-approved surfaces a permission prompt — usually framed as *"Do you want to proceed?"*.

**Cause:** Auto-mode is a **second gate**, not a replacement for the static matrix. Two distinct prompt sources still fire even with auto-mode on:

1. **The static `ask` matrix** in `templates/settings.template.json` — these are commands atelier explicitly marked as "always confirm with the operator" (e.g. anything touching `package.json`, `Dockerfile`, deploy paths). The classifier never sees these because the matcher resolves them first.
2. **The classifier's own decision** — for commands not enumerated in `allow` / `deny` / `ask`, auto-mode evaluates and may decide the action is non-obvious enough to warrant a prompt anyway (e.g. a compound Bash like `cd /some/path && git fetch && gh pr view 120 --json mergeable` — multiple state-touching ops chained together).

**Fix (per-call):** Accept the prompt once with **Yes**, or pick **"Yes, and don't ask again for: `<pattern>`"** to add the pattern to `.claude/settings.local.json` (project-local, untracked).

**Fix (per-project):** If the command is genuinely safe and you want it pre-allowed for every task on this project, add it to the project's `.claude/settings.json` allow list (under your control). Don't add it to atelier's `templates/settings.template.json` unless it's safe for every atelier project — that file is the cross-project default.

**Not a fix:** switching away from auto mode. Auto is the supported mode for atelier sessions and `acceptEdits` is not supported for chains (#635). If a prompt keeps recurring, report the denial so the managed `autoMode` entries (#633) can cover it.

To check whether auto-mode is currently active, inside any atelier session: `/status` → Config tab → `Default permission mode`. Should show `Auto mode`.

### A high-risk command pauses, or asks when you didn't expect it (semantic risk judge)

**Symptom:** On a project where you enabled the optional semantic risk judge (M2.9), a Bash command touching your lockfile, `Dockerfile`/`docker-compose`, `.github/workflows/`, `package.json`, or a deploy/infra path takes a beat longer than usual, or surfaces a permission prompt with a reason like *"Haiku flagged a deploy action: …"*.

**Cause:** This is the opt-in layer-3 gate working as designed. When `semanticRiskJudge.enabled` is `true` in the project's `.atelier.json`, the `semantic-risk-judge` hook runs a quick Haiku judgement on commands that touch the high-risk surface (catalogued in `hooks/patterns/semantic-risk-judge.json`) and escalates the ones it judges overeager to an `ask`. The short pause is that single model call; only high-risk commands reach it (a cheap local check filters everything else first).

**It is fail-open.** If the judge can't reach the model (no network, missing `claude` CLI, timeout), it **allows** the command and records a degraded line in `<worktree>/.task-log/hook-decisions.jsonl` — it never blocks just because the model was unavailable. It also never hard-blocks: the worst it does is ask.

**Fix (per-call):** If the flagged command is fine, accept the prompt with **Yes**.

**Fix (per-project):** To turn the layer off entirely, set `"semanticRiskJudge": { "enabled": false }` in the project's `.atelier.json` (or remove the block — it defaults to off). Review past decisions in `<worktree>/.task-log/hook-decisions.jsonl` (look for `"hook":"semantic-risk-judge"`).

### `pnpm install` rejected because of `minimum-release-age`

**Symptom:** A dependency install fails with a `minimum-release-age` error mentioning a 10080-minute (7-day) threshold.

**Cause:** atelier's per-project `.npmrc` (created by `/atelier:setup-project`) enforces a 7-day cool-off for new package versions — defense against supply-chain attacks where a malicious version is published and removed before maintainers notice (PLAN.md §4).

**Fix (recommended):** Wait until the version is 7+ days old, or pick a slightly older known-good version.

**Fix (override, only when you've personally vetted the package):** Edit the project's `.npmrc` and comment out the `minimum-release-age` line, install, then restore the line. Don't commit the change.

### A hook blocked an edit / commit you expected to work

**Symptom:** An edit, write, or commit fails with a hook message like "blocked by `scan-edit-write`" or "blocked by `block-env-commit`".

**Cause:** One of the M2.4 PreToolUse hooks intercepted the operation:
- `block-env-commit` — refuses any commit that touches `.env*` files.
- `block-env-read` (#597e) — refuses shell commands that read, copy, move, delete or touch the contents of a protected `.env*` file (covers `.envrc`; `.env.example` stays viewable via shell while the Read tool denies it #597d).
- `scan-edit-write` — refuses an edit/write whose content matches a sensitive-pattern catalog.
- `scan-git-add` — refuses a `git add` that stages a `.env*` file.
- `safe-package-change` — refuses a `pnpm add/install/update` for a too-new package or unauthorized post-install scripts.
- `safe-commit` — refuses a commit when lint, typecheck or tests fail. It runs on every `git commit`; when the full suite is too slow for that cadence, set `safeCommit.testScope` to `"changed"` in `.atelier.json` and define a `test:changed` script (e.g. `vitest run --changed`) — the hook then runs only the tests related to the change, while the deliberate gate (`safe-commit` skill, run by `pr-author` before the push) and CI keep running the full suite.
- `block-cross-worktree-edit` (#196a) — refuses an `Edit`/`Write`/`MultiEdit`/`NotebookEdit` into a **different** task worktree that a different, still-active session already owns, while your session already owns some other worktree of the same repository. See the dedicated entry below.

**Fix:** Read the hook's message — it cites the specific pattern that triggered it. Address the underlying issue (remove the sensitive content, wait out the cool-off, fix the failing test, etc.). The pattern catalogs are read-only and live at `~/.claude-work/plugins/cache/akalab-tech/atelier/<version>/hooks/patterns/*.json` if you want to understand the trigger. Every hook decision — allow, block, or degraded — is appended to `<worktree>/.task-log/hook-decisions.jsonl` (one JSON object per line, fields `timestamp`/`hook`/`tool`/`pattern`/`action`/`message`); tail or `jq` that file when you need the full history rather than just the last message shown in chat.

### An edit is blocked by `block-cross-worktree-edit` (worktree owned by a different session)

**Symptom:** An `Edit`/`Write`/`MultiEdit`/`NotebookEdit` fails with `🚫 atelier:block-cross-worktree-edit BLOCKED`, citing a worktree owned by "a different, still-active session" while your session "already owns a different worktree of the same repository".

**Cause:** Per-task worktree isolation (#196a) is enforced categorically, not by the (necessarily shared) `settings.json` `Edit`/`Write` glob — every sibling task's worktree lives under the same `<worktree>-worktrees/**` parent, so no static permission pattern can express "this task's worktree only". Instead, `hooks/block-cross-worktree-edit.sh` lets a session self-claim a worktree the first time it writes into it, and denies that session from also writing into a **different**, freshly-claimed worktree belonging to someone else — most often because you (or a parallel `/atelier:next-task` / `/atelier:babysit-prs` run) are mid-task in worktree A and something in the same session tried to also edit worktree B.

**Fix:** This is almost always working as intended — finish or hand off the worktree you already own before touching the other one. In the common case (a session that finished normally — its top-level turn ended and control returned to you) its claims are already released by a `Stop` hook the moment that happens, so re-running the edit a moment later usually just works. If the other worktree's owning session crashed or was killed mid-turn (so `Stop` never fired) and you don't want to wait, the claim also ages out on its own after `ownerTtlSeconds` in that worktree's `.atelier.json` (default 43200s / 12h) — a claim that old is reclaimed automatically by the next session that touches it; an actively-used claim's mtime is refreshed on every accepted write from its owner, so an active task chain never ages out from under itself. There's no in-session override; a deliberate cross-worktree edit is the operator's own call, made manually outside Claude Code. Inspect `<worktree>/.task-log/hook-decisions.jsonl` for `"hook":"block-cross-worktree-edit"` lines to see exactly which worktree collided and when, and which `token-source` (`bridge-env`/`payload-session-id`/`transcript-parent-dir`) the deciding session resolved — `atelier-doctor` also reports whether the current session has the strong `bridge-env` source available.

### Production/staging env files inside task worktrees

**Symptom:** `atelier-doctor` reports `! task worktree contains prod/stage env file: <project> · <worktree> · <file>`.

**Cause:** A task worktree was created with or contains copies of production or staging environment files (`.env.prod*`, `.env.production*`, `.env.stage*`, `.env.staging*`). Task worktrees must never hold production or staging credentials: tasks run against development or local environments only (PLAN.md §3).

**Operator cleanup procedure:**
> [!IMPORTANT]
> Run this procedure in your own terminal, not through an agent. Agents are deliberately blocked from deleting `.env*` files by `hooks/block-env-read.sh`.

1. **List affected files by name only:** Run `atelier-doctor`, or for each registered project path `P`:
   ```bash
   git -C "$P" worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r w; do [ "$w" = "$P" ] && continue; find "$w" -maxdepth 4 \( -name .git -o -name node_modules \) -prune -o -iname '.env*' ! -iname '*.example' ! -iname '*.sample' ! -iname '*.template' ! -iname '*.dist' -print; done; find "$P-worktrees" -maxdepth 2 -iname '.env*' ! -iname '*.example' ! -iname '*.sample' ! -iname '*.template' ! -iname '*.dist' -print 2>/dev/null
   ```
   (This prints paths only; committed templates are excluded because they are never flagged.)
2. **Remove prod/stage copies:** Remove only the listed real prod/stage files (`.env.prod*`, `.env.production*`, `.env.stage*`, `.env.staging*`) from each task worktree with `rm <path>`. Committed templates (`*.example`, `*.sample`, `*.template`, `*.dist`) are never flagged and must not be deleted. Never touch the main checkout's own files.
3. **Optional exposure check by name:**
   ```bash
   grep -l -E '\.env\.(prod|production|stage|staging)' "${ATELIER_CONFIG_DIR:-$HOME/.claude}/projects"/*/*.jsonl
   ```
   lists transcripts that mention those names without printing content. Rotating credentials is the operator's call.
4. **Re-run `atelier-doctor`** and confirm no hits.

**Configuring allowed worktree env files (`worktreeEnvFiles`):**
When `atelier-worktree-create` provisions a task worktree, it copies only the env files declared in `.atelier.json` under `worktreeEnvFiles`. By default, this is `[".env.local"]`. Projects relying on other development env files must declare them explicitly. Production and staging env files (`.env.prod*`, `.env.production*`, `.env.stage*`, `.env.staging*`) are rejected by `atelier-worktree-create` even if declared. Committed templates (`*.example`, `*.sample`, `*.template`, `*.dist`) are exempt and never block creation.

**Read protection (`hooks/block-env-read.sh`):**
`hooks/block-env-read.sh` (#597e) intercepts Bash commands and blocks commands that read, copy, move, delete or otherwise touch the contents of a protected `.env*` file (including `.env`, `.env.local`, and `.envrc`). It allows name-only operations (`ls`, `test`, `[`, `[[`, `find` without `-exec`/`-delete`, `git status`, `git check-ignore`). Non-secret template files such as `.env.example`, `.env.sample`, `.env.template`, and `.env.dist` stay viewable through the shell (e.g. `cat .env.example`), while the Claude Code `Read` tool denies `./.env*` across the board (#597d).

### A command is blocked by `block-operator-gh-identity` / `block-operator-browser-github` (operator GitHub identity guard)

**Symptom:** A Bash call fails with `🚫 atelier:block-operator-gh-identity BLOCKED` (on `gh pr review`, `gh pr comment`, `gh pr/issue close` or `reopen` with `--comment` / `-c`, `gh extension/ext exec`, a `gh api` write to a review/comment endpoint, `gh auth token`, a read of `~/.config/gh` or the operator's recorded original XDG config, ...), or a Claude in Chrome call fails with `🚫 atelier:block-operator-browser-github BLOCKED`.

**Cause:** Agents must never act under *your* GitHub identity (#544). The Bash hook lets a review-like write run only when its effective `GH_CONFIG_DIR` is `$ATELIER_CONFIG_DIR/gh/author` or `gh/reviewer` and no token overrides it; it blocks `GH_CONFIG_DIR` pointing at `~/.config/gh` or the operator's recorded original XDG config directory (any spelling, symlink or `$(…)`), an unset `GH_CONFIG_DIR` with nothing inherited, and attempts to lift your token. The Chrome hook blocks any Claude in Chrome call that references github.com, because that browser is logged in as you.

**Fix:** If the message says a token is inherited (`GH_TOKEN`, `GITHUB_TOKEN` or `GH_ENTERPRISE_TOKEN` "inherited from the environment"), that variable is exported in the shell that launched the session: run `unset GH_TOKEN` (or the named variable) in that shell, remove it from your shell rc, and relaunch with `task` — it overrides the atelier identity and would post as the token's owner. Inside a session, `unset <VAR>;` or `env -u <VAR>` before the command clears it for that command only. If the message says `GH_CONFIG_DIR` is unset or personal, launch through `task` (it sets `GH_CONFIG_DIR=$ATELIER_CONFIG_DIR/gh/author`) and, for reviews, prefix `GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/reviewer"`. For GitHub work in a session use `gh`, not Chrome. There is no in-session override. As an extra control for the one path no hook can see (link clicks inside Chrome), revoke github.com in the Claude in Chrome extension's site permissions. Decisions are in `<worktree>/.task-log/hook-decisions.jsonl` (`"hook":"block-operator-gh-identity"` / `"block-operator-browser-github"`).

### A `gh api` call is blocked by `block-gh-api-write`

**Symptom:** A Bash call fails with `🛑 atelier:block-gh-api-write — blocked a gh api call: <reason>`.

**Cause:** The hook lets a `gh api` call run only when it can show the call only reads (a GET request or a GraphQL query), or when it is a GraphQL mutation limited to board items, `updateIssue` or `addComment`. Anything it cannot read with certainty is refused: a method other than GET, fields or an input body without a method (the CLI then sends a POST), a flag it does not know, a GraphQL query read from a file or built from a shell variable, or `gh` run through a wrapper or substitution the hook cannot follow. Text that merely names `gh` passes only when the command is a plain read-only one with nothing in front of it and no option outside that command's read-only set; `test`, `[` and `printf` are never inert in a segment that names `gh`, so they are refused there (use `echo`, or write the text to a file with the Write tool). `gh alias set` and `gh alias import` are refused too. The shape around the call is checked as well: a `gh api` call must stand alone, be joined to other commands by `&&`, `||`, `;` or a newline, or be piped only into the read-only filters (`jq`, `head`, `tail`, `wc`, `sort`, `uniq`, `cut`, `tr`, `base64`) with plain arguments. A background `&`, a pipe into any other program, a pipe from another command into the call, input redirection, a group or subshell, and an `if` condition or other compound construct are refused. Output may be redirected only to `/dev/null`.

**Fix:** For a read, write the call plainly: the endpoint and flags spelled out, the GraphQL query inline in single quotes. Run the `gh api` call as its own command, or pipe it only into the read-only filters; to use the result in a condition, run the call first and test its output in a separate command. For a write, use the matching `gh` subcommand (`gh pr`, `gh issue`, `gh release`, ...) or the atelier helper for the job (`atelier-project-item` for board items). If a legitimate call keeps being refused, tell the maintainer which command and which reason the message gave.

### `atelier-gh-shim: BLOCKED …` (gh identity shim)

**Symptom:** A `gh` call fails with `atelier-gh-shim: BLOCKED gh: …` and exit 1 (on `gh pr review`, `gh pr comment`, `gh issue comment`, `gh pr/issue close` or `reopen` with `--comment` / `-c`, `gh extension exec` / `gh ext exec`, a `gh api` write to a review/comment endpoint, a review/comment GraphQL mutation or one whose body can't be inspected, `gh auth token`, `gh auth git-credential`, `gh auth status --show-token`, or a non-built-in gh alias/extension).

**Cause:** The atelier `gh` shim (#582) is first on PATH in atelier sessions and enforces the identity when `gh` actually runs. The call's effective identity was not an atelier one: `GH_CONFIG_DIR` unset or pointing at your personal `~/.config/gh` (or the operator's recorded original XDG config directory), or a `GH_TOKEN`/`GITHUB_TOKEN`/`GH_ENTERPRISE_TOKEN` in the environment.

**Fix:** Launch through `task`/`atelier` (they set `GH_CONFIG_DIR=$ATELIER_CONFIG_DIR/gh/author`), `unset` any token variable in the shell that launched the session, and for reviews prefix `GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/reviewer"`. Safe non-comment operations (`gh pr close`, `gh issue close`, `gh pr status -c`), non-exec extension commands (`gh extension list`, `gh ext list`), and built-ins (`ext`, `version`) pass through to real gh without blocking. If the shim is not first on PATH (`type -a gh`), run `atelier-update --refresh-shellrc` and restart the session. Known residual, not covered by the shim: a literal absolute path to gh, PATH rewrites (`PATH=… gh`, `env PATH=… gh`), `hash -p`, and on Linux `env -i gh`; `block-operator-gh-identity` covers the text-level shapes.

### Auto-merge skipped my PR

**Symptom:** The pull request was opened and reviewed, but atelier didn't auto-merge it.

**Cause:** This is by design (PLAN.md §6). Auto-merge holds back any PR that:
- Touches `package.json` / `pnpm-lock.yaml`
- Touches `Dockerfile` / `docker-compose*`
- Touches `.github/workflows/**`
- Touches a path the project marks high-risk (`reviewRouting`); see [PR held as high-risk](#pr-held-as-high-risk-risk-routing)
- Trips the **size gate** — the default budget is `>200 lines AND >10 files` (AND-gate, after exemptions for tests/lockfiles/migrations) per `scripts/atelier-pr-size-check`. Override per-project in `<project>/.atelier.json` (`prSize.exempt` entries add to the built-in exemptions; a PR whose changes are all exempt is still OVERSIZE above `prSize.maxExemptOnlyLines`, default 400 lines). If the check exits 2 ("size check failed"), it could not evaluate the PR: fetch the base (`git fetch origin <base>`) or check `gh auth status` and the repo. PRs that trip the gate are tagged `[OVERSIZE]` by `pr-author` and the orchestrator stops without retrying (M4.24 + M7.1.F27).
- Has pending human review comments
- Has a `request-changes` from the reviewer

**Fix:** Review the PR yourself and merge it manually (`gh pr merge <N> --squash --delete-branch`). The held-back rules protect dependencies, CI, and large changes from going in without a human check. If you'd rather have atelier break the work into smaller tasks automatically, run `/atelier:slice-task` against the offending roadmap item — the `task-decomposer` agent will rewrite it as an epic with sub-tasks (M4.24).

### PR held as high-risk (risk routing)

**Symptom:** A PR is held although it touches no `package.json`, lockfile, `Dockerfile` or workflow file. The auto-merge result says `held: forbidden path(s) in diff: ... (risk: high)`, or `held: risk classification unavailable (...)`.

**Cause:** Guardrail 4 with `reviewRouting.enabled: true` in `.atelier.json` on the base branch. At least one changed path matches the built-in high-risk list or the project's `reviewRouting.high` list. The `risk classification unavailable` hold means atelier could not classify the PR (for example `fetch origin <base>` failed, the config is not valid JSON, the file list was truncated) or could not read the routing state; it holds instead of guessing.

**How to check:** From the project root run `atelier-pr-risk . --base origin/<base> --pr <N> --repo <owner/repo>`. Line 1 is the PR class (`low`, `medium` or `high`), followed by one `<class>\t<path>` line per changed file, so the `high` lines name the paths that caused the hold. `routing: off` means routing is not enabled on the base. An exit code of 2 (with `high` on line 1) is a classification error, and the reason is on stderr.

A project can list globs in `reviewRouting.highExemptIfAdded`; a newly added file under one of them is rated `medium`, but a modified, deleted or renamed file under it (or its old path) still holds.

**Fix:** Read the PR, then do one of these. Post a PR **review** (not a plain comment) from an admin or maintainer account that starts with `approve protected paths — <reason>`; a push after the approval makes it stale, so approve again. Or merge by hand (`gh pr merge <N> --squash --delete-branch`). Or, if the path should not count as high-risk, change `reviewRouting.high` in a separate PR. For `risk classification unavailable`, fix the cause the message names (fetch the base, repair `.atelier.json`) and let auto-merge re-evaluate.

### PR held with `held: CI not reported yet` on a base with no CI for PRs

**Symptom:** A PR into a branch such as `stage` stays at `held: CI not reported yet` (or `/atelier:babysit-prs` keeps showing `waiting (CI not reported yet)`), and `gh pr view <N> --json statusCheckRollup` is empty no matter how long you wait.

**Cause:** The repo has workflows, but none of them runs on pull requests into that base. A typical case is a `ci.yml` with `on: pull_request: branches: [main]`: PRs into `main` get checks, PRs into `stage` never do.

**How to check:** From the project root run `atelier-ci-coverage . <base>`. `coverage=uncovered` means no workflow runs on PRs into that base. Auto-merge then passes guardrail 3 with `CI: no workflow runs on PRs to <base> ...` and the other guardrails still apply. `coverage=unknown` means the workflow triggers could not be classified with certainty (expressions, `workflow_call`/`workflow_run`, `branches-ignore`, path filters, globs, anchors, unusual YAML); atelier treats that as "this base has CI" and keeps holding, because guessing wrong would merge unchecked code. The `reason=` line says which construct blocked the classification.

**Fix:** Either add the base to the workflow's `pull_request.branches` (so CI really runs for it; recommended), or merge the PR yourself (`gh pr merge <N> --squash --delete-branch`). To make atelier hold such PRs for a human instead of passing guardrail 3, set `autoMerge.uncoveredBaseCi` to `"hold"` in `<project>/.atelier.json`; the PR then ends as `held: no CI runs on PRs to <base> — human merge required`.

### Reviewer's `gh pr review --approve` shows as a comment, not an approval

**Symptom:** The reviewer agent ran `gh pr review --approve` but the PR still shows zero approvals in `gh pr view`. Auto-merge is held.

**Cause:** Author and reviewer are the same GitHub identity. GitHub silently downgrades approvals when the reviewer is the PR author — there's no way to override this server-side. This is **dogfood-1 finding #11**.

**Fix (recommended):** Re-run the installer, log out from GitHub in the browser between the two prompts, and sign in with a different account for the reviewer identity.

**Fix (single-developer pattern):** Accept that single-account projects merge manually. Memorize:
```bash
gh pr merge <N> --squash --delete-branch
```

### Chain ends with `held: reviewer approval blocked by auto-mode classifier`

**Symptom:** `task-orchestrator` finishes a task chain reporting `held: reviewer approval blocked by auto-mode classifier — human merge required` instead of `merged`. `gh pr view --json reviewDecision` is not `APPROVED`.

**Cause:** this only happens with `autoMerge.reviewerApprovalMode: "approve"` (the default). Claude Code's auto-mode classifier applies a `[Self-Approval]` veto: it refuses to let a reviewer sub-agent post `--approve` on a PR authored by the agent-controlled `pr-author` sub-agent, because both are spawned by the same orchestrating session. It fires even under a distinct `gh` identity and even when the command matches the `Bash(GH_CONFIG_DIR=* gh pr review*)` allow-rule (#38). The denial is terminal: `agents/reviewer.md` returns `classifier-blocked` and never re-posts the approval as a comment or reworded command.

**Reviewer modes (`autoMerge.reviewerApprovalMode` in `<project>/.atelier.json`):**
- `approve` (the default; required for branch protection that requires an approving review): the reviewer attempts `--approve`; a classifier denial is the terminal held state above.
- `verdict` (opt-in): the reviewer posts a COMMENTED review with the `<!-- atelier-reviewer-verdict/v1 -->` marker and `Decision: approve | request-changes` (bound to the head sha), for both outcomes. The auto-merge gate reads it through `atelier-review-verdict`; no `--approve` is attempted, so the classifier veto does not apply. It cannot satisfy a required-approval rule.
- `advisory`: the reviewer posts a marker-less comment and the PR is always merged by a human.

**Fix (per-task):** read the reviewer's review on the PR (full findings and checklist) and, if you agree, merge manually:
```bash
gh pr merge <N> --squash --delete-branch
```

**Fix (per-project):** denials are rare, so usually merge manually. Only on a repo with no required-approval rule that sees repeated denials, opt into `"verdict"`; otherwise merge manually or set `"advisory"` if you want every merge to be manual. Never use `"verdict"` on a base that requires approvals: it cannot satisfy that rule and holds every PR.

Do not widen the `gh pr review` / `gh pr merge` allow-rules in `templates/settings.template.json` expecting it to clear the veto: with `reviewerApprovalMode: "approve"` the classifier fires whether or not the rule matches.

Legacy case: in `verdict` mode, a PR that already carries a real `CHANGES_REQUESTED` from the reviewer login keeps resolving to `request-changes`, even after a newer v1 `approve` at the head. Recover by having a human dismiss that review, or by running the reviewer once in `approve` mode.

**Long-term fix (outside atelier's control):** the classifier would need a notion of a second, independent actor identity so an agent-controlled reviewer can legitimately approve an agent-controlled PR; that is a Claude Code harness capability.

### `task-orchestrator` (or planner) dispatch denied with `[Auto-Mode Bypass]`

**Symptom:** `/atelier:next-task`, `/atelier:resume-task` or `/atelier:plan-task` stops with `held: orchestrator dispatch denied ([Auto-Mode Bypass]) — <id>` (`held: planner dispatch denied (<tag verbatim>) — <id>` for a planner dispatch) before any agent ran. Seen on briefs for payment-domain tasks and on tasks with no payment content at all (#457).

**Cause (unverified):** reworded scope alone did not stop the denials (#457 round one). The leading candidate is session history: after a `/clear` a resume passed. Brief content is secondary: permission talk (deny rules, "if denied" instructions, "you may" grants), restated enforcement lists, contract overrides and a one-line "Read X and follow it" prompt pointing at a brief file. None of this is confirmed; an operator-gated A/B experiment is the follow-up, and no dispatch experiment runs as part of this task.

**Fix:** the dispatch is held, not retried. The command asks you once, in the same session, whether to re-dispatch the unchanged brief, leave it held, or abandon the task. An already-denied brief is never reworded. For new briefs, follow `commands/next-task.md` §8: the whole brief inline in the dispatch prompt (files as data only), facts only, domain named plainly, no discussion of the permission system, no restated enforcement lists, no contract overrides (they belong in the approved plan), no task or session history. The held session never clears, compacts or restarts itself to re-send the dispatch, and atelier never suggests `/clear` plus re-dispatch after a denial; the standing practice is a fresh context per task (`/clear` between tasks, before `/atelier:next-task`). Every denial is recorded locally: run `atelier-dispatch-denial report [--since <date>] [--project <name>]` and file `/feedback` with its output (tag, attempt, prompt hash, prior denials in the session, your choice, re-issue result); the exact prompts are kept 0600 under `~/.local/state/atelier/dispatch-denials/`. See `operator-rules.md` § "Multi-session setups (plan + worker sessions)".

**Note (#590):** the settings template now allows `Agent(atelier:task-orchestrator)` and `Agent(atelier:planner)`. Auto mode (the supported mode) drops `Agent` allow rules on entry on Claude Code 2.1.309, so the dispatch is still classified and this denial can still occur. The rule does not change the hold-and-ask flow above. Evidence: `docs/research/agent-allow-rule-classifier-2026-10-23.md`.

### Agent dispatch refused: "a hook changed this call's input" (context-mode)

**Symptom:** in auto mode an `Agent` dispatch (for example `task-orchestrator` or `planner`) is refused once with "a hook changed this call's input", and `atelier-doctor` shows a `context-mode <version>: PreToolUse hook appends <context_window_protection> ...` warning.

**Cause:** context-mode's PreToolUse hook (matcher `Agent`) appends a `<context_window_protection>` block to every Agent prompt, unconditionally. Claude Code 2.1.317 classifies the input as it was before that hook ran, so the rewritten call is treated as different from what was approved. Any other enabled plugin whose PreToolUse matcher covers `Agent`/`Task` can trigger the same refusal.

**What atelier does:** two atelier hooks neutralise context-mode's rewrite (#728): `strip-context-mode-agent-block.sh` (PreToolUse/`Agent`) removes the appended block, and `readd-context-mode-block.sh` (SubagentStart) gives the subagent its routing block, rendered from the installed context-mode. `atelier-doctor` reports `context-mode <version>: Agent rewrite neutralised by atelier` when both are registered, a render self-check passes and the version is in the tested range; otherwise it warns `unhandled` with a reason (`hooks-not-registered`, `render-failed`, `untested-version`). It only reports and never fixes anything. If a dispatch is still refused (context-mode's hook won the race), it is re-issued once automatically: exactly as first issued (the block-free brief) when context-mode is neutralised, never the hook-produced input; the hook-produced input verbatim for any other plugin hook. If that is refused again it is held, not retried, and ends in `held: <agent> dispatch refused — plugin hook <plugin_key> rewrites Agent input (hook-changed-input) — <id>`, where `<plugin_key>` is the enabled plugin whose hook matches `Agent` (from `atelier-agent-input-hooks detect`; `unknown` when none is found). Each such hold is recorded locally: run `atelier-dispatch-denial report` and look for the tag `hook-changed-input (<plugin_key>)`. Each automatic re-issue is recorded too, with choice `auto-reissue` (and the tag `hook-changed-input`).

**Fix:** run `atelier-doctor`. If it says `unhandled`, follow the reason: `hooks-not-registered` means the installed atelier is older than #728 (run `/atelier:update`, then `/reload-plugins`); `render-failed` means the installed context-mode no longer exposes its routing block to atelier; `untested-version` means the context-mode version is outside the tested range. Until then, leave auto mode for the session or disable context-mode for it, then re-dispatch. Do not hand-edit context-mode's matcher: its self-heal and `ctx-upgrade` undo the edit.

**Diagnostics:** `atelier-agent-input-hooks detect` lists every enabled plugin whose PreToolUse matcher matches `Agent`/`Task` (plugin, version, matcher, tested range, `handling` and its reason); add `--json` for machine output. No output means none was found.

### Worker session asks you to paste a phrase

**Symptom:** in a multi-terminal setup, a worker session asks you to type or paste a sentence (an "authorization phrase") into its terminal before it will review or merge a PR.

**Cause:** atelier never asks for this. The auto-mode classifier accepts consent only from your own message in the session that acts, and it ignores approval-like text that arrives through briefs or peer messages (it treats it as a bypass signal), so a pasted phrase does not clear a denial. The ritual usually comes from a session's own memory notes, or from a worker that skipped `/atelier:next-task` and is writing and reviewing the same PR itself.

**Fix:** decline the phrase. Have workers take tasks only through `/atelier:next-task` or `/atelier:resume-task <id>`. If a PR really is `held` after a classifier denial, the plan session asks you once (with a selector, naming the PR and head sha) and, on your answer, dispatches `task-orchestrator` via `/atelier:resume-task <id>`. See `operator-rules.md` § "Multi-session setups (plan + worker sessions)". Remove any old session-memory note that tells a session to ask for a phrase.

### Task is stuck — atelier created a `blocked` GitHub issue

**Symptom:** atelier opened a GitHub issue labeled `blocked` and stopped working on a task.

**Cause:** This is the failure-recovery path (PLAN.md §8). atelier tried up to three implementation attempts, reset the worktree, tried three more, and gave up. The issue contains the `.task-log/<timestamp>-<attempt>.md` files describing each failure.

**Fix:** Read the latest `.task-log` excerpt in the issue to understand what went wrong. Decide:
- **(a) Retry:** refine the task description in `ROADMAP.md`, close the `blocked` issue, then run `task` again.
- **(b) Abandon:** close the `blocked` issue with a `wontfix` comment, manually mark the task `[x]` in `ROADMAP.md` (or move to `HISTORY.md`). Optionally remove the worktree with `git wt rm <name>`.

### Edits succeed on a deny-listed path after a worktree reset

**Symptom:** During retry attempts 04–06 (after the first reset between attempts 03 and 04), Claude completes an `Edit` call on a path that's in the project's deny list. Earlier attempts (01–03) on the same path were correctly refused.

**Cause:** Claude Code's permission cache is stale. When `retry-with-logs` removes and recreates the worktree, the harness's per-session deny patterns don't always re-evaluate the recreated directory. This is **dogfood-1 finding B** — a Claude Code harness limitation, not an atelier bug.

**Mitigation until Claude Code fixes the harness:** When the orchestrator triggers a reset between attempt 03 and 04, **restart your Claude Code session** before continuing. The fresh session loads `.claude/settings.json` clean and the deny patterns apply correctly.

### `git-wt` commands fail

**Symptom:** `task` opens Claude but task-orchestrator errors with "command not found: git-wt" or "git-wt: invalid usage".

**Cause:** The external `git-wt` binary at `~/.local/bin/git-wt` is missing, outdated, or shadowed by a different `git-wt` on `PATH`.

**Fix:** Run `atelier-doctor` (or `atelier-doctor --fix` to auto-repair the symlink when possible) — the report will flag the issue with the exact fix. The fix is the snippet from `install.sh:check_git_wt_drift` (clone git-wt, run its `install.sh --skill-for=claude`, record the SHA). Or simply re-run the atelier installer.

### `atelier-hooks-version` mismatch warning during install

**Symptom:** The installer prints `→ refreshing atelier shellrc block (v0 → v1)` (or similar version pair).

**Cause:** This is **expected behavior** when upgrading atelier from one version to a later one (M7.1.F7c). The shellrc block in your `~/.zshrc` is older than the current `install.sh` ships; the installer strips the old block and re-injects the new one in place.

**Fix:** Nothing. The message is informational. After `source ~/.zshrc`, the new shell functions (`task`, `atelier`) are active.

### A session still runs the old atelier version

**Symptom:** After `atelier-update`, an open Claude Code session shows a note like `atelier 0.50.0 is installed; this session runs 0.49.0`, or behaves like the previous version.

**Cause:** Claude Code loads plugins when a session starts. `atelier-update` refreshes the plugin cache, but open sessions keep the old version's hooks, commands, agents and the operator rules injected at start.

**Fix:** In that session, type `/reload-plugins` (use `/reload-plugins --force` if it warns that reloading would change MCP tools), then run `/atelier:refresh`. The refresh command compares the loaded, installed and helper versions; on a match it re-loads the operator rules and session-start context. The nudge stops once the session runs the new version. The old version's directory stays on disk for 14 days, so stale sessions keep working meanwhile. Details and sources: [research/session-reload.md](research/session-reload.md).

**Still needs a restart:**

- Plugin monitors (atelier ships none).
- Plugin MCP server changes in non-interactive sessions (`claude -p`, SDK, desktop): `/reload-plugins` there does not (dis)connect MCP servers.
- Settings keys that Claude Code reads only at session start.
- A new Claude Code binary.

**Bootstrap caveat:** a session started before this feature shipped has no nudge hook and no `/atelier:refresh` command in its loaded version. Type `/reload-plugins` once by hand; from then on the new hook and command exist. If the version you are updating from predates it and `/atelier:refresh` is not found after the reload, restart that session once.

---

### `atelier-doctor` says the cache is "unreleased code under a release number" / `atelier-update` refuses the swap

The plugin cache holds a commit that is not the released `vX.Y.Z` tag (the catalog entry used to track `main` HEAD, #548). `atelier-update` stops before touching the runtime dir or helper symlinks and prints both commits. Fix: `claude plugin marketplace update akalab-tech`, then `claude plugin update atelier@akalab-tech`, then `atelier-update`. If the catalog is not yet pinned to the release, the refusal persists until the next `/atelier:release` pins it; report it. When the tag cannot be looked up (offline, rate limited, no `gitCommitSha`), both tools only warn or SKIP.

## When all else fails

If the doctor passes but tasks still fail or atelier behaves unexpectedly:

1. **Capture the doctor output:** `atelier-doctor > /tmp/doctor.txt`
2. **Confirm you're on the latest atelier:** `atelier-update` (no-op if you're current).
3. **Find the failing worktree:** look at `IN_PROGRESS.md` to identify the active task; the worktree lives at `~/Work/<project>-worktrees/<task>/`.
4. **Read the most recent task log:** `cat ~/Work/<project>-worktrees/<task>/.task-log/*.md | tail -200`. The log records each attempt with full agent output.
5. **Check the `blocked` GitHub issues:** `gh issue list --label blocked` shows tasks that hit the retry budget.
6. **Open a bug report:** https://github.com/AkaLab-Tech/atelier/issues/new — paste the doctor output and the last task log entry.

---

## Reset everything (nuclear option)

If atelier is in a state you cannot unwind from the steps above, you can wipe and reinstall. Your project files and any `.claude/` folders inside your projects are **not** touched.

```bash
atelier-uninstall --purge          # removes ~/.claude-work (atelier's config root) AND
                                   # the managed runtime dir (~/.local/share/atelier)
curl -fsSL https://raw.githubusercontent.com/AkaLab-Tech/atelier/main/bootstrap.sh | bash
```

(Clone-based install? Add `rm -rf <your-clone>` between the two steps if you also want a fresh checkout, then re-clone and run `./install.sh` from it instead of the one-liner.)

After re-install, re-register each project with `atelier /atelier:setup-project <path>` (idempotent — won't overwrite existing files). Confirm the registry with `atelier-list-projects` once you're done.

### Less drastic: remove just one project

If only one project is broken and the rest of atelier is healthy, you don't need to nuke everything. Run:

```bash
atelier-remove-project <path>           # deregister; keep files
atelier-remove-project <path> --purge   # also strip the .gitignore / .npmrc atelier-additions
atelier-remove-project <path> --unregister-only   # drop only the registry entry; touch no file
```

Then re-run `atelier /atelier:setup-project <path>` if you want to start fresh on that project.

---

## Decision broker (M4.26, v0.9.0+)

### atelier made a strategic decision I disagree with

**Symptom:** the PR's `## Autonomous decisions taken` section shows atelier picked an option for a catalogued category (e.g. `oversize-handling: open-anyway`) that you would have decided differently.

**Cause:** your project's `.atelier.json` `decisionPolicy` has that category set to `"auto"`, and the broker's evaluator agent picked the option. The choice is logged with a rationale; the choice is not a bug — it's the broker doing exactly what the policy said.

**Fix:**

1. **For this PR specifically**: revert the autonomous decision by hand (e.g. close the PR and split the task; or merge but address the choice in a follow-up). The decision was logged; the PR body has the rationale you can challenge.
2. **For future tasks in this project**: set the offending category to `ask` (or to a fixed option id you prefer) in `<project>/.atelier.json`. Either edit the file directly:

   ```json
   {
     "decisionPolicy": {
       "byCategory": {
         "oversize-handling": "ask"
       }
     }
   }
   ```

   Or run `/atelier:set-policy oversize-handling` from inside an atelier session and pick `[s]ask`.
3. **For this category in every project**: if the catalog's `default` is wrong for your context across all projects, open an issue at https://github.com/AkaLab-Tech/atelier/issues. The catalog is atelier-managed and only the maintainer changes it.

### `/atelier:abort-auto` did not stop atelier from deciding autonomously

**Symptom:** you ran `/atelier:abort-auto` from inside an atelier session and a subsequent strategic decision was still made autonomously.

**Cause (most likely):** you are running the chain in a different worktree than the one where you ran `abort-auto`. The panic flag is **per-worktree** at `<worktree>/.atelier-abort-auto.flag` — by design, so parallel chains in sibling worktrees don't accidentally panic each other.

**Fix:** check which worktree you are actually in:

```bash
git rev-parse --show-toplevel
ls -la .atelier-abort-auto.flag
```

If the flag is not in the worktree where the chain is running, re-run `/atelier:abort-auto` from there. If it IS there but the broker still decided autonomously, this is a real bug — capture the entry in `<worktree>/.task-log/decisions.jsonl` (look for `source` not equal to `"panic"`) and open an issue with that entry verbatim.

### `task --policy=auto` didn't make atelier fully autonomous

**Symptom:** ran `task --policy=auto` but atelier still asked the operator at some point during the chain.

**Cause:** the wrapper flag overrides `decisionPolicy.default`, but it does **not** override per-category fixed values or `byCategory.<category>: "ask"` entries. **Specific beats global.** If you set `oversize-handling: "ask"` in `.atelier.json`, that category will continue to ask even when `--policy=auto` is in effect.

**Fix:**

1. Inspect the project policy: `cat <project>/.atelier.json | jq .decisionPolicy`.
2. Use `--ask-for` for the categories you want asked, and let `--policy` cover the rest. The two are designed to combine: `task --policy=auto --ask-for=merge-conflict-substantive #42`.
3. If you want a clean slate per-invocation, edit `.atelier.json` once and remove the offending per-category entries — those that `task --policy=auto` would override.

### `## Autonomous decisions taken` section is missing from a PR I expected it on

**Symptom:** a task ran under `auto` policy and the resulting PR has no audit section in its body.

**Cause (most likely):** the broker resolved every situation via `mode: ask` or `mode: panic` — both are operator-resolved interactively and produce no autonomous decision to audit. `pr-author` skips the section when the JSONL only contains those modes; restating ask-resolved decisions in the PR body adds noise without adding signal.

**Less likely**: the `<worktree>/.task-log/decisions.jsonl` file is missing or unreadable. Check inside the worktree.

**Fix:** none usually. If you want a section regardless, set at least one category to `auto` or to a fixed option id in `.atelier.json` so a non-ask decision actually gets logged.

### Catalog says my category is missing

**Symptom:** atelier surfaced a strategic decision to you with the rationale *"Category 'X' is not in the atelier catalog yet. Falling back to operator decision."*

**Cause:** the broker hit a situation that does not match any catalogued category. The fallback (asking the operator) is correct; the message is a **growth signal** — atelier's catalog should grow to cover this case.

**Fix:**

1. Resolve the immediate decision yourself, the same way you would pre-broker.
2. Open an issue at https://github.com/AkaLab-Tech/atelier/issues describing the situation: what the agent was about to ask, what the legitimate options were, and what you ended up choosing. The maintainer adds the category in a future version.

### `BLOCKED: test failed` although a baseline override exists

**Symptom:** `/validate` accepted the failing tests as waived, but the commit is blocked with `🚫 atelier:safe-commit BLOCKED` and ``Reason: `$pm run test` failed with exit N`` (`$pm` is your package manager, e.g. `pnpm`). An `override` in `decisions.jsonl` only waives `/validate`; a commit needs your signed answer to the baseline-override question, which only the main session can ask. Unattended runs hold with `held: baseline override needs operator confirmation (<N> tests)`.

**Check:** run `atelier-baseline-override --worktree <wt>`. `override=valid ...` means the record is fine; read the hook's `Baseline override: not applied — <reason>` line:

1. `runner-unsupported` — the `test` script is not jest or vitest (v1 covers only those).
2. `reporter-missing` / `reporter-unparsable` — the JSON reporter wrote no file or unreadable output.
3. `runtime-error` — a suite crashed instead of failing a test.
4. `suite-error` — a suite failed with no individual failing test (import or setup error).
5. `empty-set` — no failing test could be read from the report.
6. `outside-set` — a failing test is not in the waived set; the lines under `Not waived:` are the new failures.

With no `Baseline override:` line, no valid record exists (`override=none|invalid`): re-run `/atelier:next-task` or `/atelier:resume-task` to be asked. Lint and typecheck are never waived.

### Selector waiver not honoured

**Symptom:** you answered the size-waiver question ("Waive the size limit for ...?") but the PR is still `held — OVERSIZE`.

**Check:** run `atelier-size-waiver --project . <owner/repo> <NN>` and read the result.

**Causes and fix** (in every case, re-run `/atelier:babysit-prs` to be asked again):

1. **Stale sha** — the PR got a new push after you answered; the answer covered the old commit.
2. **Grown size** — the PR now counts more lines or files than when you answered; run `atelier-pr-size-check --pr <NN>` to compare.
3. **An "Other" free-text answer** — only the affirmative options ("Yes, waive the size limit" and its variants) count; "No" and typed text record nothing.
4. **A missing record** — the question was answered in a subagent, in a non-interactive session (`--yes`), or before the selector shipped, so no record exists.

### Selector approval not honoured

**Symptom:** you answered the protected-paths question ("Approve the protected paths of ...?") but the PR is still held on forbidden files.

**Check:** run `atelier-size-waiver --kind protected-paths --project . <owner/repo> <NN>` and read the result (`source=selector` marks a selector record).

**Causes and fix** (in every case, re-run `/atelier:babysit-prs` to be asked again):

1. **Stale sha** — the PR got a new commit after you answered; the answer covered the old one.
2. **Changed path list** — the set of held paths differs from what you approved (a file was added or removed); the record is bound to the exact list.
3. **An "Other" free-text answer** — only "Yes, approve these protected paths" (or "Sí, apruebo estos archivos protegidos") counts; "No" and typed text record nothing.
4. **A missing record** — the question was answered in a subagent, in a non-interactive session (`--yes`), or before the selector shipped, so no record exists.
5. **Selector disabled or narrowed** — `autoMerge.protectedPathsSelector` on the base branch is `off` (or unreadable or unknown, which counts as off), or `risk-only` while a package, lockfile, Docker or workflow file is held; use the GitHub review instead.
6. **Risk classification unavailable** — still a terminal hold that neither form clears; fix `atelier-pr-risk` first.

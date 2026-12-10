# AI-Operated Workstation — Plan

> Source of truth for design. All decisions below are agreed unless marked otherwise.
> Status legend: ✅ agreed · 🟡 proposed · ❓ open decision · ✂️ removed

---

## 0. Goal

Enable a non-technical operator to deliver software work end-to-end (features, tests, bug fixes, e2e validation, PRs) by only talking to Claude. The operator never needs to know what a branch, a test, or a PR is. They open a session, ask "what's next?", and the AI executes autonomously.

This repo (`atelier`) is the single artifact the operator clones. `install.sh` leaves the machine fully configured.

**Separation of concerns:** the install configures the machine for an **operator profile**. It does NOT overwrite the developer's personal `~/.claude/CLAUDE.md`. The operator's Claude environment is intentionally more permissive (autonomous pushes, dependency installs under guardrails) than a typical developer's, because the goal is zero-intervention task execution.

---

## 1. Architecture overview ✅

### Two-layer configuration

- **Global** — distributed as a **Claude Code native plugin**. This repo ships `.claude-plugin/plugin.json` only; the marketplace catalog (`marketplace.json`) that lists `atelier` lives in a dedicated repo, [AkaLab-Tech/claude-plugins](https://github.com/AkaLab-Tech/claude-plugins), alongside every other AkaLab-Tech plugin. The operator installs everything with `/plugin marketplace add AkaLab-Tech/claude-plugins` + `/plugin install atelier@akalab-tech`. Claude Code auto-discovers `agents/`, `skills/`, `commands/`, `hooks/`, `CLAUDE.md` and `.mcp.json` from the plugin root. Hooks and scripts reference files via `$CLAUDE_PLUGIN_ROOT` — never hardcoded paths.
- **Host-OS layer** (handled by `install.sh` before the plugin is installed): things that can't live inside a Claude plugin — base deps, Claude Code itself, GitHub auth, `git-wt` external package, `.env*` in git excludes, `fnm`/alias shellrc hooks, git identity.
- **Per project** (created by `/setup-project <path>`): `ROADMAP.md`, `.claude/settings.json` (generated from `settings.template.json`), `.claude/CLAUDE.md` with project-specific rules, `.npmrc` (pnpm supply-chain guardrails — see §4), optional project-specific agents/skills that override globals.

### Isolation guarantees

- Each `task` invocation anchors to the current working directory's project.
- Agents in project A do not see context or permissions of project B.
- All edits happen inside the task's **worktree**. The slash command `/next-task` instantiates a fresh `.claude/settings.json` from `settings.template.json`, injecting the worktree path into `additionalDirectories` and `Edit`/`Write` patterns.
  **✂️ retracted (#196a):** this used to also claim "on task close the settings revert to the base (no editable paths)". That was never actually true: `settings.json`'s `Edit`/`Write` grants are scoped to `<worktree>-worktrees/**`, a directory every sibling task's worktree also lives under, so the static permission layer cannot express "this task's worktree, not any other" — narrowing it to a single task worktree would deny every task. Several load-bearing flows also need the **main checkout** writable regardless of any task's lifecycle: `unblocker` Step 5, `task-orchestrator` Step 8's oversize terminal, `/atelier:plan-task` under `committed`/`local` planStorage, auto-merge step 4, and `/adopt-roadmap` / `/atelier:release` / `/atelier:setup-project` / `/atelier:align`. The isolation this line promised is enforced instead by the categorical `PreToolUse` hook `hooks/block-cross-worktree-edit.sh` (see §3) — a session that already owns one worktree is denied editing a sibling it does not own, while a session that owns nothing (the operator's own troubleshooting reads/edits) is never denied. This design change was flagged to and approved by the operator directly.

### Why a plugin and not symlinks

The native plugin system gives us: (a) one-liner install/update via `/plugin marketplace update akalab-tech` (refreshes every AkaLab-Tech plugin in the catalog), (b) semver via `plugin.json`, (c) `$CLAUDE_PLUGIN_ROOT` for clean multi-checkout support, (d) auto-discovery by convention. It does **not** increase lock-in vs symlinks — both depend on Claude Code loading skills/agents/hooks; the manifest just formalizes the same contract. Reference: [Yeachan-Heo/oh-my-claudecode](https://github.com/Yeachan-Heo/oh-my-claudecode) validated this pattern at scale.

### `/setup-project` CI/CD detection + scaffold offer

`atelier-setup-project` (the bash helper) gained a read-only `detect_ci_status()` alongside its existing detectors (roadmap format, tracking layout, backend), emitting `atelier-ci-status=present|absent`. When `absent` on an **existing**, **GitHub-hosted**, **pnpm/Node** project, the `/setup-project` slash command (Phase 5) offers to scaffold a baseline GitHub Actions pipeline — lint + typecheck + test steps inferred with the same detection rules `/validate`'s Fast layer uses (`commands/validate.md`), pinning Node via `.nvmrc` and enabling pnpm via `pnpm/action-setup`.

The write is gated behind explicit confirmation — interactive `AskUserQuestion`, or the headless `--scaffold-ci` opt-in flag; plain `--yes`/`-y`/`$ATELIER_AUTO` only prints a recommendation. This is deliberate, not incidental: `templates/settings.template.json`'s deny list blocks `Edit`/`Write` on `.github/workflows/**` **inside per-task worktrees** (agents must never touch CI config autonomously while executing a task). That deny does not reach `/setup-project`'s own session — it runs in the operator's main session against the target project's root, outside any task worktree — so the scaffold write is legitimate there, but still requires the same class of explicit, operator-gated confirmation the branch-protection step (M7.1.F31) uses, rather than writing silently just because the session's `Write` grant technically covers the path.

An existing CI config of any recognised provider (not just GitHub Actions) short-circuits the offer entirely — `ci-status=present` is never overwritten. Non-GitHub remotes and non-Node projects are out of scope for v1 (skipped with a short note); a future milestone could extend detection/scaffolding to other providers or ecosystems.

---

## 2. Installation flow (`install.sh`) ✅

The operator runs **one command** and answers at most **two prompts** (Claude login + GitHub login).

### Phase A — Preparation (no interaction, plus one optional Chrome prompt)
1. Detect OS (macOS/Linux) and architecture.
2. Verify / install base dependencies via Homebrew (mac) or apt (linux):
   - `git`, `gh`, `fnm`, `pnpm`, `jq`, `fzf`. (Playwright moved to M3.1 / `e2e-runner`: only operators running e2e tasks need the ~250 MB browser bundle.)
   - **Node** is managed by `fnm` (Rust-based, fast startup, native `.nvmrc` support). Each project pins its Node version in a `.nvmrc` file at its root; `fnm` auto-switches on `cd` via `eval "$(fnm env --use-on-cd)"` (added to the operator's shellrc in Phase C). If a project has no `.nvmrc`, `fnm` falls back to the latest LTS installed at provisioning time.
   - **`pnpm`** is the package manager of choice — never fall back to `npm`. Installed via `corepack enable` once Node is available.
   - **`fzf`** enables the interactive picker for `git wt switch` (see Phase C, `git-wt` install).
3. Install Claude Code if not present via the official native installer: `curl -fsSL https://claude.ai/install.sh | bash`. Lands the signed native binary at `~/.local/bin/claude` and self-updates in the background. The `curl|sh` pattern is in the agent-level deny-list (PLAN.md §3), but `install.sh` runs in the operator's terminal before atelier's agent layer is active, so it is out of that scope.
4. **Optional: system Chrome for `mcp__plugin_atelier_playwright`** (M3.4). Detect Chrome platform-appropriately: macOS — `[ -d "/Applications/Google Chrome.app" ] || [ -d "$HOME/Applications/Google Chrome.app" ]`; Linux — `command -v google-chrome[-stable]`. If present, log and continue. If absent **and** the operator is interactive (TTY + no `--yes`), prompt `Install Google Chrome now via 'brew install --cask google-chrome'? [Y/n]` on macOS — Y installs via brew cask, N skips with the install command for later. On Linux, surface the manual install commands (`apt`/`rpm` snippets) — too distro-dependent to automate generically. In non-interactive mode (`--yes` or no TTY), warn and continue without installing. The MCP server returns an actionable error on first call if Chrome is still missing, and `/doctor` check 4.f re-warns persistently.

### Phase B — Authentication (only human interaction)
4. Claude Code login: run `claude auth login`, which opens a browser tab for OAuth. (The `/login` slash command — described in earlier drafts — only works inside an interactive `claude` session; the CLI subcommand achieves the same flow from a shell script.) Idempotency: `claude auth status` exits `0` if already authenticated, so the script skips the browser when the operator re-runs `install.sh`.
5. GitHub login — **HTTPS only, no SSH keys ever**, and **two distinct atelier-isolated identities** stored inside atelier's config root (M5.0.1):
   ```bash
   # 5a — atelier-author: every operational gh call (pr-author, commits,
   #      push, gh pr create, gh issue) runs under this identity.
   GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/author"   gh auth login --hostname github.com --git-protocol https --web --skip-ssh-key --scopes "repo,workflow,project,read:org"
   GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/author"   gh auth setup-git   # registers gh as git credential helper (idempotent). The helper is dynamic — it reads $GH_CONFIG_DIR at invocation time, so the operator's normal shell (no GH_CONFIG_DIR exported) falls back to ~/.config/gh/ untouched.

   # 5b — atelier-reviewer: only the `reviewer` agent uses this, and only for
   #      gh pr view/review/comment. Must authenticate with a DIFFERENT
   #      GitHub user than 5a — same-identity self-review makes GitHub
   #      downgrade the approval to a comment (Finding #11 from dogfood-1).
   GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/reviewer" gh auth login --hostname github.com --git-protocol https --web --skip-ssh-key --scopes "repo,workflow,project,read:org"
   ```
   `--skip-ssh-key` is defense-in-depth — `--git-protocol https` already pins HTTPS, but skipping the SSH key prompt prevents any residual SSH affordance. Token stored under each role's config dir (no OS-keychain dependency for the isolated installs). All slash commands must clone via HTTPS (`gh repo clone` or `https://github.com/...`). Idempotency: `GH_CONFIG_DIR=... gh auth status --hostname github.com` exits `0` if already authenticated, so re-runs of `install.sh` don't re-prompt. Phase B ends with `GH_CONFIG_DIR=$ATELIER_CONFIG_DIR/gh/<role> gh api user --jq .login` against each role; if the two logins resolve to the same GitHub user, install.sh **warns loudly** (without aborting) so the operator knows Finding #11 will persist for this install. The same rule covers plugin clones: `claude plugin update` clones `github`-shorthand sources over SSH unless `CLAUDE_CODE_PLUGIN_PREFER_HTTPS=1` is set, so every atelier-issued `claude plugin` call runs with it and install.sh / atelier-update write `env.CLAUDE_CODE_PLUGIN_PREFER_HTTPS="1"` into `$ATELIER_CONFIG_DIR/settings.json` (never a global git `insteadOf` rewrite, #442).

   Install.sh never touches the operator's `~/.config/gh/` — that is the operator's personal `gh` state, independent of atelier. The `task()` shellrc alias exports `GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/author"` for the session, so every agent inherits the author identity by default; `reviewer` overrides this inline with `GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/reviewer"`.

Phase B is the only interactive step in `install.sh`. When the script runs without a TTY (CI, piped install, `ssh host 'bash install.sh'` without `-t`), Phase B auto-skips with a clear message that lists the manual commands the operator should run from a real terminal. Phases C.1/C.2 continue regardless, so the rest of host-OS configuration still lands.

### Phase C — Host-OS configuration + plugin install

Phase C is split in two: **C.1** handles what can't live inside a Claude Code plugin (host binaries, shell, git config, external tools). **C.2** installs the atelier plugin itself via Claude Code's native plugin system.

#### C.1 — Host-OS configuration (no interaction)

6. Install **`git-wt`** (external, [AkaLab-Tech/git-wt](https://github.com/AkaLab-Tech/git-wt)) non-interactively for Claude:
   ```bash
   git clone https://github.com/AkaLab-Tech/git-wt.git /tmp/git-wt
   /tmp/git-wt/install.sh --skill-for=claude
   ```
   Installs the binary to `~/.local/bin/git-wt`, injects the shell wrapper into `~/.zshrc`/`~/.bashrc`, and drops the Claude skill at `~/.claude/skills/git-wt/`.
7. **pnpm supply-chain guardrails are per-project, not global.** `install.sh` no longer touches `~/.npmrc`. The `.npmrc` file with
   ```ini
   ignore-scripts=true          # block postinstall/preinstall scripts
   minimum-release-age=10080    # 7 days in minutes — anti supply-chain
   audit-level=moderate         # pnpm audit fails on moderate+ vulns
   ```
   is written by `/setup-project` (M2.3) into each atelier-managed project once the project has a `package.json` (a project with none yet gets no `.npmrc`; re-running `/setup-project` after the first `package.json` exists writes it). **Rationale:** writing the guardrail globally during `install.sh` broke unrelated host-level tooling on the maintainer's machine (Claude Code's own native-binary postinstall). Per-project scope keeps the guardrail close to where atelier actually executes `pnpm add`, while leaving the operator's host pnpm/npm usage untouched.
8. Ensure `.env*` is in git's global excludes (`core.excludesFile`).
9. Configure git identity (PR #9 refinement): always prompt for global `user.name` and `user.email`, showing the currently configured values (`git config --global --get user.name`/`user.email`) as defaults so the operator can accept with Enter or overwrite. When there is no TTY (CI / piped install) and both values are already set, keep them silently; when there is no TTY and either is missing, print a clear hint with the manual `git config --global …` commands and continue.
10. Add shell hooks and aliases to `~/.zshrc`/`~/.bashrc`:
    - `eval "$(fnm env --use-on-cd)"` → auto-switch Node version per project's `.nvmrc`.
    - `task` → opens a Claude session that auto-invokes `/next-task` for the current project (detected from cwd).
    - `task-status` → shows the operator's open PRs.

#### C.2 — Claude Code plugin install (last step)

11. Install the `atelier` plugin from the central AkaLab-Tech marketplace catalog ([AkaLab-Tech/claude-plugins](https://github.com/AkaLab-Tech/claude-plugins)). This replaces the old symlink-into-`~/.claude/` approach. `install.sh` calls the `claude plugin` CLI verbs (the slash-command form `/plugin …` only works inside an interactive `claude` session; the CLI subcommand achieves the same flow from a shell script, same pattern as the `claude auth login` refinement for Phase B):
    - **Preferred** — `install.sh` runs non-interactively:
      ```bash
      claude plugin marketplace add AkaLab-Tech/claude-plugins
      claude plugin install atelier@akalab-tech
      ```
      Idempotency: `claude plugin marketplace list --json` is checked for the `akalab-tech` entry before the `add`, and `claude plugin list --json` is checked for `atelier@akalab-tech` before the `install`.
    - **Fallback** — when `claude` is missing from PATH or `claude auth status` reports unauthenticated (e.g. Phase B skipped due to no TTY), `install.sh` prints both commands and continues so the operator can paste them later from a real session.

    Once installed, Claude Code auto-discovers `agents/`, `skills/`, `commands/`, `hooks/` and `CLAUDE.md` from `$CLAUDE_PLUGIN_ROOT`. Subsequent updates use `claude plugin marketplace update akalab-tech` followed by `claude plugin update atelier@akalab-tech` — no re-symlinking. The same `marketplace add` also exposes the other plugins in the catalog, so step 12 below does not need to add it again.

12. Install the **`claude-roadmap-tools`** plugin (separate repo, [AkaLab-Tech/claude-roadmap-tools](https://github.com/AkaLab-Tech/claude-roadmap-tools); see ROADMAP.md M1.6). Provides `/create-roadmap`, `/adopt-roadmap`, `/migrate-roadmap` and the `roadmap-tracking-flow` skill — kept sovereign in its own repo so projects that do not use the full atelier stack can install it standalone. Tracking-format transformations live here, not in atelier: `/adopt-roadmap` normalizes a repo whose tracking files exist but are not canonical (e.g. an `IN_PROGRESS.md` used as a multi-phase tracker). atelier's `/setup-project` only **detects** that case and **delegates** to `/adopt-roadmap` (M7.1.F50) — it never rewrites tracking files inline, preserving the sovereignty boundary. Step 11 already added the `akalab-tech` marketplace, so only the install command is needed here:
    - **Preferred** — `install.sh` runs non-interactively:
      ```bash
      claude plugin install claude-roadmap-tools@akalab-tech
      ```
      Same idempotency hinge: `claude plugin list --json` is checked for `claude-roadmap-tools@akalab-tech` before the `install`.
    - **Fallback** — same condition as step 11 (`claude` missing or unauthenticated); `install.sh` prints the command and continues.

    Subsequent updates use `/plugin marketplace update akalab-tech` followed by `/plugin update claude-roadmap-tools@akalab-tech`, and are surfaced by `/doctor` (see §7). The `claude-roadmap-tools` plugin code still lives in its own GitHub repository; the catalog entry in `AkaLab-Tech/claude-plugins` references it via the `github` plugin source so each plugin retains independent versioning and release cadence (same sovereignty model as `atelier` and the external `git-wt`).

13. Final verification: `claude --version`, `gh auth status`, `git wt help`, presence of the `atelier` **and** `claude-roadmap-tools` plugins in `~/.claude/plugins/` (or Claude's equivalent cache), and a call to the bundled `/doctor` slash command (see §7) to sanity-check the plugin surface. Print ✅/❌ per check.

---

## 3. Permissions matrix ✅

Lives in `settings.template.json`. `/next-task` instantiates a per-task `settings.json` that injects the current worktree path to scope `Edit`/`Write`.

**Defense-in-depth.** This matrix is the **first** security layer: it gates *which tool* an agent can invoke. It does **not** inspect the *content* the tool would act on — `Edit(<worktree>/**)` is allowed for any file in the worktree regardless of what is being written to it, and (per §1's retraction, #196a) it cannot express "this task's worktree, not any sibling task's worktree" at all, since every worktree lives under the same `<worktree>-worktrees/**` parent. The **second** layer is the `PreToolUse` hook suite delivered in M2.4 (`scan-edit-write`, `scan-git-add`, `safe-package-change`, `block-env-commit`, `safe-commit`) plus `block-env-read` (#605: blocks shell reads, copies, moves and deletes of `.env*` files; name-only listing and `.env.example`-style templates stay allowed — before this hook nothing blocked such reads; a heredoc script written by `cat >`/`tee` and run in the same command (`bash F`, `./F`, `source F`, `cat F | sh`, ...) must not name any non-template env file, while a heredoc that is only written stays text, and a script written with `Write` and run in a separate call, indirect runs (package.json scripts, Makefiles, `core.hooksPath`) and obfuscated targets remain known limits; `block-env-commit` and `scan-git-add` also cover `git add|commit --pathspec-from-file`, checking a readable file's entries and failing closed against every dirty env file for stdin or an unreadable file), `block-protected-push` (#194) and `block-cross-worktree-edit` (#196a): those hooks intercept allowed tool calls and validate intent — proposed file contents, staged git diff, `package.json` changes before `pnpm install`/`add`/`update`/`run`, the actual resolved git-push destination, and (for `block-cross-worktree-edit`) which worktree a session already owns before it touches a sibling's. A **third** layer — LLM-backed semantic judgment for commands layers 1+2 cannot enumerate (shell composition, context-dependent destinations, novel binaries) — is deferred; the A/B/C choice (native auto-mode, custom `PreToolUse` hook, or both) is the M2.6 spike, and the chosen implementation lands as §11 v2.3. Neither layer alone is enough — a leaky static matrix would let through forbidden tools, and a leaky hook layer would miss tools that should never have been invoked. Both must hold for a real attack to land.

**Allowed runners execute project code (#811).** Test runners and the allowed package scripts (`pnpm test*`, `pnpm run lint|typecheck|test*`, `pnpm exec vitest|jest|playwright*`, bare `vitest`/`jest`/`pytest`/`playwright test`) run code that lives in the project by design, so the `PreToolUse` Bash hooks are defense in depth for them, not a closure: a hook sees the command line, not what the project code does afterwards. The final boundary is enforced by server-side controls (branch protection, required reviews, scoped credentials). **Compose hook (#811):** `hooks/block-compose-escape.sh` (matcher `Bash`) is a closed allowlist. It lexes the command with `hooks/lib/shell-lex.sh`; a command that names a container-creating or container-starting compose subcommand (`up`, `run`, `create`, `start`, `restart`, `watch`, `scale`, `build`, `exec`, `cp`) is allowed only in the docker-env skill's exact shape, `docker compose -p <name> --file <worktree>/docker-compose.yml up -d --wait`, optionally after a top-level `cd <worktree> &&`, with nothing else on the line. Every other shape that names such a subcommand is blocked (exit 2, decision logged as `not-allowlisted-shape`). For the allowed shape the hook resolves the effective config read-only (`docker compose ... config --format json`, time-bounded with `hooks/lib/portable-timeout.sh`, fail closed) and blocks bind sources outside the task worktree, privileged mode, host namespaces, device and capability grants and runtime-socket mounts. Read-only subcommands, text that only mentions compose, and hosts without `docker` are untouched. Residual gaps are the usual class: scripts written first and run later, indirect runs, obfuscation.

**`defaultMode`: `auto`** — decision 2026-10-26 (#635): auto mode is the supported default for atelier sessions. It is set user-level in `$ATELIER_CONFIG_DIR/settings.json` (the per-project template carries no `defaultMode`, so the user-level value is not masked). `acceptEdits` is not a supported mode for chains; denials are handled by the managed `autoMode` entries (#633) and the held flow. This supersedes #590's Amendment 1 and the `acceptEdits` half of #626. A session that leaves auto mode is surfaced by `hooks/mode-drift-nudge.sh`, and `atelier-doctor` flags project/local `defaultMode` overrides (#402).

### 🟢 Allow
- Read: `Read(<worktree>/**)`, Glob, Grep.
- Edit / Write: restricted to the current task's worktree (including docs).
- Git read: `status`, `diff`, `log`, `show`, `branch`, `blame`, `fetch`, `ls-files`.
- Git write: `add`, `commit`, `checkout -b`, `switch`, `worktree`, `stash`.
- Git push: `git push origin task/*` **only** — plus `git push --force-with-lease origin task/*` to reconcile a diverged task branch (lease-guarded; never a hard `--force`, never a remote-branch delete, never a protected branch). Deny everything else.
- GitHub CLI: `gh issue *`, `gh pr create/view/list/comment`, `gh pr merge` (only under §6 conditions), `gh project *`, `gh repo clone/view`, `gh auth status` (read-only identity check). Also `Bash(GH_CONFIG_DIR=* gh ...)` for the reviewer's atelier-isolated identity override (M5.0.1): `gh auth status`, `gh api user`, `gh pr view/list/diff/review/comment`.
- pnpm: `install`, `add`, `remove`, `update`, `run lint*` / `run typecheck*` / `run test*`, `test*`, `exec eslint|prettier|tsc|vitest|jest|playwright*`, `audit`, `view` (#811: no general `run *`, no `exec tsx*`; any other script or `pnpm exec` binary is judged by the auto-mode classifier). Inline evaluation through `pnpm exec` (`node`/`tsx` with `-e`/`-p`/`--eval`/`--print`) is denied.
- Docker: `docker info*`, `docker ps*`, `docker logs*`, `docker compose version*`, and compose only in the docker-env shape `docker compose -p <name> --file <worktree>/docker-compose.yml ...` (or the `<worktree>-worktrees/**` equivalent); any other compose invocation goes to the classifier (#811).
- Tests / lint / types: `vitest`, `jest`, `pytest`, `playwright test`, `eslint`, `prettier`, `tsc`, `biome`.
- Filesystem in worktree: `ls`, `mkdir -p`, `mv`, `cp`.
- Subagent dispatch (#590): `Agent(atelier:task-orchestrator)` and `Agent(atelier:planner)` only (namespaced spelling; no wildcard, no other agent). Auto mode drops `Agent` allow rules on entry on Claude Code 2.1.309, so the dispatch is still classified (the rules only matter outside auto mode, which is not supported for chains) (`docs/research/agent-allow-rule-classifier-2026-10-23.md`).
- Network: **allowlist-based**, grown organically as needed.

### 🔴 Deny (absolute)
- `Bash(rm -rf:*)` and variants touching `/`, `~`, `*` — enumerated as sibling deny entries in `settings.template.json`: `-Rf`/`-fR`, the separated `-r -f`/`-f -r`/`-R -f`/`-f -R` forms, the long `--recursive --force`/`--force --recursive` forms (plus the mixed `-r --force`/`--recursive -f`), and the verbose bundles `-rfv`/`-Rfv`/`-frv`. This is a finite glob list, not a parser — it cannot cover every ordering/interspersion (`rm -rf --verbose`, `rm -i -Rf`) or compound commands (`cd x && rm -rf .`); only a `PreToolUse` hook that tokenizes the `rm` invocation would close it categorically, and none exists yet for `rm` (see §3 deny-list note below for the equivalent `git push` precedent).
- `Bash(sudo:*)`.
- `Bash(git push --force)`, `Bash(git push --force *)`, `git push -f*` — hard force is denied. **Exception:** `git push --force-with-lease origin task/*` is allowed (the safe, lease-guarded way to reconcile a diverged task branch; refuses if the remote moved unexpectedly, and preserves the open PR). The lease form is *not* a hard `--force` and is the only force variant `pr-author` may use.
- `Bash(git push * --delete *)`, `git push * -d *` — deleting a remote branch with a delete flag is denied, for any remote. The colon-delete forms `git push origin :*` and `git push * :*` are **not** in the template (#617): a rule ending in `:*` is a legacy prefix rule in which every other `*` is a literal, so "a refspec that starts with `:`" cannot be written (`* :*` never matches; `origin :*` most likely matches the whole prefix `git push origin`), and `Bash(git push *)` would deny every push. Any colon delete (`git push origin :<dst>`, any branch or tag) and a bare `:` push are blocked categorically by `hooks/block-protected-push.sh` (`check_refspec`, #841), by refspec shape alone. **Syntax note:** no template rule may end in `:*` after an inner `*` or after a space. A diverged `task/*` branch is reconciled with `--force-with-lease`, **never** by delete-then-re-push (destructive, orphans the open PR, and the auto-mode classifier blocks it mid-chain).
- `Bash(git push --all*)`, `git push * --all*`, `git push --mirror*`, `git push * --mirror*` — bulk pushes update (and, for `--mirror`, delete) *every* remote ref, protected branches included, without ever naming one (#35). `--tags` stays allowed: tag pushes are sanctioned by the release flow and cannot move a branch ref.
- `Bash(git push * main)`, `* master`, `* develop`, `* staging`, plus the refspec forms `*:main`/`*:master`/`*:develop`/`*:staging`, `git push origin +*`, and the trailing-flag forms `* main --force`/`* main -f` (and the `master`/`develop`/`staging` equivalents, #94 partial).
  **These globs are prefix/suffix-anchored string matches, not a refspec parser** — they cover the common literal shapes but cannot express "protected branch named anywhere in the refspec" or "force flag anywhere in the args" in general (any less-common flag ordering or spacing still slips past the static list). The categorical mechanism is the `PreToolUse` Bash hook `hooks/block-protected-push.sh` (#194): it runs two layers (#808). **Layer 1** is the broad text-level detection carried over unchanged from the original hook. **Layer 2** is a lexer plus resolver that can only add blocks; a command is allowed only when both layers allow it. Because layer 1 is text-level, quoted text, heredoc prose and search patterns that mention a protected push (commit messages, PR body text, `echo`, `rg`, `git log --grep`) are blocked too: this over-blocking is expected and its reduction is tracked as follow-up #814. Layer 2 parses the command with the shared quote-aware lexer `hooks/lib/shell-lex.sh` (heredoc prose dropped from its own view; recursion, with a depth bound, into `$(…)`/backtick substitutions and `bash -c`/`eval` bodies; `$`/backtick inside single quotes are literal) and resolves each git invocation with `hooks/lib/git-invocation.sh` (#808): leading assignments and wrappers (`env`, `command`, `exec`, `nohup`, `time`, …) are skipped, a path-qualified binary is reduced to its basename, git's global options are walked with their real value arity (`-C`/`-c`/`--git-dir`/`--work-tree`/`--config-env`/…), and the subcommand is classified as a push when it is `push`, a push plumbing command (`send-pack`, `http-push`, blocked categorically), or an alias (defined by in-invocation `-c` or by persistent config read read-only with `git config --get` in the repository the invocation selects; shell aliases are re-lexed and rescanned, expansion is depth-bounded). Push options are matched the way git matches them (unambiguous long-option prefixes, short-flag clusters, value-taking options consume their value, `--` ends options); `--force-with-lease`/`--force-if-includes` stay sanctioned, `--all`/`--mirror` (and their prefixes) stay blocked, and `--receive-pack`/`--exec` and `--prune` without an explicit refspec are blocked. Long push options are matched against git's full option table (minimum unique prefix). Values of git options and config keys that git runs as commands (remote-side program options on any subcommand, helper/editor/transport config values, related environment assignments) are rescanned as scripts, and remote program config keys on a push are blocked outright. Each destination is normalised the way git's ref lookup reads it (leading `+` dropped, `src:dst` followed to `dst`, leading `refs/`/`heads/` stripped repeatedly, repeated slashes collapsed): destinations in the tags namespace stay allowed (the `/release` tag push), any other destination whose last path component is `main|master|develop|staging` (compared case-insensitively) is blocked, and so is a wildcard destination that could match one. With no refspec, or a bare `HEAD`, the current branch, `push.default` and configured `remote.<name>.push` refspecs (in-invocation or persistent) are resolved read-only; a cwd that is not a repository is tolerated. In-command writes of alias or remote-push config (`git config alias.*`, `remote.*.push`, also `GIT_CONFIG_*` and `--config-env` injections) are blocked. Unresolved shell expansion (variable, substitution, brace) in a push's command word, subcommand, options or refspecs fails closed, but only for segments that could be a push; commands over 100000 bytes or 1500 segments that name git fail closed, and so does an analysis that exceeds its 5 s time budget, instead of risking a hook timeout (which Claude Code treats as a non-blocking error, i.e. fail-open). Any command word that is not a recognised git/shell/wrapper and not on a small data-only list (`echo`, `printf`, `cat`, `gh`, `rg`/`grep`, `jq`, file utilities, …: commands whose arguments are never executed) is treated as a possible command runner (`caffeinate`, `stdbuf`, `ssh`, `watch`, `flock`, `parallel`, `pnpm exec`, …): a later token whose basename is `git`/`git-*` or a shell starts a command and is scanned like one, and a token containing whitespace is rescanned as a script (`ssh host 'git push …'`). A shell reading its script from stdin (no script file, `-s`, `/dev/stdin`, `source <(…)`) has the statically known text feeding it rescanned: here-string words, heredoc bodies (any delimiter quoting; also when a heredoc feeds a shell, `ssh`, `docker`, an interpreter, … through a pipe) and the literal arguments of `echo`/`printf` in the same command, in any order. Hard-force flags, `+refspec` and bulk pushes are detected the same way in any position and spelling. The Layer-1 `deny[]` additionally lists `git send-pack*`, `git http-push*` and alias / remote-push config writes. **Residual gaps (defense in depth, not closure):** scripts written first and run later (same class: a whitespace-free script-path value for the upload-program option or key on `fetch`, `clone` or `ls-remote` is not scanned), obfuscation through files or encoded payloads (base64, piecewise strings, variable indirection that never appears in the command), a command string whose text is not in the command itself (read from a file or another command's output) fed to a shell, direct edits of `.git/config`, and server-side protection (a separate control — the hook cannot replace branch protection on the remote); the last-path-component rule also blocks harmless branches such as `feature/main`. The static globs above are belt-and-suspenders for the literal cases; the hook is what makes the deny categorical.

  **Plugin-root override (#809).** The Layer-1 `deny[]` also lists the `--plugin-root` flag on `atelier-update` and `atelier-setup-project` (leading and non-leading position, with or without `=`). The categorical check is in the scripts: a root given through `--plugin-root` or `$ATELIER_PLUGIN_ROOT` must canonicalise to the script's own source root, the managed runtime dir (`current` or a version child) or the marketplace install under `$ATELIER_CONFIG_DIR/plugins/*/atelier`, otherwise the helper refuses unless stdin is an interactive terminal; `atelier-update` clone mode also checks the `origin` remote name (advisory). The interactive-terminal escape hatch relies on the Layer-1 deny of pseudo-terminal wrappers (`script`, `unbuffer`, `expect`, in leading, chained, and common-prefix positions), which keeps an agent Bash call from presenting a terminal to the helper; as with the push globs, this deny is a static glob layer, not a complete closure.
  **Implicit pushes:** an argument-less `git push` (or a bare `HEAD`) is not allowed blindly: the hook reads the current branch, `push.default`, the upstream merge ref and `remote.*.push` read-only (`git config`, in the repository the invocation selects) and blocks when the resolved destination is protected. An unresolvable repository (not a repo, detached HEAD) is tolerated, since the push itself cannot succeed there. The residual gaps are the ones listed above; none is specific to implicit pushes.
- `Bash(git reset --hard*)` on non-task branches.
- `Bash(git config --global*)`.
- `Bash(gh auth logout*)`, `gh auth refresh*`.
- `Bash(gh repo delete*)`.
- `Bash(gh api -X POST*)`, `-X PATCH*`, `-X PUT*`, `-X DELETE*` (plus spaceless `-XPOST*` etc., `--method`/`--method=` equivalents, and endpoint-first orderings, #197). This is a coarse deny net over the *explicit*-method surface, not a full closure of API mutations: `gh` performs an implicit POST whenever fields are passed without any `-X`/`--method` (e.g. `gh api repos/O/R/issues -f title=x`, `gh api graphql -f query='mutation {...}'`), and no glob-only deny can distinguish that shape from a plain read. The `github-project` tracking backend relies on exactly this implicit-POST shape for its own sanctioned mutations (`addProjectV2DraftIssue`, `updateProjectV2ItemFieldValue`, `addProjectV2ItemById`), so blanket-denying `-f`/`-F`/`--field`/`--raw-field`/`--input`/`graphql` would break board tracking — not a viable fix here. The categorical closure is the `PreToolUse` hook `hooks/block-gh-api-write.sh` (#812). It is a closed allowlist that fails closed: a `gh api` call passes only when the hook can prove it is a read, so the deny list above is no longer the only barrier and the blanket field/`graphql` deny stays out. It reads the lexed command (quotes removed, heredoc prose dropped, live expansions marked), finds `gh` after assignments and a closed set of wrappers, and parses the arguments with the documented `gh api` flag grammar (short clusters and `=` forms resolved the way the CLI's parser does). A call is a proven read when every method value is GET, or no method is given and no field/raw-field/input flag is (the CLI then sends a POST); the endpoint and method words hold no live expansion; headers are limited to `Accept` and `X-GitHub-Api-Version`; and, for the GraphQL endpoint, the query is inline, passed only through the raw-field flag (the typed-field flag is blocked because the CLI rewrites typed values before sending), with no live expansion and no `mutation` name token. A GraphQL mutation passes only when it parses as one operation whose top-level fields are all in the board-item allowlist (`addProjectV2DraftIssue`, `addProjectV2ItemById`, `updateProjectV2ItemFieldValue`, `clearProjectV2ItemFieldValue`, `updateProjectV2DraftIssue`) plus `updateIssue` and `addComment`. The structure around the call is closed as well: the operator string between segments is read, and a `gh api` segment passes only when it is standalone, joined to its neighbours by `&&`, `||`, `;` or a newline, or piped through a plain `|` into read-only filters (`jq`, `head`, `tail`, `wc`, `sort`, `uniq`, `cut`, `tr`, `base64`) with plain arguments. Background `&`, `|&`, a pipe at the end of a line, input redirection, groups, subshells, process substitution, keyword or compound constructs (an `if` condition, a negation), a pipe into the call and a pipe into any other program are blocked; output redirects are allowed only to `/dev/null`; a help flag given a value is checked as an ordinary call. Sibling segments joined by `&&`, `||` or `;` that mention neither `gh` nor `api` are ignored (a `cd` before the call passes); siblings that mention `gh` are still checked. A segment holding a `gh` word anywhere other than the command word (after the closed wrapper set) is blocked unless the command word is inert text (echo, commit messages, searches, heredoc prose; `test`, `[` and `printf` are never inert in a segment that names `gh`) with nothing before it and, for words that have program-running options, only read-only options from a closed per-word set, whether or not `api` appears (a segment of assignments only passes only when each value that names `gh` is exactly one command substitution): an argument-forwarding program can supply the subcommand from outside the segment. Anything else (unknown flag, unreadable body, `gh` behind an unknown wrapper or an expansion, `gh alias set|import`) is blocked with exit 2, and the message names the safe alternative. Residual gaps, as for the compose guard (#811): a script written first and run later, indirect runs, obfuscated invocations and other code-execution primitives are not covered; server-side controls own the final boundary.
- `Bash(pnpm publish*)`, `npm publish*`.
- `Bash(curl*|*sh*)`, `wget*|*sh*`, plus the process-substitution forms `*<(curl*`, `*<(wget*` (catches `bash <(curl url)`, `source <(curl url)`).
- `Read(~/.ssh/**)`, `~/.aws/**`, `~/.gnupg/**`, `~/.config/gh/**`.
- `Read(.env*)` — project root, task worktree and every sibling worktree (`./.env*`, `<worktree>/.env*`, `<worktree>-worktrees/**/.env*`). Finding (#604): before this change no `Read` deny covered `.env*` (only `Edit`/`Write` were in Ask) while the allow list grants `Read(<worktree>/**)` and `Read(<worktree>-worktrees/**)`, so secrets were readable. Deny wins over allow; the broad glob also covers `.env.example` and `.envrc`.
- `Edit(~/.zshrc)`, `~/.bashrc`, `~/.ssh/**`.
- `Edit(.github/workflows/**)`.
- `Edit(package.json)` and `Edit(pnpm-lock.yaml)` — always via `pnpm add/remove/update`.
- **Path rules are written only as `Edit(path)` (#617).** `Edit(path)` covers every file-writing tool (`Write`, `NotebookEdit`); `Write(path)` never matches anything and is not used in the template, in allow, ask or deny. Every path-scoped rule above (workflows, `package.json`, `pnpm-lock.yaml`, `.env*`, `Dockerfile`, `docker-compose*`, `**/state/consent/**`, the worktree allow grants) therefore appears as `Edit(...)` only.
- Any `Edit`/`Write` outside the current task's worktree.
  **These grants are `<worktree>-worktrees/**`-scoped, not per-task.** The static permission layer cannot express "this task's worktree only" — every sibling task's worktree lives under the same parent directory, so a glob narrow enough to exclude siblings would exclude the task's own worktree too (§1's retraction, #196a). The categorical mechanism is the `PreToolUse` hook `hooks/block-cross-worktree-edit.sh` (#196a): it self-claims a worktree for the calling session on first write (keyed per worktree, not per session — one `/atelier:babysit-prs` pass may own many at once) and denies a session from editing a **different**, freshly foreign-owned worktree of the same repository while it already owns one of its own. The repository's primary (main) checkout is never ownable — it is never claimed and never counts as "another worktree you own". A session that owns nothing yet — the operator's own troubleshooting reads/edits from outside any claimed worktree — is never denied. Freshness is a two-sided liveness proxy, not a bare mtime-since-claim: the same script also runs as a `Stop` hook that releases every claim the ending session held (resolving the dead-owner lockout the moment a task chain finishes normally, rather than waiting out `ownerTtlSeconds`), and an owner's own accepted writes refresh its claim's mtime so an actively-used claim never ages into "stale" purely from wall-clock time. A crash mid-turn never fires `Stop`, so `ownerTtlSeconds` remains the fallback net for that case — no reliable pid-based liveness check was found to survive a `Task` subagent dispatch in this harness. The session-token source (`bridge-env` > payload `session_id` > transcript-parent-dir > none) is logged on every decision, since nothing in this repo sets `CLAUDE_CODE_BRIDGE_SESSION_ID` today and a real run may always be resolving the weaker, per-subagent-unstable `session_id` fallback with no other visible sign of it; `atelier-doctor` surfaces the live-session view. Same residual gap class as `block-protected-push`: bash-mediated writes (in-place stream edits, shell redirection, `mv`/`cp`) bypass the hook, since it only intercepts `Edit`/`Write`/`MultiEdit`/`NotebookEdit`.
  **No agent acts under the operator's GitHub identity (#544).** The operator's login (the personal `~/.config/gh`, any token in their environment, their logged-in Chrome) must never be used by an agent to post a PR review, review comment, approval or PR conversation comment. Three categorical `PreToolUse` hooks (plugin code in `hooks/hooks.json`, not settings) enforce it, in the `block-protected-push` style (stdin JSON, exit 2 + stderr explanation, decisions logged via `hooks/lib/log-decision.sh`, fail open only when `jq` is missing). **`hooks/block-operator-gh-identity.sh`** (matcher `Bash`): a *review-like write* — `gh pr review`, `gh pr comment`, comment-posting `pr close` / `issue close` / `pr reopen` / `issue reopen` (with `--comment`, `-c`, `-dc`), extension execution (`gh extension exec`, `gh ext exec`), `gh api` writes (explicit non-GET method, or any `-f`/`-F`/`--field`/`--raw-field`/`--input`) to `pulls/<n>/reviews[/…]`, `pulls/<n>/comments`, `pulls/comments/<id>`, `issues/<n>/comments`, `issues/comments/<id>`, and `gh api graphql` review/comment mutations (`addPullRequestReview`, `submitPullRequestReview`, `updatePullRequestReview`, `addPullRequestReviewComment`, `addPullRequestReviewThread`, `addComment`, `dismissPullRequestReview`) — runs only when its effective identity resolves (purely on paths and env, no `gh` call) to `$ATELIER_CONFIG_DIR/gh/author` or `gh/reviewer` (rejecting `$HOME/.config/gh`, `$XDG_CONFIG_HOME/gh`, and the operator's recorded original XDG config directory #624). Precedence: inline / `env` `GH_CONFIG_DIR=…`, then an earlier in-command `export` / `declare -x` / `typeset -x` (a plain assignment or `declare` without `-x` counts only when `GH_CONFIG_DIR` is already exported, inherited or by an earlier `export`, because an unexported value never reaches `gh`; a later bare `export GH_CONFIG_DIR` promotes it), then the inherited `$GH_CONFIG_DIR`, then the personal default (blocked). The value is expanded (`~`, `$HOME`, `$ATELIER_CONFIG_DIR`) and resolved through symlinks; any dynamic value (`$(…)`, backticks, unknown `$VAR`) fails closed. A non-empty inline, exported or *inherited* `GH_TOKEN`/`GITHUB_TOKEN`/`GH_ENTERPRISE_TOKEN` also blocks (the message names the variable to `unset`). The hook lexes the command (quote-aware, heredoc prose dropped) and also scans `bash -c`/`sh -c`/`eval` bodies and `$(…)`/backtick substitutions. Credential-exfiltration shapes are blocked whatever the subcommand: `gh auth token` / `gh auth status --show-token` under a non-atelier config, any argument pointing into `~/.config/gh/**`, `security find-generic-password`/`find-internet-password` naming `github.com`, `curl`/`wget` to `api.github.com` with an Authorization header and a write method or review/comment endpoint, and `osascript` aimed at Chrome/Chromium/Safari with `execute`/`javascript`/a github.com URL. Reads, board (`ProjectV2`) mutations and the sanctioned reviewer shapes (`GH_CONFIG_DIR="$ATELIER_CONFIG_DIR/gh/reviewer" gh pr review …`, session-default `gh pr comment`) are untouched. **`hooks/block-operator-browser-github.sh`** (matcher `mcp__claude-in-chrome__.*` and plugin-namespaced variants): Claude in Chrome drives the operator's own logged-in profile, so *any* tool input that references `github.com`, `*.github.com` or `api.github.com` (`navigate`, `tabs_create_mcp`, other URL-taking calls, `javascript_tool` code including fetch/XHR) is blocked — agents use `gh` for GitHub, read-only browsing included. The Playwright MCP is out of scope: it launches its own browser profile (no `--user-data-dir` is passed in `.mcp.json`), so it holds no operator session. **`hooks/block-github-mcp-write.sh`** (hooks.json matcher `mcp__.*[Gg][Ii][Tt][Hh][Uu][Bb].*__.*`; the script re-checks that the server segment contains "github" in any case, #648, widened in #686): The GitHub MCP server runs authenticated as the operator's personal user. Write actions (`create_*`, `update_*`, `add_*`, `delete_*`, `remove_*`, `merge_*`, `push_*`, `fork_*`, `dismiss_*`, `manage_*`, `mark_*`, `run_*`, `star_*`, `unstar_*`, `request_*`, `*_write`, `*_trigger`, `*review*`, `*comment*`, `sub_issue*`, `projects_write`, or unclassified tools failing closed) are blocked categorically (exit 2); read tools (`get_*`, `list_*`, `search_*`, `run_secret_scanning`, `*_read`, `*_get`, `*_list`, `check_*`, `*similarity_search`, `*_search`, evaluated after `mark_*`, so `mark_all_notifications_read` stays a write) are allowed (exit 0). Agents use `gh` under the atelier identities for GitHub writes. **Residual gaps (defense in depth, not closure):** script files written first and run later; obfuscation (base64, piecewise strings, variable indirection); a command string piped into a shell (`echo '…gh pr review…' | bash`, including `cat <<EOF | bash`); `find … -exec gh pr review …` under a personal gh config; shell functions, aliases and gh aliases defined and invoked in the same command (e.g. `f(){ gh pr review 1 --approve; }; GH_CONFIG_DIR=~/.config/gh f`); `python -c` / `node -e` using an already-leaked token; screen-level computer-use clicks; link-click navigation inside Chrome and `javascript_tool` run against a tab already on GitHub (a hook sees neither) — the operator revoking github.com in the Claude in Chrome extension's site permissions closes that one and is the recommended control. **Amended by #638 (flagged change to this ✅ decision):** the former blanket "no in-session override" now has one narrow exception, operator consent for an explicit allowlist of guards, with the same threat model kept (see "Operator consent override (#638)" below); the review-like-write and credential-exfiltration guards (`block-operator-gh-identity`, the gh shim, `block-github-mcp-write`) stay categorical.
  **Exec-time layer: the `gh` shim (#582).** `scripts/shims/gh` (marker `# atelier-gh-shim`) is placed first on PATH in atelier sessions — by the `SessionStart` hook `hooks/gh-shim-path.sh` (appends to `$CLAUDE_ENV_FILE`) and by the `task()` / `atelier()` launchers (shellrc block v7). It runs after the shell finished all expansion, so it sees the real argv and environment, and requires an atelier identity (no `GH_TOKEN`/`GITHUB_TOKEN`/`GH_ENTERPRISE_TOKEN`/`GITHUB_ENTERPRISE_TOKEN`; `GH_CONFIG_DIR` canonically `$ATELIER_CONFIG_DIR/gh/author` or `gh/reviewer`, rejecting `$HOME/.config/gh`, `$XDG_CONFIG_HOME/gh`, and the operator's recorded original XDG config directory #624) for the same review-like and exfiltration calls as #544 (plus `gh issue comment`, comment-posting `pr/issue close` / `reopen` commands (`--comment`, `-c`, `-dc`), extension execution `extension exec` / `ext exec`, bodies it cannot inspect, and non-built-in gh aliases/extensions; the credential shapes are `gh auth token`, `gh auth git-credential` (its `get` prints `password=<token>`) and `gh auth status --show-token`); otherwise it exits 1 with `atelier-gh-shim: BLOCKED …`. Safe non-comment subcommands (`gh pr close`, `gh issue close`, `gh pr status -c`), non-exec extension commands (`gh extension list`, `gh ext list`), and built-ins (`ext`, `version`) pass through cleanly under personal identity (#624). Persistent recording of the operator's `$XDG_CONFIG_HOME` via `ATELIER_ORIGINAL_XDG_CONFIG_HOME` and `$ATELIER_CONFIG_DIR/.operator-xdg` prevents evasion via runtime config unsetting. Everything else is exec'd unchanged on the real gh. The shim ships in the runtime payload (`~/.local/share/atelier/<version>/scripts/shims/gh`, reached through `current`) and is never symlinked into `~/.local/bin`. `block-operator-gh-identity.sh` stays as the text-level defense in depth. **Residual (documented, not fixed):** a literal absolute path (`/opt/homebrew/bin/gh pr review …`), PATH rewrite (`PATH=… gh`, `env PATH=… gh`), `hash -p /…/gh gh`, and on Linux `env -i gh` resolving through `/usr/bin`.
  **Top-level sessions only orchestrate (#405a).** The permission matrix says what *may* run; it cannot say *who* runs it. Beyond the matrix, the rule is that a top-level session (plan or worker) never authors code, pushes a branch, opens/reviews/merges PRs, or dispatches the chain specialists — only `task-orchestrator` and its sub-agents do. Carve-outs: **R1** commits whose staged set is only plan/tracking files (`.plan/**`, `ROADMAP.md`, `IN_PROGRESS.md`, `HISTORY.md`, the indexed tracking dir; gitignored/out-of-repo paths too), and **R2** `/release`'s semver tag push `origin v*`; `/resume-task` and `/align` additionally make prepare-only edits in a temporary worktree before handing commit/push/PR to the orchestrator (§7 invariant; `operator-rules.md` § "Top-level sessions only orchestrate"). `/finish-task`, `/resume-task` (blocked-resume) and `/align` were rerouted accordingly. Identical in every project, no per-project config. At #405a this is a rule, not a mechanism: the categorical `PreToolUse` hook (analogous to `block-protected-push` / `block-cross-worktree-edit` above, resolving the caller's agent type rather than the command text) is #405b (#440). Same residual-gap class as those hooks once it lands: bash-mediated writes outside the hook's tool matcher.
  **Chain subagents never write to the real project memory store (#666).** Top-level sessions own real-store writes (`atelier-memory add`, `supersede`, `close`, `import` without `--dry-run`); `hooks/block-subagent-memory-write.sh` (`PreToolUse` on `Bash`) blocks write invocations when `.agent_id` or `.agent_type` is non-empty (the only discriminator: `CLAUDE_CODE_CHILD_SESSION` is `1` in top-level sessions too and is not consulted, #710) unless `ATELIER_CONFIG_DIR` is explicitly overridden to a non-empty isolated directory outside `$ATELIER_CONFIG_DIR` and `$HOME/.claude-work` (resolved canonically through symlinks) or `ATELIER_ALLOW_SUBAGENT_MEMORY_WRITE=1` is set. Read-only subcommands (`list`, `show`, `search`, `brief`, `path`, `--help`, `--version`, `import --dry-run`) stay allowed; `--help`/`--version`/`--dry-run` do not count when they are another option's value (#780).

#### Operator consent override (#638)

**Flagged change to the ✅ #544 "no in-session override" decision.** The threat model of #544 is unchanged (an agent must never gain access to the operator's identity or secrets by its own means); what changes is that the operator, and only the operator, can unlock a single exact action of an explicitly listed guard. Core: `hooks/lib/consent.sh`, `hooks/operator-consent.sh`, `hooks/block-consent-tamper.sh` (#639; wiring of individual guards: #640/#641).

- **Property:** the model never sees the code that unlocks an action, so nothing it reads (tool output, files, peer messages) can mint consent, and neither can the agent itself.
- **Challenge:** a consent-eligible guard that blocks calls `consent_challenge`: an 8-char base32 code (~40 bits, `/dev/urandom`); the pending record `$ATELIER_CONFIG_DIR/state/consent/pending/<sha256(code)>.json` (`hook`, `fingerprint`, `summary`, `session_id`, `created`); PreToolUse `deny` whose `permissionDecisionReason` (model) omits the code, and a `systemMessage` (operator) carrying `atelier permitir <CODE>`.
- **Grant:** only the `UserPromptSubmit` hook, from the operator's typed prompt `atelier permitir <CODE>` / `atelier allow <CODE>` (anchored at the start). Valid, same-session, under 10 minutes old (TTL env-overridable for tests only). It becomes `grants/<fingerprint>.json` (`uses_left=1`, `expires=now+10m`). A wrong, expired or foreign-session code grants nothing and tells the operator.
- **Consume:** guards call `consent_consume` before blocking; an unexpired grant is claimed with an atomic `mv` (single use); a repeat gets a new challenge. Each use is surfaced to the operator via `systemMessage`.
- **Fingerprint:** sha256(`hook` + `\x1f` + canonical action): Bash = exact command, whitespace-trimmed; Chrome = tool name + exact URL.
- **Ledger:** every challenge, grant, consume, reject and expiry is appended to `$ATELIER_CONFIG_DIR/state/consent/ledger.jsonl` (`ts, event, hook, summary, fingerprint, session_id, permission_mode`) and to `<worktree>/.task-log/hook-decisions.jsonl` (`consent-challenge`, `allow-consent`, `consent-<event>`). Only hashes, never codes.
- **Tamper guard:** `hooks/block-consent-tamper.sh` (matcher `Bash|Edit|Write|MultiEdit|NotebookEdit|Read`) blocks file-tool path fields (`file_path`, `path`, `notebook_path`) and Bash path arguments/redirections that resolve into `state/consent` (literal, resolved `$ATELIER_CONFIG_DIR`, `~`/`$HOME` forms, case and `//` `/./` variants, symlinks into the root; `$(...)` substitutions re-scanned); free-text mentions (content, commit messages, PR bodies, heredoc text, search patterns) are allowed (#651). Residual gaps: obfuscated references, and a script written first and run later; `Edit(**/state/consent/**)` is denied in the template as the second layer.
- **Consent-eligible allowlist (`consent_eligible`):** `block-operator-browser-github`, `block-gh-api-mutation`. **Never grantable (categorical):** secrets (`block-env-commit`, `block-env-read`, `scan-git-add`, `scan-edit-write`); force and protected pushes; review-like writes and credential exfiltration under the operator's gh identity (`block-operator-gh-identity`, the gh shim, `block-github-mcp-write`); `safe-commit`; `safe-package-change`; cross-worktree edits; the tamper guard.
- **Fail closed:** no `jq` or an unwritable state dir means no challenge is issued and no grant is honoured; guards behave as before.
- **Session binding:** the token is `CLAUDE_CODE_BRIDGE_SESSION_ID` when set, else the payload `session_id` (subagents carry their own `session_id`, see `block-cross-worktree-edit.sh`).
- **Residual gap (documented, not fixed):** hooks run as the same OS user as the agent; an obfuscated write (string pieces, variable indirection, a script written then run) can evade the text-level tamper guard.
- **Residual gap, size-waiver selector (documented, not fixed):** hooks and agents run as the same OS user, so the HMAC key in `state/consent` is shielded only by the text-level tamper guard; and headless/SDK modes may auto-answer `AskUserQuestion`. That is why the chain never asks the size-waiver selector in non-interactive mode.
- **Residual gap, protected-paths selector (documented, not fixed):** same as the size-waiver selector (same OS user, so the HMAC key in `state/consent` is shielded only by the text-level tamper guard; headless/SDK modes may auto-answer `AskUserQuestion`, which is why only interactive main sessions ask). This widens that gap to protected files, including `.github/workflows/**`. Mitigations: its own key and HMAC domain, answers from sub-agents are rejected, only the exact affirmative label counts, the record is bound to the head sha and the exact held-path list, and `autoMerge.protectedPathsSelector` (`risk-only` | `off`, read from the base) shrinks or removes it.

### 🟡 Ask
- `Edit(.env*)` — allowed locally, never committed (hook blocks commits that include `.env*`).
- `Edit(Dockerfile)`, `Edit(docker-compose*)` — allowed but must document the change and validate it doesn't break the build.
- `Bash(gh pr close*)`.

### 🛡️ Threat-model addendum for M2.4 content-scanning hooks

The static matrix above gates *which* tools an agent invokes. The M2.4 `PreToolUse` hook suite gates *what* those allowed tools act on. This subsection enumerates the exact pattern catalogue each content-scanning hook checks, the rationale for each pattern, and the action it takes (block / warn / ask). This is the catalogue an implementer must validate before any matcher code lands.

**Conventions used below:**
- **Block:** the hook returns non-zero and the tool call is rejected outright with the printed message.
- **Warn:** the hook returns 0 but prints a visible warning to the operator's terminal; the tool call proceeds.
- **Ask:** the hook returns 2 (the documented "ask" exit code from the Claude Code hooks reference) so the operator must confirm before the tool call proceeds.

Each hook MUST log its decision (matched pattern, file, action) to `<worktree>/.task-log/hook-decisions.jsonl` for post-mortem auditing. Logs persist across the retry budget (§8) so the `unblocker` agent can see why hooks fired.

#### `scan-edit-write` — `PreToolUse` on `Edit` / `Write`

Scans the **proposed** file contents (the new content the agent wants to write), not the file as it currently is on disk. Runs on every `Edit` and `Write` call inside the worktree.

| Pattern (description) | Match heuristic | Action |
|---|---|---|
| Unsanitised `eval(<input>)` in JS/TS | regex: `\beval\s*\(\s*(req|input|query|params|stdin|process\.argv)` | **Block** |
| Unsanitised `exec` / `execSync` of user input in Node | regex: `\b(exec\|execSync\|spawnSync)\s*\(\s*\$?\{?(req|input|query|params)` | **Block** |
| Hardcoded secrets — generic high-entropy string assignment | regex: `(secret\|token\|api[_-]?key\|password)\s*[:=]\s*["'`][A-Za-z0-9+/=]{24,}["'`]` AND value Shannon entropy ≥ 4.5 | **Block** |
| Hardcoded secrets — known credential prefixes | substring match for any of: `sk-`, `gho_`, `github_pat_`, `ghp_`, `xoxb-`, `xoxp-`, `AKIA`, `ASIA`, `AIza`, `-----BEGIN RSA PRIVATE KEY-----`, `-----BEGIN OPENSSH PRIVATE KEY-----` | **Block** |
| SQL injection shape — string template with user input | regex: `["'`].*SELECT.*\$\{(req\|input\|query\|params)` (case-insensitive) | **Warn** |
| Shell injection shape — string template into `exec` / `spawn` | regex: `(exec\|spawn).*\$\{(req\|input\|query\|params)` | **Warn** |
| Python `eval` / `exec` of user input | regex: `\b(eval\|exec)\s*\(\s*(request\|input\|sys\.argv\|stdin)` | **Block** |
| Disabled security headers / CSP relaxation | regex (case-insensitive): `content-security-policy.*unsafe-eval\|x-frame-options:?\s*allow-all` | **Warn** |

**Known false-positive surfaces (operator/maintainer should be aware before tuning):**
- Test fixtures intentionally containing planted patterns (e.g. a JS test asserting that `eval(input)` is rejected). Mitigation: skip the scan when the file path matches `**/__fixtures__/**` or `**/test*/**/*.fixture.*` or has a leading `// scan-edit-write: skip` comment in the first 5 lines.
- Educational / demo code in `docs/**` or `README*`. Mitigation: skip when path matches `docs/**` or basename starts with `README`.

#### `scan-git-add` — `PreToolUse` on `git add`

Scans the **proposed staged contents** — the diff of what would land in the index. Computed via `git diff --cached --no-color` after a synthetic dry-run, then matched line-by-line.

Reuses every pattern from `scan-edit-write` (a `git add` of a file the agent already wrote may include patterns that slipped past the Edit/Write scan — e.g. they were already in the file before atelier started touching it). Adds these secret-detection patterns that are tuned for diff context rather than full-file context:

| Pattern (description) | Match heuristic | Action |
|---|---|---|
| Added `.env*` file (any path), except committed templates `*.example\|*.sample\|*.template\|*.dist` (shared list `hooks/lib/env-names.sh`; template content is still secret-scanned); staged deletions are never blocked | filename match `**/.env*` in the staged paths | **Block** (same outcome as the existing `block-env-commit` hook; this duplicate is intentional defence-in-depth) |
| Added file under `**/secrets/**` or `**/credentials/**` | filename glob match | **Block** |
| AWS access key in an added line | regex on added lines: `\b(AKIA\|ASIA)[0-9A-Z]{16}\b` | **Block** |
| GitHub fine-grained PAT in an added line | regex: `\bgithub_pat_[0-9a-zA-Z_]{82}\b` | **Block** |
| Generic 32+ char high-entropy added-line content not in a code-fence or comment | Shannon entropy ≥ 4.5 over a run of ≥ 32 base64-ish characters, line not starting with `#`, `//`, `/*`, `*` | **Ask** |
| Private key block in added lines | substring match for `-----BEGIN (RSA\|OPENSSH\|EC\|DSA\|PGP\|ED25519) PRIVATE KEY-----` | **Block** |

**Known false-positive surfaces:**
- Snapshot test files (`*.snap`, `__snapshots__/**`) often contain high-entropy strings that aren't secrets. Skip these paths.
- Lock files (`pnpm-lock.yaml`, `package-lock.json`, `yarn.lock`) — already in the static matrix deny list (M1.4) for `Edit`, but staged via `git add` if the agent ran `pnpm install` and then naively added everything. Skip the entropy check for lock files.

#### `safe-package-change` — `PreToolUse` on `pnpm install` / `add` / `update` / `run`

Triggers before pnpm modifies dependencies or runs scripts. Analyses (a) the proposed `package.json` (after the agent's prospective change), and (b) for `pnpm add`/`update`, the published `package.json` of each new direct dependency fetched from `https://registry.npmjs.org/<pkg>`.

| Pattern (description) | Match heuristic | Action |
|---|---|---|
| `scripts.preinstall` / `scripts.postinstall` / `scripts.prepare` newly added or changed | JSON-diff comparison of the `scripts` object; flag any new or changed entry in these three fields | **Ask** |
| Lifecycle script that fetches and executes remote code | regex on the script value: `(curl\|wget).*\|\s*(sh\|bash\|zsh\|fish)` or `eval.*\$\(curl` or `node -e ['"]require\(.https` | **Block** |
| Dependency name with typosquatting shape against known top packages | Levenshtein distance ≤ 2 against a curated list (start with: react, vue, angular, lodash, axios, express, next, vite, typescript, jest, vitest, eslint, prettier, playwright). Exact match is fine; near-match triggers. | **Ask** |
| Dependency name with non-ASCII characters | regex: `[^\x00-\x7F]` in package name | **Block** (homoglyph-attack defence) |
| `bin` entry pointing outside the package directory | any `bin` field value containing `../` or starting with `/` (other than published-package-relative paths) | **Block** |
| Direct dependency with `<` 7 days since first publish on npm | query `npm view <pkg> time --json`, compare oldest version's timestamp to current time | **Block** (mirrors the per-project `.npmrc minimum-release-age=10080` from §4 but applies at the hook level too, defense-in-depth) |
| `dependencies` / `devDependencies` entry with a git URL or tarball URL outside `https://registry.npmjs.org` | substring check on the version specifier | **Ask** |
| Removal of an existing lockfile (`pnpm-lock.yaml` not present after the operation) | filesystem check post-dry-run | **Block** |

**Known false-positive surfaces:**
- Legitimate post-install builds (native modules like `sharp`, `puppeteer`, `playwright`, `node-gyp` consumers). Mitigation: maintain a small allowlist of known-good packages whose lifecycle scripts are expected; the hook downgrades the action from Block to Ask for allowlisted packages.
- New typosquat-shaped names from packages adopting a brand close to a popular one (false positive). Mitigation: Ask, not Block — the operator decides.

#### Implementation guardrails

- Each hook script lives at `hooks/<name>.sh` and is registered in `hooks/hooks.json` with an explicit `matcher` for the tool it intercepts. No global "PreToolUse on everything" — each matcher is narrow.
- Scripts MUST be idempotent. Re-running a scan on the same content MUST produce the same decision.
- Scripts MUST exit within 2 seconds on the median input (10 KB file or 200-line diff). The hook system enforces a 10 s hard timeout; staying well under it leaves room for the operator's slower hardware.
- Pattern catalogues live in `hooks/patterns/<hook>.json` (one JSON file per hook), so adding a pattern doesn't require touching the hook script. Each pattern entry has `name`, `description`, `regex` (or `match_type`), `action`, and `rationale` fields. The catalogue file is what an operator reviews when triaging a false positive.
- Every hook decision is appended to `<worktree>/.task-log/hook-decisions.jsonl` with: `timestamp`, `hook`, `tool_call`, `matched_pattern`, `action`, `message`. The `unblocker` agent reads this log when escalating to a blocked issue.

---

## 4. Dependency install rules ✅

The agent must follow these before any `pnpm add`:

1. **Self-question**: does stdlib / existing utilities already solve this?
2. **Compare** ≥2 alternatives. Prefer: more downloads, maintained in last 6 months, minimal transitive deps.
3. **Justify** the choice in commit message / PR description.
4. **Never** install a package < 7 days old (enforced by the per-project `.npmrc minimum-release-age=10080` written by `/setup-project`).
5. **Never** install with reported vulnerabilities (enforced by the per-project `.npmrc audit-level=moderate`).
6. Use `/safe-install <pkg>` which wraps: `pnpm view` → decision → `pnpm add` → `pnpm audit`.

---

## 5. ROADMAP.md format ✅

Markdown with nested checkboxes + inline metadata. One file per project, written by the product owner. **Source of truth** — not synced to GitHub Issues (for now).

```markdown
# Roadmap — <project>

## 🔥 P0 — Blockers

- [ ] `bug` Login redirects to 404 after OAuth `#23` `~2h`
  - Repro: Chrome, new account, click "Login with Google" → 404.
  - Acceptance: redirects to dashboard + e2e test covers flow.

## 🎯 P1 — Next

- [ ] `feat` Export reports to CSV `~4h` `blocked_by:#23`
  - Button "Export" at `/reports`, downloads CSV with active filters applied.

## 💭 P2 — Backlog

- [ ] `chore` Upgrade Vite to v6 `~1h`
```

**Conventions:**
- Sections ordered by priority: P0 → P1 → P2.
- Item line: `- [ ] [ready] <type> <title> [<id>] [~estimate] [blocked_by:...]` — the `[ready]` token is optional and sits immediately after the checkbox (see **Planning gate** below).
- Types: `bug`, `feat`, `chore`, `docs`, `refactor`.
- Sub-bullets: context, repro, acceptance criteria.
- `[x]` marks completed tasks (kept for history).
- `[ready]` marks a task whose plan a product lead has approved; only `[ready]` tasks are claimable by the orchestrator (see **Planning gate**).

**`blocked_by` — intra-repo and cross-repo (§15):**
- Intra-repo (unchanged): `blocked_by:#<id>` references another task id in the *same* `ROADMAP.md`; resolved within that file.
- Cross-repo (workspaces only): `blocked_by:<token>#<id>` references task `#<id>` in a **sibling member** of the same workspace, where `<token>` is that member's workspace token (§15.2). Resolved **offline** against the sibling's `HISTORY.md` (the task is "merged" when it appears there as a closed entry with a PR reference) via `atelier-resolve-dep`. A `<token>` that is not a workspace member, or an `<id>` that appears nowhere in the sibling's tracking, **refuses** the dependent task — it is never silently eligible.
- Mixed/multiple allowed: `blocked_by:#23,backend#5`.
- The cross-repo `<id>` must match the **task id convention** the sibling repo uses in its `HISTORY.md`, not a GitHub PR number (the two coincide only if the repo uses PR numbers as task ids).

### Epic + sub-tasks (M4.24.a)

A single task that would produce a PR larger than the project's size budget (see §6) can be expressed as an **epic** with sub-tasks. The epic acts as a container; each sub-task is an independent unit the orchestrator can claim, implement, and PR separately.

```markdown
- [ ] `feat` Epic: Landing page editor `#42` `~6h`
  - [ ] `feat` schema + API endpoints `#42a` `~2h`
  - [ ] `feat` admin form UI `#42b` `~2h` `blocked_by:#42a`
  - [ ] `feat` public landing renderer `#42c` `~2h` `blocked_by:#42a`
```

**Epic conventions:**

- Epic title prefix is the literal token `Epic:` followed by the human-readable title.
- Sub-tasks are indented **two spaces** under the epic line. Same `- [ ] <type> ...` shape as a top-level item, but the `<id>` uses a **letter suffix** under the epic's id (`#42a`, `#42b`, `#42c`, ...).
- Sub-tasks may reference each other via `blocked_by:#<sibling-id>`. Cross-epic `blocked_by` (a sub-task blocked by a different epic's task) is allowed but discouraged — usually a signal that the split is wrong.
- The epic line's checkbox `[ ]` / `[x]` is **derived**, not edited by the operator: it auto-flips to `[x]` when every sub-task is `[x]`. Tooling (`task-discovery` skill) computes this on read; nothing writes the epic checkbox manually.
- The epic's `~estimate` should be the sum of its sub-tasks' estimates. Drift is harmless but suggests the split changed shape from what was planned.

### Planning gate (M4.30) ✅

Planning is a separate, explicit, **product-lead-owned** step that runs *before* the orchestrator can claim a task. The orchestrator never improvises a plan and never asks the operator to approve one — an unplanned task is simply not claimable.

- **`[ready]` marker.** A claimable unit (top-level task **or** sub-task) carries the literal token `[ready]` immediately after its checkbox: `- [ ] [ready] \`feat\` Export reports to CSV \`#42\` \`~4h\``. Readiness is a **per-unit** property — the **epic line is never marked `[ready]`** (it is a container; the orchestrator descends into sub-tasks). `[ready]` is independent of `[x]` (done), `[OVERSIZE]`, and `[BLOCKED]`; a `[ready]` task still has to pass the `blocked_by` filter before it is claimed.
- **`.plan/<id>.md` artifact.** Each `[ready]` unit has a committed plan at `.plan/<id-without-#>.md` (e.g. `.plan/42.md`, `.plan/42a.md`) holding: approach, affected areas, acceptance criteria, risks/open questions, and a decomposition note. The `.plan/` directory is **tracked** (the approved plan is spec + evidence). A `[ready]` marker without its `.plan/<id>.md` is an inconsistency — tooling surfaces it and treats the unit as not-ready.
- **The flow.** The product lead runs **`/plan-task <id>`**, which dispatches the `planner` agent (reads the task, scans the codebase, writes the draft plan; when the task is oversize-likely the planner invokes `task-decomposer` and writes one plan per sub-task). The product lead reviews the draft; on **explicit approval** the command commits the plan(s) and flips the unit(s) to `[ready]`. No approval → nothing is committed and nothing becomes `[ready]`.
- **Scope.** The gate governs the operator-facing P0/P1/P2 flow. Atelier's own dev roadmap (`## High / Medium / Low Priority`) does not use `[ready]`.

**Selection order (extended):**

The orchestrator selects work in this order:

1. Highest-priority section (P0 → P1 → P2).
2. Within a section, the first unchecked top-level item. If that item is an epic, descend into its sub-tasks.
3. Within an epic, the first unchecked sub-task with no open `blocked_by` (resolved against sibling sub-tasks first, then global tasks).
4. The candidate must carry `[ready]` with a committed `.plan/<id>.md` (Planning gate above). Unplanned items are skipped exactly like `blocked_by`-gated ones.
5. Sub-tasks marked `[OVERSIZE]` or `[BLOCKED]` are skipped (same as top-level tasks — see M7.1.F26 / M7.1.F27.1).

An epic with **all** sub-tasks `[x]` is fully complete; the epic line itself auto-flips to `[x]` and moves to `HISTORY.md` as a single closing entry referencing each sub-task's PR.

**Decomposition** (M4.24.b → M4.30): oversize-likely tasks are decomposed during **planning**, not during orchestration. The `planner` (invoked by `/plan-task`) evaluates the oversize-likely heuristics and, when they trip, runs the `task-decomposer` agent to rewrite the top-level task as an epic with sub-tasks in place — then plans each sub-task. The operator can pre-empt this by writing the epic structure manually, by running `/atelier:slice-task <id>` to pre-split, or disable the auto-pass via `<project>/.atelier.json`'s `taskDecomposer.enabled: false`. The orchestrator itself never decomposes (the old step-4 auto-trigger is removed). See M4.24.a (this section) for the *format*, M4.24.b for the *engine*, M4.30 for the planning gate that owns it.

---

## 6. Push / PR / Merge rules ✅

### Push
Push to `origin task/<id>-<slug>` when and only when:
1. Lint passes.
2. Type-check passes.
3. Unit + integration tests pass (a red test step may be waived only by the operator's signed baseline override, #744: jest/vitest only, never lint or typecheck; a `baseline-conflict` `override` in `decisions.jsonl` waives `/validate` only and never grants a commit; the commit needs the operator's main-session selector answer, and unattended runs hold).
4. Commit message ready (Conventional Commits style).

The per-commit `safe-commit` hook is the reflexive safety net behind these preconditions, not their definition. A project may scope that hook's `test` step to a `test:changed` script via `safeCommit.testScope: "changed"` in `.atelier.json` (#399): the deliberate gate (`safe-commit` skill, run by `pr-author` before the push and by `tester`) and CI still run the full suite, so precondition 3 is unchanged — only the per-`git commit` re-run is narrowed.

### PR
Open a PR (not draft) when:
1. All push preconditions are met, **and**
2. e2e (Playwright) passes with screenshots attached, **and**
3. Description auto-generated: roadmap reference, summary, validation checklist, screenshots.

### Merge — option B (auto-merge after agent review) with guardrails

Auto-merge when:
1. CI green, **and**
2. Independent `reviewer` agent (Opus, fresh context) approves per checklist. The approval is published as an `APPROVED` review by default, or as a head-sha-bound verdict review in opt-in `verdict` mode (COMMENTED, read by the gate through `atelier-review-verdict`) (#407, #465). Review depth follows the `atelier-pr-risk` class when `reviewRouting` is enabled on the base; a missing class or routing off means `medium`, and depth never changes any guardrail (see [agents/reviewer.md](agents/reviewer.md) § Review depth by risk class). When `autoMerge.designReview` (`off` default | `high` | `medium` | `always`, read from the base) says the class needs it, a second verdict is also required: the `design-reviewer` agent's head-sha-bound COMMENTED verdict, read through `atelier-review-verdict --design`, must be `approve` on the same sha as the correctness verdict. It only adds a hold; a size waiver or protected-paths approval never stands in for it. A classification failure holds, and with routing off every PR is `medium`, so `high` never requires it.

**Classifier-blocked reviewer approval (#38).** The Claude Code auto-mode classifier applies a `[Self-Approval]` veto to a reviewer sub-agent's `--approve` on a PR authored by the agent-controlled `pr-author` sub-agent — it fires regardless of the two distinct `gh` identities and regardless of whether the exact command matches the `templates/settings.template.json` allow-rule; it is a hard actor/session veto, not a missing-allow-rule gap. This applies to `approve` mode only (#407b): `reviewer` returns `classifier-blocked` and never re-posts the denied approval as a comment; `task-orchestrator` treats this as a terminal `held: reviewer approval blocked by auto-mode classifier — human merge required` state (never a `request-changes`, never retry-able) and `reviewDecision` correctly stays non-`APPROVED`, so guardrail #2 below withholds the merge for a human. Per-project `autoMerge.reviewerApprovalMode` (`"approve"` default | `"advisory"` | `"verdict"`) controls how the reviewer publishes: `approve` attempts `--approve` (required for repos whose branch protection requires an approving review), `verdict` (opt-in, only for repos with no required-approval rule that see repeated denials) posts a COMMENTED review (marker `<!-- atelier-reviewer-verdict/v1 -->`, `Decision: approve | request-changes` + `Head:` block) from the reviewer identity for both outcomes (never a real `--request-changes`, which GitHub keeps sticky), `advisory` is human-merge only. See `agents/reviewer.md` § Output, `agents/task-orchestrator.md` step 8, and `docs/troubleshooting.md`. The durable fix is harness-level second-actor support (an independent-identity notion the classifier can honor) — outside atelier's unilateral control.

**Held-escalation path (#403).** Any classifier denial of a review or merge dispatch (not only `[Self-Approval]`) ends as a structured `held` report carrying the PR, head sha and the denial tag verbatim. Authorization never travels between sessions or into sub-agent briefs (the classifier does not treat delegated or peer-session text as the user's own message), so no agent composes a phrase for the operator to paste elsewhere and none moves the denied review or merge to another lane. The plan session asks the operator once via `AskUserQuestion` and, only on the operator's own answer, acts solely by dispatching `task-orchestrator` (`/atelier:resume-task <id>`); it never commits, pushes, reviews or merges from its own top level. The same path covers a denied `task-orchestrator` or planner dispatch (#457): `held: orchestrator dispatch denied (<tag verbatim>) — <id>`, the operator asked once in the same session, the identical brief re-issued once only on their answer and never reworded; new briefs follow the Scope wording rule in `commands/next-task.md` §8, are dispatched inline (files as data only), carry no contract overrides (those live in the approved plan), and every denied dispatch is recorded locally by `atelier-dispatch-denial`. All guardrails in this section still apply. See `operator-rules.md` § "Multi-session setups (plan + worker sessions)".

The orchestrator waits (bounded) for CI to complete before invoking the merge gate, so a still-running CI at chain-end does not require a manual re-invoke. Pending CI (`IN_PROGRESS`/`QUEUED`) is waited on; failed CI (`FAILURE`/`CANCELLED`/`TIMED_OUT`/`STARTUP_FAILURE`) is terminal and stops the chain without merging (CI failure after a green reviewer pass requires the operator to push a fix and re-invoke). Wait budget defaults: `maxWaitSeconds: 900`, `pollIntervalSeconds: 15` — configurable per project via `ciWait` in `<project>/.atelier.json`. "CI green" is never satisfied by an empty `statusCheckRollup` on a repo with workflows or required status checks (or when that cannot be determined): the merge gate holds (`held: CI not reported yet`) until checks report. "Has CI" means a workflow actually runs on PRs into the PR's base, not merely that `.github/workflows` is non-empty (an unfiltered `push` trigger counts as covered): `atelier-ci-coverage <root> <base>` classifies the workflows on `origin/<base>` as `covered` / `uncovered` / `unknown` / `none` (fail closed: anything it cannot parse with certainty is `unknown`, treated as covered). When the rollup is empty, coverage is `uncovered` (workflows exist but none triggers on PRs into this base, e.g. `pull_request: branches: [main]` for a PR into `stage`) and no required checks exist, no CI will ever report, so guardrail 3 passes with an explicit report line instead of waiting forever (`autoMerge.uncoveredBaseCi: "hold"` turns that into the terminal `held: no CI runs on PRs to <base> — human merge required`); the orchestrator's wait and `/atelier:babysit-prs` use the same probe. See `agents/task-orchestrator.md` § Pre-merge CI wait.

**Never auto-merge** (falls back to human operator):
- Changes to `package.json` / `pnpm-lock.yaml`. A `package.json` diff that changes only the top-level `"version"` value needs no approval; any other key change, and any lockfile change, still does. …unless the operator posted a protected-paths approval (a review from a non-agent repo admin or maintainer, with the approval phrase and a reason, on the current head sha) or an answer to the protected-paths selector in the main session (a second source: bound to the head sha and the exact list of held paths; a new push or a changed list voids it; recorded by a capture hook, read by `atelier-size-waiver --kind protected-paths` with `source=selector`; opt-out via `autoMerge.protectedPathsSelector`, `all` default | `risk-only` | `off`, read only from the base). The approval affects only this guardrail. It never satisfies the size guardrail, and a size waiver never satisfies this one.
- Changes to `Dockerfile` / `docker-compose*`. …unless the operator posted a protected-paths approval (a review from a non-agent repo admin or maintainer, with the approval phrase and a reason, on the current head sha) or an answer to the protected-paths selector in the main session (a second source: bound to the head sha and the exact list of held paths; a new push or a changed list voids it; recorded by a capture hook, read by `atelier-size-waiver --kind protected-paths` with `source=selector`; opt-out via `autoMerge.protectedPathsSelector`, `all` default | `risk-only` | `off`, read only from the base). The approval affects only this guardrail. It never satisfies the size guardrail, and a size waiver never satisfies this one.
- Changes to `.github/workflows/**`. …unless the operator posted a protected-paths approval (a review from a non-agent repo admin or maintainer, with the approval phrase and a reason, on the current head sha) or an answer to the protected-paths selector in the main session (a second source: bound to the head sha and the exact list of held paths; a new push or a changed list voids it; recorded by a capture hook, read by `atelier-size-waiver --kind protected-paths` with `source=selector`; opt-out via `autoMerge.protectedPathsSelector`, `all` default | `risk-only` | `off`, read only from the base). The approval affects only this guardrail. It never satisfies the size guardrail, and a size waiver never satisfies this one.
- Paths `atelier-pr-risk` classes `high`, when `reviewRouting.enabled` is true in the base branch's `.atelier.json` (opt-in, off by default; never read from the PR head). …unless the operator posted a protected-paths approval (same phrases and head-sha binding, or the protected-paths selector answer; with `protectedPathsSelector` `risk-only` the selector is offered only when no static path is held). Risk routing only adds paths to this guardrail; it never relaxes one, and if the classification is unavailable the PR holds.
- PR exceeds the per-project size budget. Default: `>200 lines` **AND** `>10 files`, post-exemptions for tests / lockfiles / migrations (see `scripts/atelier-pr-size-check`). The AND-gate means either dimension alone (a tightly-scoped long diff, or a broad refactor that stays small) is fine; only PRs that breach both axes fall back to human review, unless the operator posted a size waiver (a review from a non-agent repo admin/maintainer, containing a waiver phrase and a reason, on the current head sha) or answered the size-waiver selector in the main session (a second source: bound to repo, PR, head sha and counted size; a new push or a larger size voids it; recorded by a capture hook, read by `atelier-size-waiver` with `source=selector`). The waiver affects only this guardrail and never satisfies protected paths; CI, review, forbidden paths, pending comments and request-changes are unchanged, and a size-check error is never waivable. Root `ROADMAP.md` / `IN_PROGRESS.md` / `HISTORY.md` are always exempt. A PR whose changes are all exempt is capped separately (`prSize.maxExemptOnlyLines`, default 400 lines) so exemptions cannot hide a huge change. Per-project override via `<project>/.atelier.json`'s `prSize.{maxLines,maxFiles,maxExemptOnlyLines,exempt}`; `exempt` entries extend the built-in defaults, never replace them. The check fails closed: an unreachable base/branch or a failed or truncated `gh` file list exits 2, never OK.
- A PR whose head is not in the same repository, or whose author is not the atelier author identity, falls back to a human (checked by `scripts/atelier-pr-origin`; an unreadable origin also holds).
- Human comments pending on PR.
- Reviewer marks `request-changes` with structural findings (scope alignment, oversize, missing dependency justification, or pending human comments) that the review-fix loop does not auto-fix, OR `reviewFix.enabled` is `false` in `<project>/.atelier.json`. When `reviewFix.enabled` is `true` (default), a `request-changes` verdict with **code-addressable** findings (correctness / test coverage / code quality / security) triggers a bounded automated fix→re-review loop (up to `reviewFix.maxCycles` cycles, default 2) before falling back to human; a converged `approve` re-enters the normal merge gate. See `agents/task-orchestrator.md` § Review-fix loop and `agents/pr-author.md` § Follow-up mode.

**Merge strategy:** squash.
**Post-merge:** delete remote branch, remove local worktree, mark roadmap item `[x]`.

**Unattended watcher:** `/atelier:babysit-prs` (§7) drives open `task/*` PRs that are not yet reviewed or merged — re-entering at the `reviewer → auto-merge` segment — without any manual re-invocation. Loop it with `/loop <interval> /atelier:babysit-prs`; it runs one idempotent pass per invocation and reports the per-PR verdict.

**Standalone (non-task) PR flows delegate the whole coordination to the orchestrator too**: no driving session runs both `gh pr create` (or `Task(pr-opener)`) and the `reviewer` / `auto-merge` dispatch for the same PR — see `agents/task-orchestrator.md` § Non-task PR coordination mode and `operator-rules.md` § "PR authoring is always sub-agent work".

---

## 7. Agents, skills, slash commands ✅

### Agents (with model assignment)

| Agent | Model | Purpose |
|---|---|---|
| `planner` | Opus | Produces the approved plan (`.plan/<id>.md`); decomposes oversize tasks via `task-decomposer`. Product-lead-invoked via `/plan-task` |
| `task-orchestrator` | Opus | Claims only `[ready]` tasks; routes them through specialists (never plans or decomposes) |
| `implementer` | Sonnet | Writes feature / fix code |
| `tester` | Sonnet | Writes and runs unit + integration tests |
| `e2e-runner` | Sonnet | Drives Playwright, captures screenshots |
| `pr-author` | Sonnet | Opens PR, writes description, posts status |
| `pr-opener` | Sonnet | Authoring primitive the orchestrator dispatches for non-task PRs (e.g. `/atelier:align`'s base PR) |
| `reviewer` | Opus | Independent review before merge; depth routed by PR risk class (stays on Opus) |
| `design-reviewer` | Opus | Parallel design/architecture review alongside `reviewer` when `autoMerge.designReview` requires it; posts a COMMENTED head-sha-bound design verdict |
| `unblocker` | Sonnet | Handles failure recovery + blocking issues |

**Invariant — file-producing agents hold `Write`.** `pr-author`, `reviewer`, `unblocker`, `pr-opener`, `e2e-runner` (plus `implementer` / `tester` / `docker-runner`) hold `Write`; the first five write only inside the task worktree, temporaries under `<worktree>/.task-log/tmp/`, and PR / review / issue bodies and commit messages go through `--body-file` / `git commit -F`, never heredocs.

**Invariant — PR authoring is always sub-agent work.** Two orthogonal axes gate
review: git identity (`gh/author` vs `gh/reviewer`, §6) and actor/session (the
auto-mode classifier blocks a `reviewer`/`auto-merge` dispatch as self-approval
when the *same session* pushed that PR, independent of which `gh` identity it
used). Delegating only the authoring is NOT sufficient: the classifier
attributes a sub-agent's push back to the orchestrating session the moment
that same session turns around and dispatches `reviewer` / `auto-merge`
itself (confirmed empirically by PR #293). So a driving session never
coordinates both authoring and review of the same PR — it delegates the
entire author→review→merge coordination one level down to
`task-orchestrator`, which dispatches the author (`pr-author` for
`task/<id>-<slug>` branches, `pr-opener` for non-task branches, via its
"non-task PR coordination mode") and `reviewer` as its own sub-agents. See
`operator-rules.md` § "PR authoring is always sub-agent work" for the full
rule (the former `/finish-task` "benign exception" was removed in #405a — see the orchestrate-only invariant below).

**Invariant — top-level sessions only orchestrate (#405a, amends the invariant above).** The boundary tightens from "never both author and review" to "never author at top level": no top-level session authors code, pushes a non-tag branch, opens/reviews/merges a PR, or dispatches `implementer`, `tester`, `e2e-runner`, `docker-runner`, `pr-author`, `pr-opener`, `reviewer` or `unblocker`; only `task-orchestrator` does. Two sanctioned carve-outs (the only ones): **R1** top-level commits whose staged set is only plan/tracking files (`.plan/**`, `ROADMAP.md`, `IN_PROGRESS.md`, `HISTORY.md`, the indexed tracking dir; gitignored/out-of-repo paths too) and **R2** `/release`'s semver tag push `origin v*`; prepare-only edits in a temporary worktree (`/resume-task`, `/align`) precede the hand-off. **Known gap (pre-enforcement):** `/release` step 6 still dispatches `implementer` from the top level for the version bump, which conflicts with this invariant; it is a documented, unsanctioned gap that must be rerouted through `task-orchestrator` (non-task PR coordination mode) before the #405b (#440) hook enforces it. `/finish-task`, `/resume-task` (blocked-resume docs PR) and `/align` (every policy) therefore delegate to `task-orchestrator` (`pr-author` for the `task/*` finish-task head, `pr-opener` in non-task coordination mode otherwise). The plan session's held-PR escalation (#403) acts through `task-orchestrator` too (`/resume-task` pr-open for `task/*` PRs; `mode: non-task-pr` + `pr_number` open-PR re-entry for any other branch), never by reviewing and merging from its own turn. Identical in every project; no per-project config. The categorical `PreToolUse` hook lands in #405b (#440).

The invariant binds **every top-level session**, including worker sessions in a
multi-session setup (#403): a worker enters tasks only through
`/atelier:next-task` / `/atelier:resume-task` and never both writes and
reviews/merges the same PR from its own top level. A handoff between sessions
carries facts (task id, PR, head sha), never authority.

**Even with correct delegation, the classifier can still veto the reviewer's
approval (#38).** Delegating authoring and review to separate sub-agents
satisfies the actor/session rule above, but the classifier's `[Self-Approval]`
veto is broader: it can still refuse a reviewer sub-agent's `--approve` on a
PR authored by the agent-controlled `pr-author` sub-agent, purely because both
are agent-controlled — independent of the delegation depth. The denial rate is
harness-version dependent (a 2026-09/10 transcript scan: reviewer-identity
`--approve` 0 denials in ~220 calls on 2.1.272–2.1.295, 5/40 on 2.1.296;
non-approve reviewer writes 0/207). Since #407b the opt-in `verdict` mode
publishes a COMMENTED, head-sha-bound review instead of `--approve`, so the
gate does not depend on an approval in that mode. In `approve` mode `reviewer` returns
`classifier-blocked` and `task-orchestrator` surfaces a terminal held state
(§6 above) rather than treating it as a bug in the delegation chain; the denied
approval is never re-posted as a comment.

Decision (#465/#464): `approve` is again the default, while the explicit opt-in is `verdict`. Denials are rare (0–3%), dispatch denials are unchanged under `verdict`, and `verdict` cannot satisfy required-approval branch protection (it holds every PR on such a base).

### Skills (global)

Auto-discovered by Claude Code from the plugin's `./skills/` directory (no explicit manifest entries needed).

- `task-discovery` — parse `ROADMAP.md`, pick next task.
- `git-wt` — worktree per task. **Sourced externally** from [AkaLab-Tech/git-wt](https://github.com/AkaLab-Tech/git-wt); installed in Phase C step 6. Not maintained in this repo.
- `pr-flow` — branch → commit → push → PR.
- `visual-validation` — Playwright screenshots.
- `safe-commit` — lint + typecheck + tests before commit.
- `safe-install` — audit + `pnpm view` before `pnpm add`.

### MCP servers ✅

Declared in `.mcp.json` at the plugin root and auto-loaded when atelier is active. Connections are stdio (lazy: the server process spawns on first tool call, not at session start).

**Namespace convention.** Claude Code namespaces MCP servers loaded via a plugin's `.mcp.json` as `plugin_<pluginname>_<servername>` to avoid collisions with project-level `.mcp.json` servers of the same name. So a server declared as `playwright` in `atelier`'s plugin `.mcp.json` exposes its tools as `mcp__plugin_atelier_playwright__<tool>` (not `mcp__playwright__<tool>`). `settings.template.json` allow/deny entries and agent `tools:` frontmatter must use the prefixed name.

- `playwright` — official `@playwright/mcp` server, started via `npx -y @playwright/mcp@latest`. Provides a controllable browser as an agent tool (`mcp__plugin_atelier_playwright__*`) so `implementer` can validate UI work as it builds and `reviewer` can independently exercise the flow during PR review. Distinct from M3.1's `visual-validation` skill, which drives the project's own `@playwright/test` suite for the PR gate (§6).

  **Scope by agent.** `mcp__plugin_atelier_playwright__*` is in the allow list of `settings.template.json`; only `implementer` and `reviewer` list `mcp__plugin_atelier_playwright` in their agent `tools:` frontmatter, so no other agent can invoke it.

  **First-call cost.** `@playwright/mcp` uses the operator's system Chrome by default — no full browser-bundle download. First call materializes only a profile directory: ~9 MB on macOS at `~/Library/Caches/ms-playwright/mcp-chrome-<hash>/`, equivalent on Linux at `~/.cache/ms-playwright/mcp-chrome-<hash>/`. Distinct from M3.1's `visual-validation` skill which runs `pnpm exec playwright install` and downloads the full ~250 MB chromium/firefox/webkit bundles.

  **Chrome-missing failure mode.** If the operator has no system Chrome installed, the first tool call returns a structured MCP error: `Error: Browser "chrome" is not installed. Run \`npx @playwright/mcp install-browser chrome\` to install`. Recoverable in one command (Playwright's channel install supports `chrome` since v1.30 — on macOS it triggers the Chrome installer, on Linux it goes through apt/yum). On macOS Chrome is near-universal so this is rare; on Linux dev workstations it may not be present. The error is actionable enough that an `implementer` subagent reading the structured response can surface it to the operator with the install command. Pre-flighted by `/doctor` check 4.f, which detects Chrome on macOS via `/Applications/Google Chrome.app` and on Linux via `command -v google-chrome[-stable]` — surfaces the install command before the operator hits the error in a real task.

  **Hard deny: `mcp__plugin_atelier_playwright__browser_run_code_unsafe`.** The MCP server exposes 23 tools; 22 are sandboxed to the browser (navigate, click, snapshot, evaluate-in-page, etc.). The 23rd — `browser_run_code_unsafe` — is documented by the server itself as "Run a Playwright code snippet. Unsafe: executes arbitrary JavaScript in the Playwright server process and is RCE-equivalent." That executes against the operator's host as the operator's user, breaking the read-only contract of `reviewer` and giving `implementer` an unbounded escape hatch. `settings.template.json` denies this single tool by name; the other 22 stay covered by the wildcard.

### Slash commands (global)

- `/plan-task <id>` — product-lead planning gate: dispatch the `planner`, review the draft, and on approval commit `.plan/<id>.md` + mark the task `[ready]` (§5 Planning gate). A task is only claimable once planned.
- `/next-task` — full pickup-to-PR flow (claims only `[ready]` tasks). When nothing is claimable it surfaces a ranked shortlist of plan candidates (via `task-discovery`'s `plan_candidates`, capped at 5, `P0 > P1 > P2` then no-open-`blocked_by`-first) instead of a bare error, and in interactive mode can dispatch `/plan-task <id>` on the top candidate — planning approval itself still happens inside `/plan-task`. Headless runs print the shortlist only.
- `/resume-task <id>` — continue after interruption.
- `/abandon-task <id> [--yes|-y]` — stop and discard an in-flight task: close its open PR without merging, remove the worktree and branch, move tracking to a terminal state. The inverse of `/next-task`'s claim; preserves the approved plan and task for re-claiming — not a permanent kill.
- `/finish-task` — finalize PR.
- `/status` — what's in progress, blocked, awaiting review.
- `/setup-project <path>` — initialize a new project with `.claude/settings.json`, `ROADMAP.md`, `.npmrc` (pnpm guardrails — see §4; only once the project has a `package.json`), `.gitignore` entries. The tracking files (`ROADMAP.md` / `IN_PROGRESS.md` / `HISTORY.md`) are created only for the `files` backend — an existing `.roadmap.json` naming another backend skips them (#466). **Idempotent**: writes `~/.claude/.atelier-config.json` with `setupCompleted` (ISO timestamp) + `setupVersion`. Re-running on a configured project skips the wizard and offers a "reconfigure" flow instead. Pattern borrowed from [`omc-setup`](https://github.com/Yeachan-Heo/oh-my-claudecode/blob/main/skills/omc-setup/SKILL.md).
- `/doctor` — health check. Verifies: update status for the three artefacts the operator depends on — `atelier` and `claude-roadmap-tools` via local `plugin.json:version` vs latest release/tag (both live in the shared `akalab-tech` marketplace, so a single `/plugin marketplace update akalab-tech` followed by `/plugin update <name>@akalab-tech` refreshes whichever is stale), and `git-wt` via locally installed SHA (recorded by `install.sh` Phase C.1) vs `gh api repos/AkaLab-Tech/git-wt/commits/main` (re-run external `install.sh --skill-for=claude` to apply, since `git-wt` is **not** a native plugin); no legacy hooks leaking into `~/.claude/settings.json`; `git-wt` binary present; `fnm` hook active in shellrc; current project's `.npmrc` guardrails in place; per-project `.atelier-config.json` consistency; project registry integrity (offline: registered paths missing on disk, and one git remote registered at 2+ paths, naming the older-tip path as likely stale with the manual fix `atelier-remove-project <path> --unregister-only`, #466). When an update is available, `/doctor` prints the exact command for the operator to apply it — it does **not** apply updates automatically. Borrowed from [`omc-doctor`](https://github.com/Yeachan-Heo/oh-my-claudecode/tree/main/skills/omc-doctor).
- `/babysit-prs [--workspace] [--yes|-y]` — unattended watcher: one idempotent pass over every open `task/*` PR — triage each against the `auto-merge` six guardrails (read-only), drive eligible PRs to merge via `task-orchestrator` `pr-open` dispatch, report per-PR status (`merged` / `waiting (CI)` / `needs fix` / `held — <reason>` / `skipped`). Designed to be looped: `/loop 10m /atelier:babysit-prs`. Composes with the CI-wait (#23) and review-fix (#24) features when present; degrades gracefully without them. See `commands/babysit-prs.md`.

---

## 8. Failure recovery ✅

**Per-attempt logging:** each attempt writes to `<worktree>/.task-log/<timestamp>-<attempt>.md` with:
- Initial hypothesis.
- Actions taken.
- Final error.
- Reasoning on what went wrong.

**Retry logic:**
1. Attempts 1–3: retry, feeding prior logs as context.
2. If 3 attempts fail → **reset**: wipe worktree, start over from a clean state (still feeding logs).
3. Attempts 4–6 (post-reset): retry.
4. If 6 total attempts fail → **hard stop**: open a `blocked` issue on GitHub with all logs, notify operator, move to next task.

On successful merge, logs are attached to the PR as an artifact.

✂️ **Budget exemption — CPU capacity (#524).** Removed by #584: with no machine-wide CPU limit there is no CPU capacity block on commit, so the `capacity-held` / `held: CPU capacity unavailable …` state, `safeCommit.capacityRequeues` and `safeCommit.slotMaxWait` no longer exist.

✅ **No machine-wide CPU limit (#584, operator decision 2026-10-23).** Commits, suites, builds and e2e runs start as soon as they are requested: nothing queues for, waits on or measures a CPU slot or load. `atelier-cpu-slot <cmd>` remains only as a pass-through for compatibility and no agent, skill or command wraps work in it.

**Review-fix loop:** when `reviewer` returns `request-changes` with code-addressable findings and `reviewFix.enabled` is `true` in `<project>/.atelier.json` (default), the orchestrator automatically re-dispatches `implementer` (and `tester` when coverage is implicated) for up to `reviewFix.maxCycles` fix→re-review cycles (default 2, configurable per project). Each fix attempt is logged through the same `.task-log/` mechanism above — the 6-attempt ceiling is **shared** across the inner implementer↔`/validate` loop and review-fix cycles, so the loop cannot spin past the §8 budget regardless of which cap is hit first. On exhaustion (no convergence to `approve` within the cycle bound or the attempt budget), the orchestrator surfaces accumulated findings and `.task-log/` paths and leaves the PR open for the operator. See `agents/task-orchestrator.md` § Review-fix loop.

**Pre-review scope check (#452):** after every `implementer` return (before `/validate`) and before every authoring dispatch, the orchestrator runs the read-only `atelier-diff-scope-check`, which compares the tree against the merge base and fails on removed Markdown headings, removed files, or deletion-heavy hunks the approved plan does not name. A failure is an ordinary implementer attempt failure: it goes through `retry-with-logs` and uses exactly one of the 6 attempts. It is not a review-fix cycle and adds no budget of its own; both budgets stay fixed. Helper errors fail closed.

---

## 9. Update flow (`atelier-update`) ✅

Implemented as `scripts/atelier-update` and the `/atelier:update` slash command (M6.1.a + M6.1.b, shipped v0.6.x). Originally named `update.sh` in this section — renamed to `atelier-update` so it matches the rest of the `atelier-*` helper family.

1. `git pull` inside the `atelier` repo (default `~/atelier`, overridable via `ATELIER_HOME`).
2. Detect changed files since the last pull (`git diff --name-only <prev-head> HEAD`).
3. Apply only the deltas: re-instantiate any changed templates under `$ATELIER_CONFIG_DIR/templates/`, refresh the `~/.local/bin/atelier-*` symlinks if a new helper was added, refresh `$ATELIER_CONFIG_DIR/atelier-help.txt` (M7.1.F34), then `CLAUDE_CONFIG_DIR="$ATELIER_CONFIG_DIR" claude plugin update atelier@akalab-tech` to pick up the new plugin version.
4. **If `settings.template.json` changed**, surface a detailed permission diff via `scripts/atelier-permission-diff` (M6.1.b) — added/removed permissions, plus a human-readable description column (the description table is hardcoded in the script):

```
⚠️  The update changes the agent's permissions

NEW permissions (the agent will now do this without asking you):
  + Bash(pnpm audit:*)       → audit vulnerabilities
  + Edit(docker-compose.yml) → modify container config

REMOVED permissions (the agent can no longer do this):
  - Bash(gh api -X POST*)    → explicit REST mutations blocked

Impact on your day-to-day:
  - Docker-related tasks now progress without asking (previously asked).
  - If a task needs to explicitly POST/PATCH/PUT/DELETE via the GitHub API,
    it will get blocked and ask you.

Apply? [y/N]
  · If you are NOT 100% sure, answer N and talk to the Product Owner.
```

**Decision (#486): open sessions pick up an update without a restart.** After an update, the operator types the built-in `/reload-plugins` (`--force` when it warns), then `/atelier:refresh`: the reload swaps skills / commands / agents / hooks, and `/atelier:refresh` compares the loaded, installed and helper versions and re-injects `operator-rules.md` and the SessionStart context (chat language, orient, notification reconcile), which a reload does not replace. A `UserPromptSubmit` hook (`hooks/version-drift-nudge.sh`) nudges once per (session, installed version) when the loaded plugin version differs from `installed_plugins.json`; it uses jq and local files only and fails open. A restart stays necessary only for plugin monitors, plugin MCP changes in non-interactive sessions, settings keys read at session start, and a new Claude Code binary. Whether a reload re-runs SessionStart hooks and whether the model can type `/reload-plugins` itself are not verified (assumed no for both); see `docs/research/session-reload.md`.

---

## 10. Secrets handling ✅

- Project secrets live in `.env` files **inside each project** (never committed).
- `install.sh` adds `.env*` to git's global excludes.
- `PreToolUse` hook blocks any `git add` / `git commit` that touches `.env*`, even if `.gitignore` is missing. Committed templates (`*.example`, `*.sample`, `*.template`, `*.dist`, list shared in `hooks/lib/env-names.sh`) are exempt when their content is placeholder-only, and staged deletions of env files are never blocked, including `--pathspec-from-file` (file entries are checked; stdin or an unreadable file fails closed against every dirty env file).
- Revisit if more complex secret management is needed (1Password CLI, keychain, etc.).

---

## 11. Out of scope (v1) and deferred to v2

### Out of scope (v1)

- **Atomic** multi-repo changes — a single task/PR that spans more than one repo. atelier never produces a cross-repo atomic PR; every task is one worktree of one repo and one PR. (Note: *grouping* several single-repo projects into a **workspace**, with *sequenced* cross-repo dependencies, is now **in scope** — see §15. An "epic across repos" is expressed as ordinary single-repo tasks chained by `blocked_by:<token>#id`, never as one atomic unit.)
- Deployment / release management **in atelier core**. (Deploy/manage capabilities are delivered as *separate, optional* plugins that atelier only offers to install and configure via opt-in `install.sh` prompts + `/atelier:setup-*`; atelier core itself performs no deployment. Shipped: [`coolify-integration`](https://github.com/AkaLab-Tech/coolify-integration) (Coolify VPS, M4.22/M4.23), [`vercel-integration`](https://github.com/AkaLab-Tech/vercel-integration) (Vercel, M4.27), [`neon-integration`](https://github.com/AkaLab-Tech/neon-integration) (Neon Postgres, M4.28). **Not the same thing as versioning atelier-managed repos themselves** — cutting a `vX.Y.Z` SemVer release per §14 is in scope and is now a first-class command, `/atelier:release` (§14.9); "release management" here means *shipping application deployments*, which stays out of atelier core.)
- Cost monitoring / per-task budget caps.
- Visual regression (baseline diff) — v2. v1 uses raw screenshots.
- Bidirectional ROADMAP ↔ GitHub Issues sync.

### Deferred to v2 — borrowed patterns from OMC

Concrete ideas to revisit once v1 is stable. All sourced from [oh-my-claudecode](https://github.com/Yeachan-Heo/oh-my-claudecode).

| # | Idea | OMC reference | Value for atelier |
|---|---|---|---|
| v2.1 | **Skill auto-injector hook** (`UserPromptSubmit`) that picks skills by context signals so agents load only what they need | [`scripts/skill-injector.mjs`](https://github.com/Yeachan-Heo/oh-my-claudecode/blob/main/scripts/skill-injector.mjs) | Smaller context per turn, lower cost |
| v2.2 | **Router skill with subcommands** (`/atelier setup\|doctor\|update\|reconfigure`) | [`skills/oh-my-claudecode`](https://github.com/Yeachan-Heo/oh-my-claudecode/tree/main/skills/oh-my-claudecode) | Single entry point, less command clutter |
| v2.3 | **Layer 3 of the permission model** — LLM-backed semantic judgment for commands the static matrix (§3) and M2.4 pattern hooks do not enumerate (shell composition, context-dependent destinations, novel binaries). **Decided in [docs/research/permission-layer-3.md](docs/research/permission-layer-3.md) (M2.6 spike 2026-05-29 + M2.7 empirical validation 2026-05-29): Option C — adopt Claude Code's native `auto` permission mode as the primary layer 3. The M2.6 conditional is resolved: OQ-A/B/C all favorable on Claude Code v2.1.156.** Adoption work tracked as M2.8 (ROADMAP, Phase 4 — High Priority). The custom `PreToolUse` Haiku hook (originally option B / the OMC reference) stays as a targeted second layer above auto-mode for the high-risk surface (anything touching `pnpm-lock.yaml`, deploy paths, never-auto-merge files), tracked separately as M2.9 (after M2.8 lands). Option C **complements** layers 1+2, does not replace them — Anthropic's auto-mode reports ~17% false negatives on overeager actions (concentrated in Tier-2 file edits and ambiguous-consent Bash, both of which atelier already scopes via `additionalDirectories` + deny list), so the static layer carries primary responsibility. | [`scripts/permission-handler.mjs`](https://github.com/Yeachan-Heo/oh-my-claudecode/blob/main/scripts/permission-handler.mjs) (option B reference, deferred to M2.9) · [Claude Code auto-mode docs](https://code.claude.com/docs/en/permission-modes) (option A, adopted in M2.8) | Catches semantic-intent attacks that pattern-based layers miss, without sacrificing the auditable allow/deny matrix |
| v2.4 | **Project-memory hooks** (`SessionStart` + `PostToolUse`) that auto-detect project state and persist learnings per project | [`scripts/project-memory-session.mjs`](https://github.com/Yeachan-Heo/oh-my-claudecode/blob/main/scripts/project-memory-session.mjs) + [`scripts/project-memory-posttool.mjs`](https://github.com/Yeachan-Heo/oh-my-claudecode/blob/main/scripts/project-memory-posttool.mjs) | Replaces manual registry writes with automatic observation |
| v2.5 | **`/learner` + `/skillify`** — extract reusable patterns from successful tasks into new skills | [`skills/learner`](https://github.com/Yeachan-Heo/oh-my-claudecode/tree/main/skills) family | The reviewer loop becomes a learning loop. The review-lesson part was pulled forward by #846 (#853–#855, see §17); `/skillify` stays deferred |
| v2.6 | **Node.js hook dispatcher** (`scripts/run.cjs`): all hooks call a wrapper that handles timeouts, fail-open, Node binary resolution, Windows compatibility | [`scripts/run.cjs`](https://github.com/Yeachan-Heo/oh-my-claudecode/blob/main/scripts/run.cjs) | Robustness + portability; required if we add the v2 hooks above |

---

## 12. Implementation plan

Phases are sequential. Each phase ends with a verifiable milestone.

### Phase 1 — Foundation
**Deliverables:**
- M1.1 Repo skeleton: `.claude-plugin/`, `agents/`, `skills/`, `commands/`, `hooks/`, `templates/`, `scripts/`.
- M1.2 Plugin manifest: `.claude-plugin/plugin.json` (name `atelier`, version, description, author). The marketplace catalog (`marketplace.json`, name `akalab-tech`) initially shipped here too but was subsequently extracted to the dedicated [AkaLab-Tech/claude-plugins](https://github.com/AkaLab-Tech/claude-plugins) repo so a single marketplace can list every AkaLab-Tech plugin (see ROADMAP.md M1.6 architecture refinement). The `skills/` directory at the plugin root is auto-discovered by Claude Code, so the `skills` field is intentionally omitted. Validate the plugin loads in a clean Claude Code install via `/plugin marketplace add AkaLab-Tech/claude-plugins` → `/plugin install atelier@akalab-tech`.
- M1.3 `install.sh` doing **only** Phase A (deps) + Phase B (auth) + Phase C.1 (host-OS: git-wt, `.env*` excludes, git identity, shell hooks) + Phase C.2 (drive Claude Code to install the plugin, or print the paste-in commands). Note: per-project `.npmrc` guardrails are written by `/setup-project` (M2.3), not by `install.sh`.
- M1.4 `settings.template.json` with the full allow/deny/ask matrix from §3 (stays as a template; per-task instantiation is a Phase 2 skill).
- M1.5 Global operator `CLAUDE.md` at repo root with the rules agents must follow (dep install §4, push/PR/merge §6).

**Done when:** a fresh Mac runs `install.sh`, logs into both services, finishes with the `atelier` plugin installed and verifiable via `/doctor` showing all ✅.

### Phase 2 — Single-project workflow
**Deliverables:**
- M2.1 Agents: `task-orchestrator`, `implementer`, `tester`, `pr-author`.
- M2.2 Skills: `task-discovery` (parses ROADMAP §5), `pr-flow`, `safe-commit`, `safe-install`. (`git-wt` skill ships from the external package.)
- M2.3 Slash commands: `/next-task`, `/status`, `/finish-task`, `/setup-project` (idempotent via `.atelier-config.json`; writes the project's `.npmrc` guardrails per §4), `/doctor`.
- M2.4 Hooks: `block-env-commit`, `safe-commit` (lint+test pre-commit).

**Done when:** in a toy repo with 3 tasks in ROADMAP.md, `task` picks the first one, implements it, opens a PR, and reports back — without any operator intervention after the initial `task`.

### Phase 3 — Validation + review
**Deliverables:**
- M3.1 `e2e-runner` agent + `visual-validation` skill.
- M3.2 `reviewer` agent (Opus) with explicit checklist.
- M3.3 Auto-merge logic with all guardrails from §6.
- M3.4 Playwright MCP server registered via plugin `.mcp.json` (`@playwright/mcp@latest` via `npx -y`); `mcp__plugin_atelier_playwright__*` allowed in `settings.template.json`; `implementer` and `reviewer` list `mcp__plugin_atelier_playwright` in their tools. Gives those two agents a controllable browser for live visual validation, separate from the PR-gate suite driven by M3.1's `visual-validation` skill.

**Done when:** the toy-repo flow ends with a merged PR (squash), closed roadmap item, deleted branch, cleaned worktree.

### Phase 4 — Robustness
**Deliverables:**
- M4.1 Retry logic with log persistence (§8).
- M4.2 `unblocker` agent: hard stop + blocking issue creation.
- M4.3 Resume flow: `/resume-task` continues after interruption.

**Done when:** injecting a failing test into the toy repo causes 3 retries, then a reset, then 3 more retries, then a clean blocking issue + operator notification.

### Phase 5 — Multi-project
**Deliverables:**
- M5.0 Config root isolation: atelier lives under `$ATELIER_CONFIG_DIR` (default `~/.claude-work/`), separate from the operator's personal Claude.
- M5.0.1 `gh` auth isolation: two atelier-isolated `gh` identities at `$ATELIER_CONFIG_DIR/gh/author/` (used by every operational agent) and `$ATELIER_CONFIG_DIR/gh/reviewer/` (used only by the `reviewer` agent). The two must be different GitHub users: the reviewer identity is the provenance anchor for the verdict (the gate accepts a verdict only from the reviewer login, never the PR author), and in `approve` mode `gh pr review --approve` lands as a real approval, fixing Finding #11.
- M5.0.2 Preflight collision check + dynamic `ATELIER_CONFIG_DIR` so the operator can choose a different path when the default already has unrelated content.
- M5.0.3 `atelier-uninstall` with chat-session preservation (default) + `--purge` opt-in.
- M5.1 Project registry at `$ATELIER_CONFIG_DIR/projects.json`.
- M5.2 `/setup-project` bootstraps a new project end-to-end: `.claude/settings.json`, `ROADMAP.md`, `.claude/CLAUDE.md`, `.npmrc` (pnpm guardrails), `.gitignore`, and registry entry.
- M5.3 `task` alias resolves current project from cwd (fallback to menu if not inside one).

**Done when:** two toy projects coexist, `task` in each picks from its own ROADMAP.md, agents don't cross-pollinate.

### Phase 6 — Update + documentation
**Deliverables:**
- M6.1 `atelier-update` with incremental diff + permissions-prompt UX (§9). ✅ Shipped as `scripts/atelier-update` (M6.1.a) + `scripts/atelier-permission-diff` (M6.1.b) + `/atelier:update` slash wrapper.
- M6.2 Operator guide (Jr-friendly). ✅ [docs/operator-guide.md](docs/operator-guide.md).
- M6.3 Product owner guide (how to write ROADMAP.md).
- M6.4 Troubleshooting doc. ✅ [docs/troubleshooting.md](docs/troubleshooting.md).

**Done when:** a Jr following only the operator guide can clone, install, and run a full task cycle on a pre-configured project.

### Phase 7 — End-to-end validation
**Deliverables:**
- M7.1 Dogfood on a real (non-toy) project. **In progress** — see [docs/dogfood-guide.md](docs/dogfood-guide.md) and the M7.1.F* finding stream in [HISTORY.md](HISTORY.md) (F1–F35 closed across v0.4.x → v0.7.x).
- M7.2 Iterate on the network allowlist based on actual usage.
- M7.3 Measure: % of tasks reaching merged state without intervention. ✅ Shipped as `scripts/atelier-measure-merge-rate` + [docs/measurements/autonomous-merge-rate.md](docs/measurements/autonomous-merge-rate.md).

**Done when:** ≥ 80% of a sample of 10 real tasks complete to a merged PR autonomously.

---

## 13. Next step

Start **Phase 1**. First piece: repo skeleton + `install.sh` Phase A (dependencies).

---

## 14. Release policy ✅

Captured 2026-05-23 as the outcome of M5.0.4. Authoritative for atelier, `claude-roadmap-tools`, and `git-wt` (all three repos under `AkaLab-Tech`).

### 14.1 Release trigger ✅

**Per-PR merge to main.** Each PR that lands on `main` produces exactly one release. The PR itself **must** include the appropriate bump of `plugin.json:version` (or the equivalent version reference for `git-wt`) coherent with the change it ships, per the SemVer mapping in §14.2. Releases are tagged + cut as part of the same PR's effects — manually for now (M5.0.5 may automate later via a GH Actions workflow on merge).

**Why per-PR and not per-milestone**: per-milestone reads cleaner but requires defining "milestone-closing PR" precisely (the close commit is usually `chore(history): close MX.X`, separate from the feat commit). Per-PR is mechanical and unambiguous: every merged commit on main has a corresponding release. Operators always see the version that matches what's actually deployed, with no gap between "feature shipped" and "release cut".

**Tradeoff accepted**: docs-only / chore PRs (`docs(roadmap): ...`, `chore(history): backfill ...`) produce patch releases that are mostly noise. Mitigation: skip releasing when the PR's diff is purely `ROADMAP.md` / `IN_PROGRESS.md` / `HISTORY.md` whitespace-or-link edits (no functional change). This is judgment-call territory; default to release when in doubt.

### 14.2 SemVer mapping ✅

- **`patch`** (`0.1.x`) — docs / chore / bug fix that does **not** change agent prompts, slash commands, hooks, MCP servers, or the permission model (`templates/settings.template.json`).
- **`minor`** (`0.x.0`) — new agent / skill / slash command / hook / MCP server, OR material change to an existing agent's prompt or capabilities, OR new fields/entries in `templates/settings.template.json` that are additive only.
- **`major`** (`x.0.0`) — breaking change. Specifically: reshape or shrink of the permission model (`templates/settings.template.json` deny list expansion that breaks existing workflows, `additionalDirectories` layout change), modification to the agent dispatch contract (how `task-orchestrator` invokes specialists), or anything that requires the operator to re-run `/setup-project` against already-bootstrapped projects to pick up the change.

**First major bump (`1.0.0`) is reserved for "production-ready" — separate discussion when atelier reaches that bar.** Pre-1.0, breaking changes still bump major (e.g. `0.5.0` → `1.0.0` is valid pre-production), but the canonical `1.0.0` carries production-ready semantics: stable UX, complete docs, observed operator usage across multiple real projects.

### 14.3 Tag format ✅

**`v`-prefixed** (e.g. `v0.1.0`, `v0.2.0`, `v1.0.0`). The initial three releases (`atelier`, `claude-roadmap-tools`, `git-wt`) use this format; staying consistent costs nothing and `commands/doctor.md` strips the leading `v` before comparing against `plugin.json:version`, so both formats compare equal in the drift check.

### 14.4 Release notes ✅

**PR-body-driven.** The body of the PR that ships the release is the source of truth for release notes. When cutting the release manually (e.g. `gh release create v0.X.Y --notes "..."`), copy the PR body's `## Summary` + `## Delivered` + `## Decisions captured` sections into the release notes. Operator-readable directly; zero additional drafting work per release.

For docs-only / chore PRs that still warrant a release (per §14.1), a one-line release note is sufficient: *"Tracking / housekeeping commit; no functional change since `<previous-tag>`."*

### 14.5 Cross-plugin synchronization ✅

**Independent.** `atelier` and `claude-roadmap-tools` are separate repos in the same marketplace, with no shared code today. Each plugin has its own `plugin.json:version` and its own release cadence — bumped only when *its own* repo lands a PR. `/atelier:doctor` reports two numbers, one per plugin.

**Why independent rather than lockstep**: lockstep would force a re-release of `claude-roadmap-tools` every time `atelier` lands a PR (and vice versa), even with zero code change in the unaffected repo. That distorts the version number — `claude-roadmap-tools` would jump from `0.1.0` to `0.5.0` reflecting `atelier`'s activity, not its own. Independent versioning is the truth.

### 14.6 `marketplace.json` and versions ✅

**Pinned per release (`ref: vX.Y.Z` + `sha`), written by `/atelier:release` step 8b.** The `marketplace.json` entry at `AkaLab-Tech/claude-plugins` for `atelier` is a `source` object carrying `ref` (the `v`-prefixed tag) and `sha` (the peeled tag commit); `atelier-release pin-marketplace` rewrites only that plugin's `source`, and the pin lands through a `chore/pin-<plugin>-v<ver>` PR on the non-task-pr chain after the tag push. `atelier-update` (managed mode) refuses to swap the runtime when the cache's `gitCommitSha` is not the peeled `v<ver>` tag (warns and continues only when the tag cannot be verified: offline, rate limit, no `gitCommitSha`); `/doctor` reports a mismatch as FAIL ("unreleased code under a release number") and whether the catalog entry is tag-pinned.

**Decision log (2026-10-22, #548):** reverses the earlier "no pinning, resolves to `main` HEAD" decision — it let a cache stamped `0.52.0` hold unreleased code (`abe8136`). Reversal signed off by the operator. Pinning other plugins and a stop-gap pin for the current release are separate tasks.

**Decision log (2026-10-23, #575):** the pin is prepared by an `implementer` sub-agent (uncommitted), authored by `pr-opener`, reviewed by `reviewer` and merged by `task-orchestrator` via `auto-merge`, mirroring release steps 6-7; the command's own turn no longer runs `pin-marketplace` (the earlier top-level run had the pin PR's merge denied `[Self-Approval]`). A classifier-denied merge is a held terminal state, with no retry and no alternative merge.

### 14.7 `git-wt` versioning ✅

**Same rules as atelier**: SemVer per §14.2, `v`-prefixed tags per §14.3, per-PR releases per §14.1, PR-body-driven notes per §14.4. Cadence is whatever PR activity `git-wt` sees — currently low (the binary is small and stable), so most months will see no `git-wt` release at all, and `/doctor` reports `up to date` against the existing `v0.1.0` tag indefinitely.

**`install.sh` continues to clone `main` HEAD shallow** (§14.6 pins atelier per release; pinning `git-wt` is a follow-up, out of scope of #548). The recorded SHA at `~/.local/state/atelier/git-wt.sha` is whatever `main` HEAD was at install time; `/doctor` drift detection works against this.

### 14.8 Out of scope (future milestones)

The following are recognized as logical follow-ups to the policy in §14, but are not part of M5.0.4. Each becomes its own milestone when picked up:

- **Automation (M5.0.5 — to be captured separately)**: GH Actions workflow on merge to `main` that (a) verifies `plugin.json:version` was bumped in the PR per §14.2's criteria, (b) creates the tag + release with notes from the PR body. Replaces the manual `gh release create` step.
- **Pre-merge CI bump gate**: refuse merge of a PR that meets bump criteria in §14.2 but did not bump `plugin.json:version`. Defensive, prevents version drift between code state and release state.
- **Pre-1.0 → 1.0 transition checklist**: criteria for cutting the first `1.0.0` (production-ready). Not a versioning rule — a release-management ritual.

### 14.9 `/atelier:release` command ✅

Captured 2026-07-03 (#43). Ships a first-class `/atelier:release [<version>|major|minor|patch] [--project <path>] [--all] [--yes|-y]` slash command that cuts the §14.1 per-PR release through the **existing independent chain** — it does not introduce a new merge path or a GH Actions workflow (that remains the separate, still-deferred M5.0.5 idea in §14.8).

- **Resolution is a pure helper.** `scripts/atelier-release resolve --project <path>` reads `.claude-plugin/plugin.json:version` (current) plus Conventional-Commit prefixes on `origin/main` since the last `vX.Y.Z` tag, and infers the §14.2 bump (`feat` → minor; `fix`/`chore` → patch; `!` after the type or `BREAKING CHANGE` in a body → major). An explicit `<version>`/`major`/`minor`/`patch` argument overrides inference. It refuses (non-zero exit) on a dirty or behind-`origin/main` project, or when the resolved version does not advance past current; it no-ops (exit 0, no chain) when there are zero unreleased commits.
- **The command never authors the bump PR from its own turn.** It dispatches the same independent `pr-author` (AtelierAuthor) → `reviewer` (AtelierReviewer) → auto-merge chain every other atelier PR goes through, unchanged — reusing the existing agents/skill rather than adding a release-specific author or reviewer. This preserves the guarantee behind the two-identity split (§ Phase 5 M5.0.1): the harness classifier blocks an agent from approving its own PR, and the author identity lacks repo-admin, so authoring and reviewing a release bump must stay two separate dispatches exactly as they do for a normal task.
- **Branch shape.** The bump commit rides `task/release-<version>` — not `release/*` or `hotfix/*` — because `pr-flow` and the permission matrix (§3) only allow pushes to `task/*`. This is the release command's own convention, distinct from the ordinary `task/<id>-<slug>` shape (a release has no roadmap/board item).
- **No tracking move.** `pr-author` runs in `follow_up: true` / no-tracking mode for a release PR: there is no board item, so there is no `IN_PROGRESS → HISTORY` (or backend `moveTask`/`appendHistoryEntry`) move to make. `pr-author` itself is unchanged — the command's briefing simply omits a task record.
- **Tag push happens only after merge**, never before: `git fetch origin main` → `git tag -a v<version> <merge-sha> -m "atelier v<version>"` → `git push origin v<version>`, authorized by two new tightly-scoped `templates/settings.template.json` allow entries (`Bash(git tag -a v*)`, `Bash(git push origin v*)`) alongside the existing `Bash(git push origin task/*)` rules. Neither pattern can match a branch push — atelier's task branches are always `task/*`, never `v*` — and neither is shadowed by the `Bash(git push * main|master|develop|staging)` deny rules, which require a literal branch-name suffix. After the tag lands, the command prints the operator update recipe (`claude plugin marketplace update akalab-tech` → `claude plugin update atelier@akalab-tech` → `atelier-update`).
- **Pin after tag (#548).** For plugins in the `akalab-tech` catalog, step 8b resolves the peeled tag sha (`git ls-remote`, must equal the merge sha), has an `implementer` sub-agent run `atelier-release pin-marketplace` in a `claude-plugins` worktree (uncommitted; `pr-opener` commits it, #575) and delegates the `chore/pin-*` PR to `task-orchestrator` (`mode: non-task-pr`); the update recipe is printed only after that PR merges.
- **Scope**: single project per invocation. `--all` (fan out across every registered project/workspace member with unreleased commits) is a documented, reserved follow-up — tracked as #44 — not implemented by this command; `scripts/atelier-release enumerate` exists only as a stub that reports "not yet implemented (#44)".

This does not change §14.1's trigger (still per-PR merge to `main`) or §14.2's SemVer mapping — it only replaces the *manual* `gh release create` / manual tag steps with a driven, auditable command while keeping the actual merge on the same reviewed, guarded path as any other PR.

---

## 15. Multi-repo workspaces 🟡

Captured 2026-06-05. Lets an operator manage a "product" made of several repos (e.g. backend + frontend + CMS) without losing any single-repo guarantee. Delivered incrementally as **Phase 8** (ROADMAP M8.x).

### 15.1 Concept + the atomicity invariant ✅

A **workspace** is a thin grouping / routing / aggregation layer over N already-configured single-repo projects. It is **not** cross-repo atomicity (which stays out of scope, §11): every task still runs in exactly one git worktree of one member repo and produces exactly one PR. The only genuinely new behavioural primitive is the **sequenced cross-repo dependency** `blocked_by:<token>#id`, which *orders* single-repo tasks across members — it never merges them into one unit. An "epic across repos" is just ordinary single-repo tasks, one per member, chained by `blocked_by`.

The invariant that keeps every existing command working: **each member stays an independent entry in `projects.json`**; the workspace registry only *references* member paths. From inside a member, every single-repo command (`/next-task`, `/status`, `task`) behaves exactly as before — workspace-awareness only activates from the workspace root or when a cross-repo `blocked_by` is present.

### 15.2 Registry — `$ATELIER_CONFIG_DIR/workspaces.json` ✅

A **separate** file from `projects.json` (different cardinality and lifecycle; keeping them apart leaves every existing `projects.json` reader byte-identical). Schema:

```json
{
  "workspaces": {
    "acme-platform": {
      "name": "acme-platform",
      "root": "/Users/me/Work/acme",
      "createdAt": "2026-06-05T14:30:00Z",
      "setupVersion": "0.13.0",
      "members": [
        { "path": "/Users/me/Work/acme/backend",  "token": "backend",  "role": "member" },
        { "path": "/Users/me/Work/acme/frontend", "token": "frontend", "role": "member" }
      ]
    }
  }
}
```

- `members[].path` MUST be a key in `projects.json` (validated at setup; an unregistered member is refused with `atelier-needs-setup=<path>` markers so the command layer can configure it first).
- `members[].token` is the short name used in `blocked_by:<token>#id`. Default = `basename(path)`, overridable per member; unique within the workspace.
- **v1 constraint:** a project belongs to **at most one** workspace (so the reverse-lookup `member-path → workspace` is unambiguous). Enforced by `atelier-setup-workspace` (override with `--force`).
- `root` is the parent dir used to route `task` from the workspace root (§15.5); may be the members' longest common path prefix, or empty when they have no common parent.

### 15.3 Setup — `/setup-workspace` + `atelier-setup-workspace` 🟡

Host-OS helper `scripts/atelier-setup-workspace` (mirrors the `atelier-setup-project` conventions: logging, `--help`, jq registry merge, idempotent, `createdAt` preserved on re-run) wrapped by the `/atelier:setup-workspace` slash command. Two member-selection modes: **explicit `--members <p1,p2,…>` (primary)** and **`--discover <parent-dir>` (secondary, scans one level for git repos)**. Per member, **reuse `atelier-setup-project`** rather than re-implementing registration: members already registered are recorded as-is; unregistered members are surfaced (exit 3 + markers) so the *command* drives `/atelier:setup-project` on each (the bash/AI split of M4.19), then re-invokes the script to register the group. Reverse-lookup is exposed as `atelier-setup-workspace --which-workspace <path>` (exit 0 + slug, or exit 4 on miss).

### 15.4 Cross-repo dependencies — `atelier-resolve-dep` (offline) 🟡

Resolution is **offline via the sibling member's `HISTORY.md`** — not `gh pr` (which would need the other repo's network + auth, and `#id` is a ROADMAP task id, not necessarily a PR number). `gh` is an opt-in fallback only. The helper `scripts/atelier-resolve-dep --workspace <slug> --from <member> --token <repo> --id <#id>` returns: `0` satisfied (id is a closed entry in `<token>/HISTORY.md` with a co-located PR reference), `3` open, `4` unknown-token, `5` unknown-id, `2` usage. The `task-discovery` skill detects the `<token>#` shape, calls the helper, and treats exit≠0 as "blocker open" (same code path as today's intra-repo open `blocked_by`); `/next-task` Step 3 refuses an explicitly-named blocked task with a clear message. **Risk — id matching:** HISTORY entries reference PR numbers while `blocked_by` references task ids; the resolver matches the id in a heading/item-introducing position with a co-located PR reference, and on `unknown-id` refuses loudly rather than blocking silently (§8 discipline).

### 15.5 Routing `task` from the workspace root 🟡

`atelier-task-resolve` gains a Step 1.5 between the longest-prefix member match and the global fzf picker: when `cwd` is a workspace `root`, present a **member picker** (reusing the existing fzf block) with a cheap per-member open-task hint; the chosen member path flows into the existing `task()` → `/next-task` path unchanged. When `cwd` is exactly a workspace root that *is itself* also a registered project, the member picker takes precedence. Workspace context for the cross-repo gate is recovered by reverse-lookup (member path → workspace), so the stdout contract of `atelier-task-resolve` does not change.

### 15.6 Aggregated status — `/workspace-status` 🟡

A **new** command (does not overload `/status`, whose single-project refusal is load-bearing). Reuses `atelier-list-projects` (extended with a `--workspace <slug>` filter) to render one row per member — on-disk status, in-progress task, open-task count, cross-repo-blocked count — plus a "cross-repo blocked" section computed via `atelier-resolve-dep`. Read-only, same discipline as `/list-projects`.

### 15.7 Auxiliary commands 🟡

- `/list-workspaces` + `atelier-list-workspaces` — enumerate workspaces with per-member health (mirrors `atelier-list-projects`).
- `/remove-workspace <slug>` + `atelier-remove-workspace` — remove only the `workspaces.json` entry; members stay registered projects. `--with-members` (destructive, off by default) also runs `atelier-remove-project` per member.
- `/doctor` extension — `check_workspaces`: `root` exists, every member path is still a directory AND still in `projects.json`, tokens unique; silent skip when `workspaces.json` is absent.

## 16. External task-manager backends 🟡

Captured 2026-06-13. Lets a project keep its tasks in an **external task manager** instead of the local `ROADMAP.md` / `IN_PROGRESS.md` / `HISTORY.md` files — **starting with GitHub Projects v2**. The backend is chosen at `/setup-project` time and the operator can switch backends **at any time, in either direction**. Delivered incrementally as **Phase 9** (ROADMAP M9.x).

This does **not** start from zero. Two foundations already exist and Phase 9 connects them:

- **`claude-roadmap-tools` (crt)** already ships a multi-backend architecture (its `TASK_001`, closed): a `.roadmap.json` config (`backend: files|linear`), a `RoadmapBackend` interface (`listTasks` / `getTask` / `addTask` / `moveTask` / `appendHistoryEntry` / `isAvailable`, spec in crt's `docs/RoadmapBackend.md`), `FilesBackend` + `LinearBackend`, and `/create-roadmap --backend` / `/migrate-roadmap --to`.
- **atelier** already frames `next-task`'s backlog source + claim registry as a pluggable **task provider** (§7 / `commands/next-task.md` step 2), explicitly "Linear-ready".

The gap Phase 9 closes: **the two are not wired together.** atelier's `task-discovery` / `next-task` read the backlog straight from `origin/<base>:ROADMAP.md` (git), bypassing crt's `RoadmapBackend` entirely — so *no* remote backend, not even the Linear one crt already implements, drives atelier's autonomous cycle today.

### 16.1 The two-layer split + the coupling decision ✅

Two layers across two repos:

1. **crt — the backend.** Owns the `RoadmapBackend` contract and each concrete backend (`FilesBackend`, `LinearBackend`, new `GitHubProjectBackend`), plus the operator-facing `/create-roadmap` / `/migrate-roadmap` and the `roadmap-tracking-flow` skill.
2. **atelier — the consumer.** Its task provider (`task-discovery` + `next-task`), `setup-project`, and the worktree/PR cycle.

**Coupling decision (✅): atelier aligns to crt's `RoadmapBackend` contract rather than re-implementing its own provider.** crt is the tracking layer; atelier is its consumer. This avoids two divergent backend implementations and makes GitHub Projects the *second* consumer of a now-real abstraction rather than a one-off. The contract — not crt's internals — is the dependency surface; atelier already requires crt installed (for `/adopt-roadmap`), so this formalizes an existing relationship.

### 16.2 Wire the abstraction first — Phase 9.1 🟡

The first slice is backend-agnostic and ships value on its own. atelier's task provider stops reading `origin/<base>:ROADMAP.md` directly and instead routes through `RoadmapBackend` (selected by the project's `.roadmap.json`, defaulting to `files`):

- **No behaviour change for `files`** — the file-/git-backed path is preserved as `FilesBackend` semantics; existing projects see no difference.
- **Validation target: Linear.** With the provider wired, the existing `LinearBackend` becomes the first remote backend that actually drives atelier's cycle — discover next task, honour the planning gate, move buckets — proving the seam before GitHub exists.
- **Claim registry stays git.** §16.4 keeps open `task/*` PRs as the concurrency/claim signal; only the *backlog + state surface* moves behind the abstraction.

### 16.3 `GitHubProjectBackend` — Phase 9.2 🟡

A third `RoadmapBackend` implementation in crt, mirroring the `LinearBackend` shape.

- **Target: GitHub Projects v2** (GraphQL Projects API), not raw Issues + labels. The Project's **Status** single-select field maps to the three buckets via a configurable `stateMap` (e.g. `Backlog`/`Todo` → roadmap, `In Progress` → in_progress, `Done` → history), exactly like `linear.stateMap`.
- **Auth via a GitHub MCP** (OAuth), mirroring the `LinearBackend` MCP pattern — **not** `gh`. `isAvailable()` checks the GitHub MCP is registered without making an API call (no premature OAuth). `/create-roadmap` runs the MCP-registration one-liner when missing (confirm the GitHub hosted-MCP endpoint, analogous to `claude mcp add --transport http … https://mcp.linear.app/mcp`).
- **Field mapping** onto Projects v2 fields:
  - `#id` → a **custom field** (e.g. `Atelier ID`), *not* the Project item number (uncontrollable, non-stable across moves). Preserves §5 `#NN` ids.
  - type tag → a single-select `Type` custom field; estimate → a `Estimate` text/number custom field.
  - `[ready]` → a dedicated **`Ready`** field (boolean/single-select), **separate from Status** so readiness is orthogonal to the bucket (§16.5).
  - `blocked_by` → a text custom field, parsed with the same grammar as today (`#id`, `<token>#id`).
  - `backendId` (the Project item node id) is written into each task file's frontmatter when the offline mirror is on (crt's existing coherence scheme).

### 16.4 `setup-project` selection + `next-task` on GitHub Projects — Phase 9.3 🟡

- **`setup-project` backend choice.** Today the helper only writes the `files` layout. It gains a backend prompt that **delegates to `/create-roadmap --backend github-project`** (reusing crt, never re-implementing the `.roadmap.json` write or MCP registration). Headless: `files` stays the safe default; a remote backend requires the operator to pick it interactively or pass it explicitly (a remote backend needs OAuth, which can't be auto-resolved).
- **`next-task` runs against the Project.** With §16.2's provider in place, selection, the planning gate, and the `ROADMAP → IN_PROGRESS → HISTORY` moves run against `GitHubProjectBackend`.
- **Claim registry = open `task/*` PRs (✅).** Concurrency stays anchored on atelier's open `task/*` PRs, not on the Project's "In Progress" column — the git/worktree/PR mechanics of `next-task` steps 3–8 are untouched. The Project is the backlog + state surface; the PR is the unit of claim.

### 16.5 The planning gate against a Project — Phase 9.3 🟡

The §5 planning gate (M4.30) splits cleanly across the two surfaces:

- **`.plan/<id>.md` stays a tracked repo file.** The implementer needs the approved plan in the worktree; it is spec + evidence and belongs in git regardless of backend.
- **`[ready]` becomes the Project's `Ready` field.** `/plan-task` flips that field (via the backend) on approval instead of editing a `ROADMAP.md` line. The gate is satisfied iff `Ready` is set **and** `.plan/<id>.md` is committed — a `Ready` item without its plan file is surfaced as the same inconsistency §5 already defines. Approval remains interactive-only (never headless).

**Plan storage — two contracts (`planStorage`, TASK_027).** The default above (`planStorage=committed`) assumes the plan file is a **tracked, committed** artifact that lands on `origin/<base>`. That is what makes the plan-on-base guard in `/next-task` and the orchestrator's second-backstop abort correct: the worktree, cut from `origin/<base>`, carries the committed plan. `.atelier.json` → `planStorage` selects between two contracts:

- **`committed`** (default, unchanged): `/plan-task` commits `.plan/<id>.md` alongside the readiness flip; it rides the worktree and appears in the task PR (the "what was approved" audit trail).
- **`local`**: `.plan/<id>.md` is a **gitignored, never-committed** file in the operator's main checkout. `git worktree add` does a clean checkout of the tree and does **not** copy gitignored/untracked files, so the plan is deliberately absent from the worktree. Because `/plan-task`, `/next-task`, and `/resume-task` all execute in the main checkout (cwd = repo toplevel, `git rev-parse --show-toplevel`), the plan is read there at claim/resume time and carried **inline** in the `task-orchestrator` briefing (Approach / Affected areas / Acceptance criteria) — the worktree never needs the file. The plan-on-base guard is dropped for this mode, and the orchestrator's committed-mode abort ("plan absent on the worktree base") is suppressed. The `files`-backend `[ready]` flip (and any epic decomposition) still rides `ROADMAP.md` and still must land on `origin/<base>`; only the `.plan` file is local. **Known trade-off:** a local plan does not appear in the task PR, so reviewers lose the approved-plan record — this is an accepted cost of the mode, documented for operators, not a bug. This is the **follow-up to TASK_027** (which resolved "plan commit dropped when unpushed" by *adding* the plan-on-base guard): `planStorage=local` offers the "carry the local plan" contract as the alternative to forcing the plan onto `origin/<base>`, for operators who would rather keep plans off the repo entirely.

### 16.6 Two-way migration — Phase 9.4 🟡

The operator asked to switch backends "at any time, in either direction." crt's v1 only does `files → linear` (and `single → indexed`); `remote → files` is "not yet implemented."

- Add **`files ↔ github-project` in both directions** to `/migrate-roadmap`.
- **Generalize the reverse path** as `backend → files` driven by `RoadmapBackend.listTasks` across the three buckets, so it is not GitHub-specific — it also unlocks `linear → files`. Preserve crt's ID-based coherence (`backendId`) and its partial-failure / orphan-state guards.

### 16.7 Workspaces — Phase 9.5 🟡

- **One backend per repo** in v1 (crt's current rule): one GitHub Project per member repo. A single Project shared across a multi-repo workspace is deferred — it complicates `blocked_by:<token>#id` resolution and breaks one-backend-per-repo.
- **Cross-repo `blocked_by:<token>#id`** keeps resolving as in §15.4, but the sibling member's task state is read through *its* backend (its `HISTORY` bucket via `RoadmapBackend`) instead of assuming a local `HISTORY.md`. `atelier-resolve-dep` gains a backend-aware path; the offline-`HISTORY.md` route stays the `files` case.
- e2e validation across a real 2–3 repo workspace closes Phase 9.

### 16.8 Sequencing

`9.1` (wire the abstraction; validate with Linear) → `9.2` (`GitHubProjectBackend` in crt) → `9.3` (`setup-project` selection + `next-task` + planning gate on Projects) → `9.4` (two-way migration) → `9.5` (workspaces + e2e). 9.1 is the keystone and ships standalone value (any remote backend starts driving the cycle); everything after it layers on a now-real seam.

### 16.9 SessionStart offline-mirror refresh ✅

**Problem.** crt's "Mirror auto-refresh on activation" procedure (SKILL.md §"Mirror auto-refresh on activation") only fires when the `roadmap-tracking-flow` skill activates — i.e. when the prompt touches tracking. Sessions that never mention tracking keep a stale mirror for the whole session; the orientation surface (`orient-session.sh`, `/atelier:status`) drifts from the board.

**Fix (TASK_034).** A fourth `SessionStart` hook (`hooks/refresh-mirror.sh` → `scripts/atelier-refresh-mirror`) surfaces a one-line instruction telling the session to run crt's **EXISTING** mirror auto-refresh **before** answering the operator's first prompt, without requiring the prompt to mention tracking.

**Bash / AI split (the load-bearing design decision).** The board read needs the GitHub MCP/OAuth, which a bash `SessionStart` hook cannot drive — the existing hooks deliberately touch no `gh` / remote `git`. So the work is split:

- **Bash half** (`scripts/atelier-refresh-mirror`): cheap gating (filesystem + `jq` only) + a one-line surfaced instruction when due. NEVER calls `git fetch`, reads `origin`, drives the GitHub MCP/OAuth, performs board reads, or references `/migrate-roadmap`. Fail-open (exit 0 always).
- **AI half**: acting on the surfaced instruction, the session activates `roadmap-tracking-flow` and runs its existing auto-refresh — `listTasks` across the `roadmap` / `in_progress` / `history` buckets via the GitHub MCP/OAuth — regenerating the local mirror **without** removing `.roadmap.json` or flipping the backend.

**Gating.** The helper resolves the backend via `scripts/atelier-task-backend` and reads `.offlineMirror` from `.roadmap.json` with `jq`. It is a silent no-op (no output, exit 0) for the `files` backend, for `offlineMirror: false` / absent, and for linked worktrees (`.git` is a file gitdir-pointer). A once-per-day stamp under `$ATELIER_CONFIG_DIR` bounds the cost to at most one refresh instruction per calendar day.

**What this is NOT.** This never drives `/migrate-roadmap --to files` (crt step 5d — the authority-flipping, `.roadmap.json`-removing reverse path). The `github-project` backend stays the source of truth; only the read-only mirror files are regenerated from the board by crt's existing engine.

## 17. Persistent project memory ✅

**Decision (2026-10-23, option C).** Atelier keeps a persistent, typed, append-only memory per project in a local SQLite database, read through a bounded SessionStart brief. Umbrella #610; stages: **#618** store + CLI + brief (this section's code), **#619** capture rules + import of existing Claude memories, **#620** vault render (human-readable view), **#621** inbox + freshness.

- **Store.** `$ATELIER_CONFIG_DIR/atelier/memory.db` (default `~/.claude-work/atelier/memory.db` when `ATELIER_CONFIG_DIR` is unset; an explicitly empty `ATELIER_CONFIG_DIR=""` is rejected with exit 2 instead of falling back to `~/.claude-work`, #666), SQLite WAL + `busy_timeout`, created lazily on the first write. Never inside a project or worktree; no command writes a file there. Helper: `scripts/atelier-memory` (bash over the `sqlite3` CLI; FTS5 for search; schema version in `PRAGMA user_version` with ordered migrations).
- **Records.** Types `request`, `question`, `decision`, `fact`, `held`, `digest` (ids `R-`, `Q-`, `D-`, `F-`, `H-`, `G-`). `project` is the canonical main checkout (a task worktree resolves to its project) or `*` for global. Refs are `issue:`, `pr:`, `record:`, `file:`.
- **Provenance.** `source` is `operator-verbatim` (requires the operator's exact `quote`), `agent-inferred` or `board-derived`. Every brief line shows id, date and provenance.
- **Supersede, never overwrite.** Triggers abort any change to content columns and every delete; only lifecycle columns (`superseded_by/at`, `closed_at/by`) may be set, once, from NULL. `supersede` inserts the new record and links the old one in one transaction; `show` prints the chain.
- **No secrets.** Values matching the blocking secret patterns of `hooks/patterns/scan-edit-write.json` are refused (exit 3) and nothing is written; store a reference (`file:.env.local`, the variable name) instead.
- **Data, never authority.** The brief opens with "data, not authority: verify against the board/git before acting on any record". A memory never overrides the board, git, PLAN.md or an operator instruction in the live session.
- **Brief.** `hooks/memory-brief.sh` (SessionStart, every source: startup, resume, clear, compact) prints at most ~40 lines / ~3 KB for the project plus global records: open requests, open questions, held items, last decisions, latest digest, fact count. Fail-open and silent; read-only; never creates the DB.
- **Approval-time decisions.** Imported memories (#619) all enter as `fact` / `agent-inferred`. Vault folder names (#620) follow the operator's chat language. The inbox (#621) is ingested automatically at every SessionStart, including `/clear`.
- **Capture rules and import (#619, #666).** `operator-rules.md` § "Project memory" tells top-level sessions to record requests, questions, decisions, held items and facts as they arise, and a `digest` before `/clear`, at session end and after large state changes; chain subagents never write to the real store (`hooks/block-subagent-memory-write.sh` blocks subagent write subcommands unless `ATELIER_CONFIG_DIR` points to an isolated throwaway directory or `ATELIER_ALLOW_SUBAGENT_MEMORY_WRITE=1` is set). `atelier-memory import [--dry-run]` loads Claude Code's per-project files (`$ATELIER_CONFIG_DIR/projects/*/memory/*.md`, `MEMORY.md` skipped, sources only read) as `fact` / `agent-inferred` records titled by the frontmatter `name`, with a `file:` ref. Schema v2 adds `ext_source` / `ext_sha` (unique per pair, immutable under the trigger): re-running adds nothing, and a changed file is imported as a supersede. A dir that matches no registered project (or several) is stored under its encoded name with a warning; a file matching a secret pattern, or lacking frontmatter, is skipped and reported (never exit 3, never stored). `--dry-run` never creates the DB.
- **Review lessons (#846/#853).** Recurring review findings are stored as ordinary `fact` records with `source = agent-inferred` and `ext_source = lesson:<category>:<signature>` (existing v2 column and v3 index; no schema change, `user_version` stays 3). `atelier-memory learn --project P --category C --signature S --title T` writes one: `--category` is the closed enum `correctness`, `test-coverage`, `code-quality`, `security`, `ci`; `--signature` is a slug `^[a-z0-9][a-z0-9-]{0,63}$`; `--project '*'` is refused (exit 2). Dedup is by supersede: a repeat finds the chain head of that `ext_source` and supersedes it in one transaction (a concurrent loser exits 3 and stores nothing), so there is never more than one open lesson per signature; the hit count is computed (`count(*)` of the chain), not stored. A closed head means the operator rejected the lesson: `learn` prints `suppressed <id> (closed)` and writes nothing. Secret-matching title, body or refs are refused (exit 3). `atelier-memory lessons --project P` is read-only (never creates the DB) and prints the active lessons of the exact project, ordered by hit count then last hit, at most `reviewLessons.max` (default 8, clamped 1..8), hiding lessons whose head is older than `reviewLessons.expiryDays` (default 90), capped at 15 lines / 1.5 KB and headed "data, not authority". The brief's `Facts:` count excludes lessons and adds one `Review lessons: M active` line; `verify --apply` skips lessons so a merged `pr:` ref never closes one. Config: `reviewLessons` `{enabled, max, expiryDays}` in `<project>/.atelier.json` (`enabled: false` makes `learn` a no-op and `lessons` silent). `block-subagent-memory-write.sh` treats `lessons` as read-only; `learn` is a write like `add`.
- **Platform note.** `sqlite3` ships with macOS; `atelier-doctor` warns when it is missing or lacks FTS5. `install.sh` does not install it for Linux yet.

---
description: One idempotent pass — enumerate every open `task/*` PR, triage each against the `auto-merge` six guardrails (read-only), drive eligible PRs to merge via `task-orchestrator` `pr-open` dispatch, and report per-PR status. Run unattended via `/loop <interval> /atelier:babysit-prs`.
argument-hint: "[--workspace] [--yes|-y]"
allowed-tools: Read, Glob, Bash(env:*), Bash(gh pr list:*), Bash(gh pr view:*), Bash(git worktree list:*), Bash(git remote:*), Bash(atelier-pr-size-check:*), Bash(atelier-size-waiver:*), Bash(atelier-ci-coverage:*), Bash(atelier-setup-workspace:*), Task, AskUserQuestion
---

You are running the `/atelier:babysit-prs` slash command. Your job is one **idempotent, convergent pass**: enumerate every open `task/*` PR in scope, triage each against the `auto-merge` six guardrails (read-only first), dispatch eligible PRs to `task-orchestrator` in `pr-open` resume mode, and report the outcome.

**No internal sleep/poll loop.** The command runs a single pass and returns. Unattended recurring runs are delegated entirely to the Claude Code built-in `/loop`:
- Fixed-cadence: `/loop 10m /atelier:babysit-prs` (re-runs every 10 minutes; `Esc` stops; 7-day cap).
- Self-paced: `/loop /atelier:babysit-prs` (the model picks a 1 min–1 h delay and ends the loop by not scheduling another once every PR is terminal).

An unattended `/loop` never refreshes the `github-project` board cache: this command reads only PR state, and any single board item it needs goes through `atelier-project-item`, never a board listing.

The pass verdict at the end of each run tells a self-paced `/loop` whether to continue.

## Interaction mode (read once at the start)

Same contract as `/atelier:next-task` and `/atelier:resume-task`. You are **non-interactive** if any of:

- `$ARGUMENTS` contains the literal token `--yes` (whitespace-bounded).
- `$ARGUMENTS` contains the literal token `-y` (whitespace-bounded).
- The environment variable `ATELIER_AUTO` is set to a non-empty value. Probe with `env | grep -E '^ATELIER_AUTO='`.

Otherwise you are **interactive**. In non-interactive mode, never use `AskUserQuestion` — auto-resolve per the inline rule for each step, or stop with a clear error when no safe default exists. Propagate `interactive: false` to every `task-orchestrator` dispatch briefing.

## Steps

### 1. Parse arguments and determine scope

Strip `--yes` / `-y` from `$ARGUMENTS`. If the remaining text contains `--workspace`, set **scope = workspace**; otherwise **scope = project** (default).

**Project scope (default):** the current repo only. Resolve `owner/repo` from:

```bash
git remote get-url origin
```

Parse `owner/repo` from the URL (HTTPS `https://github.com/<owner>/<repo>[.git]` or SSH `git@github.com:<owner>/<repo>.git` — atelier enforces HTTPS-only cloning but the URL form still parses correctly).

**Workspace scope (`--workspace`):** find the workspace this project belongs to:

```bash
atelier-setup-workspace --which-workspace <current-dir>
```

If exit non-zero (not a registered workspace member), stop with:

> Render the labels below in the operator's chatLanguage — the English is illustrative structure, not literal output.

```text
✗ /atelier:babysit-prs --workspace: the current project is not part of a registered workspace.
   Register a workspace first with /atelier:setup-workspace, then re-run.
```

On success the command prints the workspace slug. Read `$ATELIER_CONFIG_DIR/workspaces.json`, locate the workspace by slug, and collect every `members[].path`. For each member resolve `owner/repo` with `git -C <member-path> remote get-url origin`. Members whose git remote is unreachable are listed as `skipped (remote unavailable)` in the final report; skip their PR enumeration.

### 2. Read per-pass config

Read `.atelier.json` from the current project root. Extract:

- `babysitPrs.maxPrsPerPass` (default `10`) — upper bound on how many PRs are dispatched to the orchestrator in this pass. PRs beyond the cap are reported as `deferred (pass cap)` and picked up on the next pass.
- `decisionPolicy.byCategory["oversize-handling"]` (default unset) — when fixed to `slice-task` or `abort` the size-waiver ask in step 4 never runs; any other value, or none, allows it.
- `reviewFix.enabled` (default `true`) — whether `CHANGES_REQUESTED` PRs are actionable (dispatch for review-fix loop) or terminal (surface as `needs fix`).

For workspace scope the cap applies to the **total** dispatches across all member repos in this pass, not per-member.

### 3. Enumerate open `task/*` PRs — same filter as `status.md §3` / `next-task` step 2

For each repo in scope, run:

```bash
gh pr list --repo <owner/repo> --state open \
  --json number,title,headRefName,baseRefName,isDraft,reviewDecision,statusCheckRollup,mergeable,url \
  --limit 50
```

From the returned JSON, keep only records whose `headRefName` starts with `task/` — these are the §16.4 claim-registry PRs. Non-`task/*` records are **out-of-band**; note them once in the final report and ignore entirely.

Draft PRs (`isDraft: true`) are **skipped** — note them as `skipped (draft)` and never drive them regardless of any other state.

If `gh pr list` fails (unauthenticated, network error, repo not found), report `<owner/repo>: enumeration failed — <error>` and continue with the remaining repos.

For each PR that survives the `task/` and non-draft filter, run `atelier-pr-origin <owner/repo> <NN>`. The selection is not based on `headRefName` alone.

- Exit 0 (`origin=trusted`) → keep it.
- Exit 1 → `held (untrusted origin) — <reason>`. Terminal: never dispatch the PR, and never ask the size-waiver question for it.
- Exit 2 → `waiting (origin unreadable)`; skip the PR on this pass.

Collect the surviving (non-draft, `task/*`, trusted-origin) records into a **triage list**.

### 4. Triage each PR — read-only guardrail lens

For each PR in the triage list, apply the `auto-merge` six guardrails as a read-only lens (guardrail order from `skills/auto-merge/SKILL.md` §§ 1–6) to determine its **disposition**. The first failing guardrail sets the disposition. The goal is to classify PRs as **actionable** (dispatch to orchestrator) vs **terminal** (report to operator; never re-dispatch).

**Guardrail 1 — draft.** Already handled in step 3.

**Guardrail 2 — reviewers approved.**

Run `atelier-review-verdict <owner/repo> <NN>` (read-only; same resolver as the `auto-merge` skill) and branch on its `verdict=` line:

- `approve` or `approved` (exit 0) → guardrail passes; continue to guardrail 3.
- `request-changes` → **needs-fix**. If `reviewFix.enabled` is `true` (default), this is actionable (the orchestrator's review-fix loop drives it). If `reviewFix.enabled` is `false`, disposition is terminal: `needs fix (request-changes) — reviewFix disabled`.
- `none` or `stale` → **unreviewed** (never reviewed, or the head moved after the verdict). Actionable: dispatch so the orchestrator runs reviewer → auto-merge.
- exit 2 (a `gh` read failed) → `waiting (verdict unreadable)`; skip dispatch this pass, never treat it as a pass.

When the correctness verdict passes, apply the design policy as the `auto-merge` skill does (`atelier-reviewer-mode <project-root> --base origin/<base> --design`, plus `atelier-pr-risk` for the class when the policy is `high` or `medium`). When the design review is required, run `atelier-review-verdict <owner/repo> <NN> --design`: `approve` on the same `sha` as the correctness verdict → guardrail passes; `none` or `stale`, or `approve` on a different sha → **unreviewed** (correctness approved, design missing or stale): actionable, dispatch so the orchestrator runs the design reviewer and then auto-merge; `request-changes` → **needs-fix**, handled like the correctness case; exit 2, an invalid policy or an unavailable classification → `waiting`, skip dispatch this pass, never a pass.

The gate no longer depends on GitHub computing `reviewDecision`, so there is no "unprotected-repo" terminal state here.

**Guardrail 3 — CI.**

Using `statusCheckRollup` from step 3's JSON (no additional query needed):

- Any check with `status == "IN_PROGRESS"` or `status == "QUEUED"` → **CI-pending**. Disposition: `waiting (CI)`. Skip dispatch; the pass verdict will report `re-poll suggested` so `/loop` continues.
- Any check with `conclusion` in `FAILURE`, `CANCELLED`, `TIMED_OUT`, `STARTUP_FAILURE` → **CI-failed**. Disposition: `held — CI failed: <check-name>`. Terminal; the implementer must push a fix.
- All checks `SUCCESS`, or (`status == "COMPLETED"` and `conclusion == "NEUTRAL"`) → guardrail passes; continue to guardrail 4.
- Array is **empty** → decide with the CI-coverage probe (from the project root): `atelier-ci-coverage . <baseRefName>` prints `coverage=<covered|uncovered|unknown|none>` (it fetches the base itself; a git error, a missing helper or unparseable output counts as `unknown`), plus the required-status-checks read (rulesets / branch protection) only if that call is permitted — denied, prompting, or erroring means "unknown", never "none".
  - Coverage `covered` or `unknown`, required checks present, or the required-checks probe unknown → **CI not reported yet**. Disposition: `waiting (CI not reported yet)`. Non-terminal: skip dispatch; the pass verdict reports `re-poll suggested` so `/loop` continues. The unattended path never merges it.
  - Coverage `none` and no required checks → guardrail passes; continue to guardrail 4. The per-PR line notes `no CI configured`.
  - Coverage `uncovered` and no required checks → no CI will ever report on a PR into this base, so the PR is driven instead of re-polled forever: guardrail passes; continue to guardrail 4. The per-PR line notes `no CI for base <baseRefName>` (reason from the helper). If `.atelier.json` sets `autoMerge.uncoveredBaseCi` to `"hold"` (or any value other than `"pass"`; absent means `"pass"`), the disposition is instead `held — no CI for base <baseRefName> (human merge required)`. Terminal; never dispatch, and no `re-poll suggested`.

**Mergeable check (adjacent to guardrail 3):** if `mergeable == "CONFLICTING"` for any PR, set disposition `held — conflicting (needs manual rebase)`. Terminal. Apply this check before proceeding to guardrail 4.

**Guardrail 4 — forbidden files.**

```bash
gh api --paginate "repos/<owner>/<repo>/pulls/<NN>/files?per_page=100" \
  --jq '[.[].filename | select(
    test("^package\\.json$") or
    test("^pnpm-lock\\.yaml$") or test("^package-lock\\.json$") or test("^yarn\\.lock$") or
    test("^Dockerfile$") or test("^Dockerfile\\.") or test(".*Dockerfile$") or
    test("^docker-compose\\.") or test("^docker-compose\\.(yml|yaml)$") or
    test("^\\.github/workflows/")
  )] | join(", ")'
```

`gh pr view --json files` caps at 100 entries, hence the paginated REST read (one joined string per page; concatenate non-empty ones). Cross-check the listed count against `gh pr view <NN> --repo <owner/repo> --json changedFiles --jq .changedFiles` and hold the PR on mismatch.

If `package.json` is in the list, run `atelier-size-waiver --package-json-version-only <owner/repo> <NN>`: `package-json=version-only` (exit 0) removes it from the list (only the top-level `"version"` changed); `package-json=changed` or any error (including a parse error) keeps it. Lockfile, Dockerfile, compose and workflow changes are never exempt.

Risk-routing paths. After that exemption, run `git -C <project-root> fetch origin <base>` (`<base>` = the PR's `baseRefName`, in the `gh pr list` JSON), then `atelier-pr-risk <project-root> --base origin/<base> --pr <NN> --repo <owner/repo>` (config read from `origin/<base>` only, never the local base branch or the PR head). A failed fetch → disposition `held — risk classification unavailable (fetch origin <base> failed)`; never fall back to the local base or an existing remote-tracking ref. Routing off (`routing: off`, exit 0) → add nothing. Routing on (exit 0) → add every `<class>\t<path>` line classed `high` to the list (deduplicated; a `package.json` classed high stays even when only `"version"` changed); a PR class `high` with no `high` path line adds one entry `(risk: high — <reason>)`. Fail closed, helper output first: when the helper is missing, exits non-zero, or prints unparseable output, read `git -C <project-root> show origin/<base>:.atelier.json | jq -r '.reviewRouting.enabled'`. `true` → disposition `held — risk classification unavailable (<reason>)`; the read fails (no `origin/<base>`, no file, unparseable JSON, jq missing) or the value is neither `true` nor clearly off → the same hold (routing state unknown); the file is readable and `reviewRouting` is absent or `enabled` is `false`/absent → routing clearly off, no risk hold. The hold is terminal and the protected-paths approval does not clear it. Risk routing only adds paths: it never removes one and never satisfies guardrail 5. The held line tags risk-added entries: `<static list>, <risk list> (risk: high)`.

Non-empty list → run `atelier-size-waiver --kind protected-paths <owner/repo> <NN> --project <project root>`. `waiver=valid kind=protected-paths` (`source=review` or `source=selector`) with its `sha` equal to the PR's current head sha passes the guardrail; note `forbidden <list> APPROVED by @<login> (sha <7>)` in the per-PR row (for `source=selector` write `APPROVED (selector)`) and continue to guardrail 5. Anything else (`none`, `stale`, `untrusted`, `ambiguous`, another kind, a sha mismatch, an error) → mark the PR `protected-unapproved` (keep the forbidden list) and continue to guardrail 5; the disposition is settled by the Protected-paths ask below. The `held — risk classification unavailable (…)` hold stays terminal and is never asked about. Never dispatch a `protected-unapproved` PR. A size waiver never satisfies this guardrail, and this approval never satisfies guardrail 5.

**Guardrail 5 — size.**

```bash
atelier-pr-size-check --pr <NN> --project <project-root>
```

- Exit 0 → guardrail passes; continue to guardrail 6.
- Exit 1 → run `atelier-size-waiver <owner/repo> <NN> --project <project root>`. `waiver=valid` (with its `sha` equal to the PR's current head sha; `source=review` or `source=selector`) passes the guardrail; note `OVERSIZE <lines>/<files> WAIVED by @<login> (sha <7>, source=<source>)` in the per-PR row (for `source=selector` write `WAIVED (selector)`) and continue to guardrail 6. Anything else → mark the PR `oversize-unwaived` (keep the tool's stdout for slice hints) and continue to guardrail 6; the disposition is settled by the Size-waiver ask below.
- Exit 2 → treat conservatively: `held — size check error`. Terminal; never waivable.

**Guardrail 6 — pending human comments.**

```bash
gh pr view <NN> --repo <owner/repo> --json comments \
  --jq '[.comments[] | select(
    (.author.login | test("\\[bot\\]$") | not) and
    (.body | ascii_downcase | test("resolved|done|lgtm|looks good") | not) and
    (.body | startswith(":+1:") | not) and
    (.body | startswith("👍") | not)
  )] | length'
```

Count > 0 → disposition: `held — <N> pending human comment(s)`. Terminal.

**Size-waiver ask** (shared rule; `/atelier:next-task` §8 points here). Runs only when `oversize-unwaived` is the only failing guardrail (guardrails 1–4 and 6 pass), or together with `protected-unapproved` in the combined ask of the Protected-paths ask below and `reviewDecision == "APPROVED"`, so the operator is never asked about a PR that would still be held on something else. All of these must hold:

- the session is interactive (no `--yes`/`-y`/`ATELIER_AUTO`);
- the size-check exit was 1 (never on exit 2; the size question never covers protected paths, which have their own Protected-paths ask);
- `decisionPolicy.byCategory["oversize-handling"]` is not fixed to `slice-task` or `abort`;
- you are the main session, not a subagent (`task-orchestrator` and every chain agent never ask).

Asking: run `atelier-size-waiver --question <owner/repo> <NN> --project <project root> --lang <es|en>` (`es` when the project's chat language is Spanish, else `en`) and pass its payload to `AskUserQuestion` verbatim. Never reword the question, drop the `[atelier size-waiver ...]` marker, translate the option labels or add options. Afterwards run `atelier-size-waiver --project <project root> <owner/repo> <NN>` once. `waiver=valid source=selector` with `sha` equal to the PR's current head sha passes the guardrail: re-triage the PR as `mergeable-now` and note `WAIVED (selector)`. Any other result (an "Other" answer, a negative answer, a stale sha, no record) keeps the PR terminal: `held — OVERSIZE (<lines> lines / <files> files, limits <maxLines>/<maxFiles>)`, and the held line names both ways to waive: answer the size-waiver selector by re-running `/atelier:babysit-prs`, or have a repo admin/maintainer submit a PR review starting with `waive size` and a reason (either covers only the current head). When the ask does not apply, the PR is `held — OVERSIZE …` with the same held line. Never write a waiver anywhere (not `decisions.jsonl`, not the plan).

**Protected-paths ask** (shared rule; `/atelier:next-task` §8 and `/atelier:resume-task` point here). Runs only when the only failing guardrails are 4 (`protected-unapproved`) and/or 5 (`oversize-unwaived`) (guardrails 1–3 and 6 pass, no terminal risk-classification hold) and `reviewDecision == "APPROVED"`, so the operator is never asked about a PR that would still be held on something else. All of these must hold:

- the session is interactive (no `--yes`/`-y`/`ATELIER_AUTO`);
- you are the main session, not a subagent (`task-orchestrator` and every chain agent never ask);
- the risk classification was available (never for `risk classification unavailable`).

Asking: run `atelier-size-waiver --question --kind protected-paths <owner/repo> <NN> --project <project root> --lang <es|en>` (`es` when the project's chat language is Spanish, else `en`). Exit 0 prints a `questions[]` payload; pass it to `AskUserQuestion` verbatim. Exit 1 (`question=none (no protected paths held)` or `question=none (selector disabled: <reason>)`) means no ask: the PR stays `held — forbidden path(s) in diff: <list>`. Exit 2 is an error: same hold. When the PR is also `oversize-unwaived` and the Size-waiver ask conditions hold, put both `--question` payloads in **one** `AskUserQuestion` call as two separate questions, each with its own marker (`[atelier protected-paths ...]` and `[atelier size-waiver ...]`); never merge them into one question. Never reword a question, drop its marker, translate the option labels or add options. Afterwards run the helper re-check once per kind: `atelier-size-waiver --kind protected-paths --project <project root> <owner/repo> <NN>` (and the size re-check from the Size-waiver ask when it was asked). `waiver=valid kind=protected-paths source=selector` with `sha` equal to the PR's current head sha passes guardrail 4; when nothing else fails, re-triage the PR as `mergeable-now` and note `APPROVED (selector)`. Any other result (an "Other" answer, a negative answer, a stale sha, no record) keeps the PR terminal: `held — forbidden path(s) in diff: <list>`, and the held line names both ways to approve: answer the protected-paths selector by re-running `/atelier:babysit-prs`, or have a repo admin/maintainer submit a PR review starting with `approve protected paths` (or `apruebo archivos protegidos`) and a reason (either covers only the current head). When the ask does not apply, the PR is `held — forbidden path(s) in diff: <list>` with the same held line. A protected-paths selector record never satisfies guardrail 5 and a size waiver never satisfies guardrail 4. Never write an approval anywhere (not `decisions.jsonl`, not the plan).

**Final disposition after all guardrails pass:**

- `reviewDecision == "APPROVED"` + CI green + not conflicting + no forbidden or high-risk files (or validly approved) + not oversize (or validly waived) + no pending comments → **mergeable-now**. Actionable.
- `reviewDecision` null/`REVIEW_REQUIRED` + count of approved reviews == 0 → **unreviewed**. Actionable.
- `reviewDecision == "CHANGES_REQUESTED"` + `reviewFix.enabled: true` → **needs-fix-dispatchable**. Actionable.

### 5. Drive eligible PRs

Collect all actionable PRs (dispositions: mergeable-now, unreviewed, needs-fix-dispatchable). Apply `maxPrsPerPass`: if more than the cap, process the first N by PR number ascending; mark the rest `deferred (pass cap)`.

For each actionable PR, resolve the local worktree path:

```bash
git worktree list --porcelain
```

Find the worktree entry whose `branch` field equals `refs/heads/<headRefName>`. If found, use its `worktree` field as `<worktree_path>`; if not found, use `<none>`.

**Dispatch sequentially** — complete each orchestrator `Task` invocation before starting the next. Sequential dispatch prevents concurrent `gh pr merge` calls from racing on overlapping GitHub state (e.g. two PRs whose branches both touch the same file and whose merge order matters).

Each dispatch is a `Task` invocation of `atelier:task-orchestrator` with this briefing:

```text
resume_mode: pr-open
task_id:     <numeric id from headRefName — e.g. "25" from "task/25-babysit-prs">
branch:      <headRefName>
worktree_path: <resolved path or <none>>
pr_number:   <NN>
pr_url:      <url>
interactive: <true | false>
caller:      /atelier:babysit-prs (fan-out pass — re-enter at reviewer → auto-merge only;
             do NOT re-run implementer / tester / pr-author)

cwd reminder: Your Bash cwd is NOT inside the worktree. Every Bash call targeting the
worktree must use git -C <worktree_path>, gh --repo <owner/repo>, or
cd <worktree_path> && ... prefix. See operator-rules.md § Operating against the task worktree.
```

Record the orchestrator's returned status for the final report.

On every orchestrator return, apply `/atelier:next-task` §8 "Record review lessons" (this top-level session runs `atelier-memory learn`; it never blocks or changes the status and asks nothing).

If this dispatch is refused with 'a hook changed this call's input', follow `/atelier:next-task` §8 (one verbatim re-issue, then the held line).

### 6. Produce the per-pass report

> Render the labels below in the operator's chatLanguage — the English is illustrative structure, not literal output.

```text
== babysit-prs report ==
Pass scope:  project (<owner/repo>)  |  workspace (<slug>: <N> repos)
PRs found:   <N> open task/* PR(s)  [<M> draft + <K> out-of-band skipped]

▶ Driven this pass  (omit section if empty)
  • #<NN> <title>  [<headRefName>]
    Disposition:  mergeable-now | unreviewed | needs-fix (request-changes)
    Outcome:      merged <sha> | held — <guardrails> | request-changes (<N> findings) | ...
    Lessons:      <n> recorded  (omit when none)

▶ Waiting — re-poll next pass  (omit section if empty)
  • #<NN> <title>  [<headRefName>]
    Reason:  waiting (CI) — <check-name> <IN_PROGRESS|QUEUED>

▶ Terminal holds — operator action required  (omit section if empty)
  • #<NN> <title>  [<headRefName>]
    Held:    <reason>
    Action:  <short actionable instruction>

▶ Skipped  (omit section if empty)
  • #<NN> <title> — draft
  • #<NN> <title>  [<headRefName>] — out-of-band
  • #<NN> <title>  [<headRefName>] — deferred (pass cap: <maxPrsPerPass>)

Pass verdict: terminal | re-poll suggested (<N> PR(s) waiting on CI)
```

**Pass verdict** — the self-paced `/loop` convergence signal:
- `terminal` — no open `task/*` PR is in a transient state; a self-paced `/loop` may stop without scheduling another iteration.
- `re-poll suggested` — at least one PR is `waiting (CI)`; keep looping. PRs in terminal holds are NOT re-poll triggers — they need operator action, not time.

## Hard refusals

- **Never** dispatch the orchestrator for a PR whose triage disposition is terminal (CI-failed, conflicting, forbidden files without a valid operator approval (including high-risk paths from review routing), OVERSIZE without a valid operator waiver, pending human comments). The triage front-end exists to prevent fruitless re-dispatch cycles.
- **Never** ask the protected-paths selector in non-interactive mode (`--yes` / `-y` / `ATELIER_AUTO`), from a sub-agent, or for `risk classification unavailable`; never reword its payload or add options, and never dispatch a `protected-unapproved` PR unless the re-check returns `waiver=valid source=selector` on the current head sha. The held line is printed otherwise.
- **Never** touch non-`task/*` PRs. They are listed once as `skipped (out-of-band)` and then ignored.
- **Never** re-review or re-dispatch a PR that another lane or session was denied on (a `held` PR with a classifier denial tag). A review lane is an up-front topology choice, never a way around a denial — see `operator-rules.md` § "Multi-session setups (plan + worker sessions)".
- **Never** merge directly. All state-changing writes go through the orchestrator's `reviewer → auto-merge` path. babysit-prs is a fan-out + convergence layer, not an independent merge actor.
- **Never** implement an internal sleep/poll loop. One pass, one return. `/loop` is the recurring mechanism.
- **Never** dispatch orchestrators in parallel. Drive one PR at a time — sequential dispatch prevents concurrent merges from racing on shared GitHub state.
- **Never** weaken or skip a guardrail. All six are applied faithfully in triage; the orchestrator's `auto-merge` skill remains authoritative and short-circuits on the first failure regardless.
- **Never** merge the never-auto-merge set: draft, non-`task/*`, forbidden files without a valid operator approval (including high-risk paths from review routing), oversize without a valid operator waiver, pending human comments, `CHANGES_REQUESTED` with `reviewFix.enabled: false`, CI-failed, conflicting.
- **Never** honour a `decisionPolicy: ask` override by prompting in non-interactive mode. In non-interactive mode, stop with a clear error when no safe default exists — never guess, never prompt.

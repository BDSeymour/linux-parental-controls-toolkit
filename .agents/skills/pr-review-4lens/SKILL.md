---
name: pr-review-4lens
description: Run the repository's 4-lens PR review-and-revise workflow (spec, logic, conciseness, security/license) with neutral triage, area verification, and a structured gh pr comment summary.
---

# 4-Lens PR Review & Revise Workflow

Repeatable, PR-scoped multi-agent review workflow (`#449`) calibrated on `#430`, `#432`, `#445`–`#448`, and `#450`–`#452`. Invoked on-demand by coding-agent sessions or maintainers before merge; automated GitHub Actions triggering remains an optional follow-up.

## Phase 1 — Gather PR Context

1. Fetch PR metadata, diff, and linked issue(s):
   - `gh pr view <N> --json title,body,baseRefName,headRefName,files,commits`
   - `gh pr diff <N>`
   - `gh issue view <issue-num>` for each referenced issue
2. Read `CLAUDE.md` and any `docs/` or `docs/adr/` files relevant to the diff.
3. Check branch freshness against `origin/main` (`git fetch origin && git rev-list --left-right --count origin/main...HEAD`).

## Phase 2 — Fan Out 4 Independent Reviewers (Read-Only, Parallel)

Launch four specialized reviewers in parallel against the PR diff, touched files, and linked issue/docs. Each reviewer outputs concise, line-referenced findings (`file:line`), severity (`blocker` | `suggestion` | `nit`), defect/risk, and concrete fix:

1. **`rev-spec` (Spec & Architecture Adherence)**
   - Verify every acceptance criterion in the linked issue(s) and adherence to `CLAUDE.md` / `docs/adr/` / `docs/proposed-tech-stack.md`.
   - Flag silent scope drift, unrequested refactors, undocumented behavioral deviations, or missing PR-description justification for new dependencies.
2. **`rev-logic` (Logical Correctness & Test Rigor)**
   - Audit control flow, ordering/race conditions, error and degradation paths, state transitions, and boundary inputs.
   - Verify tests fail without the fix and assert real behavior (no tautologies, over-mocked stubs, or leaked handles/temp dirs).
3. **`rev-concise` (Conciseness & Context-Bloat Guard)**
   - Trim verbose docblocks, PR post-mortems in source files, narrating-the-obvious comments, dead code, and unnecessary abstractions.
   - Deduplicate test setup (`it.each`, parameterized loops, shared local helpers) while keeping genuine rationale comments for subtle invariants.
4. **`rev-security` (Security, Privilege & GPL License Boundary)**
   - Audit privilege boundaries, shell safety, auth/secret handling, unauthenticated routes, and strict GPL isolation invariants.

## Phase 3 — Neutral Triage Judge (`verifier`)

Run a neutral `verifier` pass over all 4 lens outputs:
1. Deduplicate overlapping findings (merge IDs e.g. `CONCISE-1 + LOGIC-2`, keep highest severity).
2. Verify every cited `file:line` and claim against the actual branch code; drop false positives and out-of-scope pre-existing issues (note pre-existing follow-ups as `SKIP`).
3. Produce a crisp triage list partitioning findings into **APPLY** (warranted fixes within PR scope) and **SKIP** (not taken, with brief rationale).

## Phase 4 — Revise, Verify, Push & Comment

The branch owner executes all **APPLY** items:
1. Apply edits cleanly without expanding PR scope.
2. If behind `origin/main`, merge `origin/main` (if Drizzle schemas changed, check `cd server && npm run db:check` and `npm run db:rebase` if needed).
3. Re-run exact local verification for every touched code area after the final commit:
   - `server/`: `cd server && npm run format:check && npm run lint && npm run typecheck && npm test` (and `npm run build` / `npm run db:check` if applicable)
   - `server/frontend/`: `cd server/frontend && npm run check && npm test && npm run build`
   - `client/` / `scripts/`: `shellcheck $(find client/ scripts/ -name "*.sh")` and `bats client/tests/` (plus `bats scripts/tests/`)
   - `client/agent/`: `cd client/agent && npm run format:check && npm run lint && npm run typecheck && npm test`
   - `.github/workflows/*.yml`: `yaml.safe_load` + `bash -n` on extracted `run:` blocks
4. Commit, push to the PR branch, and post a structured `gh pr comment <N>` summary:
   - Header with short commit SHA
   - `#### Changes Applied` (numbered list tagged with lens IDs, file, and change)
   - `#### Suggestions Not Taken (with rationale)` (every skipped finding + concise reason)
   - `#### Verification` (exact commands and observed pass counts after the final commit)

---

## Repo-Specific Review Checklists

- **GPL / License Boundary (`CLAUDE.md`, `docs/licensing-analysis.md`, `.github/workflows/license-guard.yml`)**
  - No in-process GPL linkage; `timekpra` and `ansible-playbook` run strictly via subprocess (`execFile`/`spawn`/`ssh2`), `e2guardian` via config + reload, ActivityWatch & AdGuard Home via REST APIs only.
  - Docker image (`server/Dockerfile`) stays GPL-binary-free: `license-guard.yml` scans `/usr /usr/local/bin /bin /sbin /opt /app` (`-type f -perm /111`) for `ansible*`, `timekpr*`, `e2guardian*`, `adguardhome*`.
- **Shell Security (`#351` & Installers)**
  - Never write, `chown`, or `chmod` into unprivileged user `$HOME` as `root` (drop privileges or verify non-symlink path ownership).
  - Use `set -euo pipefail`, `mv -Tf` / `ln -sfT`, `mktemp -d` with single-exit `trap` cleanup, `--` before URLs/paths, and strict quoting.
  - Every `.sh` change passes `shellcheck` with 0 warnings and has real-execution Bats coverage in `client/tests/` or `scripts/tests/`.
- **Backend & Frontend Invariants**
  - TypeScript `strict: true` everywhere; no `any`, unchecked `as`, or `@ts-ignore`; validate all external inputs with Zod.
  - Server unit tests pass the 80% coverage gate; Drizzle migrations are timestamp-prefixed via `npm run db:generate` (never hand-numbered).
  - `server/frontend/src/lib/api/contract.ts` remains `import type`-only against server DTO modules (never importing runtime route barrels).
  - `/app` PWA `server/frontend/src/service-worker.ts` caches immutable `build`/`files` cache-first, serves `/app` network-first with offline shell fallback, and never intercepts `/api/*` or `/admin`.
- **CI Ruleset & Required Checks**
  - Keep changes green against required/core checks: `Unit tests`, `Lint (TypeScript)`, `SvelteKit build`, `Client agent (TypeScript)`, `Docker image build`, `Drizzle migration round-trip`, plus `ShellCheck`, `Shell tests (bats)`, `ansible-lint`, and `pre-commit hooks`.
- **Context-Bloat Guard**
  - Reject multi-paragraph PR histories or line-by-line narration in source/test files; keep docs, comments, and fixtures minimal and high-signal.

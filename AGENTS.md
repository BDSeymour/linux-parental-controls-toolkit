# AGENTS.md

**Read [`CLAUDE.md`](CLAUDE.md) first** — it is the authoritative engineering contract for this repository:

- **Stack & module layout**: TypeScript (`strict: true`, Node 22 ESM), Fastify 5 + Zod + Drizzle/SQLite (`server/`), SvelteKit 5 `adapter-static` (`server/frontend/`), client bash installers + Bats tests (`client/`), and TypeScript client bridge/agent (`client/agent/`).
- **License boundaries (non-negotiable)**: Keep strict GPL/MPL process, REST, and image boundaries — no in-process GPL/MPL linkage and no GPL binaries in the dashboard Docker image. Orchestrate `timekpra` and `ansible-playbook` strictly via subprocess, `e2guardian` via config files + reload, and ActivityWatch (MPL-2.0) / AdGuard Home via REST APIs ([`docs/licensing-analysis.md`](docs/licensing-analysis.md)).
- **Tamper-resistance ceiling**: [`docs/client-install.md`](docs/client-install.md) is the ceiling, not a baseline. Do not propose or add anti-tamper hooks, kernel/eBPF probes, obfuscation, or `/etc`/`/usr` lockdowns.
- **Branching & PR scope**: Develop on `claude/*` feature branches; keep PRs focused on one issue/milestone item and follow [`docs/proposed-tech-stack.md`](docs/proposed-tech-stack.md).

## Local verification by code area

Run the checks for every area your change touches before committing or pushing:

- **`server/`**:
  `cd server && npm run format:check && npm run lint && npm run typecheck && npm test`
- **`server/frontend/`** (ensure `cd server && npm ci` was run so `svelte-check` resolves shared `/api` Zod/Drizzle types):
  `cd server/frontend && npm run check && npm test && npm run build`
- **`client/`** (and `scripts/` shell changes):
  `shellcheck $(find client/ scripts/ -name "*.sh")` and `bats client/tests/` (plus `bats scripts/tests/` if touching `scripts/`)
- **`client/agent/`**:
  `cd client/agent && npm run format:check && npm run lint && npm run typecheck && npm test`

## PR review workflow

Use [`.agents/skills/pr-review-4lens/SKILL.md`](.agents/skills/pr-review-4lens/SKILL.md) for PR-scoped multi-agent review and revision (`#449`).
- For repo-wide cleanliness sweeps against `main`, see [`.claude/commands/code-review.md`](.claude/commands/code-review.md).
- Keep code, comments, docs, and test fixtures concise and signal-dense.

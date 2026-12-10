/**
 * Guards that the Phase-6 Ansible playbooks are packaged into the dashboard
 * image (#260).
 *
 * The first-run bootstrap (#259) syncs playbooks from an in-image read-only
 * source (`PCT_ANSIBLE_PLAYBOOK_SRC`, default `/app/ansible/playbooks`) into
 * the `/data` venv. That sync is a no-op unless the image actually ships the
 * playbooks. The image can't be built in unit tests, so these invariants
 * stand in for the build:
 *
 * - the `server/Dockerfile` `COPY`s `client/ansible/playbooks` to the exact
 *   path the runtime config defaults to (coupling packaging ↔ runtime),
 * - the playbook source dir ships the expected playbooks (the `COPY` source
 *   can't silently empty out),
 * - every non-stage `COPY` source resolves against the **repo root** build
 *   context (catches a context/path regression — the build context moved from
 *   `server/` to the repo root so the playbooks, which live outside `server/`,
 *   are reachable),
 * - the build sites (CI `docker-build`, nightly `license-guard`, `release`)
 *   build with the repo-root context and `-f server/Dockerfile`, so no single
 *   site can revert and silently drop the playbooks.
 *
 * The image-level "playbooks present" assertion runs per-PR in the CI
 * `docker-build` job (`docker run … test -f …/playbooks/activitywatch.yml`).
 *
 * Also guards the companion image/release workflow invariants in
 * `.github/workflows/license-guard.yml` and `.github/workflows/release.yml`.
 */
import { execFileSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { describe, expect, it } from "vitest";
import { parse } from "yaml";
import { z } from "zod";

import { loadSettings } from "../src/config.js";

const repoRoot = (rel: string): string => fileURLToPath(new URL(`../../${rel}`, import.meta.url));

const dockerfile = readFileSync(repoRoot("server/Dockerfile"), "utf8");

/** Playbooks the source dir is expected to ship (their absence breaks the COPY). */
const EXPECTED_PLAYBOOKS = [
  "activitywatch.yml",
  "apparmor-profiles.yml",
  "e2guardian-filtering.yml",
] as const;

/**
 * Parse `COPY <src...> <dest>` instructions, skipping `COPY --from=<stage>`
 * (those copy from a build stage, not the build context). Returns
 * `{ srcs, dest }` per instruction. Assumes single-line COPY instructions
 * (no backslash continuations) — true of server/Dockerfile today; revisit
 * this parser if a multi-line COPY is ever added.
 */
function copyInstructions(): { srcs: string[]; dest: string }[] {
  return dockerfile
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.startsWith("COPY ") && !line.includes("--from="))
    .map((line) => {
      const parts = line.slice("COPY ".length).trim().split(/\s+/);
      const dest = parts.at(-1) ?? "";
      return { srcs: parts.slice(0, -1), dest };
    });
}

describe("Phase-6 playbooks packaged into the image (#260)", () => {
  it("ships the expected playbooks at the COPY source dir", () => {
    const src = repoRoot("client/ansible/playbooks");
    expect(existsSync(src)).toBe(true);
    for (const pb of EXPECTED_PLAYBOOKS) {
      expect(existsSync(`${src}/${pb}`)).toBe(true);
    }
  });

  it("COPYs the playbooks to the path the runtime config defaults to", () => {
    const dest = loadSettings({}).ansiblePlaybookSourceDir;
    expect(dest).toBe("/app/ansible/playbooks");
    const copy = copyInstructions().find((c) => c.srcs.includes("client/ansible/playbooks"));
    expect(copy, "Dockerfile must COPY client/ansible/playbooks into the image").toBeDefined();
    expect(copy?.dest).toBe(dest);
  });

  it("resolves every build-context COPY source against the repo root", () => {
    // The build context is the repo root (-f server/Dockerfile), so sources are
    // repo-relative (e.g. `server/src`, `client/ansible/playbooks`). A leftover
    // `server/`-relative path (e.g. `src`) would not exist here and would break
    // the build — this catches that before CI does.
    for (const { srcs } of copyInstructions()) {
      for (const src of srcs) {
        expect(existsSync(repoRoot(src)), `COPY source not found at repo root: ${src}`).toBe(true);
      }
    }
  });

  it("builds every image site from the repo root with -f server/Dockerfile", () => {
    // Every site that builds the image — a single one left on the old `server/`
    // context would build an image WITHOUT the playbooks.
    const sites = [
      ".github/workflows/ci.yml",
      ".github/workflows/license-guard.yml",
      ".github/workflows/release.yml",
      "docker-compose.yml",
      "scripts/screenshots/run.sh",
    ];
    for (const site of sites) {
      const text = readFileSync(repoRoot(site), "utf8");
      // An explicit `server/Dockerfile` reference only appears once the context
      // moved off `server/` (the old form used `server/` as the context with an
      // implicit Dockerfile), so this proves the site was migrated.
      expect(text, `${site} must build with -f server/Dockerfile`).toContain("server/Dockerfile");
      // The legacy `server/`-only build context must be gone in any of its
      // forms (`context: server`, `context: ./server`, `context: /server`).
      expect(text, `${site} still uses the legacy server/ build context`).not.toMatch(
        /context:\s*\.?\/?server\b/,
      );
    }
  });
});

const workflowStepSchema = z.object({
  name: z.string().optional(),
  uses: z.string().optional(),
  run: z.string().optional(),
  with: z.record(z.string(), z.unknown()).optional(),
});
const workflowJobSchema = z.object({
  "timeout-minutes": z.number().optional(),
  steps: z.array(workflowStepSchema),
});
const workflowFileSchema = z.object({
  permissions: z.record(z.string(), z.string()).optional(),
  jobs: z.record(z.string(), workflowJobSchema),
});

describe("license-guard.yml — GPL binary scan safety", () => {
  const workflowText = readFileSync(repoRoot(".github/workflows/license-guard.yml"), "utf8");
  const workflow = workflowFileSchema.parse(parse(workflowText));
  const scanStep = workflow.jobs["check-gpl-binaries"]?.steps.find(
    (s) => s.name === "Scan for GPL binaries",
  );

  it("caps job duration with timeout-minutes and scopes token to contents: read", () => {
    expect(workflow.permissions).toEqual({ contents: "read" });
    const job = workflow.jobs["check-gpl-binaries"];
    expect(job, "license-guard.yml is missing check-gpl-binaries job").toBeDefined();
    expect(job?.["timeout-minutes"]).toBeGreaterThan(0);
    expect(job?.["timeout-minutes"]).toBeLessThanOrEqual(30);
  });

  it("overrides docker ENTRYPOINT with a timeout -k guard and scans /app and /usr/local/bin", () => {
    expect(scanStep, "Scan for GPL binaries step missing").toBeDefined();
    const run = scanStep?.run ?? "";

    // docker-entrypoint.sh ignores CMD args and runs node dist/main.js forever,
    // so the scan MUST override --entrypoint and bound execution with timeout -k.
    expect(run).toMatch(/timeout\s+-k\s+\d+\s+\d+\s+docker run\s+--rm\s+--entrypoint\s+\S+/);
    expect(run).toContain("/app");
    expect(run).toContain("/usr/local/bin");
    expect(run).toMatch(/-type f\s+(-perm \/111|-executable)/);
    // Do not mask a timed-out or broken docker run as a passing scan.
    expect(run).not.toContain("|| true");
  });

  it("runs the workflow's own find script: ignores non-executable /app assets and catches GPL executables", () => {
    const run = scanStep?.run ?? "";
    const scriptMatch = /--entrypoint\s+sh\s+\S+\s+-c\s+'([\s\S]+?)'/.exec(run);
    expect(
      scriptMatch,
      "could not extract sh -c scan script from license-guard.yml",
    ).not.toBeNull();
    const rawScript = scriptMatch?.[1] ?? "";
    const scanRoots = "/usr /usr/local/bin /bin /sbin /opt /app";
    expect(rawScript).toContain(scanRoots);

    const scratch = mkdtempSync(join(tmpdir(), "pct-license-guard-"));
    try {
      const create = (rel: string, mode: number): void => {
        const full = join(scratch, rel);
        mkdirSync(dirname(full), { recursive: true });
        writeFileSync(full, "#!/bin/sh\n");
        chmodSync(full, mode);
      };

      // Non-executable dashboard assets copied into /app that share GPL tool prefixes.
      create("app/dist/setup/ansible-venv.js", 0o644);
      create("app/dist/transport/ansible/e2guardian.js", 0o644);
      create("app/dist/transport/timekpr-mirror/index.js", 0o644);
      create("app/ansible/playbooks/e2guardian-filtering.yml", 0o644);
      create("app/ansible/playbooks/activitywatch.yml", 0o644);

      // Executable GPL binaries anywhere under the scanned roots must be caught.
      create("app/bin/ansible-playbook", 0o755);
      create("usr/local/bin/timekpra", 0o755);
      create("usr/sbin/e2guardian", 0o755);
      create("app/AdGuardHome", 0o755);
      create("app/AdGuardHome_linux_amd64", 0o755);

      const adaptedScript = rawScript.replace(scanRoots, `"${scratch}"`);
      const found = execFileSync("sh", ["-c", adaptedScript], { encoding: "utf8" })
        .trim()
        .split("\n")
        .map((line) => line.slice(scratch.length + 1))
        .sort();

      expect(found).toEqual([
        "app/AdGuardHome",
        "app/AdGuardHome_linux_amd64",
        "app/bin/ansible-playbook",
        "usr/local/bin/timekpra",
        "usr/sbin/e2guardian",
      ]);
    } finally {
      rmSync(scratch, { recursive: true, force: true });
    }
  });
});

describe("release.yml — dynamic GHCR image target", () => {
  const workflowText = readFileSync(repoRoot(".github/workflows/release.yml"), "utf8");
  const workflow = workflowFileSchema.parse(parse(workflowText));

  it("derives the GHCR image dynamically from github.repository with no hardcoded owner", () => {
    expect(workflowText.toLowerCase()).not.toContain("benseymourodb");
    const metaStep = workflow.jobs.release?.steps.find((s) =>
      (s.uses ?? "").startsWith("docker/metadata-action@"),
    );
    expect(metaStep, "release.yml is missing docker/metadata-action step").toBeDefined();
    expect(metaStep?.with?.images).toBe("ghcr.io/${{ github.repository }}");
  });
});

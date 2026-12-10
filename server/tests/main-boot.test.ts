/**
 * First-boot startup ordering tests for `src/main.ts` (`bootstrapApp`).
 *
 * Regression coverage for the fresh-`/data` SSH keygen race: `bootstrapApp`
 * must generate the server's Ed25519 key pair *before* `buildApp({ settings })`
 * runs, so `buildAppServices()` loads live SSH credentials on the very first
 * container boot (wiring `policyPush`'s `verifier`/`prober`/`adjustTimeToday`/
 * `pushPolicyNow` and a non-null `enforcementPipeline`) instead of permanently
 * falling back to the keyless stub until container restart.
 *
 * Also covers idempotent restart (never regenerating an existing key) and
 * graceful degradation when key generation fails on an unwritable volume.
 */
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { eq } from "drizzle-orm";
import type { FastifyInstance } from "fastify";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type {
  CreatePolicyPushTransportOptions,
  PolicyPushTransport,
} from "../src/transport/policy-push/index.js";

// Spy wrapper around the REAL `createPolicyPushTransport` so we can observe
// both (a) whether the SSH private key already existed on disk when
// `buildAppServices()` constructed the transport and (b) the exact live vs
// fallback `PolicyPushTransport` returned — without faking any production code.
interface ObservedTransportBuild {
  keyExistedBeforeBuild: boolean;
  transport: PolicyPushTransport;
}

const observedTransportBuilds = vi.hoisted((): ObservedTransportBuild[] => []);

vi.mock("../src/transport/policy-push/index.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/transport/policy-push/index.js")>();
  return {
    ...actual,
    createPolicyPushTransport(options: CreatePolicyPushTransportOptions): PolicyPushTransport {
      const keyExistedBeforeBuild = existsSync(options.settings.sshPrivateKeyPath);
      const transport = actual.createPolicyPushTransport(options);
      observedTransportBuilds.push({ keyExistedBeforeBuild, transport });
      return transport;
    },
  };
});

// Spy wrapper around the REAL `ensureServerSshKeyPair` so happy-path tests run
// real key generation on disk while the failure-path test can deterministically
// simulate an unwritable `/data` volume (e.g. `EROFS`) even when tests run as root.
vi.mock("../src/setup/ssh-keys.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/setup/ssh-keys.js")>();
  return {
    ...actual,
    ensureServerSshKeyPair: vi.fn(actual.ensureServerSshKeyPair),
  };
});

import { hashToken } from "../src/auth/secret-token.js";
import { loadSettings } from "../src/config.js";
import { bootstrapApp } from "../src/main.js";
import * as repo from "../src/policy/repository.js";
import { clients } from "../src/policy/schema.js";
import { ensureServerSshKeyPair } from "../src/setup/ssh-keys.js";

/** Collect structured JSON log lines written by pino. */
function collectStream(): {
  stream: { write(msg: string): void };
  lines: Record<string, unknown>[];
} {
  const lines: Record<string, unknown>[] = [];
  return {
    stream: {
      write(msg: string) {
        lines.push(JSON.parse(msg) as Record<string, unknown>);
      },
    },
    lines,
  };
}

/** Log in as the seeded admin and return a Cookie header for authenticated requests. */
async function adminCookie(app: FastifyInstance): Promise<string> {
  const res = await app.inject({
    method: "POST",
    url: "/api/auth/login",
    payload: { username: "admin", password: "test-password" },
  });
  expect(res.statusCode).toBe(200);
  const raw = res.headers["set-cookie"];
  const header = Array.isArray(raw) ? raw[0] : raw;
  expect(header).toBeDefined();
  return (header ?? "").split(";")[0] ?? "";
}

describe("bootstrapApp first-boot SSH keygen ordering", () => {
  let dataDir: string;
  const openApps: FastifyInstance[] = [];

  beforeEach(() => {
    dataDir = mkdtempSync(join(tmpdir(), "pct-main-boot-"));
    observedTransportBuilds.length = 0;
  });

  afterEach(async () => {
    while (openApps.length > 0) {
      const app = openApps.pop();
      if (app !== undefined) {
        await app.close();
      }
    }
    rmSync(dataDir, { recursive: true, force: true });
  });

  function freshSettings(overrides: Record<string, string> = {}) {
    return loadSettings({
      DATABASE_URL: join(dataDir, "policy.sqlite"),
      PCT_SSH_PRIVATE_KEY_PATH: join(dataDir, "secrets", "ssh", "id_ed25519"),
      PCT_SSH_PUBLIC_KEY_PATH: join(dataDir, "secrets", "ssh", "id_ed25519.pub"),
      PCT_ANSIBLE_DIR: join(dataDir, "ansible"),
      PCT_LOG_LEVEL: "info",
      PCT_SECRET_KEY: "boot-test-secret-key",
      PCT_ADMIN_USERNAME: "admin",
      PCT_ADMIN_PASSWORD: "test-password",
      ...overrides,
    });
  }

  it("generates the SSH keypair before buildApp reads it and wires live SSH transport + enforcementPipeline on first boot", async () => {
    const settings = freshSettings();
    // Precondition: brand-new /data volume with no pre-existing SSH keys.
    expect(existsSync(settings.sshPrivateKeyPath)).toBe(false);
    expect(existsSync(settings.sshPublicKeyPath)).toBe(false);

    const { stream, lines } = collectStream();
    const app = bootstrapApp({ settings, appOptions: { loggerStream: stream } });
    openApps.push(app);
    await app.ready();

    // Key pair was generated on disk with restrictive permissions.
    expect(existsSync(settings.sshPrivateKeyPath)).toBe(true);
    expect(existsSync(settings.sshPublicKeyPath)).toBe(true);
    expect(statSync(settings.sshPrivateKeyPath).mode & 0o777).toBe(0o600);
    expect(statSync(settings.sshPublicKeyPath).mode & 0o777).toBe(0o644);

    // Crucial ordering invariant: the key already existed BEFORE buildAppServices()
    // called createPolicyPushTransport(), so the live SSH transport was wired.
    expect(observedTransportBuilds).toHaveLength(1);
    const observed = observedTransportBuilds[0];
    expect(observed?.keyExistedBeforeBuild).toBe(true);
    expect(observed?.transport.verifier).toBeDefined();
    expect(observed?.transport.prober).toBeDefined();
    expect(observed?.transport.adjustTimeToday).toBeDefined();
    expect(observed?.transport.pushPolicyNow).toBeDefined();

    // Enforcement pipeline is also constructed on the very first boot.
    expect(app.enforcementPipeline).not.toBeNull();

    // Structured logs report first-run generation and never emit the keyless fallback warning.
    expect(lines.some((l) => l.msg === "generated server SSH key pair (first run)")).toBe(true);
    expect(
      lines.some((l) => typeof l.msg === "string" && l.msg.includes("SSH private key not found")),
    ).toBe(false);

    // End-to-end HTTP confirmation: live transport routes reach targeting checks
    // (409 no_linked_clients) instead of failing with 503 transport_unavailable.
    const cookie = await adminCookie(app);
    const userId = repo.createUser(app.db, { displayName: "Alice" }).id;

    const pushRes = await app.inject({
      method: "POST",
      url: `/api/users/${userId}/policy-push`,
      headers: { cookie },
      payload: {},
    });
    expect(pushRes.statusCode).toBe(409);
    expect(pushRes.json().error.code).toBe("no_linked_clients");

    const timeTodayRes = await app.inject({
      method: "POST",
      url: `/api/users/${userId}/time-today`,
      headers: { cookie },
      payload: { deltaSeconds: 900 },
    });
    expect(timeTodayRes.statusCode).toBe(409);
    expect(timeTodayRes.json().error.code).toBe("no_linked_clients");
  });

  it("preserves the existing key across restarts and still wires live transport", async () => {
    const settings = freshSettings();

    const firstApp = bootstrapApp({
      settings,
      appOptions: { loggerStream: collectStream().stream },
    });
    await firstApp.ready();
    const firstPrivateKey = readFileSync(settings.sshPrivateKeyPath, "utf8");
    await firstApp.close();

    observedTransportBuilds.length = 0;
    const { stream, lines } = collectStream();
    const secondApp = bootstrapApp({ settings, appOptions: { loggerStream: stream } });
    openApps.push(secondApp);
    await secondApp.ready();

    expect(readFileSync(settings.sshPrivateKeyPath, "utf8")).toBe(firstPrivateKey);
    expect(observedTransportBuilds[0]?.keyExistedBeforeBuild).toBe(true);
    expect(observedTransportBuilds[0]?.transport.verifier).toBeDefined();
    expect(secondApp.enforcementPipeline).not.toBeNull();
    expect(lines.some((l) => l.msg === "server SSH key already present; not regenerating")).toBe(
      true,
    );
  });

  it("degrades gracefully without crashing when SSH keygen fails on an unwritable volume", async () => {
    const settings = freshSettings();
    vi.mocked(ensureServerSshKeyPair).mockImplementationOnce(() => {
      throw new Error("EROFS: read-only file system, mkdir '/data/secrets/ssh'");
    });

    const { stream, lines } = collectStream();
    const app = bootstrapApp({ settings, appOptions: { loggerStream: stream } });
    openApps.push(app);
    await app.ready();

    // Server still starts and answers health probes.
    const healthRes = await app.inject({ method: "GET", url: "/healthz" });
    expect(healthRes.statusCode).toBe(200);
    expect(healthRes.json()).toEqual({ status: "ok" });

    // Transport and enforcement pipeline degrade cleanly to the keyless fallback.
    expect(observedTransportBuilds).toHaveLength(1);
    const observed = observedTransportBuilds[0];
    expect(observed?.keyExistedBeforeBuild).toBe(false);
    expect(observed?.transport.verifier).toBeUndefined();
    expect(observed?.transport.prober).toBeUndefined();
    expect(observed?.transport.adjustTimeToday).toBeUndefined();
    expect(observed?.transport.pushPolicyNow).toBeUndefined();
    expect(app.enforcementPipeline).toBeNull();

    // Keygen error is logged via structured pino error log (level 50).
    const errorLine = lines.find(
      (l) =>
        l.level === 50 && l.msg === "server SSH key bootstrap failed; continuing without a key",
    );
    expect(errorLine).toBeDefined();
    expect(errorLine?.err).toBeDefined();

    // Verify-connection surfaces 503 verification_unavailable in the degraded mode.
    const clientToken = "degraded-boot-client-token";
    const clientId = repo.createClient(app.db, {
      hostname: "kid-pc.local",
      sshUser: "pct-agent",
    }).id;
    app.db
      .update(clients)
      .set({ bearerTokenHash: hashToken(clientToken) })
      .where(eq(clients.id, clientId))
      .run();

    const verifyRes = await app.inject({
      method: "POST",
      url: `/api/clients/${clientId}/verify-connection`,
      headers: { authorization: `Bearer ${clientToken}` },
    });
    expect(verifyRes.statusCode).toBe(503);
    expect(verifyRes.json().error.code).toBe("verification_unavailable");
  });
});

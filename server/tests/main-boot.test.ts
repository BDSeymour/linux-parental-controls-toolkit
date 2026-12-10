/**
 * Boot-ordering tests for `bootstrapApp` (`src/main.ts`): first-boot SSH keygen
 * before `buildApp()`, idempotent restarts, and graceful keyless degradation.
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

// Spy around the real `createPolicyPushTransport` to record whether the private
// key already existed on disk when `buildAppServices()` constructed it.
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

// Spy around the real `ensureServerSshKeyPair` so happy paths write real keys
// while the failure test simulates an unwritable volume even when run as root.
vi.mock("../src/setup/ssh-keys.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/setup/ssh-keys.js")>();
  return {
    ...actual,
    ensureServerSshKeyPair: vi.fn(actual.ensureServerSshKeyPair),
  };
});

import { hashToken } from "../src/auth/secret-token.js";
import { loadSettings, type Settings } from "../src/config.js";
import { bootstrapApp } from "../src/main.js";
import * as repo from "../src/policy/repository.js";
import { clients } from "../src/policy/schema.js";
import { ensureServerSshKeyPair } from "../src/setup/ssh-keys.js";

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
    try {
      while (openApps.length > 0) {
        const app = openApps.pop();
        if (app !== undefined) {
          await app.close();
        }
      }
    } finally {
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  function freshSettings(): Settings {
    return loadSettings({
      DATABASE_URL: join(dataDir, "policy.sqlite"),
      PCT_SSH_PRIVATE_KEY_PATH: join(dataDir, "secrets", "ssh", "id_ed25519"),
      PCT_SSH_PUBLIC_KEY_PATH: join(dataDir, "secrets", "ssh", "id_ed25519.pub"),
      PCT_ANSIBLE_DIR: join(dataDir, "ansible"),
      PCT_LOG_LEVEL: "info",
      PCT_SECRET_KEY: "boot-test-secret-key",
      PCT_ADMIN_USERNAME: "admin",
      PCT_ADMIN_PASSWORD: "test-password",
    });
  }

  async function bootApp(
    settings: Settings,
  ): Promise<{ app: FastifyInstance; lines: Record<string, unknown>[] }> {
    const lines: Record<string, unknown>[] = [];
    const app = bootstrapApp({
      settings,
      appOptions: {
        loggerStream: {
          write(msg: string) {
            lines.push(JSON.parse(msg) as Record<string, unknown>);
          },
        },
      },
    });
    openApps.push(app);
    await app.ready();
    return { app, lines };
  }

  async function closeTrackedApp(app: FastifyInstance): Promise<void> {
    const idx = openApps.indexOf(app);
    if (idx !== -1) openApps.splice(idx, 1);
    await app.close();
  }

  it("generates the SSH keypair before buildApp reads it and wires live SSH transport + enforcementPipeline on first boot", async () => {
    const settings = freshSettings();
    expect(existsSync(settings.sshPrivateKeyPath)).toBe(false);
    expect(existsSync(settings.sshPublicKeyPath)).toBe(false);

    const { app, lines } = await bootApp(settings);

    expect(statSync(settings.sshPrivateKeyPath).mode & 0o777).toBe(0o600);
    expect(statSync(settings.sshPublicKeyPath).mode & 0o777).toBe(0o644);

    expect(observedTransportBuilds).toHaveLength(1);
    const observed = observedTransportBuilds[0];
    expect(observed?.keyExistedBeforeBuild).toBe(true);
    expect(observed?.transport.verifier).toBeDefined();
    expect(observed?.transport.prober).toBeDefined();
    expect(observed?.transport.adjustTimeToday).toBeDefined();
    expect(observed?.transport.pushPolicyNow).toBeDefined();
    expect(app.enforcementPipeline).not.toBeNull();

    expect(lines.some((l) => l.msg === "generated server SSH key pair (first run)")).toBe(true);
    expect(
      lines.some((l) => typeof l.msg === "string" && l.msg.includes("SSH private key not found")),
    ).toBe(false);

    // Live transport routes reach targeting checks (409) instead of 503 transport_unavailable.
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

    const { app: firstApp } = await bootApp(settings);
    let firstPrivateKey: string;
    try {
      firstPrivateKey = readFileSync(settings.sshPrivateKeyPath, "utf8");
    } finally {
      await closeTrackedApp(firstApp);
    }

    observedTransportBuilds.length = 0;
    const { app: secondApp, lines } = await bootApp(settings);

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

    const { app, lines } = await bootApp(settings);

    const healthRes = await app.inject({ method: "GET", url: "/healthz" });
    expect(healthRes.statusCode).toBe(200);
    expect(healthRes.json()).toEqual({ status: "ok" });

    expect(observedTransportBuilds).toHaveLength(1);
    const observed = observedTransportBuilds[0];
    expect(observed?.keyExistedBeforeBuild).toBe(false);
    expect(observed?.transport.verifier).toBeUndefined();
    expect(observed?.transport.prober).toBeUndefined();
    expect(observed?.transport.adjustTimeToday).toBeUndefined();
    expect(observed?.transport.pushPolicyNow).toBeUndefined();
    expect(app.enforcementPipeline).toBeNull();

    const errorLine = lines.find(
      (l) =>
        l.level === 50 && l.msg === "server SSH key bootstrap failed; continuing without a key",
    );
    expect(errorLine).toBeDefined();
    expect(errorLine?.err).toBeDefined();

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

/**
 * End-to-end tests for the Phase-2 stub transport seam (#54): drive real #51
 * policy mutations through `app.inject()` (with a genuine admin session) and
 * assert the structured `transport/stub` "would push" line — one per affected
 * client — that the stub logs in lieu of an SSH/Ansible dispatch.
 */
import type { InjectOptions } from "fastify";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { SESSION_COOKIE } from "../../src/auth/session.js";
import { loadSettings } from "../../src/config.js";
import {
  createLinuxPolicyRunner,
  createPlatformRunnerRegistry,
  createPolicyPushDispatcher,
  createPolicyPushExecutor,
} from "../../src/transport/policy-push/index.js";
import { PUSH_STUB_COMPONENT, PUSH_STUB_MESSAGE } from "../../src/transport/stub.js";
import { buildTestApp, type TestApp } from "../helpers/app.js";
import { testDb } from "../helpers/db.js";

/** Settings with a secret, a seeded admin, and `info` logging (so the stub's
 * `info` lines reach the capture stream). */
function configuredSettings() {
  return loadSettings({
    PCT_LOG_LEVEL: "info",
    PCT_SECRET_KEY: "push-stub-test-secret",
    PCT_ADMIN_USERNAME: "ben",
    PCT_ADMIN_PASSWORD: "hunter2",
  });
}

function sessionCookie(res: { headers: Record<string, unknown> }): string {
  const raw = res.headers["set-cookie"];
  const headers = Array.isArray(raw) ? (raw as string[]) : [String(raw ?? "")];
  const match = headers.find((h) => h.startsWith(`${SESSION_COOKIE}=`));
  if (match === undefined) throw new Error("no session cookie set");
  return match.split(";")[0] ?? "";
}

describe("stub transport push on policy change (#54)", () => {
  let harness: TestApp;
  let cookie: string;
  let lines: Record<string, unknown>[];

  beforeEach(async () => {
    lines = [];
    harness = buildTestApp({
      appOptions: {
        settings: configuredSettings(),
        loggerStream: {
          write(msg: string) {
            lines.push(JSON.parse(msg) as Record<string, unknown>);
          },
        },
      },
    });
    await harness.app.ready(); // triggers first-admin bootstrap
    const login = await harness.app.inject({
      method: "POST",
      url: "/api/auth/login",
      payload: { username: "ben", password: "hunter2" },
    });
    cookie = sessionCookie(login);
  });

  afterEach(async () => {
    await harness.close();
  });

  function auth(opts: InjectOptions) {
    return harness.app.inject({ ...opts, headers: { ...opts.headers, cookie } });
  }

  /** Stub "would push" lines emitted so far, optionally filtered by reason. */
  function pushLines(reason?: string): Record<string, unknown>[] {
    return lines.filter(
      (l) =>
        l.component === PUSH_STUB_COMPONENT &&
        l.msg === PUSH_STUB_MESSAGE &&
        (reason === undefined || l.reason === reason),
    );
  }

  async function makeUserAndClient(): Promise<{ userId: number; clientId: number }> {
    const userId = (
      await auth({ method: "POST", url: "/api/users", payload: { displayName: "Alice" } })
    ).json().id;
    const clientId = (
      await auth({
        method: "POST",
        url: "/api/clients",
        payload: { hostname: "mint-01", sshUser: "pct-agent" },
      })
    ).json().id;
    return { userId, clientId };
  }

  it("logs a client.created push targeting the new client with a null user", async () => {
    const created = (
      await auth({
        method: "POST",
        url: "/api/clients",
        payload: { hostname: "mint-01", sshUser: "pct-agent" },
      })
    ).json();

    const pushed = pushLines("client.created");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId: created.id,
      userId: null,
      reason: "client.created",
      detail: { hostname: "mint-01", sshUser: "pct-agent" },
    });
  });

  it("emits no push line when a user is created with no client links", async () => {
    await auth({ method: "POST", url: "/api/users", payload: { displayName: "Alice" } });
    expect(pushLines("user.created")).toHaveLength(0);
  });

  it("logs a link.upserted push for the affected user/client pair", async () => {
    const { userId, clientId } = await makeUserAndClient();

    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${clientId}`,
      payload: { osUsername: "alice", osUserRef: "1001" },
    });

    const pushed = pushLines("link.upserted");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "link.upserted",
      detail: { osUsername: "alice", osUserRef: "1001" },
    });
  });

  it("logs a user.updated push for every client the user is linked to", async () => {
    const { userId, clientId } = await makeUserAndClient();
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${clientId}`,
      payload: { osUsername: "alice", osUserRef: "1001" },
    });

    await auth({
      method: "PATCH",
      url: `/api/users/${userId}`,
      payload: { displayName: "Alice Renamed" },
    });

    const pushed = pushLines("user.updated");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "user.updated",
      detail: { displayName: "Alice Renamed" },
    });
  });

  it("fans a user.updated push out to every client the user is linked to", async () => {
    const { userId, clientId } = await makeUserAndClient();
    const secondClientId = (
      await auth({
        method: "POST",
        url: "/api/clients",
        payload: { hostname: "mint-02", sshUser: "pct-agent" },
      })
    ).json().id;
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${clientId}`,
      payload: { osUsername: "alice", osUserRef: "1001" },
    });
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${secondClientId}`,
      payload: { osUsername: "alice", osUserRef: "1002" },
    });

    await auth({
      method: "PATCH",
      url: `/api/users/${userId}`,
      payload: { displayName: "Alice Renamed" },
    });

    const pushed = pushLines("user.updated");
    expect(pushed).toHaveLength(2);
    expect(new Set(pushed.map((l) => l.clientId))).toEqual(new Set([clientId, secondClientId]));
    for (const line of pushed) {
      expect(line).toMatchObject({
        userId,
        reason: "user.updated",
        detail: { displayName: "Alice Renamed" },
      });
    }
  });

  it("logs a user.deleted push for each linked client (resolved before cascade)", async () => {
    const { userId, clientId } = await makeUserAndClient();
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${clientId}`,
      payload: { osUsername: "alice", osUserRef: "1001" },
    });

    await auth({ method: "DELETE", url: `/api/users/${userId}` });

    const pushed = pushLines("user.deleted");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "user.deleted",
      detail: { osUsername: "alice", osUserRef: "1001" },
    });
  });

  it("logs a link.deleted push when a link is removed", async () => {
    const { userId, clientId } = await makeUserAndClient();
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${clientId}`,
      payload: { osUsername: "alice", osUserRef: "1001" },
    });

    await auth({ method: "DELETE", url: `/api/users/${userId}/clients/${clientId}` });

    const pushed = pushLines("link.deleted");
    expect(pushed).toHaveLength(1);
    // The detail carries the OS account name captured before the link
    // cascaded away, so the live executor can unmanage it on the client (#253).
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "link.deleted",
      detail: { osUsername: "alice", osUserRef: "1001" },
    });
  });

  /** A user linked to one client, ready for user-scoped policy pushes (#148). */
  async function linkedUser(): Promise<{ userId: number; clientId: number }> {
    const { userId, clientId } = await makeUserAndClient();
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${clientId}`,
      payload: { osUsername: "alice", osUserRef: "1001" },
    });
    return { userId, clientId };
  }

  it("logs a budget.created push to each linked client (#148)", async () => {
    const { userId, clientId } = await linkedUser();
    const budget = (
      await auth({
        method: "POST",
        url: "/api/budgets",
        payload: { userId, scope: "overall", window: "daily", secondsAllowed: 7200 },
      })
    ).json();

    const pushed = pushLines("budget.created");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "budget.created",
      detail: { budgetId: budget.id, scope: "overall", secondsAllowed: 7200 },
    });
  });

  it("logs a budget.deleted push (clients resolved before the row is gone)", async () => {
    const { userId, clientId } = await linkedUser();
    const budget = (
      await auth({
        method: "POST",
        url: "/api/budgets",
        payload: { userId, scope: "overall", window: "daily", secondsAllowed: 1 },
      })
    ).json();

    await auth({ method: "DELETE", url: `/api/budgets/${budget.id}` });

    const pushed = pushLines("budget.deleted");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({ clientId, userId, reason: "budget.deleted" });
  });

  it("logs a budget.updated push carrying the budget id to each linked client", async () => {
    const { userId, clientId } = await linkedUser();
    const budget = (
      await auth({
        method: "POST",
        url: "/api/budgets",
        payload: { userId, scope: "overall", window: "daily", secondsAllowed: 7200 },
      })
    ).json();

    await auth({
      method: "PATCH",
      url: `/api/budgets/${budget.id}`,
      payload: { secondsAllowed: 3600 },
    });

    const pushed = pushLines("budget.updated");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "budget.updated",
      detail: { budgetId: budget.id, secondsAllowed: 3600 },
    });
  });

  it("logs a schedule.deleted push (clients resolved before the row is gone)", async () => {
    const { userId, clientId } = await linkedUser();
    const schedule = (
      await auth({
        method: "POST",
        url: "/api/schedules",
        payload: { userId, targetKind: "overall", action: "deny" },
      })
    ).json();

    await auth({ method: "DELETE", url: `/api/schedules/${schedule.id}` });

    const pushed = pushLines("schedule.deleted");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "schedule.deleted",
      detail: { scheduleId: schedule.id },
    });
  });

  it("logs schedule.created and exception.created pushes to the linked client", async () => {
    const { userId, clientId } = await linkedUser();
    await auth({
      method: "POST",
      url: "/api/schedules",
      payload: { userId, targetKind: "overall", action: "deny" },
    });
    await auth({
      method: "POST",
      url: "/api/exceptions",
      payload: {
        userId,
        targetKind: "overall",
        action: "allow",
        expiresAt: "2026-07-01T00:00:00.000Z",
      },
    });

    const sched = pushLines("schedule.created");
    expect(sched).toHaveLength(1);
    expect(sched[0]).toMatchObject({ clientId, userId, reason: "schedule.created" });

    const exc = pushLines("exception.created");
    expect(exc).toHaveLength(1);
    expect(exc[0]).toMatchObject({ clientId, userId, reason: "exception.created" });
  });

  it("logs a notification.upserted push to each linked client (#104)", async () => {
    const { userId, clientId } = await linkedUser();

    await auth({
      method: "PUT",
      url: `/api/users/${userId}/notification-policy`,
      payload: {
        enabled: false,
        soundProfile: "prominent",
        graceSeconds: 0,
        cadenceOverrides: { "activity:1": { warningMinutes: [15, 10, 5] } },
      },
    });

    const pushed = pushLines("notification.upserted");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({
      clientId,
      userId,
      reason: "notification.upserted",
      // The full effective policy is carried so the cached client copy isn't
      // missing the cadence override the user just changed (#100/#103).
      detail: {
        enabled: false,
        soundProfile: "prominent",
        graceSeconds: 0,
        cadenceOverrides: { "activity:1": { warningMinutes: [15, 10, 5] } },
      },
    });
  });

  it("logs a notification.deleted push (clients resolved before the row is gone)", async () => {
    const { userId, clientId } = await linkedUser();
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/notification-policy`,
      payload: { enabled: false },
    });

    await auth({ method: "DELETE", url: `/api/users/${userId}/notification-policy` });

    const pushed = pushLines("notification.deleted");
    expect(pushed).toHaveLength(1);
    expect(pushed[0]).toMatchObject({ clientId, userId, reason: "notification.deleted" });
  });

  it("does not push for activity/group definitions (no per-client effect)", async () => {
    await auth({ method: "POST", url: "/api/activities", payload: { kind: "app", matcher: "x" } });
    await auth({ method: "POST", url: "/api/activity-groups", payload: { name: "G" } });
    expect(pushLines().length).toBe(0);
  });

  it("does not emit a stub line for reads or rejected writes", async () => {
    const before = pushLines().length;

    await auth({ method: "GET", url: "/api/users" });
    // Invalid timezone → 400, short-circuited before the handler.
    const bad = await auth({
      method: "POST",
      url: "/api/users",
      payload: { displayName: "Alice", tz: "Mars/Phobos" },
    });
    expect(bad.statusCode).toBe(400);
    // Anonymous write → 401, guarded before the handler.
    const anon = await harness.app.inject({
      method: "POST",
      url: "/api/clients",
      payload: { hostname: "nope", sshUser: "pct-agent" },
    });
    expect(anon.statusCode).toBe(401);

    expect(pushLines().length).toBe(before);
  });
});

describe("DELETE /api/users/:id live unmanage wiring (#444)", () => {
  let harness: TestApp;
  let cookie: string;
  let calls: { hostname: string; username: string; calls: string[] }[];

  beforeEach(async () => {
    calls = [];
    const db = testDb();
    const registry = createPlatformRunnerRegistry([
      createLinuxPolicyRunner({
        buildClient: ({ client, username }) => {
          const rec = { hostname: client.hostname, username, calls: [] as string[] };
          calls.push(rec);
          return {
            setTimeLimits: async (d) => void rec.calls.push(`setTimeLimits:${d.join(",")}`),
            setTimeLimitWeek: async (s) => void rec.calls.push(`setTimeLimitWeek:${s}`),
            setTimeLimitMonth: async (s) => void rec.calls.push(`setTimeLimitMonth:${s}`),
            setWeeklyAllowedHours: async (w) =>
              void rec.calls.push(`setWeeklyAllowedHours:${w.size}`),
          };
        },
      }),
    ]);
    const executor = createPolicyPushExecutor({ db, registry, defaultTz: "UTC" });
    harness = buildTestApp({
      db,
      appOptions: {
        settings: loadSettings({
          PCT_LOG_LEVEL: "silent",
          PCT_SECRET_KEY: "push-stub-test-secret",
          PCT_ADMIN_USERNAME: "ben",
          PCT_ADMIN_PASSWORD: "hunter2",
        }),
        policyPush: {
          dispatcher: createPolicyPushDispatcher({
            db,
            executor,
            log: {
              child: () => ({ info: vi.fn(), error: vi.fn() }),
            } as unknown as Parameters<typeof createPolicyPushDispatcher>[0]["log"],
          }),
          pushPolicyNow: async () => ({ results: [] }),
          dispose: () => undefined,
        },
      },
    });
    await harness.app.ready();
    const login = await harness.app.inject({
      method: "POST",
      url: "/api/auth/login",
      payload: { username: "ben", password: "hunter2" },
    });
    cookie = sessionCookie(login);
  });

  afterEach(async () => {
    await harness.close();
  });

  function auth(opts: InjectOptions) {
    return harness.app.inject({ ...opts, headers: { ...opts.headers, cookie } });
  }

  it("unmanages every linked client when a user is deleted", async () => {
    const userId = (
      await auth({ method: "POST", url: "/api/users", payload: { displayName: "Alice" } })
    ).json().id;
    const c1 = (
      await auth({
        method: "POST",
        url: "/api/clients",
        payload: { hostname: "mint-01", sshUser: "pct-agent" },
      })
    ).json().id;
    const c2 = (
      await auth({
        method: "POST",
        url: "/api/clients",
        payload: { hostname: "mint-02", sshUser: "pct-agent" },
      })
    ).json().id;
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${c1}`,
      payload: { osUsername: "alice1", osUserRef: "1001" },
    });
    await auth({
      method: "PUT",
      url: `/api/users/${userId}/clients/${c2}`,
      payload: { osUsername: "alice2", osUserRef: "1002" },
    });
    calls.length = 0;

    const del = await auth({ method: "DELETE", url: `/api/users/${userId}` });
    expect(del.statusCode).toBe(204);

    await vi.waitFor(() => {
      expect(calls).toHaveLength(2);
    });
    expect(calls).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          hostname: "mint-01",
          username: "alice1",
          calls: [
            "setTimeLimits:86400,86400,86400,86400,86400,86400,86400",
            "setTimeLimitWeek:604800",
            "setTimeLimitMonth:2678400",
            "setWeeklyAllowedHours:7",
          ],
        }),
        expect.objectContaining({
          hostname: "mint-02",
          username: "alice2",
          calls: [
            "setTimeLimits:86400,86400,86400,86400,86400,86400,86400",
            "setTimeLimitWeek:604800",
            "setTimeLimitMonth:2678400",
            "setWeeklyAllowedHours:7",
          ],
        }),
      ]),
    );
  });

  it("handles deleting a user with zero links cleanly", async () => {
    const userId = (
      await auth({ method: "POST", url: "/api/users", payload: { displayName: "Unlinked" } })
    ).json().id;

    const del = await auth({ method: "DELETE", url: `/api/users/${userId}` });
    expect(del.statusCode).toBe(204);
    await Promise.resolve();
    expect(calls).toHaveLength(0);
  });
});

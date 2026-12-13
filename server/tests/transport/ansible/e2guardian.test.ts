/**
 * Unit tests for the e2guardian filter-plan generation + push wiring (#90) —
 * the `playbook-generation` tier in `docs/testing.md`. No `ansible-playbook` is
 * spawned; the runner is an injected stub. Live behaviour is a Molecule
 * integration test tracked separately (see the issue linked from the PR).
 */
import { describe, expect, it, vi } from "vitest";

import {
  addActivityToGroup,
  addUserToGroup,
  createActivity,
  createActivityGroup,
  createClient,
  createGroupSchedule,
  createSchedule,
  createUser,
  createUserGroup,
  upsertLink,
} from "../../../src/policy/repository.js";
import {
  AnsiblePlaybookFailedError,
  AnsibleUnavailableError,
  AnsibleUnreachableError,
} from "../../../src/transport/ansible/errors.js";
import {
  buildE2guardianPlan,
  DEFAULT_PROXY_PORT,
  E2GUARDIAN_PLAYBOOK,
  e2guardianTimeTag,
  pushE2guardianFiltering,
  type E2guardianPlan,
} from "../../../src/transport/ansible/e2guardian.js";
import type {
  AnsibleHost,
  AnsibleRunner,
  AnsibleRunResult,
  RunPlaybookOptions,
} from "../../../src/transport/ansible/index.js";
import type { AuditEntry, AuditSink } from "../../../src/transport/audit/index.js";
import { testDb, type TestDb } from "../../helpers/db.js";

/**
 * Link a fresh supervised user to `clientId` and return their id. `uid` is the
 * Linux uid; it is stored as the string `os_user_ref` the link model uses (#230).
 */
function addLinkedUser(
  db: TestDb,
  clientId: number,
  displayName: string,
  osUsername: string,
  uid: number,
): number {
  const userId = createUser(db, { displayName }).id;
  upsertLink(db, userId, clientId, { osUsername, osUserRef: String(uid) });
  return userId;
}

/** Run a test body against a fresh DB with one client and Alice (uid 1001), always closing the DB. */
function withSingleUser(fn: (ctx: { db: TestDb; clientId: number; alice: number }) => void): void {
  const db = testDb();
  try {
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    fn({ db, clientId, alice });
  } finally {
    db.$client.close();
  }
}

describe("buildE2guardianPlan", () => {
  it("collects a user's always-on domain denies into a deterministic filter group", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);

    const youtube = createActivity(db, { kind: "domain", matcher: "youtube.com" });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: youtube.id,
      action: "deny",
    });

    const plan = buildE2guardianPlan(db, clientId);

    expect(plan.proxyPort).toBe(DEFAULT_PROXY_PORT);
    expect(plan.redirectPorts).toEqual([80, 443]);
    expect(plan.users).toEqual([
      {
        osUsername: "alice",
        osUserRef: "1001",
        filterGroup: 2,
        listenPort: DEFAULT_PROXY_PORT + 1,
        bannedSites: ["youtube.com"],
        windows: [],
      },
    ]);
    db.$client.close();
  });

  it("expands a group-targeted deny to its domain members (apps ignored), deduped + sorted", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);

    const group = createActivityGroup(db, { name: "Distractions" });
    const fb = createActivity(db, { kind: "domain", matcher: "facebook.com" });
    const ig = createActivity(db, { kind: "domain", matcher: "instagram.com" });
    const steam = createActivity(db, { kind: "app", matcher: "steam" });
    addActivityToGroup(db, group.id, fb.id);
    addActivityToGroup(db, group.id, ig.id);
    addActivityToGroup(db, group.id, steam.id);

    // Plus a direct domain deny that overlaps instagram → deduped.
    const ig2 = createActivity(db, { kind: "domain", matcher: "instagram.com" });
    createSchedule(db, { userId: alice, targetKind: "group", targetId: group.id, action: "deny" });
    createSchedule(db, { userId: alice, targetKind: "activity", targetId: ig2.id, action: "deny" });

    const plan = buildE2guardianPlan(db, clientId);

    expect(plan.users[0]?.bannedSites).toEqual(["facebook.com", "instagram.com"]);
    db.$client.close();
  });

  it("ignores allow/extend rules (including active date-scoped ones) and out-of-range denies", () => {
    withSingleUser(({ db, clientId, alice }) => {
      const tiktok = createActivity(db, { kind: "domain", matcher: "tiktok.com" });
      const news = createActivity(db, { kind: "domain", matcher: "news.example" });
      const games = createActivity(db, { kind: "domain", matcher: "games.example" });
      const range = {
        effectiveFrom: new Date("2026-01-01T00:00:00Z"),
        effectiveTo: new Date("2026-12-31T00:00:00Z"),
      };

      // Always-on allow, active date-scoped allow, and active date-scoped recurring extend.
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: tiktok.id,
        action: "allow",
      });
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: games.id,
        action: "allow",
        ...range,
      });
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: games.id,
        action: "extend",
        recurrenceDays: 0b0011111,
        recurrenceStartMinute: 16 * 60,
        recurrenceEndMinute: 18 * 60,
        ...range,
      });
      // Out-of-range date-scoped deny (starts after `at`).
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: news.id,
        action: "deny",
        effectiveFrom: new Date("2026-09-01T00:00:00Z"),
      });

      expect(
        buildE2guardianPlan(db, clientId, { at: new Date("2026-06-15T12:00:00Z") }).users,
      ).toEqual([]);
    });
  });

  it("gates date-scoped non-recurring denies on [effective_from, effective_to) including open bounds (#385)", () => {
    withSingleUser(({ db, clientId, alice }) => {
      const social = createActivity(db, { kind: "domain", matcher: "social.example" });
      const news = createActivity(db, { kind: "domain", matcher: "news.example" });
      const start = new Date("2026-06-01T00:00:00Z");
      const end = new Date("2026-09-01T00:00:00Z");

      // Open-ended upper bound (effectiveFrom only).
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: news.id,
        action: "deny",
        effectiveFrom: start,
      });
      // Open-ended lower bound (effectiveTo only).
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: social.id,
        action: "deny",
        effectiveTo: end,
      });

      // Before `start`: only `social.example` is active.
      const beforeStart = buildE2guardianPlan(db, clientId, { at: new Date(start.getTime() - 1) });
      expect(beforeStart.users[0]?.bannedSites).toEqual(["social.example"]);
      expect(beforeStart.users[0]?.windows).toEqual([]);

      // At `start` (inclusive) and 1ms before `end`: both active.
      expect(buildE2guardianPlan(db, clientId, { at: start }).users[0]?.bannedSites).toEqual([
        "news.example",
        "social.example",
      ]);
      expect(
        buildE2guardianPlan(db, clientId, { at: new Date(end.getTime() - 1) }).users[0]
          ?.bannedSites,
      ).toEqual(["news.example", "social.example"]);

      // At `end` (exclusive): `social.example` drops out; `news.example` stays active.
      expect(buildE2guardianPlan(db, clientId, { at: end }).users[0]?.bannedSites).toEqual([
        "news.example",
      ]);
    });
  });

  it("includes inherited group date-scoped denies and deduplicates with always-on denies (#385)", () => {
    withSingleUser(({ db, clientId, alice }) => {
      const kids = createUserGroup(db, { name: "Kids" });
      addUserToGroup(db, kids.id, alice);
      const social = createActivity(db, { kind: "domain", matcher: "social.example" });
      const games = createActivity(db, { kind: "domain", matcher: "games.example" });
      const range = {
        effectiveFrom: new Date("2026-06-01T00:00:00Z"),
        effectiveTo: new Date("2026-09-01T00:00:00Z"),
      };

      // Always-on own deny + active date-scoped group deny on the same domain + another group deny.
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: social.id,
        action: "deny",
      });
      createGroupSchedule(db, {
        userGroupId: kids.id,
        targetKind: "activity",
        targetId: social.id,
        action: "deny",
        ...range,
      });
      createGroupSchedule(db, {
        userGroupId: kids.id,
        targetKind: "activity",
        targetId: games.id,
        action: "deny",
        ...range,
      });

      const inRange = buildE2guardianPlan(db, clientId, { at: new Date("2026-07-01T00:00:00Z") });
      expect(inRange.users[0]?.bannedSites).toEqual(["games.example", "social.example"]);

      const afterRange = buildE2guardianPlan(db, clientId, {
        at: new Date("2026-09-01T00:00:00Z"),
      });
      expect(afterRange.users[0]?.bannedSites).toEqual(["social.example"]);
    });
  });

  it("rejects an invalid `options.at` Date", () => {
    withSingleUser(({ db, clientId }) => {
      expect(() => buildE2guardianPlan(db, clientId, { at: new Date(Number.NaN) })).toThrow(
        RangeError,
      );
    });
  });

  it("ignores an overall (null-target) deny — it is not a per-website filter", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    createSchedule(db, { userId: alice, targetKind: "overall", action: "deny" });

    expect(buildE2guardianPlan(db, clientId).users).toEqual([]);
    db.$client.close();
  });

  it("skips domain_group denies (named bundles owned by #178/#195)", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const bundle = createActivity(db, { kind: "domain_group", matcher: "ads" });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: bundle.id,
      action: "deny",
    });

    expect(buildE2guardianPlan(db, clientId).users).toEqual([]);
    db.$client.close();
  });

  it("omits users with nothing to block and assigns groups/ports in listClientLinks (user-id) order", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    // bob is created first (lowest user id), carol next (nothing to block), alice last.
    const bob = addLinkedUser(db, clientId, "Bob", "bob", 1002);
    addLinkedUser(db, clientId, "Carol", "carol", 1003);
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);

    const yt = createActivity(db, { kind: "domain", matcher: "youtube.com" });
    const tw = createActivity(db, { kind: "domain", matcher: "twitch.tv" });
    createSchedule(db, { userId: alice, targetKind: "activity", targetId: yt.id, action: "deny" });
    createSchedule(db, { userId: bob, targetKind: "activity", targetId: tw.id, action: "deny" });

    const plan = buildE2guardianPlan(db, clientId);

    // listClientLinks orders by user id, so bob (created first) precedes alice; carol omitted.
    expect(plan.users.map((u) => u.osUsername)).toEqual(["bob", "alice"]);
    expect(plan.users.map((u) => u.filterGroup)).toEqual([2, 3]);
    expect(plan.users.map((u) => u.listenPort)).toEqual([8081, 8082]);
    db.$client.close();
  });

  it("honours a custom proxyPort and redirectPorts", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const yt = createActivity(db, { kind: "domain", matcher: "youtube.com" });
    createSchedule(db, { userId: alice, targetKind: "activity", targetId: yt.id, action: "deny" });

    const plan = buildE2guardianPlan(db, clientId, { proxyPort: 9000, redirectPorts: [80] });
    expect(plan.proxyPort).toBe(9000);
    expect(plan.redirectPorts).toEqual([80]);
    expect(plan.users[0]?.listenPort).toBe(9001);
    db.$client.close();
  });

  it("includes an inherited always-on group-schedule domain deny in the plan (#362)", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);

    // The deny is authored on a user-group the child belongs to, not on the child.
    const kids = createUserGroup(db, { name: "Kids" });
    addUserToGroup(db, kids.id, alice);
    const youtube = createActivity(db, { kind: "domain", matcher: "youtube.com" });
    createGroupSchedule(db, {
      userGroupId: kids.id,
      targetKind: "activity",
      targetId: youtube.id,
      action: "deny",
    });
    // Plus an own deny, to prove own + inherited denies combine (deduped + sorted).
    const tiktok = createActivity(db, { kind: "domain", matcher: "tiktok.com" });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: tiktok.id,
      action: "deny",
    });

    const plan = buildE2guardianPlan(db, clientId);

    expect(plan.users).toHaveLength(1);
    expect(plan.users[0]?.bannedSites).toEqual(["tiktok.com", "youtube.com"]);
    db.$client.close();
  });

  it("returns an empty plan for a client with no linked users", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    expect(buildE2guardianPlan(db, clientId).users).toEqual([]);
    db.$client.close();
  });
});

describe("e2guardianTimeTag", () => {
  it("formats a weekday intra-day window (bit0=Mon..bit4=Fri) as cron digits 1..5", () => {
    // 0b0011111 = Mon–Fri; 16:00–18:00.
    expect(e2guardianTimeTag(0b0011111, 16 * 60, 18 * 60)).toBe("16 0 18 0 12345");
  });

  it("maps the weekend (Sat=bit5, Sun=bit6) to sorted cron digits 0,6", () => {
    // e2guardian days are Sun=0..Sat=6, so Sat(6)+Sun(0) sort to "06".
    expect(e2guardianTimeTag(0b1100000, 8 * 60, 20 * 60)).toBe("8 0 20 0 06");
  });

  it("treats a null weekday mask as every day (0123456)", () => {
    expect(e2guardianTimeTag(null, 9 * 60, 17 * 60)).toBe("9 0 17 0 0123456");
  });

  it("treats a null minute pair as all day (0 0 24 0)", () => {
    // A weekday-only deny (all day on those days).
    expect(e2guardianTimeTag(0b0000001, null, null)).toBe("0 0 24 0 1");
  });

  it("formats the end-of-day sentinel 1440 as the idiomatic hour 24", () => {
    expect(e2guardianTimeTag(null, 21 * 60, 1440)).toBe("21 0 24 0 0123456");
  });

  it("preserves non-zero minutes on both bounds", () => {
    expect(e2guardianTimeTag(0b0000100, 16 * 60 + 30, 18 * 60 + 45)).toBe("16 30 18 45 3");
  });
});

describe("buildE2guardianPlan — recurring time-window denies (#216)", () => {
  it("collects a recurring windowed deny into a #time:-tagged window", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: reddit.id,
      action: "deny",
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    });

    const plan = buildE2guardianPlan(db, clientId);

    expect(plan.users).toEqual([
      {
        osUsername: "alice",
        osUserRef: "1001",
        filterGroup: 2,
        listenPort: DEFAULT_PROXY_PORT + 1,
        bannedSites: [],
        windows: [{ timeTag: "16 0 18 0 12345", sites: ["reddit.com"] }],
      },
    ]);
    db.$client.close();
  });

  it("collapses denies sharing an identical window into one list (deduped + sorted)", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const yt = createActivity(db, { kind: "domain", matcher: "youtube.com" });
    const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
    const reddit2 = createActivity(db, { kind: "domain", matcher: "reddit.com" });
    const window = {
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    } as const;
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: yt.id,
      action: "deny",
      ...window,
    });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: reddit.id,
      action: "deny",
      ...window,
    });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: reddit2.id,
      action: "deny",
      ...window,
    });

    const plan = buildE2guardianPlan(db, clientId);

    expect(plan.users[0]?.windows).toEqual([
      { timeTag: "16 0 18 0 12345", sites: ["reddit.com", "youtube.com"] },
    ]);
    db.$client.close();
  });

  it("keeps distinct windows separate, sorted by time tag", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
    const tiktok = createActivity(db, { kind: "domain", matcher: "tiktok.com" });
    // Afternoon weekday window.
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: reddit.id,
      action: "deny",
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    });
    // Nightly (all-days) bedtime window.
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: tiktok.id,
      action: "deny",
      recurrenceStartMinute: 21 * 60,
      recurrenceEndMinute: 1440,
    });

    const plan = buildE2guardianPlan(db, clientId);

    // "16 0 18 0 12345" sorts before "21 0 24 0 0123456".
    expect(plan.users[0]?.windows).toEqual([
      { timeTag: "16 0 18 0 12345", sites: ["reddit.com"] },
      { timeTag: "21 0 24 0 0123456", sites: ["tiktok.com"] },
    ]);
    db.$client.close();
  });

  it("gives a windowed-only user a filter group + port (empty always-on list)", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: reddit.id,
      action: "deny",
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    });

    const plan = buildE2guardianPlan(db, clientId);
    expect(plan.users).toHaveLength(1);
    expect(plan.users[0]?.filterGroup).toBe(2);
    expect(plan.users[0]?.listenPort).toBe(DEFAULT_PROXY_PORT + 1);
    expect(plan.users[0]?.bannedSites).toEqual([]);
    db.$client.close();
  });

  it("carries always-on and windowed denies together on one user", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const facebook = createActivity(db, { kind: "domain", matcher: "facebook.com" });
    const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
    // Always-on deny.
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: facebook.id,
      action: "deny",
    });
    // Windowed deny.
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: reddit.id,
      action: "deny",
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    });

    const plan = buildE2guardianPlan(db, clientId);
    expect(plan.users[0]?.bannedSites).toEqual(["facebook.com"]);
    expect(plan.users[0]?.windows).toEqual([{ timeTag: "16 0 18 0 12345", sites: ["reddit.com"] }]);
    db.$client.close();
  });

  it("expands a group-targeted windowed deny to its domain members (apps ignored)", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const group = createActivityGroup(db, { name: "Distractions" });
    const fb = createActivity(db, { kind: "domain", matcher: "facebook.com" });
    const ig = createActivity(db, { kind: "domain", matcher: "instagram.com" });
    const steam = createActivity(db, { kind: "app", matcher: "steam" });
    addActivityToGroup(db, group.id, fb.id);
    addActivityToGroup(db, group.id, ig.id);
    addActivityToGroup(db, group.id, steam.id);
    createSchedule(db, {
      userId: alice,
      targetKind: "group",
      targetId: group.id,
      action: "deny",
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    });

    const plan = buildE2guardianPlan(db, clientId);
    expect(plan.users[0]?.windows).toEqual([
      { timeTag: "16 0 18 0 12345", sites: ["facebook.com", "instagram.com"] },
    ]);
    db.$client.close();
  });

  it("includes an inherited recurring group deny as a window (recurring half of #362)", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);

    // A recurring deny authored on a user-group the child belongs to, not the child.
    const kids = createUserGroup(db, { name: "Kids" });
    addUserToGroup(db, kids.id, alice);
    const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
    createGroupSchedule(db, {
      userGroupId: kids.id,
      targetKind: "activity",
      targetId: reddit.id,
      action: "deny",
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    });

    const plan = buildE2guardianPlan(db, clientId);
    expect(plan.users[0]?.windows).toEqual([{ timeTag: "16 0 18 0 12345", sites: ["reddit.com"] }]);
    db.$client.close();
  });

  it("gates a date-scoped recurring deny as a #time: window on [effective_from, effective_to) (#385)", () => {
    withSingleUser(({ db, clientId, alice }) => {
      const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
      const start = new Date("2026-01-01T00:00:00Z");
      const end = new Date("2026-12-31T00:00:00Z");
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: reddit.id,
        action: "deny",
        recurrenceDays: 0b0011111,
        recurrenceStartMinute: 16 * 60,
        recurrenceEndMinute: 18 * 60,
        effectiveFrom: start,
        effectiveTo: end,
      });

      // Before start and at/after end → skipped.
      expect(
        buildE2guardianPlan(db, clientId, { at: new Date(start.getTime() - 1) }).users,
      ).toEqual([]);
      expect(buildE2guardianPlan(db, clientId, { at: end }).users).toEqual([]);

      // At start (inclusive) and 1ms before end → #time: window only, no static entry.
      for (const instant of [start, new Date(end.getTime() - 1)]) {
        const plan = buildE2guardianPlan(db, clientId, { at: instant });
        expect(plan.users[0]?.windows).toEqual([
          { timeTag: "16 0 18 0 12345", sites: ["reddit.com"] },
        ]);
        expect(plan.users[0]?.bannedSites).toEqual([]);
      }
    });
  });

  it("collapses a date-scoped recurring deny into an identically-tagged recurring window (#385)", () => {
    withSingleUser(({ db, clientId, alice }) => {
      const reddit = createActivity(db, { kind: "domain", matcher: "reddit.com" });
      const tumblr = createActivity(db, { kind: "domain", matcher: "tumblr.com" });
      const window = {
        recurrenceDays: 0b0011111,
        recurrenceStartMinute: 16 * 60,
        recurrenceEndMinute: 18 * 60,
      } as const;
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: reddit.id,
        action: "deny",
        ...window,
      });
      createSchedule(db, {
        userId: alice,
        targetKind: "activity",
        targetId: tumblr.id,
        action: "deny",
        ...window,
        effectiveFrom: new Date("2026-01-01T00:00:00Z"),
        effectiveTo: new Date("2026-12-31T00:00:00Z"),
      });

      const plan = buildE2guardianPlan(db, clientId, { at: new Date("2026-06-15T12:00:00Z") });
      expect(plan.users[0]?.windows).toEqual([
        { timeTag: "16 0 18 0 12345", sites: ["reddit.com", "tumblr.com"] },
      ]);
    });
  });

  it("skips a domain_group windowed deny (named bundles owned by #178/#195)", () => {
    const db = testDb();
    const clientId = createClient(db, { hostname: "mint-01", sshUser: "pct-agent" }).id;
    const alice = addLinkedUser(db, clientId, "Alice", "alice", 1001);
    const bundle = createActivity(db, { kind: "domain_group", matcher: "ads" });
    createSchedule(db, {
      userId: alice,
      targetKind: "activity",
      targetId: bundle.id,
      action: "deny",
      recurrenceDays: 0b0011111,
      recurrenceStartMinute: 16 * 60,
      recurrenceEndMinute: 18 * 60,
    });

    expect(buildE2guardianPlan(db, clientId).users).toEqual([]);
    db.$client.close();
  });
});

const HOST: AnsibleHost = { hostname: "mint-01.lan", sshUser: "pct-agent" };

const SAMPLE_PLAN: E2guardianPlan = {
  proxyPort: 8080,
  redirectPorts: [80, 443],
  users: [
    {
      osUsername: "alice",
      osUserRef: "1001",
      filterGroup: 2,
      listenPort: 8081,
      bannedSites: ["youtube.com"],
      windows: [],
    },
  ],
};

/** A stub runner that records its single call and returns a canned result or throws. */
function stubRunner(behaviour: { result?: AnsibleRunResult; error?: unknown } = {}): {
  runner: AnsibleRunner;
  calls: RunPlaybookOptions[];
} {
  const calls: RunPlaybookOptions[] = [];
  const runner: AnsibleRunner = {
    runPlaybook: vi.fn(async (options: RunPlaybookOptions) => {
      calls.push(options);
      if (behaviour.error !== undefined) throw behaviour.error;
      return (
        behaviour.result ?? {
          playbook: options.playbook,
          exitCode: 0,
          stdout: "ok",
          stderr: "",
        }
      );
    }),
  };
  return { runner, calls };
}

function collectingSink(): { sink: AuditSink; entries: AuditEntry[] } {
  const entries: AuditEntry[] = [];
  return { sink: { record: (entry) => entries.push(entry) }, entries };
}

describe("pushE2guardianFiltering", () => {
  it("runs the playbook limited to the host with the plan as nested extra-vars", async () => {
    const { runner, calls } = stubRunner();

    const result = await pushE2guardianFiltering({ runner, host: HOST, plan: SAMPLE_PLAN });

    expect(result.exitCode).toBe(0);
    expect(calls).toHaveLength(1);
    expect(calls[0]?.playbook).toBe(E2GUARDIAN_PLAYBOOK);
    expect(calls[0]?.hosts).toEqual([HOST]);
    expect(calls[0]?.limit).toBe(HOST.hostname);
    expect(calls[0]?.extraVars).toEqual({
      e2guardian: {
        proxyPort: 8080,
        redirectPorts: [80, 443],
        users: [
          {
            osUsername: "alice",
            osUserRef: "1001",
            filterGroup: 2,
            listenPort: 8081,
            bannedSites: ["youtube.com"],
            windows: [],
          },
        ],
      },
    });
  });

  it("passes recurring time-window denies through to the nested extra-vars", async () => {
    const { runner, calls } = stubRunner();
    const windowedPlan: E2guardianPlan = {
      proxyPort: 8080,
      redirectPorts: [80, 443],
      users: [
        {
          osUsername: "alice",
          osUserRef: "1001",
          filterGroup: 2,
          listenPort: 8081,
          bannedSites: [],
          windows: [{ timeTag: "16 0 18 0 12345", sites: ["reddit.com", "youtube.com"] }],
        },
      ],
    };

    await pushE2guardianFiltering({ runner, host: HOST, plan: windowedPlan });

    expect(calls[0]?.extraVars).toEqual({
      e2guardian: {
        proxyPort: 8080,
        redirectPorts: [80, 443],
        users: [
          {
            osUsername: "alice",
            osUserRef: "1001",
            filterGroup: 2,
            listenPort: 8081,
            bannedSites: [],
            windows: [{ timeTag: "16 0 18 0 12345", sites: ["reddit.com", "youtube.com"] }],
          },
        ],
      },
    });
  });

  it("records a successful run in the audit sink", async () => {
    const { runner } = stubRunner();
    const { sink, entries } = collectingSink();
    let t = 1000;

    await pushE2guardianFiltering({
      runner,
      host: HOST,
      plan: SAMPLE_PLAN,
      sink,
      clientId: 7,
      actor: "admin",
      reason: "policy.changed",
      now: () => (t += 250),
    });

    expect(entries).toHaveLength(1);
    const entry = entries[0];
    expect(entry?.outcome).toBe("ok");
    expect(entry?.exitCode).toBe(0);
    expect(entry?.signal).toBeNull();
    expect(entry?.errorMessage).toBeNull();
    expect(entry?.durationMs).toBe(250);
    expect(entry?.target).toEqual({ host: "mint-01.lan", port: 22, username: "pct-agent" });
    expect(entry?.command).toEqual([
      "ansible-playbook",
      E2GUARDIAN_PLAYBOOK,
      "--limit",
      "mint-01.lan",
    ]);
    expect(entry?.context).toEqual({ clientId: 7, actor: "admin", reason: "policy.changed" });
  });

  it("records an unreachable host and rethrows the retryable error", async () => {
    const error = new AnsibleUnreachableError(4, "stdout", "stderr");
    const { runner } = stubRunner({ error });
    const { sink, entries } = collectingSink();

    await expect(
      pushE2guardianFiltering({ runner, host: HOST, plan: SAMPLE_PLAN, sink, clientId: 7 }),
    ).rejects.toBe(error);

    expect(entries[0]?.outcome).toBe("unreachable");
    expect(entries[0]?.exitCode).toBe(4);
    expect(entries[0]?.errorMessage).toContain("unreachable");
    // un-attributed run defaults actor to omitted (sink fills `system`).
    expect(entries[0]?.context).toEqual({ clientId: 7, reason: null });
  });

  it("records a failed run as outcome=failed with the playbook exit code", async () => {
    const error = new AnsiblePlaybookFailedError(2, "out", "err");
    const { runner } = stubRunner({ error });
    const { sink, entries } = collectingSink();

    await expect(
      pushE2guardianFiltering({ runner, host: HOST, plan: SAMPLE_PLAN, sink }),
    ).rejects.toBe(error);

    expect(entries[0]?.outcome).toBe("failed");
    expect(entries[0]?.exitCode).toBe(2);
  });

  it("records a non-exit failure (binary missing) as failed with a null exit code", async () => {
    const error = new AnsibleUnavailableError("/data/ansible/venv/bin/ansible-playbook");
    const { runner } = stubRunner({ error });
    const { sink, entries } = collectingSink();

    await expect(
      pushE2guardianFiltering({ runner, host: HOST, plan: SAMPLE_PLAN, sink }),
    ).rejects.toBe(error);

    expect(entries[0]?.outcome).toBe("failed");
    expect(entries[0]?.exitCode).toBeNull();
  });

  it("truncates an overlong error message in the audit entry", async () => {
    const error = new Error("x".repeat(5000));
    const { runner } = stubRunner({ error });
    const { sink, entries } = collectingSink();

    await expect(
      pushE2guardianFiltering({ runner, host: HOST, plan: SAMPLE_PLAN, sink }),
    ).rejects.toBe(error);

    const message = entries[0]?.errorMessage ?? "";
    expect(message.length).toBeLessThan(5000);
    expect(message.endsWith("…")).toBe(true);
  });

  it("works without an audit sink", async () => {
    const { runner, calls } = stubRunner();
    await expect(
      pushE2guardianFiltering({ runner, host: HOST, plan: SAMPLE_PLAN }),
    ).resolves.toBeDefined();
    expect(calls).toHaveLength(1);
  });

  it("rejects a malformed plan before invoking the runner", async () => {
    const { runner, calls } = stubRunner();
    // filterGroup 1 is reserved for the permissive baseline — the schema rejects it.
    const bad: E2guardianPlan = {
      ...SAMPLE_PLAN,
      users: SAMPLE_PLAN.users.map((u) => ({ ...u, filterGroup: 1 })),
    };

    await expect(pushE2guardianFiltering({ runner, host: HOST, plan: bad })).rejects.toThrow();
    expect(calls).toHaveLength(0);
  });
});

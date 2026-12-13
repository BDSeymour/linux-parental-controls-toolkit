/**
 * Effective-policy resolution engine (#143).
 *
 * Covers the ADR-0005 "is this rule active at instant *T*?" predicate and the
 * day resolver that composes recurring windows (first-match-wins, ADR 0004),
 * uniform daily budgets, and active grants into the effective picture for a
 * day — all in the user's effective timezone.
 */
import { describe, expect, it } from "vitest";

import {
  effectivePolicy,
  isRuleActiveAt,
  overallDailySecondsForWeekday,
  ruleActiveAt,
  selectBudgetsForWeekday,
  withinEffectiveDateRange,
  type BudgetInput,
  type EffectivePolicyInput,
  type ExceptionInput,
  type GrantInput,
} from "../../src/policy/resolve.js";
import { resolveEffectiveAction, type ScheduleRule } from "../../src/policy/schedule-precedence.js";

/** ISO-8601 weekday bit for a Monday-only mask (bit 0). */
const MONDAY = 1;
/** All seven weekdays set. */
const EVERY_DAY = 127;

/** Build a {@link ScheduleRule}, defaulting to an always-on `overall` allow. */
function mkRule(overrides: Partial<ScheduleRule> = {}): ScheduleRule {
  return {
    id: 1,
    ordinal: 0,
    targetKind: "overall",
    targetId: null,
    recurrenceDays: null,
    recurrenceStartMinute: null,
    recurrenceEndMinute: null,
    effectiveFrom: null,
    effectiveTo: null,
    action: "allow",
    ...overrides,
  };
}

/**
 * Build an {@link ExceptionInput}, defaulting to an `overall` `deny` that is
 * active across the whole test day (2024-06-03). Overridable per test.
 */
function mkException(overrides: Partial<ExceptionInput> = {}): ExceptionInput {
  return {
    id: 1,
    targetKind: "overall",
    targetId: null,
    action: "deny",
    effectiveFrom: null,
    expiresAt: new Date("2024-06-10T00:00:00Z"),
    createdAt: new Date("2024-06-01T00:00:00Z"),
    ...overrides,
  };
}

/** A resolver input over UTC with empty rows, overridable per test. */
function mkInput(overrides: Partial<EffectivePolicyInput> = {}): EffectivePolicyInput {
  return {
    date: { year: 2024, month: 6, day: 3 }, // a Monday
    tz: "UTC",
    schedules: [],
    budgets: [],
    grants: [],
    ...overrides,
  };
}

describe("withinEffectiveDateRange — the date gate alone", () => {
  const at = new Date("2024-06-03T12:00:00Z");

  it("an unscoped rule (both bounds null) is always in range", () => {
    expect(withinEffectiveDateRange(mkRule(), at)).toBe(true);
  });

  it("is false before effective_from and true at/after it (inclusive lower bound)", () => {
    const rule = mkRule({ effectiveFrom: at });
    expect(withinEffectiveDateRange(rule, new Date(at.getTime() - 1))).toBe(false);
    expect(withinEffectiveDateRange(rule, at)).toBe(true);
  });

  it("treats effective_to as an exclusive upper bound", () => {
    const rule = mkRule({ effectiveTo: at });
    expect(withinEffectiveDateRange(rule, new Date(at.getTime() - 1))).toBe(true);
    expect(withinEffectiveDateRange(rule, at)).toBe(false);
  });

  it("ignores recurrence fields — it gates only on the calendar range", () => {
    // A recurring window whose weekday/time would not match `at` is still
    // within the (open) date range: the recurrence gate is a separate concern.
    const rule = mkRule({
      recurrenceDays: MONDAY,
      recurrenceStartMinute: 0,
      recurrenceEndMinute: 1,
    });
    expect(withinEffectiveDateRange(rule, at)).toBe(true);
  });

  it("evaluates bounded [from, to) ranges and rejects empty or inverted bounds", () => {
    const start = new Date("2024-06-01T00:00:00Z");
    const end = new Date("2024-06-10T00:00:00Z");
    const bounded = mkRule({ effectiveFrom: start, effectiveTo: end });
    expect(withinEffectiveDateRange(bounded, new Date(start.getTime() - 1))).toBe(false);
    expect(withinEffectiveDateRange(bounded, start)).toBe(true);
    expect(withinEffectiveDateRange(bounded, new Date(end.getTime() - 1))).toBe(true);
    expect(withinEffectiveDateRange(bounded, end)).toBe(false);

    // Empty (from === to) and inverted (from > to) ranges never match.
    expect(withinEffectiveDateRange(mkRule({ effectiveFrom: at, effectiveTo: at }), at)).toBe(
      false,
    );
    expect(withinEffectiveDateRange(mkRule({ effectiveFrom: end, effectiveTo: start }), at)).toBe(
      false,
    );
  });

  it("fails closed when `at` or either bound is an invalid Date", () => {
    const invalid = new Date(Number.NaN);
    expect(withinEffectiveDateRange(mkRule(), invalid)).toBe(false);
    expect(withinEffectiveDateRange(mkRule({ effectiveFrom: invalid }), at)).toBe(false);
    expect(withinEffectiveDateRange(mkRule({ effectiveTo: invalid }), at)).toBe(false);
  });
});

describe("isRuleActiveAt — date gate", () => {
  const at = new Date("2024-06-03T12:00:00Z");

  it("always-on rule is active whenever the date gate allows", () => {
    expect(isRuleActiveAt(mkRule(), at, "UTC")).toBe(true);
  });

  it("is inactive before effective_from and active at/after it", () => {
    const rule = mkRule({ effectiveFrom: new Date("2024-06-03T12:00:00Z") });
    expect(isRuleActiveAt(rule, new Date("2024-06-03T11:59:59Z"), "UTC")).toBe(false);
    expect(isRuleActiveAt(rule, at, "UTC")).toBe(true); // inclusive lower bound
  });

  it("treats effective_to as an exclusive upper bound", () => {
    const rule = mkRule({ effectiveTo: new Date("2024-06-03T12:00:00Z") });
    expect(isRuleActiveAt(rule, new Date("2024-06-03T11:59:59Z"), "UTC")).toBe(true);
    expect(isRuleActiveAt(rule, at, "UTC")).toBe(false); // exclusive upper bound
  });
});

describe("isRuleActiveAt — recurrence gate", () => {
  it("honours the weekday mask in the effective timezone", () => {
    const mondayOnly = mkRule({ recurrenceDays: MONDAY });
    expect(isRuleActiveAt(mondayOnly, new Date("2024-06-03T12:00:00Z"), "UTC")).toBe(true); // Mon
    expect(isRuleActiveAt(mondayOnly, new Date("2024-06-04T12:00:00Z"), "UTC")).toBe(false); // Tue
  });

  it("weekday is read in the user's zone, not UTC", () => {
    // 2024-06-04T02:00Z is Tuesday UTC but still Monday in Los Angeles (UTC-7).
    const mondayOnly = mkRule({ recurrenceDays: MONDAY });
    const instant = new Date("2024-06-04T02:00:00Z");
    expect(isRuleActiveAt(mondayOnly, instant, "UTC")).toBe(false);
    expect(isRuleActiveAt(mondayOnly, instant, "America/Los_Angeles")).toBe(true);
  });

  it("honours the half-open intra-day window [start, end)", () => {
    // Active 16:00–18:00 local (960..1080).
    const window = mkRule({ recurrenceStartMinute: 960, recurrenceEndMinute: 1080 });
    expect(isRuleActiveAt(window, new Date("2024-06-03T15:59:00Z"), "UTC")).toBe(false);
    expect(isRuleActiveAt(window, new Date("2024-06-03T16:00:00Z"), "UTC")).toBe(true);
    expect(isRuleActiveAt(window, new Date("2024-06-03T17:59:00Z"), "UTC")).toBe(true);
    expect(isRuleActiveAt(window, new Date("2024-06-03T18:00:00Z"), "UTC")).toBe(false);
  });

  it("requires both weekday and intra-day gates to pass when both are set", () => {
    const rule = mkRule({
      recurrenceDays: MONDAY,
      recurrenceStartMinute: 960,
      recurrenceEndMinute: 1080,
    });
    // Monday but outside the window:
    expect(isRuleActiveAt(rule, new Date("2024-06-03T12:00:00Z"), "UTC")).toBe(false);
    // Inside the window but a Tuesday:
    expect(isRuleActiveAt(rule, new Date("2024-06-04T17:00:00Z"), "UTC")).toBe(false);
    // Monday and inside the window:
    expect(isRuleActiveAt(rule, new Date("2024-06-03T17:00:00Z"), "UTC")).toBe(true);
  });
});

describe("ruleActiveAt — composes with schedule-precedence", () => {
  it("resolves the winning action for an instant via first-match-wins", () => {
    const rules: ScheduleRule[] = [
      mkRule({
        id: 1,
        ordinal: 0,
        action: "deny",
        recurrenceStartMinute: 960,
        recurrenceEndMinute: 1080,
      }),
      mkRule({ id: 2, ordinal: 1, action: "allow" }),
    ];
    const inWindow = ruleActiveAt(new Date("2024-06-03T17:00:00Z"), "UTC");
    const outOfWindow = ruleActiveAt(new Date("2024-06-03T12:00:00Z"), "UTC");
    expect(resolveEffectiveAction(rules, inWindow, "allow")).toBe("deny");
    expect(resolveEffectiveAction(rules, outOfWindow, "allow")).toBe("allow");
  });
});

describe("effectivePolicy — allowed windows", () => {
  it("defaults to allow all day with no schedule rules", () => {
    const result = effectivePolicy(mkInput());
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
    expect(result.date).toBe("2024-06-03");
    expect(result.tz).toBe("UTC");
    expect(result.activeRules).toEqual([]);
  });

  it("carves deny windows out of the baseline-allow day", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({ action: "deny", recurrenceStartMinute: 480, recurrenceEndMinute: 1080 }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([
      { start: 0, end: 480 },
      { start: 1080, end: 1440 },
    ]);
  });

  it("first-match-wins: an earlier allow pre-empts a later deny", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({ id: 1, ordinal: 0, action: "allow" }),
          mkRule({
            id: 2,
            ordinal: 1,
            action: "deny",
            recurrenceStartMinute: 480,
            recurrenceEndMinute: 1080,
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("first-match-wins: an earlier deny pre-empts a later allow → no access", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({ id: 1, ordinal: 0, action: "deny" }),
          mkRule({
            id: 2,
            ordinal: 1,
            action: "allow",
            recurrenceStartMinute: 480,
            recurrenceEndMinute: 1080,
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([]);
  });

  it("treats `extend` as permitting access and respects its precedence", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({
            id: 1,
            ordinal: 0,
            action: "extend",
            recurrenceStartMinute: 600,
            recurrenceEndMinute: 720,
          }),
          mkRule({
            id: 2,
            ordinal: 1,
            action: "deny",
            recurrenceStartMinute: 480,
            recurrenceEndMinute: 1080,
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([
      { start: 0, end: 480 },
      { start: 600, end: 720 },
      { start: 1080, end: 1440 },
    ]);
  });

  it("`extend` widens the allowed window past a higher-precedence deny (ADR 0012 §2)", () => {
    // A higher-precedence blanket deny would normally block the whole day; a
    // lower-precedence `extend` window unions allowed time back in on top.
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({ id: 1, ordinal: 0, action: "deny" }),
          mkRule({
            id: 2,
            ordinal: 1,
            action: "extend",
            recurrenceStartMinute: 960,
            recurrenceEndMinute: 1080,
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 960, end: 1080 }]);
  });

  it("unions multiple `extend` windows over a deny, merging abutting ones", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({ id: 1, ordinal: 0, action: "deny" }),
          mkRule({
            id: 2,
            ordinal: 1,
            action: "extend",
            recurrenceStartMinute: 480,
            recurrenceEndMinute: 600,
          }),
          mkRule({
            id: 3,
            ordinal: 2,
            action: "extend",
            recurrenceStartMinute: 600,
            recurrenceEndMinute: 720,
          }),
          mkRule({
            id: 4,
            ordinal: 3,
            action: "extend",
            recurrenceStartMinute: 900,
            recurrenceEndMinute: 960,
          }),
        ],
      }),
    );
    // The two abutting extends (480–600, 600–720) merge into one; the disjoint
    // 900–960 stays separate. Everything else remains denied.
    expect(result.allowedWindows).toEqual([
      { start: 480, end: 720 },
      { start: 900, end: 960 },
    ]);
  });

  it("merges adjacent allowed segments split by a rule boundary into one window", () => {
    // A mid-day allow rule on a baseline-allow day splits the timeline into
    // three abutting allowed segments; they must collapse back to a single
    // [0, 1440) window rather than leak three identical-action fragments.
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({ action: "allow", recurrenceStartMinute: 480, recurrenceEndMinute: 720 }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("resolves three overlapping overall rules by precedence", () => {
    // ordinal 0 allow [600,720) punches through ordinal 1 deny [480,1080),
    // which itself overrides ordinal 2 allow [0,1440). The lowest-precedence
    // all-day allow only shows where neither higher rule covers.
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({
            id: 1,
            ordinal: 0,
            action: "allow",
            recurrenceStartMinute: 600,
            recurrenceEndMinute: 720,
          }),
          mkRule({
            id: 2,
            ordinal: 1,
            action: "deny",
            recurrenceStartMinute: 480,
            recurrenceEndMinute: 1080,
          }),
          mkRule({ id: 3, ordinal: 2, action: "allow" }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([
      { start: 0, end: 480 },
      { start: 600, end: 720 },
      { start: 1080, end: 1440 },
    ]);
  });

  it("ignores a rule whose weekday mask excludes the resolved day", () => {
    // A Monday-only deny has no effect on a Tuesday (2024-06-04).
    const result = effectivePolicy(
      mkInput({
        date: { year: 2024, month: 6, day: 4 },
        schedules: [mkRule({ action: "deny", recurrenceDays: MONDAY })],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
    expect(result.activeRules).toEqual([]);
  });

  it("applies a rule whose weekday mask includes the resolved day", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({
            action: "deny",
            recurrenceDays: EVERY_DAY,
            recurrenceStartMinute: 0,
            recurrenceEndMinute: 60,
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 60, end: 1440 }]);
  });

  it("date-gates a rule whose effective window does not overlap the day", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [mkRule({ action: "deny", effectiveFrom: new Date("2024-07-01T00:00:00Z") })],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });
});

describe("effectivePolicy — activeRules", () => {
  it("lists every candidate rule (all scopes) in precedence order", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [
          mkRule({ id: 5, ordinal: 1, targetKind: "activity", targetId: 9, action: "deny" }),
          mkRule({
            id: 3,
            ordinal: 0,
            action: "allow",
            recurrenceStartMinute: 480,
            recurrenceEndMinute: 1080,
          }),
        ],
      }),
    );
    expect(result.activeRules).toEqual([
      {
        id: 3,
        targetKind: "overall",
        targetId: null,
        action: "allow",
        startMinute: 480,
        endMinute: 1080,
      },
      {
        id: 5,
        targetKind: "activity",
        targetId: 9,
        action: "deny",
        startMinute: 0,
        endMinute: 1440,
      },
    ]);
    // The activity-scoped rule does not shape the overall allowed windows.
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });
});

describe("effectivePolicy — date-specific exceptions (#142)", () => {
  it("an active `deny` override blocks access over a baseline-allow day", () => {
    const result = effectivePolicy(mkInput({ exceptions: [mkException({ action: "deny" })] }));
    expect(result.allowedWindows).toEqual([]);
  });

  it("an active `allow` override wins over a recurring deny for the day", () => {
    const result = effectivePolicy(
      mkInput({
        // A recurring blanket deny that, alone, would block the whole day.
        schedules: [mkRule({ id: 1, ordinal: 0, action: "deny" })],
        exceptions: [mkException({ action: "allow" })],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("is not active before its effective_from (future-dated override)", () => {
    const result = effectivePolicy(
      mkInput({
        // Override starts 2024-06-05, resolving the 2024-06-03 day → not yet active.
        exceptions: [
          mkException({ action: "deny", effectiveFrom: new Date("2024-06-05T00:00:00Z") }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("becomes active on the day its effective_from opens", () => {
    const result = effectivePolicy(
      mkInput({
        date: { year: 2024, month: 6, day: 5 },
        exceptions: [
          mkException({
            action: "deny",
            effectiveFrom: new Date("2024-06-05T00:00:00Z"),
            expiresAt: new Date("2024-06-06T00:00:00Z"),
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([]);
  });

  it("is not active after it has expired", () => {
    const result = effectivePolicy(
      mkInput({
        exceptions: [mkException({ action: "deny", expiresAt: new Date("2024-06-02T00:00:00Z") })],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("uses created_at as the active-window start when effective_from is null", () => {
    // created_at is after the resolved day → not yet active despite no effective_from.
    const result = effectivePolicy(
      mkInput({
        exceptions: [
          mkException({
            action: "deny",
            effectiveFrom: null,
            createdAt: new Date("2024-06-04T00:00:00Z"),
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("resolves overrides in precedence order — index 0 allow wins", () => {
    // Two active overall overrides; the first in the array (highest precedence)
    // decides, mirroring gatherUserExceptions' own-before-group / newest-first.
    const result = effectivePolicy(
      mkInput({
        exceptions: [
          mkException({ id: 2, action: "allow" }),
          mkException({ id: 1, action: "deny" }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("resolves overrides in precedence order — index 0 deny wins → no access", () => {
    const result = effectivePolicy(
      mkInput({
        exceptions: [
          mkException({ id: 2, action: "deny" }),
          mkException({ id: 1, action: "allow" }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([]);
  });

  it("honours a mid-day expiry: an `allow` override until 21:00 over a recurring deny", () => {
    // "allow games until 9pm tonight" — a precise-instant expiry, not a day
    // boundary — carves the [0, 1260) window out of an otherwise all-day deny.
    const result = effectivePolicy(
      mkInput({
        schedules: [mkRule({ id: 1, ordinal: 0, action: "deny" })],
        exceptions: [
          mkException({
            action: "allow",
            effectiveFrom: new Date("2024-06-03T00:00:00Z"),
            expiresAt: new Date("2024-06-03T21:00:00Z"),
          }),
        ],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1260 }]);
  });

  it("honours a mid-day expiry: a `deny` override until 21:00 on a baseline-allow day", () => {
    const result = effectivePolicy(
      mkInput({
        exceptions: [
          mkException({
            action: "deny",
            effectiveFrom: new Date("2024-06-03T00:00:00Z"),
            expiresAt: new Date("2024-06-03T21:00:00Z"),
          }),
        ],
      }),
    );
    // Denied until 21:00, then the baseline-allow resumes.
    expect(result.allowedWindows).toEqual([{ start: 1260, end: 1440 }]);
  });

  it("an `extend` override widens past a recurring deny", () => {
    const result = effectivePolicy(
      mkInput({
        schedules: [mkRule({ id: 1, ordinal: 0, action: "deny" })],
        exceptions: [mkException({ action: "extend" })],
      }),
    );
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("an override on a non-overall target does not change the overall windows", () => {
    const result = effectivePolicy(
      mkInput({
        exceptions: [mkException({ action: "deny", targetKind: "activity", targetId: 7 })],
      }),
    );
    // Overall access is untouched by an activity-scoped override (parity with
    // activity-scoped schedule rules, which also don't build overall windows).
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });

  it("ignores exceptions entirely when the field is omitted (default [])", () => {
    const result = effectivePolicy(mkInput());
    expect(result.allowedWindows).toEqual([{ start: 0, end: 1440 }]);
  });
});

describe("effectivePolicy — overall budget", () => {
  const dailyOverall: BudgetInput = {
    scope: "overall",
    targetId: null,
    window: "daily",
    secondsAllowed: 7200,
  };

  it("is null with no daily overall budget", () => {
    const weekly: BudgetInput = {
      scope: "overall",
      targetId: null,
      window: "weekly",
      secondsAllowed: 36000,
    };
    expect(effectivePolicy(mkInput({ budgets: [weekly] })).overallSeconds).toBeNull();
  });

  it("sums multiple daily overall budget rows (the schema allows more than one)", () => {
    const second: BudgetInput = {
      scope: "overall",
      targetId: null,
      window: "daily",
      secondsAllowed: 1200,
    };
    expect(effectivePolicy(mkInput({ budgets: [dailyOverall, second] })).overallSeconds).toBe(8400);
  });

  it("is the daily baseline when no grants apply", () => {
    expect(effectivePolicy(mkInput({ budgets: [dailyOverall] })).overallSeconds).toBe(7200);
  });

  it("adds an active overall grant that overlaps the day", () => {
    const grant: GrantInput = {
      scope: "overall",
      targetId: null,
      secondsGranted: 1800,
      grantedAt: new Date("2024-06-01T00:00:00Z"),
      expiresAt: new Date("2024-06-04T00:00:00Z"),
      revokedAt: null,
    };
    expect(
      effectivePolicy(mkInput({ budgets: [dailyOverall], grants: [grant] })).overallSeconds,
    ).toBe(9000);
  });

  it("ignores revoked and non-overlapping grants", () => {
    const revoked: GrantInput = {
      scope: "overall",
      targetId: null,
      secondsGranted: 1800,
      grantedAt: new Date("2024-06-01T00:00:00Z"),
      expiresAt: new Date("2024-06-04T00:00:00Z"),
      revokedAt: new Date("2024-06-02T00:00:00Z"),
    };
    const expiredAtDayStart: GrantInput = {
      ...revoked,
      revokedAt: null,
      expiresAt: new Date("2024-06-03T00:00:00Z"), // == dayStart, exclusive → no overlap
    };
    const grantedAtDayEnd: GrantInput = {
      ...revoked,
      revokedAt: null,
      grantedAt: new Date("2024-06-04T00:00:00Z"), // == dayEnd, exclusive → no overlap
      expiresAt: new Date("2024-06-10T00:00:00Z"),
    };
    const result = effectivePolicy(
      mkInput({ budgets: [dailyOverall], grants: [revoked, expiredAtDayStart, grantedAtDayEnd] }),
    );
    expect(result.overallSeconds).toBe(7200);
  });
});

describe("effectivePolicy — per-activity quotas", () => {
  it("composes daily activity/group budgets with active grants, ascending by target", () => {
    const budgets: BudgetInput[] = [
      { scope: "activity", targetId: 2, window: "daily", secondsAllowed: 3600 },
      { scope: "group", targetId: 1, window: "daily", secondsAllowed: 1800 },
      { scope: "activity", targetId: 5, window: "weekly", secondsAllowed: 9999 }, // weekly → ignored
    ];
    const grants: GrantInput[] = [
      {
        scope: "activity",
        targetId: 2,
        secondsGranted: 600,
        grantedAt: new Date("2024-06-01T00:00:00Z"),
        expiresAt: new Date("2024-06-04T00:00:00Z"),
        revokedAt: null,
      },
      {
        // Grant on a target with no daily budget → base is unlimited → skipped.
        scope: "activity",
        targetId: 99,
        secondsGranted: 600,
        grantedAt: new Date("2024-06-01T00:00:00Z"),
        expiresAt: new Date("2024-06-04T00:00:00Z"),
        revokedAt: null,
      },
    ];
    const result = effectivePolicy(mkInput({ budgets, grants }));
    expect(result.perActivitySeconds).toEqual([
      { scope: "activity", targetId: 2, seconds: 4200 },
      { scope: "group", targetId: 1, seconds: 1800 },
    ]);
  });
});

describe("effectivePolicy — timezone & formatting", () => {
  it("resolves the day in the user's zone and zero-pads the date", () => {
    const result = effectivePolicy(
      mkInput({ date: { year: 2024, month: 1, day: 5 }, tz: "America/New_York" }),
    );
    expect(result.date).toBe("2024-01-05");
    expect(result.tz).toBe("America/New_York");
  });
});

// --- Weekday-varying budgets (#141, ADR 0013) ------------------------------

/** Saturday + Sunday mask (bits 5 and 6). */
const WEEKEND = (1 << 5) | (1 << 6); // 96
/** Monday..Friday mask (bits 0..4). */
const WEEKDAYS = 31;
/** A Saturday, five days after the mkInput default Monday (2024-06-03). */
const SATURDAY = { year: 2024, month: 6, day: 8 } as const;

const uniformOverall: BudgetInput = {
  scope: "overall",
  targetId: null,
  window: "daily",
  secondsAllowed: 7200,
};
const weekendOverall: BudgetInput = {
  scope: "overall",
  targetId: null,
  window: "daily",
  secondsAllowed: 14400,
  recurrenceDays: WEEKEND,
};

describe("selectBudgetsForWeekday", () => {
  it("shadows the uniform row with a weekday-specific row on a covered day", () => {
    // Saturday (ISO weekday 6) is in the WEEKEND mask.
    expect(selectBudgetsForWeekday([uniformOverall, weekendOverall], 6)).toEqual([weekendOverall]);
  });

  it("falls back to the uniform row on an uncovered day", () => {
    // Monday (1) is not in the WEEKEND mask.
    expect(selectBudgetsForWeekday([uniformOverall, weekendOverall], 1)).toEqual([uniformOverall]);
  });

  it("drops a weekday-specific row with no uniform fallback on an uncovered day", () => {
    expect(selectBudgetsForWeekday([weekendOverall], 1)).toEqual([]);
  });

  it("leaves a uniform-only list unchanged on every weekday (pre-#141 behaviour)", () => {
    expect(selectBudgetsForWeekday([uniformOverall], 1)).toEqual([uniformOverall]);
    expect(selectBudgetsForWeekday([uniformOverall], 6)).toEqual([uniformOverall]);
  });

  it("resolves each (scope, window, target) slot independently", () => {
    const weekdayActivity: BudgetInput = {
      scope: "activity",
      targetId: 2,
      window: "daily",
      secondsAllowed: 3600,
      recurrenceDays: WEEKDAYS,
    };
    // On Monday the overall weekend row drops (no uniform), the weekday activity stays.
    expect(selectBudgetsForWeekday([weekendOverall, weekdayActivity], 1)).toEqual([
      weekdayActivity,
    ]);
  });

  it("keeps every weekday-specific row that covers the day for same-slot summing", () => {
    const second: BudgetInput = { ...weekendOverall, secondsAllowed: 600 };
    expect(selectBudgetsForWeekday([weekendOverall, second], 6)).toEqual([weekendOverall, second]);
  });
});

describe("effectivePolicy — weekday-varying budgets", () => {
  it("applies the weekday-specific overall budget on a covered day", () => {
    const result = effectivePolicy(
      mkInput({ date: SATURDAY, budgets: [uniformOverall, weekendOverall] }),
    );
    expect(result.overallSeconds).toBe(14400);
  });

  it("falls back to the uniform overall budget on an uncovered day", () => {
    // mkInput default date is a Monday.
    const result = effectivePolicy(mkInput({ budgets: [uniformOverall, weekendOverall] }));
    expect(result.overallSeconds).toBe(7200);
  });

  it("yields no daily limit when only a non-covering weekday budget exists", () => {
    const result = effectivePolicy(mkInput({ budgets: [weekendOverall] })); // Monday
    expect(result.overallSeconds).toBeNull();
  });

  it("varies a per-activity quota by weekday", () => {
    const weekdayActivity: BudgetInput = {
      scope: "activity",
      targetId: 2,
      window: "daily",
      secondsAllowed: 3600,
      recurrenceDays: WEEKDAYS,
    };
    const weekendActivity: BudgetInput = {
      scope: "activity",
      targetId: 2,
      window: "daily",
      secondsAllowed: 10800,
      recurrenceDays: WEEKEND,
    };
    const budgets = [weekdayActivity, weekendActivity];
    expect(effectivePolicy(mkInput({ budgets })).perActivitySeconds).toEqual([
      { scope: "activity", targetId: 2, seconds: 3600 },
    ]);
    expect(effectivePolicy(mkInput({ date: SATURDAY, budgets })).perActivitySeconds).toEqual([
      { scope: "activity", targetId: 2, seconds: 10800 },
    ]);
  });

  it("adds an active grant on top of the weekday-resolved baseline", () => {
    const grant: GrantInput = {
      scope: "overall",
      targetId: null,
      secondsGranted: 1800,
      grantedAt: new Date("2024-06-07T00:00:00Z"),
      expiresAt: new Date("2024-06-10T00:00:00Z"),
      revokedAt: null,
    };
    const result = effectivePolicy(
      mkInput({ date: SATURDAY, budgets: [uniformOverall, weekendOverall], grants: [grant] }),
    );
    expect(result.overallSeconds).toBe(14400 + 1800);
  });
});

describe("overallDailySecondsForWeekday", () => {
  it("returns the covered weekday value", () => {
    expect(overallDailySecondsForWeekday([uniformOverall, weekendOverall], 6)).toBe(14400);
  });

  it("returns the uniform fallback on an uncovered weekday", () => {
    expect(overallDailySecondsForWeekday([uniformOverall, weekendOverall], 1)).toBe(7200);
  });

  it("returns null when no overall daily budget applies that weekday", () => {
    expect(overallDailySecondsForWeekday([weekendOverall], 1)).toBeNull();
  });
});

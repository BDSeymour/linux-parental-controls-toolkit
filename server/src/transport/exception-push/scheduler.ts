/**
 * Date-specific override enforcement push (#399, Phase 13; ADR 0012 §3).
 *
 * Each tick pushes the exception-inclusive weekly allowed-hours grid for users
 * with a materially-active override via the offline queue + audited `timekpra`
 * executor (`policy.push.exceptions`), and reverts once to the standing grid
 * after the override's week rolls past. (A Monday override is the edge: its
 * revert fires once the clock reaches the next Monday, so the stale slot can
 * linger up to one cron interval.)
 *
 * License boundary: none touched — croner (MIT) + Drizzle over the policy store;
 * remote commands run over the injected SSH-subprocess executor (`CLAUDE.md`).
 */
import { Cron } from "croner";
import type { FastifyBaseLogger } from "fastify";

import type { PolicyDb } from "../../policy/db.js";
import { gatherUserExceptions, gatherUserScheduleRules } from "../../policy/group-resolution.js";
import { getUser, listUserLinks, listUsers } from "../../policy/repository.js";
import { resolveWeeklyAllowedWindows } from "../../policy/weekly-windows.js";
import type { WeeklyAllowedWindows } from "../timekpr/allowed-hours.js";
import { pushOrEnqueue, type ActionExecutor, type NewQueuedAction } from "../queue/index.js";

/** The queue `kind` a date-specific override push is stored/dispatched under. */
export const EXCEPTION_PUSH_KIND = "policy.push.exceptions";

/** The audit `reason` every override push carries (a stable query key). */
export const EXCEPTION_PUSH_REASON = "exception.window";

/** The pino `component` tag every scheduler log line carries (#11). */
export const EXCEPTION_PUSH_LOG_COMPONENT = "transport/exception-push";

/** Default cadence: every 15 minutes, bounding lag on override start/revert. */
export const DEFAULT_EXCEPTION_PUSH_PATTERN = "*/15 * * * *";

/**
 * Steady-state lookback for recently-expired exceptions: 8 days gives a full
 * day of margin over the 7-day ISO-weekday aliasing horizon. (On restart, the
 * first pass reconciles any user with an exception row regardless of age.)
 */
export const DEFAULT_EXCEPTION_LOOKBACK_MS = 8 * 24 * 60 * 60 * 1000;

/** Wiring for {@link startDateOverridePush}. */
export interface DateOverridePushOptions {
  /** The shared policy-store handle candidate users + overrides are read from. */
  readonly db: PolicyDb;
  /** The `includeExceptions: true` push executor driven by `pushOrEnqueue` and the drainer. */
  readonly executor: ActionExecutor;
  /** Server-default timezone for users with no `tz` override. */
  readonly defaultTz: string;
  /** Base logger; a `transport/exception-push` child is derived for the job. */
  readonly log: FastifyBaseLogger;
  /** croner pattern; defaults to {@link DEFAULT_EXCEPTION_PUSH_PATTERN}. */
  readonly pattern?: string;
  /** Clock seam; defaults to `() => new Date()`. */
  readonly now?: () => Date;
  /** Expired-override candidacy lookback; defaults to {@link DEFAULT_EXCEPTION_LOOKBACK_MS}. */
  readonly lookbackMs?: number;
}

/** A running scheduler the caller can kick manually or stop on shutdown. */
export interface DateOverridePushHandle {
  /** Run one reconcile pass now (also what each cron tick invokes). */
  tick(): Promise<void>;
  /** Stop the schedule permanently (e.g. on `app.close()`). */
  stop(): void;
}

/** A stable, order-independent signature of a weekly allowed-hours grid. */
function weeklySignature(weekly: WeeklyAllowedWindows): string {
  const days: string[] = [];
  for (const weekday of [1, 2, 3, 4, 5, 6, 7] as const) {
    const windows = weekly.get(weekday) ?? [];
    days.push(windows.map((w) => `${w.start}-${w.end}`).join(","));
  }
  return days.join("|");
}

/**
 * Start the date-specific override enforcement push scheduler.
 *
 * Re-asserts materially-active overrides every tick (so an out-of-band standing
 * push clobber self-heals within one cron interval), reverts once when an
 * override lapses, and sweeps all users with any exception row on the first
 * pass after startup.
 */
export function startDateOverridePush(options: DateOverridePushOptions): DateOverridePushHandle {
  const { db, executor, defaultTz, log } = options;
  const pattern = options.pattern ?? DEFAULT_EXCEPTION_PUSH_PATTERN;
  const now = options.now ?? ((): Date => new Date());
  const lookbackMs = options.lookbackMs ?? DEFAULT_EXCEPTION_LOOKBACK_MS;
  const child = log.child({ component: EXCEPTION_PUSH_LOG_COMPONENT });

  // Users with an active override (or a failed revert pending retry). Used only
  // to fire the revert push once when the grid falls back to standing.
  const tracking = new Set<number>();
  let firstPass = true;
  let stopped = false;

  /**
   * Fan a desired-state push out to every client the user is on. Returns `true`
   * iff every client push succeeded or was durably queued (no non-retriable error
   * and not aborted by `stop()`).
   */
  async function pushToClients(userId: number): Promise<boolean> {
    let allDispatched = true;
    for (const link of listUserLinks(db, userId)) {
      if (stopped) return false;
      const action: NewQueuedAction = {
        clientId: link.clientId,
        // Shared coalesce key with standing pushes so newer desired state wins.
        coalesceKey: `user:${userId}`,
        kind: EXCEPTION_PUSH_KIND,
        payload: { userId, reason: EXCEPTION_PUSH_REASON, detail: {} },
      };
      try {
        const outcome = await pushOrEnqueue(db, action, executor);
        child.debug(
          { userId, clientId: link.clientId, status: outcome.status },
          "date-override push dispatched",
        );
      } catch (error) {
        allDispatched = false;
        child.warn({ userId, clientId: link.clientId, err: error }, "date-override push failed");
      }
    }
    return allDispatched;
  }

  /** Reconcile one user's override state for this pass. */
  async function reconcileUser(userId: number, reference: Date): Promise<void> {
    const exceptions = gatherUserExceptions(db, userId);
    const tracked = tracking.has(userId);

    if (firstPass) {
      if (exceptions.length === 0) return;
    } else {
      const recent = exceptions.some(
        (e) => e.expiresAt.getTime() >= reference.getTime() - lookbackMs,
      );
      if (!recent && !tracked) return;
    }

    const tz = getUser(db, userId)?.tz ?? defaultTz;
    const schedules = gatherUserScheduleRules(db, userId);
    const overrideGrid = resolveWeeklyAllowedWindows({ schedules, tz, reference, exceptions });
    const standingGrid = resolveWeeklyAllowedWindows({ schedules, tz, reference });
    const materiallyActive = weeklySignature(overrideGrid) !== weeklySignature(standingGrid);

    // Re-assert every tick while materially active so an out-of-band standing
    // push clobber self-heals within one cron interval; otherwise push once to
    // revert (when tracked or on the first-pass restart sweep).
    if (!materiallyActive && !tracked && !firstPass) return;

    const allDispatched = await pushToClients(userId);
    if (stopped) return;
    if (materiallyActive) {
      tracking.add(userId);
      if (allDispatched) child.info({ userId }, "date-specific override pushed");
    } else if (allDispatched) {
      tracking.delete(userId);
      child.info({ userId }, "date-specific override reverted to standing policy");
    } else {
      // Keep/mark tracked so the next tick retries the failed revert.
      tracking.add(userId);
    }
  }

  const tick = async (): Promise<void> => {
    if (stopped) return;
    const reference = now();
    const users = listUsers(db);
    const activeIds = new Set(users.map((u) => u.id));
    for (const id of tracking) {
      if (!activeIds.has(id)) tracking.delete(id);
    }
    for (const user of users) {
      if (stopped) return;
      try {
        await reconcileUser(user.id, reference);
      } catch (error) {
        if (firstPass) tracking.add(user.id);
        child.error({ userId: user.id, err: error }, "date-override reconcile error");
      }
    }
    firstPass = false;
  };

  const job = new Cron(
    pattern,
    {
      name: "date-override-push",
      protect: true,
      catch: (error: unknown) => child.error({ err: error }, "date-override tick failed"),
    },
    tick,
  );

  return {
    tick,
    stop: () => {
      stopped = true;
      job.stop();
    },
  };
}

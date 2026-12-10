# Architecture

This document expands the layered architecture described in
[`proposed-tech-stack.md`](proposed-tech-stack.md) into the concrete component
diagram, data-flow, and policy model the implementation should follow. The
license-boundary rules in [`licensing-analysis.md`](licensing-analysis.md)
constrain how components are allowed to communicate.

## Component diagram

How the three consumer surfaces flow into the dashboard, through the
policy store, and out through the transport facade to its four
runners. The runners' targets on the client side are listed in the
table beneath the diagram (kept out of the diagram so Mermaid renders
the dashboard at full width).

```mermaid
flowchart TB
    subgraph Consumers["Consumers"]
        direction LR
        Admin["<b>Admin (desktop)</b><br/><code>/admin</code><br/>SvelteKit admin routes"]
        PWA["<b>Parent / child (phone)</b><br/><code>/app</code><br/>SvelteKit PWA, home-screen"]
        Ext["<b>External integrator</b><br/>e.g. next-digital-wall-calendar"]
    end

    subgraph Server["Server — Docker container"]
        direction TB
        subgraph Fastify["Fastify (TypeScript · Node.js 22)"]
            direction TB
            RAdmin["<code>/admin</code> · static SvelteKit"]
            RApp["<code>/app</code> · static SvelteKit (PWA)"]
            RApi["<code>/api</code> · JSON"]
            RInt["<code>/integrations</code> · token-auth webhooks"]
        end
        Policy["Policy service<br/>+ Grant ledger"]
        DB[("SQLite")]
        Transport["Transport facade"]
        subgraph Runners["Transport runners"]
            direction LR
            SSHTr["SSH + timekpra<br/>(subprocess)"]
            AnsTr["Ansible runner<br/>(subprocess)"]
            AWTr["AW REST client<br/>(HTTP via SSH tunnel)"]
            AGTr["AdGuard REST client<br/>(HTTP, LAN)"]
        end
        AdGuard["AdGuard Home<br/>managed or external<br/>see server-deployment.md"]

        RAdmin --> Policy
        RApp --> Policy
        RApi --> Policy
        RInt --> Policy
        Policy --> DB
        Policy --> Transport
        Transport --> SSHTr
        Transport --> AnsTr
        Transport --> AWTr
        Transport --> AGTr
        AGTr -.REST.-> AdGuard
    end

    Admin -->|HTTPS| RAdmin
    PWA -->|HTTPS JSON| RApi
    Ext -->|HTTPS bearer token| RInt
```

### Transport → client component mapping

Each transport runner reaches one or more client-side components over
SSH (or HTTP for AdGuard Home). All client-side components are
installed by `client/install-client.sh`; the server never ships their
binaries (see [`licensing-analysis.md`](licensing-analysis.md)).

| Transport runner | Client component reached | Mechanism |
|---|---|---|
| SSH + timekpra | **Timekpr-nExT daemon** (timekpra CLI invoked as root via sudoers) | SSH key-auth, subprocess `timekpra` |
| Ansible runner | **e2guardian** (`/etc/e2guardian/*`, per-UID filter groups) | SSH key-auth, playbook run |
| Ansible runner | **iptables OUTPUT** (per-UID redirect to e2guardian) | SSH key-auth, playbook run |
| Ansible runner | **ActivityWatch** (aw-server + watchers + browser extension deployment / upgrade) | SSH key-auth, playbook run |
| AW REST client | **aw-server :5600** (telemetry pull) | SSH port-forward, then HTTP REST against `localhost:5600` |
| AdGuard REST client | **AdGuard Home** (managed sidecar **or** existing homelab instance) | HTTP REST against the configured AdGuard API |
| Event stream (`/api/events/stream`) | **`pct-client-bridge`** on each enrolled client, which routes to per-user **`pct-client-agent`** | Long-lived WebSocket, **client-initiated** outbound, bearer-token auth. Carries `grant.applied`, `policy.changed`, `enforce.force_close`, `enforce.session_lock`, `lockout.cleared` (see [`client-notifications.md`](client-notifications.md)). |

## Process boundaries (license-critical)

Every line that crosses the dashed boundary between dashboard code and an
external tool is one of:

- **subprocess** — `node:child_process` (`execFile` / `spawn`), used
  for `timekpra` (locally or via `ssh2` exec) and `ansible-playbook`.
- **local REST** — HTTP client against an API the tool exposes
  (ActivityWatch, AdGuard Home).
- **config file + signal** — writing to a config path and sending the
  daemon a reload (e2guardian; managed via Ansible task).

The dashboard's source must never link GPL code in-process. The GPL
tools we orchestrate (Timekpr-nExT, Ansible) are Python, so a Node
process cannot import them anyway — keep it that way: no bindings,
embedded interpreters, or vendored GPL source. This is enforced by
convention; CI may add a dependency-allowlist check.

## Policy model

The policy store is the single source of truth on the server. Sketched
entities (final schema lives in `server/src/policy/schema.ts`
once implementation begins):

```
User          (id, display_name, tz?)
              --  tz is a nullable IANA timezone (e.g. America/New_York);
              --  NULL means "inherit the server default" (PCT_DEFAULT_TZ).
              --  The user's effective TZ defines daily/weekly/monthly
              --  budget rollover. See docs/adr/0001-budget-timezone.md.
Client        (id, hostname, ssh_user, bearer_token_hash?, enrolled_at,
                last_seen, agent_version?, component_versions?,
                versions_reported_at?)
              --  bearer_token_hash is the SHA-256 of the per-client bearer
              --  token issued at enrolment (the /api/events/stream credential);
              --  NULL for a client created via admin CRUD, set at enrol time.
              --  agent_version / component_versions (JSON: {timekpr?,
              --  e2guardian?, activitywatch?}) / versions_reported_at are the
              --  fleet inventory the client reports at enrolment (#164); all
              --  NULL until reported. The Phase-8b heartbeat (#165/#101)
              --  refreshes agent_version + versions_reported_at later.
UserOnClient  (user_id, client_id, os_username, os_user_ref)
              --  os_username / os_user_ref are OS-neutral (#230): the local
              --  login name and an account reference — a uid on Linux, a SID
              --  on Windows — so os_user_ref is TEXT (the Linux uid in its
              --  decimal-string form). UNIQUE(client_id, os_user_ref).

EnrolmentToken (id, token_hash, hostname?, supervised_users[],
                expires_at, created_at, consumed_at?, consumed_client_id?)
              --  single-use, expiring client-enrolment credential (#77).
              --  Admin mints one bound to the policy-user ↔ OS-account
              --  mapping; POST /api/clients/enrol redeems it (creating the
              --  Client + UserOnClient rows) and marks it consumed. Only the
              --  SHA-256 token_hash is stored, never the plaintext.

Activity      (id, kind=app|app_group|domain|domain_group, matcher)
ActivityGroup (id, name)  --  many-to-many with Activity

Budget        (id, user_id, scope=overall|activity|group,
                target_id?, window=daily|weekly|monthly,
                seconds_allowed)

Schedule      (id, user_id, target_kind, target_id?,
                <recurrence>, action=allow|deny|extend, ordinal,
                effective_from?, effective_to?)
              --  Evaluated ascending by ordinal; first active rule wins.
              --  See docs/adr/0004-schedule-precedence.md.
              --  <recurrence> = day-of-week + intra-day window; NULL = always-on.
              --  effective_from/to date-scope the rule. Recurrence grammar and
              --  date scoping per docs/adr/0005-recurrence-and-date-scoping.md
              --  (columns reserved by #146; resolver is Phase 4 / #143).

Exception     (id, user_id, ...,  effective_from?, expires_at)
              --  effective_from pre-schedules the override; expires_at is the
              --  effective end. See docs/adr/0005-recurrence-and-date-scoping.md.

UsageSample   (user_id, client_id, activity_id, started_at, ended_at)
              --  populated from ActivityWatch pulls

Grant         (id, user_id, scope=overall|activity|group, target_id?,
                seconds_granted, expires_at,
                source=admin|integration:<name>, source_ref?,
                granted_at, revoked_at?)
              --  immutable ledger; per-day budget = policy + Σ(active grants)
              --  source_ref is the integrator's idempotency key
                  (e.g. the calendar's chore-completion id)

IntegrationToken (id, name, scopes[], created_at, last_used_at,
                  revoked_at?, hashed_secret)
              --  one row per external system that may call /integrations/*

NotificationPolicy (user_id, enabled, sound_profile,
                    grace_seconds, cadence_overrides_json)
              --  per-user knobs for the client-side notification
                  experience; pushed to the client and cached there
                  (see docs/client-notifications.md)
```

### Group-targeted policy (user groups)

A second axis lets policy be defined **once for a group of supervised users** and
inherited, with an individual's own rule taking precedence — "set bedtime for all
the kids once, but let Alice's calendar override it". `UserGroup` + a
many-to-many membership (a user belongs to ≥0 groups) carry the axis (#124/#181),
and the rule entities gain group-keyed twins kept in **separate tables** rather
than relaxing the user-keyed tables to nullable owners (ADR 0007 / ADR 0008 →
"Why separate tables"):

```
UserGroup     (id, name)  --  many-to-many with User (#124)
GroupSchedule (id, user_group_id, <Schedule shape minus user_id>)  --  #182
GroupException(id, user_group_id, <Exception shape minus user_id>) --  #182
GroupBudget   (id, user_group_id, scope, target_id?, window,
                seconds_allowed)  --  #134, the Budget shape minus user_id
```

The two tables for each axis converge at **resolution**, not storage. For
schedules, `policy/group-resolution.ts` → `gatherUserScheduleRules` merges a
member's own rules (first) with each group's rules into one precedence-ordered
list the existing resolver consumes (ADR 0007). For budgets,
`gatherUserBudgets` resolves the member's **effective baseline** per
`(scope, window, target)` slot: the member's own budget for the slot if set,
otherwise the inherited group budget (lowest group id wins on a multi-group tie)
— full-replace, never a sum, because a `Budget` is a single baseline figure and
**grants are the additive layer** on top (ADR 0008). Doling reward time to an
individual therefore adjusts only *that* member's effective numbers (the grant
is `user_id`-keyed); the group baseline and other members are untouched.

### Recurrence and date-scoping

Time-varying policy — "no Discord weekdays 16:00–18:00", "extra hour during
spring break" — is represented as **rules**, not materialised per-day rows, and
"what applies on day *D*" is resolved on the fly. `Schedule` carries a
purpose-built recurrence (a day-of-week set plus an intra-day start/end window,
not cron or RRULE) and an optional `effective_from`/`effective_to` date range;
`Exception` gains an optional `effective_from` (its `expires_at` is the
effective end). A rule with no recurrence and no effective window is the
degenerate **always-on** case, identical to today's uniform rule. Recurrence
weekdays and times, and the date gates, are all evaluated in the user's
effective timezone (the same rule as budget rollover, above). This grammar is
the "is this rule active at instant *T*?" predicate that
[ADR 0004](adr/0004-schedule-precedence.md) deferred; first-match-wins
precedence then ranks the rules that are active. The full decision —
grammar, date anchoring, resolve-vs-materialise, retention interaction, and the
reserved column shape — is in
[`docs/adr/0005-recurrence-and-date-scoping.md`](adr/0005-recurrence-and-date-scoping.md).
The columns are reserved in Phase 2 (#146); the resolver and editors land in
Phase 4 (#143/#140) and Phase 13 (#141/#142).

### Timezones and budget rollover

All timestamps are stored, computed, logged, and transmitted in **UTC** —
`UsageSample` times, `Grant` times, audit entries, `last_seen`, and the
JSON API / event-stream payloads. Local time enters in exactly one place:
deciding when a daily/weekly/monthly budget *rolls over*. That boundary is
computed in the user's **effective timezone** — `User.tz` if set,
otherwise the server default `PCT_DEFAULT_TZ` — so "how much does Alice
have left today?" has a precise answer without ever storing local-time
strings.

The mid-window case (a user changing timezone partway through a day, e.g.
moving house or on vacation) is resolved by
[`docs/adr/0003-mid-window-timezone-change.md`](adr/0003-mid-window-timezone-change.md):
the in-flight window is **pinned to the timezone in effect when it opened**,
so a `tz` change takes effect only from the next window boundary and a
budget edge never shifts under the user mid-window. The shared budget-window
helper (`server/src/policy/budget-window.ts`) applies this rule for every
rollup. The original storage decision, with the options weighed, is in
[`docs/adr/0001-budget-timezone.md`](adr/0001-budget-timezone.md).

Key derived views the dashboard renders:

- **Per-user budget burndown**: how much of each budget has been consumed
  today / this week / this month.
- **Per-activity timeline**: when each activity was active, sourced from
  `UsageSample`.
- **Pending policy changes**: queued for clients that are currently offline.

## Data flow

### Outbound (server → client) — policy push

1. Admin edits policy in the dashboard.
2. Dashboard writes the change to SQLite and computes the per-client diff.
3. For session-limit-only changes: invoke `timekpra` over SSH for each
   affected client.
4. For file-level changes (e2guardian groups, iptables rules, new
   ActivityWatch deployment): run the appropriate Ansible playbook against
   the client inventory.
5. If a client is offline, the change is queued; an Ansible run is
   scheduled on next reconnect (detected by SSH probe).

In **Phase 4** the session-limit push (step 3) is **live** (#201). Every
mutating policy write computes the same per-client `PolicyPushCommand` it always
did, but the dispatcher (`server/src/transport/policy-push/`,
`component: "transport/policy-push"`) now resolves the affected user's effective
overall policy and pushes it over the SSH + `timekpra` transport:

- the per-weekday daily limit, the rolling weekly/monthly limits, and the
  recurring allowed-days/allowed-hours grid (resolved via the #143 resolver and
  the #140 weekly-window bridge);
- through the **offline queue** (#84): reachable clients are pushed immediately,
  unreachable ones are queued and replayed on the next successful SSH probe
  (step 5);
- recorded in the **audit log** (#85): every issued command, with attribution,
  for the admin Clients/audit views. Read-only **health probes** (the
  `systemctl is-active` liveness checks the Clients page runs over SSH, #81)
  are deliberately **excluded** from this trail — they carry no admin intent and
  a fleet-wide probe on every page load would drown the real commands in noise,
  so the prober runs over the un-audited SSH surface by design.

Removing a user↔client link is an **unmanage** push (#253): the deleting route
captures the supervised account's `os_username` before the link cascades
away and the executor pushes a fully-**unrestricted** `timekpra` config (the
whole day every day, rolling caps at their maxima) so an unlinked account isn't
left enforced by whatever limits were last pushed. This is deliberately *not* a
session-kill or a zero limit — full lockout is a Phase-8c concern, the opposite
intent — and it rides the same offline queue + audit log as every other push.

The push is **fire-and-forget** from the HTTP handler — a mutation does not block
on SSH round-trips to (possibly offline) clients; durability for offline clients
comes from the queue + the periodic drainer. The live transport needs the
server's SSH key (generated on first run, #39); until it exists the dispatcher
falls back to the **logging stub** (`server/src/transport/stub.ts`, #54,
`component: "transport/stub"`) so the dashboard still starts and CRUD still
works (the change is logged, not dispatched). The file-level Ansible push
(step 4) is still Phase 6, and per-activity limit enforcement is Phase 8
(#98/#99, via usage-poll + agent force-close — not Timekpr PlayTime; see
[ADR 0010](adr/0010-per-activity-enforcement-mechanism.md)) — both plug into the
same call sites without reshaping them.

#### "Add time today" — the same-day adjustment lever (#257)

`POST /api/users/:userId/time-today` is a manual admin action that adjusts a
supervised user's **remaining time for today** (`timekpra --settimeleft USER
(+|-|=) SECONDS`) on their linked client(s) — the pre-Grant-ledger bonus / unlock
affordance (#185). It does **not** change the standing daily `Budget`; it is a
same-day, ephemeral nudge that Timekpr forgets at the daily rollover. The durable,
auditable, idempotent path is the **Grant ledger** (Phase 10), which supersedes
this lever.

Two ways it deliberately differs from the standing policy push above:

- **Awaitable, not fire-and-forget.** The admin clicked "give Alice 30 more
  minutes" and wants to know it took, so the route awaits the transport and
  returns a per-client `applied | unreachable | failed` result.
- **Online-only — _not_ routed through the offline queue.** The queue (#84) is
  at-least-once with coalescing and therefore requires **idempotent** executors;
  the standing push satisfies that by setting *absolute* limits. An additive
  `--settimeleft +N` is **not** idempotent — a crash-then-replay would
  double-apply and coalescing two queued adjustments would drop one. So an
  adjustment to an unreachable client is reported as `unreachable` rather than
  queued. (A queue-safe absolute-target variant could be added later if a
  same-day adjustment to an offline client is ever wanted; tracked as a
  follow-up.)

Both paths are still recorded in the **audit log** (#85) — the `--settimeleft`
command is attributed to `actor: "admin"`, `reason: "time.adjusted"`. When the
live transport isn't wired (no SSH key yet), the route returns `503
transport_unavailable` rather than silently no-op'ing.

### Inbound (client → server) — telemetry pull

1. Periodic job on the server (croner inside the dashboard process)
   opens an SSH tunnel to each enrolled client, forwarding a local port
   to the client's `aw-server` on `localhost:5600`.
2. Dashboard calls `aw-server`'s REST API to pull events for the polling
   window.
3. Events are normalised into `UsageSample` rows. Raw event blobs are
   discarded; only aggregated samples are kept.
4. The dashboard re-checks budgets; if a per-activity quota is exhausted,
   it triggers the enforcement step — `enforce.force_close` to the per-user
   agent, with an SSH ad-hoc `pkill` fallback (#98/#99). This is the single
   per-activity enforcement authority; Timekpr PlayTime is not used (see
   [ADR 0010](adr/0010-per-activity-enforcement-mechanism.md)).

ActivityWatch's REST API is unauthenticated. We never expose it on the
network — all access goes through SSH port forwarding initiated by the
server, which is consistent with the upstream project's guidance.

## Enforcement responsibilities — who does what

| Concern | Enforced by | Configured by |
|---|---|---|
| Total session time | Timekpr-nExT (logind) | `timekpra` over SSH |
| Per-app deny (hard block) | AppArmor | Ansible-deployed profile |
| Per-app / app-group time quota | Dashboard polling + agent force-close (SSH `pkill` fallback) | usage-poll decision (#98/#99) |
| Per-website filter | e2guardian | Ansible-deployed config |
| Per-website time-window | e2guardian (native `#time:` list tag) | Ansible-deployed config |
| DNS-level block | AdGuard Home | Dashboard via REST API |

Per-app *and* app-group time quotas share **one** enforcement authority: the
custom usage-poll → decision → agent force-close path. Timekpr-nExT PlayTime was
evaluated as the app-group mechanism and **not adopted** — it provides only a
single shared budget across all its activities, not the independent per-activity
budgets the policy model requires; see
[ADR 0010](adr/0010-per-activity-enforcement-mechanism.md).

Per-website **time-windows** (a recurring "no YouTube 16:00–18:00 on weekdays"
deny, #216) are enforced by e2guardian's **native `#time:` list support**, not by
a client-side systemd timer or a dashboard re-push at each window boundary. The
dashboard renders the window into a `#time:`-tagged `.Include` on the user's
filter group (`<sh> <sm> <eh> <em> <days>`, days as cron digits Sun=0..Sat=6),
and e2guardian evaluates the constraint itself at request time. This keeps
enforcement purely *config-file + reload* — no extra scheduler to install or keep
in sync, and no clock-drift race between a re-push and the window edge. e2guardian
`#time:` expresses weekday + time-of-day only; calendar **date-scoped** denies
(`effective_from`/`effective_to`) are not representable this way and ride with the
date-scoped resolver work (#142).

## External integrations

The dashboard's `/api/*` JSON contract is the single integration surface
for both the built-in frontends and for external systems. A dedicated
`/integrations/*` namespace under `/api` holds endpoints meant for
machine-to-machine calls, authenticated with per-integration tokens
managed in the admin UI.

### Planned integrator: next-digital-wall-calendar

The longer-term goal is API compatibility with
[next-digital-wall-calendar](https://github.com/BDSeymour/next-digital-wall-calendar),
a family calendar and chore-tracking app, so that completing a chore or
calendar event in the calendar app can grant screen-time rewards in the
parental-controls toolkit. Example flow:

1. A child marks "clean room" complete in the calendar app.
2. The calendar app's reward rule says "+30 min overall screen time".
3. The calendar's backend POSTs to the dashboard:
   ```http
   POST /api/integrations/grants
   Authorization: Bearer <integration-token>
   Content-Type: application/json

   {
     "user_ref": "alice",
     "scope": "overall",
     "seconds": 1800,
     "expires_at": "2026-06-05T23:59:59-04:00",
     "source_ref": "calendar:chore-completion:42a9...",
     "reason": "Cleaned room (chore reward)"
   }
   ```
4. The dashboard records a `Grant` row, recomputes Alice's effective
   budget for today, and pushes the new daily limit to her client via
   the SSH+`timekpra` transport.
5. If the calendar retries the same request (network blip, queue replay),
   the dashboard recognises `source_ref` and no double-grant occurs.

### Rules that apply to any external integrator

- All external traffic enters via `/api/integrations/*`. No side channels.
- Per-integration tokens are scoped (e.g. `grants:write`,
  `policy:read`), revocable from the admin UI, and rate-limited per token.
  The limit is a fixed in-process window keyed by the authenticated token
  (`PCT_INTEGRATIONS_RATE_LIMIT_MAX` requests per
  `PCT_INTEGRATIONS_RATE_LIMIT_WINDOW_SECONDS`, default 120 / 60 s). It is
  enforced in the integration guard right after authentication, so a noisy
  integrator is throttled regardless of the endpoint or scope it targets (an
  over-limit request is rejected before the scope check, so a wrong-scope flood
  is throttled too). Every **authenticated** response carries `RateLimit-Limit`
  / `RateLimit-Remaining` / `RateLimit-Reset` (an unauthenticated `401` carries
  none — no token is known yet); an over-limit request is rejected `429` with
  the standard `{ error: { code: "rate_limited", … } }` envelope and a
  `Retry-After` header.
- Grant requests are **idempotent by `source_ref`**. The integrator owns
  the dedupe key; the dashboard enforces uniqueness.
- The `Grant` ledger is immutable: revocations are a separate row, not an
  edit. The admin can see every grant the calendar (or any future
  integrator) has ever made.
- Grants are **additive** on top of policy budgets, never a replacement.
  Policy stays the baseline; grants are a separable, auditable overlay.
- Grant scopes mirror policy scopes (`overall`, `activity`, `group`) so
  the integrator can grant "30 minutes of overall time" or
  "45 minutes of YouTube" with the same primitive.
- Grants always have an `expires_at` (typically end-of-day) to prevent
  unbounded accumulation.

The reciprocal direction (dashboard → calendar, e.g. notifying the
calendar that a budget was exceeded) is out of scope for now but stays
open: same pattern, the dashboard would hold a per-integration outbound
webhook URL.

## API conventions

The `/api/*` surface is the single contract for both built-in frontends
and external integrators, so its conventions are fixed once (issue #50)
and every later route — policy CRUD, auth, integrations — builds on them.

- **DTOs live in `server/src/api/`** as zod schemas; consumers import the
  **inferred** types (`z.infer`) re-exported from `server/src/api/index.ts`.
  This is the documented import surface for the SvelteKit frontend — there
  are no hand-maintained interfaces and no runtime coupling between
  frontend and backend.
- **Request validation** is a zod-aware Fastify validator compiler: a route
  declares `schema: { body, querystring, params, headers }` as zod schemas,
  and a custom `ZodTypeProvider` infers the handler's `request.*` types from
  them. Invalid input never reaches a handler.
- **One error envelope.** Every `/api/*` error is serialized as
  `{ "error": { "code", "message", "details"? } }`. `code` is a stable
  machine-readable string (`validation_error`, `not_found`, …); `details`
  carries one structured entry per rejected field for validation failures.
  Unexpected errors collapse to a generic `internal_error` 500 — the real
  error is logged, never leaked to the client. (We chose this small shape
  over RFC 9457 `problem+json` for ease of typing and frontend consumption;
  the envelope is itself a zod schema, `errorEnvelopeSchema`.)
- **Encapsulation.** The validation hook, error handler, and not-found
  handler are installed inside the `/api` plugin scope only, so `/`,
  `/healthz`, and the static `/admin`·`/app` mounts keep their own
  behaviour.

`GET /api/meta` (`{ name, apiVersion }`) is the trivial route that proves
the prefix and conventions are mounted.

## Failure modes the design must handle

- **Client offline at policy-change time** — queue the change; replay on
  next successful SSH probe.
- **Telemetry gap** — accept it; budgets are conservative (no usage data
  means no consumption credited, not punitive deduction).
- **Clock skew** — clients NTP-sync; budgets compute on the server clock
  but reconcile with `UsageSample` end-times reported by the client.
  Both sides agree on UTC, so reconciliation is unambiguous; only the
  budget *rollover* boundary is interpreted in the user's effective
  timezone (see "Timezones and budget rollover" above and
  [`docs/adr/0001-budget-timezone.md`](adr/0001-budget-timezone.md)).
- **Tamper attempt on client** — periodic Ansible re-application of the
  desired state reverts unauthorised edits. Audit log records each
  reversion.
- **Server outage** — clients keep enforcing their last-known
  Timekpr-nExT / e2guardian / iptables state. The server is a control
  plane, not a data plane.

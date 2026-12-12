# Plan — #314: ADR for the pause-on-lock model & authority

Root sub-issue of the pause-on-lock epic (**#313**). Roadmap:
`docs/roadmap.md` → Phase 8b (with one Phase-4 Timekpr piece #318 and one
Phase-9 UI piece #320).

## Deliverable

[`docs/adr/0017-pause-on-lock.md`](../adr/0017-pause-on-lock.md) (renumbered
from `0015` after ADR 0015 was taken by AdGuard DNS filtering on `main`)
settles the six design forks that unblock #315–#320:

1. **Overall-clock authority**: Timekpr-native inactive tracking (`timekpra`).
2. **Per-activity authority**: Authoritative server pause-ledger exclusion in `usage.ts` / `normalise.ts`, with AFK clipping as defense-in-depth.
3. **Wire protocol**: Capability-gated `session.locked` / `session.unlocked` client→server frames (ADR 0007, no `eventProtocol` bump).
4. **Reconciliation & bounds**: Idempotent open/close keyed by `(user, client, session, lockedAt)`, optional `max_pause_minutes`, and reconnect reconciliation.
5. **System interactions**: Freeze grace timers (#292), warning cadence (#103), and parent low-time push (#65); coexist with involuntary `locked_out` (#107/#108).
6. **Policy knob**: Per-user/policy `pause_on_lock` boolean (default on) + optional `max_pause_minutes`.

Cross-referenced in `docs/roadmap.md` (Phase 8b) and `docs/client-notifications.md`.

## Non-goals

No code, schema migration, protocol module, or detector — those live in sibling
sub-issues #315–#320. License boundary and tamper ceiling remain unchanged.

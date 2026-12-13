# Plan — #345: ADR for the dashboard's client privilege model

- **Issue:** [#345](https://github.com/BDSeymour/linux-parental-controls-toolkit/issues/345)
- **Type:** decision / ADR (docs only). Gates #346 (sudoers drop-in), #348 (reconcile playbook + API), #349 (admin upgrade UI), and interacts with #350 (outbound pull-model spike).
- **Branch:** `claude/compassionate-tesla-m2g8hm`

## Deliverable

[`docs/adr/0018-client-privilege-model.md`](../adr/0018-client-privilege-model.md)
(renumbered from `0014` after ADR 0014 was taken on `main`) settles the
privilege model for `pct-agent` and is cross-linked from
`docs/client-install.md` → "Tamper resistance posture":

- **Finding:** Phase-6 playbooks use Ansible module `become: true`, which invokes `/bin/sh -c '… python3 …'` as root (even with `pipelining = True`), so a discrete NOPASSWD binary whitelist cannot scope them.
- **Recommendation:** **Option A** (dedicated, documented Ansible `become` drop-in for `pct-agent`, kept separate from the `timekpra` rule) now within the household trust model, with **Option B** (pinned reconcile-wrapper scripts) as the tightening path if the server moves outside the household (#27). Push-vs-pull is recorded for spike #350.

## Out of scope (tracked)

- Implementing the sudoers drop-in / wrapper (#346, gated on A-vs-B confirmation), reconcile playbook + API (#348), admin UI (#349), pull-model spike (#350), and live client verification (deferred to the #157 live gate).

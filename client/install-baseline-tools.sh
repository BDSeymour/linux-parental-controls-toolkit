#!/usr/bin/env bash
#
# install-baseline-tools.sh — install + baseline-configure the three upstream
# enforcement/telemetry tools on a supervised Linux client (Phase 3, #79):
#
#   - Timekpr-nExT   (session limits; driven later by the dashboard via
#                     `timekpra` over SSH)
#   - ActivityWatch  (activity telemetry; pulled later over an SSH tunnel)
#   - e2guardian     (web filtering; real rules managed later by Ansible)
#
# It also ensures the OpenSSH server is installed and running: the dashboard
# reaches every client over SSH (as the pct-agent principal #78), and a fresh
# Linux Mint ships no SSH server by default.
#
# This lays the tools down and writes a *safe baseline* only — enough that the
# post-install self-test (#80) passes. The managed configuration (real
# e2guardian filter rules, the iptables OUTPUT redirect, ActivityWatch
# upgrades, AppArmor) is owned by the Phase 6 Ansible playbooks (#90/#91/#92);
# this script deliberately stops at the baseline and leaves those as
# documented extension points. There is **no iptables work here**.
#
# License boundary (docs/licensing-analysis.md): the GPL tools are installed
# from the distribution's package manager and the projects' own upstream
# releases — never vendored into this repository or bundled into the dashboard
# image. ActivityWatch is only ever reached over its REST API.
#
# Tamper-resistance posture (docs/client-install.md): this is a least-
# privilege baseline, not lockdown. Nothing here exists to "make circumvention
# harder".
#
# The script is idempotent (re-running reconciles) and dry-run aware: set
# PCT_DRY_RUN=1 to print the intended plan without touching the system — that
# is how CI and the bats tests exercise it without root, network, or the
# tools installed.
#
# Sourceable: the orchestrator (client/install-client.sh, #76) sources this
# and calls pct_install_baseline_tools. Run directly for a standalone install:
#
#   sudo bash client/install-baseline-tools.sh --supervised-user alice
#   PCT_DRY_RUN=1 bash client/install-baseline-tools.sh --supervised-user alice

set -euo pipefail

# Resolve our own directory so we can source the shared helpers whether run
# directly or sourced from the orchestrator.
PCT_BASELINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=client/lib/pct-common.sh
. "${PCT_BASELINE_DIR}/lib/pct-common.sh"
# shellcheck source=client/lib/pct-dispatch.sh
. "${PCT_BASELINE_DIR}/lib/pct-dispatch.sh"

# --- pinned upstream artifacts ---------------------------------------------
#
# ActivityWatch publishes a prebuilt release bundle (no apt package). Pin the
# version + SHA-256 so the artifact is reproducible and under our control;
# kept in step with scripts/start-aw-server.sh so the repo pins one AW
# version. Both overridable via the environment.
AW_VERSION="${AW_VERSION:-v0.13.2}"
AW_SHA256="${AW_SHA256:-8f62b10babf8a8f108cbdf7267c02fbc1ce2a970fa9535f230b3416b803e3360}"
AW_PREFIX="${AW_PREFIX:-/opt/activitywatch}"
AW_HOST="${AW_HOST:-127.0.0.1}"
AW_PORT="${AW_PORT:-5600}"

# Set to 1 by pct_baseline_install_activitywatch when it replaces a *different*
# previously-installed AW version (a genuine upgrade). The configure step reads
# it to decide whether the running per-user units need a restart to pick up the
# new binaries. A first install (no prior version) and a same-version no-op
# re-run both leave it 0 — see #347.
PCT_AW_VERSION_CHANGED=0

# timekpr-next now ships in the Debian/Ubuntu repositories, so by default we
# install it straight from the distro (a plain `apt-get install timekpr-next`,
# no external repository). The upstream PPA is kept as an opt-in fallback for
# older releases that predate the packaged version — set PCT_TIMEKPR_USE_PPA=1
# to add it. We avoid the PPA by default because its add-apt-repository path has
# proven flaky (the Launchpad lookup's fixed ~10s timeout fails on slow links).
PCT_TIMEKPR_USE_PPA="${PCT_TIMEKPR_USE_PPA:-0}"

# Server-hosted timekpr-next mirror (#394, epic #389): when PCT_TIMEKPR_MIRROR_URL
# (or PCT_TIMEKPR_MIRROR_PROBE_URL from install-client.sh) is set, probe
# <url>/manifest.json and install the cached .deb over the LAN instead of
# hitting Launchpad. Set PCT_TIMEKPR_MIRROR_URL=none|disabled|0 to opt out.
PCT_TIMEKPR_MIRROR_URL="${PCT_TIMEKPR_MIRROR_URL:-}"
PCT_TIMEKPR_MIRROR_PROBE_URL="${PCT_TIMEKPR_MIRROR_PROBE_URL:-}"
PCT_TIMEKPR_MIRROR_REQUIRE_SHA256="${PCT_TIMEKPR_MIRROR_REQUIRE_SHA256:-0}"
PCT_MIRROR_FETCH_TIMEOUT="${PCT_MIRROR_FETCH_TIMEOUT:-30}"
PCT_CURL="${PCT_CURL:-curl}"
PCT_APT_GET="${PCT_APT_GET:-apt-get}"
PCT_DPKG_QUERY="${PCT_DPKG_QUERY:-dpkg-query}"
PCT_DPKG_DEB="${PCT_DPKG_DEB:-dpkg-deb}"

PCT_TIMEKPR_MIRROR_ACTIVE=0
PCT_TIMEKPR_MIRROR_ACTIVE_URL=""
PCT_TIMEKPR_MIRROR_PKG=""
PCT_TIMEKPR_MIRROR_VER=""
PCT_TIMEKPR_MIRROR_FILE=""
PCT_TIMEKPR_MIRROR_SHA256=""
PCT_TIMEKPR_MIRROR_INSTALLED_PKG=""
PCT_TIMEKPR_MIRROR_INSTALLED_VER=""

# Timekpr-nExT upstream PPA (Ubuntu/Mint), used only when PCT_TIMEKPR_USE_PPA=1.
# We add it ourselves rather than via `add-apt-repository`, whose Launchpad
# lookup has a ~10s timeout hardcoded in software-properties (no flag, no env
# var) — too short for a slow link. Doing the two fetches (signing-key
# fingerprint + key) with curl lets us set the timeout ourselves
# (PCT_PPA_FETCH_TIMEOUT), pins trust to that key, and drops the
# software-properties dependency for this step.
TIMEKPR_PPA="${TIMEKPR_PPA:-ppa:mjasnik/ppa}"
TIMEKPR_PPA_OWNER="${TIMEKPR_PPA_OWNER:-mjasnik}"
TIMEKPR_PPA_NAME="${TIMEKPR_PPA_NAME:-ppa}"
# Where the PPA publishes packages, and its Launchpad API record (queried for
# the signing-key fingerprint). Overridable wholesale for tests / mirrors.
TIMEKPR_PPA_URI="${TIMEKPR_PPA_URI:-https://ppa.launchpadcontent.net/${TIMEKPR_PPA_OWNER}/${TIMEKPR_PPA_NAME}/ubuntu}"
TIMEKPR_PPA_LP_API="${TIMEKPR_PPA_LP_API:-https://api.launchpad.net/devel/~${TIMEKPR_PPA_OWNER}/+archive/ubuntu/${TIMEKPR_PPA_NAME}}"
# Keyserver the signing key is fetched from, by fingerprint.
PCT_KEYSERVER_URL="${PCT_KEYSERVER_URL:-https://keyserver.ubuntu.com/pks/lookup}"
# Optionally pin the fingerprint to skip the Launchpad API entirely (most robust
# on a flaky link).
TIMEKPR_PPA_FINGERPRINT="${TIMEKPR_PPA_FINGERPRINT:-}"
# Apt suite (the Ubuntu series the PPA is built for). Defaults to the host's
# Ubuntu base codename (Mint reports it in UBUNTU_CODENAME, e.g. jammy);
# overridable.
TIMEKPR_PPA_SUITE="${TIMEKPR_PPA_SUITE:-}"
# The apt source + (armoured) keyring we write. Modern apt accepts an armoured
# key in Signed-By when the file ends .asc, so no gpg/dearmor step is needed.
TIMEKPR_PPA_KEYRING="${TIMEKPR_PPA_KEYRING:-/etc/apt/keyrings/timekpr-next-ppa.asc}"
TIMEKPR_PPA_SOURCES="${TIMEKPR_PPA_SOURCES:-/etc/apt/sources.list.d/timekpr-next-ppa.sources}"
# Per-fetch network timeout (seconds) for the Launchpad/keyserver curls — the
# whole point of adding the PPA ourselves: a value we control, unlike
# add-apt-repository's fixed ~10s. Raise it on a slow link.
PCT_PPA_FETCH_TIMEOUT="${PCT_PPA_FETCH_TIMEOUT:-60}"
# Idempotency: presence of our sources file — or a legacy add-apt-repository
# `*mjasnik*.list` from an earlier install — means the repo is already
# configured. Overridable so tests can point it at a fixture.
TIMEKPR_PPA_LIST_GLOB="${TIMEKPR_PPA_LIST_GLOB:-/etc/apt/sources.list.d/*mjasnik*.list}"

# Timekpr-nExT's own config + client-indicator autostart (#268). In Alpha-1 the
# richer pct-client-agent cadence/grace UX (Phase 8b) is not shipped, so
# Timekpr-nExT's native client indicator is the ONLY warning a supervised user
# gets before a session cutoff. We tune its warning lead times to be generous
# and ensure its indicator autostarts for each supervised user. All paths +
# values are overridable on the established PCT_* pattern so the tests can
# exercise this without root or the package installed.
PCT_TIMEKPR_CONF="${PCT_TIMEKPR_CONF:-/etc/timekpr/timekpr.conf}"
# Seconds before a cutoff for the single "time's almost up" heads-up
# (upstream default 60). Generous Alpha-1 value: 5 minutes of warning.
# Invariant: keep this >= the final-warning countdown below — the heads-up
# fires first, then the continuous countdown runs through to the cutoff. If you
# override one, override the other so the ordering holds.
PCT_TIMEKPR_FINAL_NOTIFICATION_TIME="${PCT_TIMEKPR_FINAL_NOTIFICATION_TIME:-300}"
# Seconds of continuous final countdown before a cutoff (upstream default 10).
# Generous Alpha-1 value: the whole final minute counts down.
PCT_TIMEKPR_FINAL_WARNING_TIME="${PCT_TIMEKPR_FINAL_WARNING_TIME:-60}"
# The package's system-wide client-indicator autostart entry, and the per-user
# filename we drop into ~/.config/autostart to guarantee + force-enable it.
PCT_TIMEKPR_AUTOSTART_SRC="${PCT_TIMEKPR_AUTOSTART_SRC:-/etc/xdg/autostart/timekpr-client.desktop}"
PCT_TIMEKPR_CLIENT_DESKTOP="${PCT_TIMEKPR_CLIENT_DESKTOP:-timekpr-client.desktop}"

# Where the per-supervised-user e2guardian baseline skeletons live. A
# pct-namespaced directory so we never disturb a household's existing
# e2guardian config; Phase 6 Ansible reads these as the seed for the real
# per-UID filter groups.
E2G_DIR="${E2G_DIR:-/etc/e2guardian}"
E2G_PCT_DIR="${E2G_PCT_DIR:-${E2G_DIR}/pct.d}"

# The OpenSSH server's systemd unit. On Debian/Ubuntu/Mint the openssh-server
# package's unit is ssh.service (sshd.service is an alias). Kept overridable and
# named to match self-test.sh's PCT_SSHD_SERVICE so the two stay in lockstep.
PCT_SSHD_SERVICE="${PCT_SSHD_SERVICE:-ssh.service}"

# The systemctl, loginctl, and sudo binaries, overridable so the bats suite can
# point them at recorder stubs without root or a live systemd.
PCT_SYSTEMCTL="${PCT_SYSTEMCTL:-systemctl}"
PCT_LOGINCTL="${PCT_LOGINCTL:-loginctl}"
PCT_SUDO="${PCT_SUDO:-sudo}"

# Per-user systemd runtime directory root and wait knobs for the user bus after
# `loginctl enable-linger` (overridable so bats tests can exercise both the
# active-bus and no-bus-yet paths without sleeping or touching /run/user).
PCT_RUN_USER_DIR="${PCT_RUN_USER_DIR:-/run/user}"
PCT_USER_BUS_WAIT_ATTEMPTS="${PCT_USER_BUS_WAIT_ATTEMPTS:-5}"
PCT_USER_BUS_WAIT_DELAY="${PCT_USER_BUS_WAIT_DELAY:-1}"

# Restart/reload a system unit to APPLY a config change, but only when the config
# actually changed across this run. `before` is a pct_file_checksum captured
# before the write; if the file's checksum still matches, this is a no-op — so a
# re-run that changes nothing never bounces the daemon. Without this, the baseline
# only `enable --now`s a unit (a no-op for an already-running one), so on a re-run
# changed config is written to disk but the running daemon keeps the old config
# until a manual restart — the upgrade-in-place gap this closes (#347).
#
# `action` is a systemctl verb; use the `try-*` forms (try-restart,
# try-reload-or-restart) so an *inactive* unit is a clean no-op rather than an
# error under the caller's `set -e`. A genuine failure of an active unit to come
# back up is NOT swallowed — it returns non-zero and aborts the run, which is
# the intended behaviour (a daemon that won't restart should surface, not pass
# silently). Dry-run prints the conditional intent.
pct_apply_change() {
  local file="$1" before="$2" unit="$3" action="$4"
  if pct_is_dry_run; then
    printf '%s %s %s %s (only if %s changed)\n' \
      "$PCT_DRYRUN_PREFIX" "$PCT_SYSTEMCTL" "$action" "$unit" "$file" >&2
    return 0
  fi
  if [ "$before" = "$(pct_file_checksum "$file")" ]; then
    pct_log "${file} unchanged; not restarting ${unit}"
    return 0
  fi
  pct_log "${file} changed; ${action} ${unit} to apply"
  "$PCT_SYSTEMCTL" "$action" "$unit"
}

# --- step: apt repositories & server mirror --------------------------------

pct_mirror_valid_url() {
  local re='^https?://[^[:space:]"'\''<>?#@[:cntrl:]]+$'
  [[ "$1" =~ $re ]]
}

pct_mirror_is_opted_out() {
  case "${1:-}" in
  none | disabled | 0 | false | no) return 0 ;;
  *) return 1 ;;
  esac
}

# Validate package, version, .deb basename, and optional sha256 against strict allowlists.
pct_mirror_validate_fields() {
  local pkg="$1" ver="$2" name="$3" sha256="${4:-}"
  local ver_re='^[A-Za-z0-9._+~:-]{1,64}$'
  local file_re='^[A-Za-z0-9][A-Za-z0-9._+~-]*\.deb$'
  local sha_re='^[0-9a-fA-F]{64}$'
  case "$pkg" in
  timekpr-next | timekpr-next-beta) ;;
  *)
    pct_err "timekpr mirror has invalid package '${pkg}'"
    return 1
    ;;
  esac
  [[ "$ver" =~ $ver_re ]] || {
    pct_err "timekpr mirror has invalid version '${ver}'"
    return 1
  }
  { [[ "$name" =~ $file_re ]] && [[ "$name" != *".."* ]] && [[ "$name" == "${pkg}_"* ]]; } || {
    pct_err "timekpr mirror has unsafe filename '${name}'"
    return 1
  }
  if [ -n "$sha256" ] && [[ ! "$sha256" =~ $sha_re ]]; then
    pct_err "timekpr mirror has invalid sha256"
    return 1
  fi
}

pct_mirror_activate() {
  PCT_TIMEKPR_MIRROR_ACTIVE=1
  PCT_TIMEKPR_MIRROR_ACTIVE_URL="$1"
  pct_ok "Timekpr-nExT mirror active at ${1} (${PCT_TIMEKPR_MIRROR_PKG} ${PCT_TIMEKPR_MIRROR_VER}); skipping Launchpad PPA"
}

# Parse and validate a mirror manifest JSON payload ({package,version,filename,sha256?}).
pct_baseline_parse_mirror_manifest() {
  local json="$1"
  local pkg ver file sha256 sha_re='\"sha256\"[[:space:]]*:[[:space:]]*([^,[:space:]\}]+)'
  pkg="$(printf '%s' "$json" | pct_json_string package)"
  ver="$(printf '%s' "$json" | pct_json_string version)"
  file="$(printf '%s' "$json" | pct_json_string filename)"
  sha256="$(printf '%s' "$json" | pct_json_string sha256)"
  if [[ "$json" =~ $sha_re ]] && [ "${BASH_REMATCH[1]}" != "null" ] && [ -z "$sha256" ]; then
    pct_err "timekpr mirror has invalid sha256"
    return 1
  fi
  if [ -z "$sha256" ] && pct_is_true "$PCT_TIMEKPR_MIRROR_REQUIRE_SHA256"; then
    pct_err "timekpr mirror manifest omitted required sha256"
    return 1
  fi

  pct_mirror_validate_fields "$pkg" "$ver" "$file" "$sha256" || return 1

  PCT_TIMEKPR_MIRROR_PKG="$pkg"
  PCT_TIMEKPR_MIRROR_VER="$ver"
  PCT_TIMEKPR_MIRROR_FILE="$file"
  PCT_TIMEKPR_MIRROR_SHA256="$(printf '%s' "$sha256" | tr '[:upper:]' '[:lower:]')"
}

# Probe <mirror>/manifest.json. On 200 with a valid manifest, activates the
# mirror path so Launchpad PPA setup and distro timekpr-next are skipped. On
# 404/503/unreachable/unset (or bad 200 on implicit probe), falls back cleanly.
pct_baseline_probe_timekpr_mirror() {
  PCT_TIMEKPR_MIRROR_ACTIVE=0
  PCT_TIMEKPR_MIRROR_ACTIVE_URL=""
  PCT_TIMEKPR_MIRROR_PKG=""
  PCT_TIMEKPR_MIRROR_VER=""
  PCT_TIMEKPR_MIRROR_FILE=""
  PCT_TIMEKPR_MIRROR_SHA256=""

  local mirror_url="" explicit=0
  if pct_mirror_is_opted_out "${PCT_TIMEKPR_MIRROR_URL:-}"; then
    pct_log "Timekpr-nExT mirror disabled via PCT_TIMEKPR_MIRROR_URL=${PCT_TIMEKPR_MIRROR_URL}"
    return 0
  elif [ -n "${PCT_TIMEKPR_MIRROR_URL:-}" ]; then
    mirror_url="${PCT_TIMEKPR_MIRROR_URL%/}"
    explicit=1
  elif [ -n "${PCT_TIMEKPR_MIRROR_PROBE_URL:-}" ]; then
    mirror_url="${PCT_TIMEKPR_MIRROR_PROBE_URL%/}"
    explicit=0
  else
    return 0
  fi

  if ! pct_mirror_valid_url "$mirror_url"; then
    pct_err "invalid timekpr mirror URL '${mirror_url}' (must be http:// or https:// without query/fragment/userinfo)"
    return 1
  fi

  local manifest_url="${mirror_url}/manifest.json"
  if pct_is_dry_run; then
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" \
      "${PCT_CURL} --silent --show-error --max-time ${PCT_MIRROR_FETCH_TIMEOUT} -- ${manifest_url}" >&2
    local fake="${PCT_FAKE_MIRROR_MANIFEST:-}"
    if [ "$fake" = "404" ] || [ "$fake" = "503" ] || [ "$fake" = "disabled" ]; then
      pct_log "no cached timekpr mirror at ${manifest_url} (HTTP ${fake}); falling back to distro/PPA"
      return 0
    fi
    if [ -z "$fake" ]; then
      if [ "$explicit" -eq 0 ]; then
        pct_log "probed ${manifest_url} (uses server mirror if cached, else falls back to distro/PPA)"
        return 0
      fi
      fake='{"package":"timekpr-next","version":"0.5.5","filename":"timekpr-next_0.5.5_all.deb"}'
    fi
    if ! pct_baseline_parse_mirror_manifest "$fake"; then
      [ "$explicit" -eq 0 ] && {
        pct_warn "invalid timekpr mirror manifest at ${manifest_url}; falling back to distro/PPA"
        return 0
      }
      return 1
    fi
    pct_mirror_activate "$mirror_url"
    return 0
  fi

  local body_file http rc=0 manifest_json=""
  body_file="$(mktemp)"
  http="$("$PCT_CURL" --silent --show-error \
    --max-time "$PCT_MIRROR_FETCH_TIMEOUT" \
    --output "$body_file" \
    --write-out '%{http_code}' \
    -- "$manifest_url")" || rc=$?
  manifest_json="$(cat "$body_file" 2>/dev/null || true)"
  rm -f "$body_file"

  if [ "$rc" -ne 0 ]; then
    pct_warn "could not reach timekpr mirror at ${manifest_url} (curl exit ${rc}); falling back to distro/PPA"
    return 0
  fi

  case "$http" in
  200)
    if ! pct_baseline_parse_mirror_manifest "$manifest_json"; then
      if [ "$explicit" -eq 0 ]; then
        pct_warn "invalid timekpr mirror manifest at ${manifest_url}; falling back to distro/PPA"
        return 0
      fi
      return 1
    fi
    pct_mirror_activate "$mirror_url"
    ;;
  404 | 503)
    pct_log "no cached timekpr mirror at ${manifest_url} (HTTP ${http}); falling back to distro/PPA"
    ;;
  *)
    pct_warn "timekpr mirror ${manifest_url} returned HTTP ${http}; falling back to distro/PPA"
    ;;
  esac
}

# Resolve the Ubuntu series (apt "Suite") the PPA is consumed for. Mint reports
# its Ubuntu base in UBUNTU_CODENAME (e.g. jammy); plain Ubuntu uses
# VERSION_CODENAME. Honours the TIMEKPR_PPA_SUITE override. Echoes the suite (or
# the empty string if it can't be determined).
pct_baseline_ppa_suite() {
  if [ -n "$TIMEKPR_PPA_SUITE" ]; then
    printf '%s' "$TIMEKPR_PPA_SUITE"
    return 0
  fi
  local os_release="${PCT_OS_RELEASE:-/etc/os-release}" line ubuntu="" version=""
  if [ -r "$os_release" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
      UBUNTU_CODENAME=*) ubuntu="${line#*=}" ;;
      VERSION_CODENAME=*) version="${line#*=}" ;;
      esac
    done <"$os_release"
  fi
  local suite="${ubuntu:-$version}"
  suite="${suite%\"}"
  suite="${suite#\"}"
  printf '%s' "$suite"
}

# Echo the PPA signing-key fingerprint: the pinned value if given, else fetched
# from the Launchpad API with our own (configurable) timeout. Non-zero + empty
# on failure.
pct_baseline_ppa_fingerprint() {
  if [ -n "$TIMEKPR_PPA_FINGERPRINT" ]; then
    printf '%s' "$TIMEKPR_PPA_FINGERPRINT"
    return 0
  fi
  local json
  json="$(pct_retry curl --fail --silent --show-error \
    --max-time "$PCT_PPA_FETCH_TIMEOUT" "$TIMEKPR_PPA_LP_API")" || return 1
  # The LP API record carries "signing_key_fingerprint": "<40 hex>".
  if [[ "$json" =~ \"signing_key_fingerprint\"[[:space:]]*:[[:space:]]*\"([0-9A-Fa-f]+)\" ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

# Add the Timekpr-nExT PPA without add-apt-repository: resolve the signing key
# and write an apt source pinned to it, with every network fetch bounded by a
# timeout we control (PCT_PPA_FETCH_TIMEOUT) rather than the fixed ~10s baked
# into software-properties' Launchpad lookup.
pct_baseline_add_timekpr_ppa() {
  local suite
  suite="$(pct_baseline_ppa_suite)"
  pct_log "Adding Timekpr-nExT PPA ${TIMEKPR_PPA} (suite ${suite:-unknown}, fetch timeout ${PCT_PPA_FETCH_TIMEOUT}s)"

  if pct_is_dry_run; then
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" \
      "resolve signing key (curl --max-time ${PCT_PPA_FETCH_TIMEOUT} ${TIMEKPR_PPA_LP_API} + ${PCT_KEYSERVER_URL})" >&2
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" "write ${TIMEKPR_PPA_KEYRING}" >&2
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" \
      "write ${TIMEKPR_PPA_SOURCES} (deb ${TIMEKPR_PPA_URI} ${suite:-<suite>} main)" >&2
    return 0
  fi

  if [ -z "$suite" ]; then
    pct_err "could not determine the Ubuntu series for the PPA; set TIMEKPR_PPA_SUITE (e.g. jammy)"
    return 1
  fi

  local fpr
  if ! fpr="$(pct_baseline_ppa_fingerprint)" || [ -z "$fpr" ]; then
    pct_err "could not resolve the Timekpr-nExT PPA signing key from ${TIMEKPR_PPA_LP_API} (slow/unreachable Launchpad?); raise PCT_PPA_FETCH_TIMEOUT, or pin TIMEKPR_PPA_FINGERPRINT"
    return 1
  fi

  # Fetch the ASCII-armoured signing key by fingerprint, with our own timeout.
  mkdir -p "$(dirname "$TIMEKPR_PPA_KEYRING")"
  if ! pct_retry curl --fail --silent --show-error --max-time "$PCT_PPA_FETCH_TIMEOUT" \
    --output "$TIMEKPR_PPA_KEYRING" \
    "${PCT_KEYSERVER_URL}?op=get&options=mr&search=0x${fpr}"; then
    pct_err "failed to fetch the PPA signing key 0x${fpr} from ${PCT_KEYSERVER_URL}"
    return 1
  fi
  chmod 0644 "$TIMEKPR_PPA_KEYRING"

  # Write a deb822 source pinned (Signed-By) to the key we just fetched.
  pct_write_file "$TIMEKPR_PPA_SOURCES" <<EOF
Types: deb
URIs: ${TIMEKPR_PPA_URI}
Suites: ${suite}
Components: main
Signed-By: ${TIMEKPR_PPA_KEYRING}
EOF
  pct_ok "Timekpr-nExT PPA configured (${TIMEKPR_PPA_SOURCES})"
}

pct_baseline_add_repositories() {
  pct_step "Add upstream package repositories"
  pct_baseline_probe_timekpr_mirror
  # timekpr-next: prefer the server-hosted mirror when active, else distro (or
  # opt-in PPA). Skipping the PPA here keeps Launchpad off the critical path.
  if [ "${PCT_TIMEKPR_MIRROR_ACTIVE:-0}" = "1" ]; then
    :
  elif ! pct_is_true "$PCT_TIMEKPR_USE_PPA"; then
    pct_ok "Installing timekpr-next from the distribution repositories (no PPA); set PCT_TIMEKPR_USE_PPA=1 to add ${TIMEKPR_PPA} on a release that lacks it"
  elif compgen -G "$TIMEKPR_PPA_LIST_GLOB" >/dev/null 2>&1 || [ -f "$TIMEKPR_PPA_SOURCES" ]; then
    pct_ok "Timekpr-nExT PPA already present"
  else
    pct_baseline_add_timekpr_ppa
  fi
  pct_retry "$PCT_APT_GET" update -q
  # ActivityWatch is an upstream release bundle (handled below); e2guardian
  # ships in the distro repositories — no extra repo needed for either.
}

# --- step: distro packages -------------------------------------------------

# True if a .deb package is already installed.
pct_pkg_installed() {
  local status
  # shellcheck disable=SC2016  # '${Status}' is a dpkg-query format placeholder.
  status="$("$PCT_DPKG_QUERY" -W -f='${Status}' "$1" 2>/dev/null || true)"
  [[ "$status" == *"install ok installed"* ]]
}

# True if a .deb package is installed at the exact version.
pct_pkg_version_installed() {
  local pkg="$1" want_ver="$2" out
  # shellcheck disable=SC2016  # '${Status}'/'${Version}' are dpkg-query placeholders.
  out="$("$PCT_DPKG_QUERY" -W -f='${Status}\t${Version}' "$pkg" 2>/dev/null || true)"
  [[ "$out" == *"install ok installed"$'\t'"${want_ver}" ]]
}

pct_mirror_mark_installed() {
  # shellcheck disable=SC2034  # Read by install-client.sh after sourcing this module.
  PCT_TIMEKPR_MIRROR_INSTALLED_PKG="$1"
  # shellcheck disable=SC2034
  PCT_TIMEKPR_MIRROR_INSTALLED_VER="$2"
}

pct_mirror_install_staged() {
  local tmp_dir="$1" deb_url="$2" pkg="$3" ver="$4" filename="$5" sha256="$6"
  local deb_path="${tmp_dir}/${filename}"

  pct_log "Downloading ${pkg} ${ver} from ${deb_url}"
  pct_retry "$PCT_CURL" --fail --silent --show-error \
    --max-time "$PCT_MIRROR_FETCH_TIMEOUT" \
    --output "$deb_path" \
    -- "$deb_url" || {
    pct_err "failed to download ${deb_url}"
    return 1
  }
  if [ ! -s "$deb_path" ]; then
    pct_err "downloaded mirror package ${deb_path} is empty"
    return 1
  fi
  if [ -n "$sha256" ]; then
    pct_log "Verifying SHA-256 of ${filename}"
    printf '%s  %s\n' "$sha256" "$deb_path" | sha256sum --check --status || {
      pct_err "SHA-256 verification failed for ${filename}"
      return 1
    }
  else
    [[ "$deb_url" == http://* ]] && pct_warn "installing ${filename} over plain HTTP without sha256 verification"
    if [ "$(head -c 7 "$deb_path" 2>/dev/null || true)" != '!<arch>' ] ||
      { command -v "$PCT_DPKG_DEB" >/dev/null 2>&1 && ! "$PCT_DPKG_DEB" --info "$deb_path" >/dev/null 2>&1; }; then
      pct_err "downloaded mirror file ${filename} is not a valid Debian package"
      return 1
    fi
  fi

  pct_log "Installing ${pkg} ${ver} from local mirror package"
  pct_retry env DEBIAN_FRONTEND=noninteractive "$PCT_APT_GET" install -y --no-install-recommends "$deb_path"
}

# Download a mirror .deb into a private root-owned mktemp dir, verify sha256
# (or .deb structure when sha256 is absent per #438), and install via apt-get.
pct_baseline_install_timekpr_deb() {
  local mirror_url="$1" pkg="$2" ver="$3" filename="$4" sha256="${5:-}"
  pct_mirror_valid_url "$mirror_url" || {
    pct_err "invalid timekpr mirror URL '${mirror_url}'"
    return 1
  }
  pct_mirror_validate_fields "$pkg" "$ver" "$filename" "$sha256" || return 1
  if [ -z "$sha256" ] && pct_is_true "$PCT_TIMEKPR_MIRROR_REQUIRE_SHA256"; then
    pct_err "timekpr mirror manifest omitted required sha256"
    return 1
  fi

  if pct_pkg_version_installed "$pkg" "$ver"; then
    pct_ok "${pkg} ${ver} already installed (matches mirror)"
    pct_mirror_mark_installed "$pkg" "$ver"
    return 0
  fi

  local deb_url="${mirror_url%/}/${filename}"
  if pct_is_dry_run; then
    local dry_deb="/tmp/pct-timekpr-mirror.XXXXXX/${filename}"
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" "mktemp -d (private mirror staging dir)" >&2
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" \
      "${PCT_CURL} --fail --silent --show-error --max-time ${PCT_MIRROR_FETCH_TIMEOUT} --output ${dry_deb} -- ${deb_url}" >&2
    if [ -n "$sha256" ]; then
      printf '%s %s\n' "$PCT_DRYRUN_PREFIX" "echo ${sha256}  ${dry_deb} | sha256sum --check --status" >&2
    fi
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" \
      "env DEBIAN_FRONTEND=noninteractive ${PCT_APT_GET} install -y --no-install-recommends ${dry_deb}" >&2
    pct_mirror_mark_installed "$pkg" "$ver"
    return 0
  fi

  local tmp_dir rc=0
  tmp_dir="$(mktemp -d)"
  chmod 0700 "$tmp_dir"
  pct_mirror_install_staged "$tmp_dir" "$deb_url" "$pkg" "$ver" "$filename" "$sha256" || rc=$?
  rm -rf "$tmp_dir"
  [ "$rc" -eq 0 ] || return "$rc"

  pct_mirror_mark_installed "$pkg" "$ver"
  pct_ok "${pkg} ${ver} installed from mirror"
}

pct_baseline_install_packages() {
  pct_step "Install distro packages"
  # timekpr-next + e2guardian are the enforcement tools; curl/unzip are needed
  # to fetch + extract the ActivityWatch bundle; openssh-server is the SSH daemon
  # the dashboard connects to (as pct-agent) for policy pushes, health probes,
  # and the telemetry tunnel. Fresh Linux Mint does not ship openssh-server by
  # default — without it the dashboard can never reach this client.
  local pkg want=() pkgs=()
  if [ "${PCT_TIMEKPR_MIRROR_ACTIVE:-0}" = "1" ]; then
    pct_baseline_install_timekpr_deb \
      "$PCT_TIMEKPR_MIRROR_ACTIVE_URL" \
      "$PCT_TIMEKPR_MIRROR_PKG" \
      "$PCT_TIMEKPR_MIRROR_VER" \
      "$PCT_TIMEKPR_MIRROR_FILE" \
      "$PCT_TIMEKPR_MIRROR_SHA256"
    pkgs=(e2guardian openssh-server curl unzip)
  else
    pkgs=(timekpr-next e2guardian openssh-server curl unzip)
  fi
  for pkg in "${pkgs[@]}"; do
    if pct_pkg_installed "$pkg"; then
      pct_ok "${pkg} already installed"
    else
      want+=("$pkg")
    fi
  done
  if [ "${#want[@]}" -eq 0 ]; then
    pct_ok "all distro packages already present"
    return 0
  fi
  pct_log "Installing: ${want[*]}"
  # Network-dependent (downloads packages from the mirrors); retry on a
  # transient fetch failure rather than aborting the enrolment.
  pct_retry env DEBIAN_FRONTEND=noninteractive "$PCT_APT_GET" install -y --no-install-recommends "${want[@]}"
}

# --- step: SSH daemon ------------------------------------------------------

# Enable + start the OpenSSH server so the dashboard's SSH transport can reach
# this client. The dashboard connects as the pct-agent principal (account +
# authorized_keys provisioned by lib/provision-agent-user.sh, #78) to push
# `timekpra` policy, run health probes (#81), and tunnel telemetry (#86). The
# openssh-server PACKAGE is installed in pct_baseline_install_packages above;
# this step only ensures the daemon is running and persists across reboots.
# Fresh Linux Mint installs no SSH server by default, so without this both the
# dashboard connection and self-test.sh's sshd check (#80) fail.
pct_baseline_configure_sshd() {
  pct_step "Enable the OpenSSH server (the dashboard connects over SSH)"
  pct_run "$PCT_SYSTEMCTL" enable --now "$PCT_SSHD_SERVICE"
}

# --- step: ActivityWatch upstream bundle -----------------------------------

pct_baseline_install_activitywatch() {
  PCT_AW_VERSION_CHANGED=0
  pct_step "Install ActivityWatch ${AW_VERSION} (upstream release bundle)"
  local stamp="${AW_PREFIX}/.pct-aw-version"
  local prev=""
  [ -f "$stamp" ] && prev="$(cat "$stamp" 2>/dev/null || true)"
  if [ "$prev" = "$AW_VERSION" ]; then
    pct_ok "ActivityWatch ${AW_VERSION} already installed at ${AW_PREFIX}"
    return 0
  fi

  # A *different* previously-installed version means this is an upgrade: the new
  # binaries land at ${AW_PREFIX} but the running per-user units still execute the
  # old ones until restarted. Signal the configure step to bounce them (#347). A
  # first install (no prior version) does not need this — its units are freshly
  # enabled and start clean on the user's next login.
  if [ -n "$prev" ]; then
    PCT_AW_VERSION_CHANGED=1
    pct_log "ActivityWatch upgrade detected (${prev} -> ${AW_VERSION})"
  fi

  # The pinned upstream bundle is x86_64-only; fail loudly rather than 404 on a
  # mismatched arch (an ARM Mint/RPi client is out of scope for this baseline).
  local arch
  arch="$(uname -m 2>/dev/null || echo unknown)"
  if [ "$arch" != "x86_64" ]; then
    pct_err "ActivityWatch baseline supports x86_64 only (this host is '${arch}')"
    return 1
  fi

  local archive="activitywatch-${AW_VERSION}-linux-x86_64.zip"
  local url="https://github.com/ActivityWatch/activitywatch/releases/download/${AW_VERSION}/${archive}"
  local tmp="${PCT_AW_CACHE:-/tmp/pct-aw}"
  local zip_path="${tmp}/${archive}"

  pct_run mkdir -p "$tmp" "$AW_PREFIX"
  pct_log "Downloading ${url}"
  # Network-dependent: retry the GitHub release download on a transient failure.
  pct_retry curl --fail --location --silent --show-error --output "$zip_path" "$url"

  # Verify the checksum before extracting anything we downloaded.
  pct_log "Verifying SHA-256"
  if pct_is_dry_run; then
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" "echo ${AW_SHA256}  ${zip_path} | sha256sum --check --status" >&2
  else
    echo "${AW_SHA256}  ${zip_path}" | sha256sum --check --status
  fi

  pct_log "Extracting to ${AW_PREFIX}"
  pct_run unzip -q -o "$zip_path" -d "$AW_PREFIX"

  # Record the installed version so re-runs are a no-op.
  printf '%s\n' "$AW_VERSION" | pct_write_file "$stamp"
  pct_ok "ActivityWatch ${AW_VERSION} installed"
}

# --- step: Timekpr-nExT ----------------------------------------------------

pct_baseline_configure_timekpr() {
  pct_step "Configure Timekpr-nExT (baseline: daemon + generous Alpha-1 warnings)"
  # Initial policy is intentionally empty — the dashboard pushes limits via
  # `timekpra` over SSH after enrolment. We only ensure the daemon is up and
  # the CLI the server drives is on PATH.
  pct_run "$PCT_SYSTEMCTL" enable --now timekpr.service

  # Snapshot the config AFTER `enable --now`, not before: Timekpr's daemon may
  # normalise/rewrite timekpr.conf when it starts, and we don't want that
  # start-time rewrite to read as "our edit changed it" and trigger a spurious
  # restart. Snapshotting here means only the pct_set_conf_key edits below are
  # compared, so we restart iff our keys actually changed.
  local conf_before
  conf_before="$(pct_file_checksum "$PCT_TIMEKPR_CONF")"

  # Give supervised users plenty of advance warning before a session cutoff.
  # Alpha-1 has no pct-client-agent cadence/grace UX (Phase 8b), so this is the
  # only warning the user gets. Edit just these keys in place — the rest of the
  # upstream config (session types, excluded users, polltime, …) is preserved.
  pct_set_conf_key "$PCT_TIMEKPR_CONF" \
    TIMEKPR_FINAL_NOTIFICATION_TIME "$PCT_TIMEKPR_FINAL_NOTIFICATION_TIME"
  pct_set_conf_key "$PCT_TIMEKPR_CONF" \
    TIMEKPR_FINAL_WARNING_TIME "$PCT_TIMEKPR_FINAL_WARNING_TIME"

  # `enable --now` started the daemon with whatever timekpr.conf was on disk
  # then; if the edits above changed it (e.g. on an upgrade re-run), restart so
  # the new warning lead times take effect. Timekpr persists usage, so a restart
  # does not reset today's budgets. `try-restart` is a no-op if the unit is not
  # active, so it never errors under `set -e`.
  pct_apply_change "$PCT_TIMEKPR_CONF" "$conf_before" timekpr.service try-restart

  if pct_is_dry_run; then
    printf '%s %s\n' "$PCT_DRYRUN_PREFIX" "command -v timekpra" >&2
  elif command -v timekpra >/dev/null 2>&1; then
    pct_ok "timekpra present at $(command -v timekpra)"
  else
    pct_warn "timekpra not found on PATH; the dashboard's SSH transport needs it (check the timekpr-next install)"
  fi
}

# --- unprivileged per-user home file helpers (#351 parity) ------------------
#
# Never write as root into a supervised user's `$HOME` or run root `chown -R`:
# drop privileges via `sudo -u "$user"` (when `$user` is non-empty), normalize
# `$home` and reject symlinks at `$home` and every component down to the target,
# then publish atomically (`mktemp` + `mv -Tf` or `ln -sfT`).
pct_run_user_path_op() {
  local user="$1" mode="$2" check_path="$3" home="$4"
  shift 4

  local helper
  IFS= read -r -d '' helper <<'PCT_USER_PATH_OP_EOF' || true
set -euo pipefail
mode="$1"
check_path="$2"
base="$3"
shift 3

while [ "${#base}" -gt 1 ] && [[ "$base" == */ ]]; do
  base="${base%/}"
done
if [ -n "$base" ]; then
  if [ -L "$base" ]; then
    printf 'pct: [error] refusing to follow symlink: %s\n' "$base" >&2
    exit 1
  fi
  if [[ "$check_path" == "${base}/"* ]]; then
    rel="${check_path#"${base}/"}"
    cur="$base"
    IFS=/ read -ra parts <<<"$rel"
    for part in "${parts[@]}"; do
      [ -n "$part" ] || continue
      cur="${cur}/${part}"
      if [ -L "$cur" ]; then
        printf 'pct: [error] refusing to follow symlink: %s\n' "$cur" >&2
        exit 1
      fi
    done
  fi
fi
parent="$(dirname "$check_path")"
if [ -L "$parent" ]; then
  printf 'pct: [error] refusing to follow symlink: %s\n' "$parent" >&2
  exit 1
fi
if [ -L "$check_path" ]; then
  printf 'pct: [error] refusing to follow symlink: %s\n' "$check_path" >&2
  exit 1
fi

case "$mode" in
write)
  mkdir -p "$parent"
  tmp="$(mktemp "${parent}/.pct-tmp.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  cat >"$tmp"
  chmod 0644 "$tmp"
  mv -Tf "$tmp" "$check_path"
  trap - EXIT
  ;;
symlink)
  link_path="$1"
  target="$2"
  mkdir -p "$check_path"
  ln -sfT "$target" "$link_path"
  ;;
*)
  printf 'pct: [error] unknown user path op: %s\n' "$mode" >&2
  exit 2
  ;;
esac
PCT_USER_PATH_OP_EOF

  if [ -n "$user" ]; then
    "$PCT_SUDO" -u "$user" -- bash -c "$helper" _ "$mode" "$check_path" "$home" "$@"
  else
    bash -c "$helper" _ "$mode" "$check_path" "$home" "$@"
  fi
}

pct_write_user_file() {
  local user="$1" dest="$2" home="${3:-}"
  if pct_is_dry_run; then
    if [ -n "$user" ]; then
      printf '%s %s -u %s write %s\n' "$PCT_DRYRUN_PREFIX" "$PCT_SUDO" "$user" "$dest" >&2
    else
      printf '%s write %s\n' "$PCT_DRYRUN_PREFIX" "$dest" >&2
    fi
    cat >/dev/null
    return 0
  fi
  pct_run_user_path_op "$user" write "$dest" "$home"
}

# Create `default.target.wants/<svc>.service -> ../<svc>.service` as `$user`
# when no systemd --user bus is available yet (fresh user not logged in).
pct_aw_enable_unit_symlink() {
  local user="$1" home="$2" svc="$3"
  local wants_dir="${home}/.config/systemd/user/default.target.wants"
  local link_path="${wants_dir}/${svc}.service"
  local target="../${svc}.service"

  if pct_is_dry_run; then
    printf '%s %s -u %s ln -sfT %s %s\n' \
      "$PCT_DRYRUN_PREFIX" "$PCT_SUDO" "$user" "$target" "$link_path" >&2
    return 0
  fi
  pct_run_user_path_op "$user" symlink "$wants_dir" "$home" "$link_path" "$target"
}

# Wait briefly for a user's systemd runtime D-Bus socket to appear after
# `loginctl enable-linger` triggers `user@<uid>.service`. Returns 0 if the
# socket exists, 1 otherwise.
pct_wait_for_user_bus() {
  local bus="$1"
  local attempts="${PCT_USER_BUS_WAIT_ATTEMPTS:-5}"
  local delay="${PCT_USER_BUS_WAIT_DELAY:-1}"
  local i=0
  while [ ! -S "$bus" ] && [ "$i" -lt "$attempts" ]; do
    sleep "$delay"
    i=$((i + 1))
  done
  [ -S "$bus" ]
}

# --- step: Timekpr-nExT client indicator autostart (per supervised user) ----

# Render the package's client-indicator autostart entry to stdout, forcing it
# enabled (stripping any Hidden / X-GNOME-Autostart-enabled lines and appending
# the enabled forms).
pct_timekpr_render_user_autostart() {
  local src="$1"
  grep -viE '^[[:space:]]*(Hidden|X-GNOME-Autostart-enabled)[[:space:]]*=' "$src" || true
  printf 'Hidden=false\nX-GNOME-Autostart-enabled=true\n'
}

# Copy the package's client-indicator autostart entry to `dest`, forcing it
# enabled and writing unprivileged as `user` (when supplied) so root never
# follows a child-planted symlink inside `$HOME`. Factored out so it is
# unit-testable without resolving a real user's home. Copying the package's own
# .desktop keeps its `Exec` correct across upgrades; the force-enable defends
# against a stale per-user override.
pct_timekpr_write_user_autostart() {
  local src="$1" dest="$2" user="${3:-}" home="${4:-}"
  pct_timekpr_render_user_autostart "$src" | pct_write_user_file "$user" "$dest" "$home"
}

pct_baseline_configure_timekpr_client() {
  pct_step "Enable the Timekpr-nExT client indicator autostart (per supervised user)"
  local user home dest
  for user in "$@"; do
    if ! pct_is_dry_run && ! getent passwd "$user" >/dev/null 2>&1; then
      pct_warn "supervised user '${user}' does not exist; skipping client-indicator autostart"
      continue
    fi
    home="$(getent passwd "$user" | cut -d: -f6 || true)"
    [ -n "$home" ] || home="/home/${user}"
    dest="${home}/.config/autostart/${PCT_TIMEKPR_CLIENT_DESKTOP}"
    pct_log "Timekpr-nExT client indicator autostart for ${user}"

    if pct_is_dry_run; then
      printf '%s enable timekpr client indicator autostart for %s -> %s (from %s)\n' \
        "$PCT_DRYRUN_PREFIX" "$user" "$dest" "$PCT_TIMEKPR_AUTOSTART_SRC" >&2
      continue
    fi

    if [ ! -r "$PCT_TIMEKPR_AUTOSTART_SRC" ]; then
      pct_warn "no system autostart entry ${PCT_TIMEKPR_AUTOSTART_SRC}; is timekpr-next installed? the time-left indicator may not appear for ${user}"
      continue
    fi
    pct_timekpr_write_user_autostart "$PCT_TIMEKPR_AUTOSTART_SRC" "$dest" "$user" "$home"
  done
}

# --- step: ActivityWatch per-user systemd --user units ---------------------

# Write the aw-server config that binds it to loopback only. The dashboard
# pulls telemetry over an SSH tunnel; aw-server is never network-exposed
# (docs/architecture.md). Written as `$user` when provided (never as root).
pct_aw_server_config() {
  local home="$1" user="${2:-}"
  printf '# Managed by pct install-baseline-tools.sh — loopback-only baseline.\n[server]\nhost = "%s"\nport = %s\n' \
    "$AW_HOST" "$AW_PORT" |
    pct_write_user_file "$user" "${home}/.config/activitywatch/aw-server-rust/config.toml" "$home"
}

# Write one `systemd --user` unit for a supervised user (as `$user` when
# provided, never as root).
pct_aw_unit() {
  local home="$1" name="$2" exec_path="$3" desc="$4" user="${5:-}"
  pct_write_user_file "$user" "${home}/.config/systemd/user/${name}.service" "$home" <<EOF
# Managed by pct install-baseline-tools.sh — ActivityWatch ${AW_VERSION} baseline.
# Phase 6 Ansible (#91) owns upgrades and any changes beyond this baseline.
[Unit]
Description=${desc}
After=network.target

[Service]
ExecStart=${exec_path}
Restart=on-failure

[Install]
WantedBy=default.target
EOF
}

# Best-effort `try-restart` of a supervised user's active ActivityWatch
# `systemd --user` units on upgrade (#347). Skips when no `--user` bus socket
# exists (new binaries take effect on next login); unit errors warn only.
pct_aw_restart_user_units() {
  local user="$1" uid="$2"
  if pct_is_dry_run; then
    printf '%s ActivityWatch upgraded: try-restart the aw-server/aw-watcher-* --user units for %s (only if their session is reachable)\n' \
      "$PCT_DRYRUN_PREFIX" "$user" >&2
    return 0
  fi
  local runtime="${PCT_RUN_USER_DIR}/${uid}"
  local bus_path="${runtime}/bus"
  if [ -z "$uid" ] || [ ! -S "$bus_path" ]; then
    pct_log "user ${user}'s systemd --user bus is absent; upgraded ActivityWatch takes effect on next login"
    return 0
  fi
  pct_log "ActivityWatch upgraded; restarting ${user}'s active --user units to apply"
  local svc
  for svc in aw-server aw-watcher-afk aw-watcher-window; do
    # Warn-and-continue: a single unit failing to bounce must not abort the
    # reconcile under `set -e` — the upgrade is picked up on next login.
    "$PCT_SUDO" -u "$user" env \
      "XDG_RUNTIME_DIR=${runtime}" \
      "DBUS_SESSION_BUS_ADDRESS=unix:path=${bus_path}" \
      "$PCT_SYSTEMCTL" --user try-restart "${svc}.service" ||
      pct_warn "could not restart ${user}'s ${svc}.service; it will pick up the ActivityWatch upgrade on next login"
  done
}

# Enable lingering and ActivityWatch `systemd --user` units for one user.
# Waits briefly for `/run/user/<uid>/bus` after `enable-linger`, starts the
# display-independent `aw-server` (`enable --now`) and enables the desktop
# watchers when the bus answers, or falls back non-fatally to enable symlinks.
pct_aw_enable_user_units() {
  local user="$1" home="$2" uid="$3"
  local eff_uid="$uid"
  pct_is_dry_run && eff_uid="${uid:-<uid>}"
  local runtime_dir="${PCT_RUN_USER_DIR}/${eff_uid}"
  local bus_path="${runtime_dir}/bus"
  local uctl=("$PCT_SUDO" -u "$user" env
    "XDG_RUNTIME_DIR=${runtime_dir}"
    "DBUS_SESSION_BUS_ADDRESS=unix:path=${bus_path}"
    "$PCT_SYSTEMCTL" --user)
  local svc

  pct_run "$PCT_LOGINCTL" enable-linger "$user"

  if pct_is_dry_run; then
    pct_run "${uctl[@]}" daemon-reload
    pct_run "${uctl[@]}" enable --now aw-server.service
    for svc in aw-watcher-afk aw-watcher-window; do
      pct_run "${uctl[@]}" enable "${svc}.service"
    done
    return 0
  fi

  if [ -n "$uid" ] && pct_wait_for_user_bus "$bus_path"; then
    if "${uctl[@]}" daemon-reload; then
      if ! "${uctl[@]}" enable --now aw-server.service; then
        pct_warn "could not start aw-server.service for '${user}' via user bus; falling back to enable symlink"
        pct_aw_enable_unit_symlink "$user" "$home" "aw-server"
      fi
      for svc in aw-watcher-afk aw-watcher-window; do
        if ! "${uctl[@]}" enable "${svc}.service"; then
          pct_warn "could not enable ${svc}.service for '${user}' via user bus; falling back to enable symlink"
          pct_aw_enable_unit_symlink "$user" "$home" "$svc"
        fi
      done
      return 0
    fi
    pct_warn "user systemd bus for '${user}' did not answer; enabling ActivityWatch units via symlinks (aw-server will start on ${user}'s next login or reboot)"
  else
    pct_warn "no active systemd --user bus at ${bus_path} for '${user}' (user has not logged in yet); enabling ActivityWatch units via symlinks — aw-server will start on ${user}'s next login or reboot"
  fi

  for svc in aw-server aw-watcher-afk aw-watcher-window; do
    pct_aw_enable_unit_symlink "$user" "$home" "$svc"
  done
}

pct_baseline_configure_activitywatch() {
  pct_step "Configure ActivityWatch systemd --user units (per supervised user)"
  local user home
  for user in "$@"; do
    if ! pct_is_dry_run && ! getent passwd "$user" >/dev/null 2>&1; then
      pct_warn "supervised user '${user}' does not exist; skipping ActivityWatch setup"
      continue
    fi
    pct_log "ActivityWatch units for ${user}"
    home="$(getent passwd "$user" | cut -d: -f6 || true)"
    [ -n "$home" ] || home="/home/${user}"
    local uid
    uid="$(id -u "$user" 2>/dev/null || true)"

    # All writes inside `$home` drop privileges to `$user` and refuse symlinks
    # (no root writes into child-owned dirs and no root `chown -R`).
    # aw-server bound to loopback only.
    pct_aw_server_config "$home" "$user"

    pct_aw_unit "$home" "aw-server" \
      "${AW_PREFIX}/activitywatch/aw-server-rust/aw-server-rust --host ${AW_HOST} --port ${AW_PORT}" \
      "ActivityWatch server (loopback only)" "$user"
    pct_aw_unit "$home" "aw-watcher-afk" \
      "${AW_PREFIX}/activitywatch/aw-watcher-afk/aw-watcher-afk" \
      "ActivityWatch AFK watcher" "$user"
    pct_aw_unit "$home" "aw-watcher-window" \
      "${AW_PREFIX}/activitywatch/aw-watcher-window/aw-watcher-window" \
      "ActivityWatch window watcher" "$user"

    # The browser extension can't be installed unattended; leave a note.
    pct_write_user_file "$user" "${home}/Desktop/install-aw-browser-extension.md" "$home" <<'EOF'
# Install the ActivityWatch browser extension

ActivityWatch tracks application/window time automatically, but accurate
*per-site* time needs the browser extension. Install it for your browser:

- Firefox:  https://addons.mozilla.org/firefox/addon/aw-watcher-web/
- Chrome/Chromium/Edge:  https://chromewebstore.google.com/detail/activitywatch-web-watcher/nglaklhklhcoonedhgnpgddginnjdadi

It talks only to your local ActivityWatch server (127.0.0.1:5600) — nothing
leaves this machine until the dashboard pulls it over a secure tunnel.
EOF

    # Enable lingering + per-user units (starting aw-server immediately when the
    # user's systemd bus is available, or falling back to enable symlinks when
    # the user has never logged in yet).
    pct_aw_enable_user_units "$user" "$home" "$uid"

    # On an upgrade re-run the units above are already enabled and running the
    # OLD binary; restart them so the just-installed version takes effect (#347).
    if [ "${PCT_AW_VERSION_CHANGED:-0}" = "1" ]; then
      pct_aw_restart_user_units "$user" "$uid"
    fi
  done
}

# --- step: e2guardian baseline ---------------------------------------------

# Write the permissive default filter group: high naughtiness limit + no block
# lists, so installing e2guardian never silently breaks browsing before the
# admin pushes real rules. Factored out so its content is unit-testable.
pct_e2g_baseline_filtergroup() {
  pct_write_file "${E2G_DIR}/e2guardianf1.conf" <<'EOF'
# Managed by pct install-baseline-tools.sh — PERMISSIVE Phase 3 baseline.
#
# This is intentionally allow-all so the tool can be installed without
# blocking the supervised user before the admin pushes real rules. The
# managed per-UID filter groups + iptables OUTPUT redirect are owned by the
# Phase 6 Ansible playbooks (#90); do not hand-edit beyond the baseline.
groupmode = 1
naughtynesslimit = 9999
reportinglevel = 0
EOF
}

pct_baseline_configure_e2guardian() {
  pct_step "Configure e2guardian (permissive baseline + per-user skeleton)"
  # Snapshot the filter group e2guardian actually reads, so we only signal a
  # reload if the rules changed (a no-op re-run must not disturb the proxy).
  local f1_before
  f1_before="$(pct_file_checksum "${E2G_DIR}/e2guardianf1.conf")"

  # Let the service run (some Debian packagings ship it gated off). Real filter
  # rules + the iptables OUTPUT redirect are Phase 6 Ansible's job (#90); this
  # baseline must NOT block traffic.
  printf '# Managed by pct install-baseline-tools.sh (Phase 3 baseline).\nRUN=yes\n' |
    pct_write_file "/etc/default/e2guardian"

  pct_e2g_baseline_filtergroup

  # Per-supervised-user skeleton placeholders, namespaced under pct.d so a
  # household's existing e2guardian config is left untouched. Phase 6 reads
  # these as the seed for the real per-UID filter groups.
  local user
  for user in "$@"; do
    local uid
    uid="$(id -u "$user" 2>/dev/null || echo "")"
    pct_write_file "${E2G_PCT_DIR}/${user}.filtergroup" <<EOF
# Skeleton baseline for supervised user '${user}' (uid=${uid:-unknown}).
# Phase 6 Ansible (#90) expands this into the managed per-UID filter group and
# wires the iptables OUTPUT redirect. Baseline is intentionally empty/allow.
EOF
  done

  pct_run "$PCT_SYSTEMCTL" enable --now e2guardian.service

  # Apply baseline filter-rule changes on a re-run. We key the change-detection
  # on e2guardianf1.conf as the deliberate proxy for "the baseline filter rules
  # changed": /etc/default/e2guardian is read only at service start (a reload
  # wouldn't pick it up, and a first install flips f1.conf absent->present so a
  # restart happens anyway), and the pct.d/*.filtergroup skeletons are inert
  # placeholders for Phase 6 Ansible, not read by this baseline. `try-reload-or-
  # restart` reloads in place when the unit supports it — but the stock
  # e2guardian unit ships no ExecReload (upstream e2guardian#182), so in practice
  # this is a restart; either way the new rules are applied. It is a clean no-op
  # when the unit is inactive.
  pct_apply_change "${E2G_DIR}/e2guardianf1.conf" "$f1_before" e2guardian.service \
    try-reload-or-restart
}

# --- orchestration ---------------------------------------------------------

pct_install_baseline_tools() {
  # Args: the supervised Linux usernames to configure.
  if [ "$#" -eq 0 ]; then
    pct_err "no supervised users given; pass at least one --supervised-user"
    return 2
  fi
  pct_require_supported_client
  pct_baseline_add_repositories
  pct_baseline_install_packages
  pct_baseline_configure_sshd
  pct_baseline_install_activitywatch
  pct_baseline_configure_timekpr
  pct_baseline_configure_activitywatch "$@"
  pct_baseline_configure_timekpr_client "$@"
  pct_baseline_configure_e2guardian "$@"
  pct_ok "baseline tool install complete for: $*"
  if pct_is_dry_run; then
    pct_log "(dry-run: nothing was changed)"
  fi
}

# --- CLI -------------------------------------------------------------------

pct_baseline_usage() {
  cat >&2 <<'EOF'
Usage: install-baseline-tools.sh --supervised-user USER [--supervised-user USER ...]

Installs and baseline-configures Timekpr-nExT, ActivityWatch, and e2guardian
on a Debian/Ubuntu/Mint client. Run as root (or via sudo) for a real install.

Options:
  --supervised-user USER     A Linux account to supervise (repeatable). May also
                             be supplied via PCT_SUPERVISED_USERS (space list).
  --timekpr-mirror-url URL   Server-hosted timekpr-next mirror base URL (e.g.
                             https://dashboard.lan/apt/timekpr), or 'none' to
                             disable. Overrides PCT_TIMEKPR_MIRROR_URL.
  -h, --help                 Show this help.

Environment:
  PCT_DRY_RUN=1              Print the plan without changing anything.
  PCT_TIMEKPR_MIRROR_URL     Optional timekpr-next mirror base URL.
EOF
}

pct_baseline_main() {
  local users=()
  # Seed from the environment list if present.
  if [ -n "${PCT_SUPERVISED_USERS:-}" ]; then
    # shellcheck disable=SC2206  # intentional word-split of a space list
    users=(${PCT_SUPERVISED_USERS})
  fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --supervised-user)
      [ "$#" -ge 2 ] || {
        pct_err "--supervised-user needs a value"
        return 2
      }
      users+=("$2")
      shift 2
      ;;
    --supervised-user=*)
      users+=("${1#*=}")
      shift
      ;;
    --timekpr-mirror-url)
      [ "$#" -ge 2 ] || {
        pct_err "--timekpr-mirror-url needs a value"
        return 2
      }
      PCT_TIMEKPR_MIRROR_URL="$2"
      shift 2
      ;;
    --timekpr-mirror-url=*)
      PCT_TIMEKPR_MIRROR_URL="${1#*=}"
      shift
      ;;
    -h | --help)
      pct_baseline_usage
      return 0
      ;;
    *)
      pct_err "unknown argument: $1"
      pct_baseline_usage
      return 2
      ;;
    esac
  done
  if [ "${#users[@]}" -eq 0 ]; then
    pct_err "no supervised users given"
    pct_baseline_usage
    return 2
  fi
  pct_install_baseline_tools "${users[@]}"
}

# Run main only when executed directly, not when sourced by the orchestrator.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  pct_baseline_main "$@"
fi

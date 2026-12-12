#!/usr/bin/env bats
#
# Unit tests for client/self-test.sh (issue #80). Every external probe
# (getent / systemctl / curl / timekpra) is pointed at a tiny stub whose
# behaviour is env-controlled, and the file-based checks (sudoers, SSH key,
# enrolment record) read fixtures under a tmpdir — so the full pass/fail logic
# runs without root, network, or the upstream tools.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../self-test.sh"
  TMP="$(mktemp -d)"
  BIN="${TMP}/bin"
  mkdir -p "$BIN"

  # --- stubs -------------------------------------------------------------
  # getent passwd <user> -> emit a passwd line with home = $STUB_AGENT_HOME,
  # or exit non-zero when $STUB_AGENT_EXISTS != 1.
  cat >"${BIN}/getent" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_AGENT_EXISTS:-1}" = "1" ] || exit 2
printf '%s:x:998:998:pct-agent:%s:/bin/bash\n' "$2" "${STUB_AGENT_HOME}"
EOF

  # systemctl is-active <unit> -> "active" unless the unit is $STUB_INACTIVE_UNIT.
  # systemctl --user is-active <unit> -> $STUB_USER_UNIT_STATE (default active).
  cat >"${BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "--user" ]; then
  state="${STUB_USER_UNIT_STATE:-active}"
  echo "$state"
  [ "$state" = "active" ] && exit 0
  exit 3
fi
if [ "$2" = "${STUB_INACTIVE_UNIT:-}" ]; then echo inactive; exit 3; fi
echo active
EOF

  # sudo stub: strip `-u <user>` and execute the command as the current user.
  cat >"${BIN}/sudo" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-u" ]; then
  shift 2
fi
if [ "$1" = "--" ]; then
  shift
fi
exec "$@"
EOF

  # curl ... -> a JSON object, unless told to fail or return a non-JSON body.
  cat >"${BIN}/curl" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_CURL_FAIL:-0}" = "1" ] && exit 22
if [ "${STUB_CURL_BADBODY:-0}" = "1" ]; then printf '<html>nope</html>'; exit 0; fi
printf '{"aw-watcher-window_host":{}}'
EOF

  # timekpra --userinfo <user> -> succeed unless told to fail.
  cat >"${BIN}/timekpra" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_TIMEKPRA_FAIL:-0}" = "1" ] && exit 1
printf 'TIME_SPENT_DAY: 0\n'
EOF
  chmod +x "${BIN}"/*

  # --- passing fixtures --------------------------------------------------
  STUB_AGENT_HOME="${TMP}/agenthome"
  mkdir -p "${STUB_AGENT_HOME}/.ssh"
  printf 'ssh-ed25519 AAAA...dashboard\n' >"${STUB_AGENT_HOME}/.ssh/authorized_keys"
  chmod 700 "${STUB_AGENT_HOME}/.ssh"
  chmod 600 "${STUB_AGENT_HOME}/.ssh/authorized_keys"

  SUDOERS_DIR="${TMP}/sudoers.d"
  mkdir -p "$SUDOERS_DIR"
  cat >"${SUDOERS_DIR}/pct-agent" <<'EOF'
# Managed by linux-parental-controls-toolkit — pct-agent service account.
# DO NOT EDIT BY HAND.
pct-agent ALL=(root) NOPASSWD: /usr/bin/timekpra
EOF
  chmod 440 "${SUDOERS_DIR}/pct-agent"

  # Timekpr-nExT client-indicator autostart entry (#268). The getent stub
  # resolves every supervised user's home to STUB_AGENT_HOME, so the per-user
  # autostart check finds it here.
  mkdir -p "${STUB_AGENT_HOME}/.config/autostart"
  cat >"${STUB_AGENT_HOME}/.config/autostart/timekpr-client.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Timekpr-nExT Client
Exec=timekprc --indicator
Hidden=false
X-GNOME-Autostart-enabled=true
EOF

  STATE_DIR="${TMP}/state"
  mkdir -p "$STATE_DIR"
  cat >"${STATE_DIR}/pct-client.env" <<'EOF'
PCT_SERVER_URL=https://dash.lan
PCT_CLIENT_ID=7
PCT_CLIENT_BEARER_TOKEN=deadbeef
EOF
  chmod 600 "${STATE_DIR}/pct-client.env"

  LINGER_DIR="${TMP}/linger"
  RUN_USER_DIR="${TMP}/run-user"
  mkdir -p "$LINGER_DIR" "$RUN_USER_DIR"

  # --- wire the script at the stubs/fixtures -----------------------------
  export PCT_GETENT="${BIN}/getent"
  export PCT_SYSTEMCTL="${BIN}/systemctl"
  export PCT_CURL="${BIN}/curl"
  export PCT_TIMEKPRA="${BIN}/timekpra"
  export PCT_SUDO="${BIN}/sudo"
  export PCT_LINGER_DIR="$LINGER_DIR"
  export PCT_RUN_USER_DIR="$RUN_USER_DIR"
  export PCT_AW_PROBE_ATTEMPTS=1
  export PCT_AW_PROBE_DELAY=0
  export PCT_SUDOERS_DIR="$SUDOERS_DIR"
  export PCT_STATE_DIR="$STATE_DIR"
  export STUB_AGENT_HOME
}

teardown() {
  [ -n "${TMP:-}" ] && rm -rf "$TMP"
}

run_selftest() { run env bash "$SCRIPT" "$@"; }

@test "requires at least one supervised user" {
  run_selftest
  [ "$status" -eq 2 ]
  [[ "$output" == *"no supervised users given"* ]]
}

@test "--help prints usage and exits 0" {
  run_selftest --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: self-test.sh"* ]]
}

@test "all checks green -> exit 0 with a summary" {
  run_selftest --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"self-test passed"* ]]
  [[ "$output" == *"checks green"* ]]
  [[ "$output" == *"[ok] pct-agent service account exists"* ]]
  [[ "$output" == *"[ok] dashboard SSH key authorized for pct-agent"* ]]
  [[ "$output" == *"[ok] timekpra reports status for 'alice'"* ]]
  [[ "$output" == *"[ok] Timekpr-nExT client indicator autostarts for 'alice'"* ]]
  [[ "$output" == *"[ok] aw-server reachable on 127.0.0.1:5600"* ]]
  [[ "$output" == *"[ok] client enrolled with the dashboard"* ]]
}

@test "missing pct-agent account -> failure" {
  STUB_AGENT_EXISTS=0 run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] pct-agent service account exists"* ]]
}

@test "empty authorized_keys -> SSH key check fails" {
  : >"${STUB_AGENT_HOME}/.ssh/authorized_keys"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] dashboard SSH key authorized for pct-agent"* ]]
  [[ "$output" == *"enrolment did not authorize the key"* ]]
}

@test "world-readable authorized_keys -> SSH key check fails on perms" {
  chmod 644 "${STUB_AGENT_HOME}/.ssh/authorized_keys"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"should be mode 0600"* ]]
}

@test "inactive sshd -> failure" {
  STUB_INACTIVE_UNIT=ssh.service run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] sshd is active"* ]]
}

@test "world-traversable .ssh directory -> SSH key check fails on perms" {
  chmod 755 "${STUB_AGENT_HOME}/.ssh"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"should be mode 0700"* ]]
}

@test "inactive Timekpr-nExT daemon -> failure" {
  STUB_INACTIVE_UNIT=timekpr.service run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] Timekpr-nExT daemon is active"* ]]
}

@test "sudoers naming a different timekpra path -> failure" {
  chmod u+w "${PCT_SUDOERS_DIR}/pct-agent"
  printf '# header\npct-agent ALL=(root) NOPASSWD: /usr/local/bin/timekpra\n' \
    >"${PCT_SUDOERS_DIR}/pct-agent"
  chmod 440 "${PCT_SUDOERS_DIR}/pct-agent"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected exactly"* ]]
}

@test "missing sudoers drop-in -> failure" {
  rm -f "${PCT_SUDOERS_DIR}/pct-agent"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing sudoers drop-in"* ]]
}

@test "broader sudoers grant -> failure" {
  # The fixture is 0440 (read-only even for its owner under a non-root CI
  # runner), so make it writable to append, then restore 0440 — the script
  # must still detect the extra rule on a correctly-moded drop-in.
  chmod u+w "${PCT_SUDOERS_DIR}/pct-agent"
  printf 'pct-agent ALL=(ALL) NOPASSWD: ALL\n' >>"${PCT_SUDOERS_DIR}/pct-agent"
  chmod 440 "${PCT_SUDOERS_DIR}/pct-agent"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] pct-agent sudoers scoped to timekpra only"* ]]
  [[ "$output" == *"more than the single timekpra rule"* ]]
}

@test "wrong sudoers mode -> failure" {
  chmod 644 "${PCT_SUDOERS_DIR}/pct-agent"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"should be mode 0440"* ]]
}

@test "timekpra failing for a user -> failure" {
  STUB_TIMEKPRA_FAIL=1 run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] timekpra reports status for 'alice'"* ]]
}

@test "missing timekpr client indicator autostart -> failure" {
  rm -f "${STUB_AGENT_HOME}/.config/autostart/timekpr-client.desktop"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] Timekpr-nExT client indicator autostarts for 'alice'"* ]]
  [[ "$output" == *"the time-left indicator won't appear"* ]]
}

@test "disabled (Hidden=true) timekpr client indicator autostart -> failure" {
  printf '[Desktop Entry]\nExec=timekprc --indicator\nHidden=true\n' \
    >"${STUB_AGENT_HOME}/.config/autostart/timekpr-client.desktop"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] Timekpr-nExT client indicator autostarts for 'alice'"* ]]
  [[ "$output" == *"present but disabled"* ]]
}

setup_aw_unit() {
  local user="${1:-alice}" with_linger="${2:-1}" with_bus="${3:-0}"
  mkdir -p "${STUB_AGENT_HOME}/.config/systemd/user/default.target.wants"
  printf '[Unit]\nDescription=AW\n' >"${STUB_AGENT_HOME}/.config/systemd/user/aw-server.service"
  ln -sfT ../aw-server.service "${STUB_AGENT_HOME}/.config/systemd/user/default.target.wants/aw-server.service"
  [ "$with_linger" = "1" ] && : >"${PCT_LINGER_DIR}/${user}"
  if [ "$with_bus" = "1" ]; then
    command -v python3 >/dev/null 2>&1 || skip "python3 needed to bind a UNIX domain socket"
    mkdir -p "${PCT_RUN_USER_DIR}/998"
    python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "${PCT_RUN_USER_DIR}/998/bus"
  fi
}

@test "aw-server unreachable -> failure" {
  STUB_CURL_FAIL=1 run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"no 2xx from"* ]]
}

@test "aw-server startup retry succeeds when second probe answers -> pass" {
  local count_file="${TMP}/curl-count"
  cat >"${BIN}/curl" <<EOS
#!/usr/bin/env bash
n=\$((\$(cat "${count_file}" 2>/dev/null || echo 0) + 1))
printf '%s' "\$n" >"${count_file}"
[ "\$n" -ge 2 ] || exit 7
printf '{}'
EOS
  chmod +x "${BIN}/curl"
  PCT_AW_PROBE_ATTEMPTS=2 PCT_AW_PROBE_DELAY=0 run_selftest --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"[ok] aw-server reachable on 127.0.0.1:5600"* ]]
}

@test "aw-server unreachable because user has not logged in yet (unit enabled + linger, no bus) -> warning, exit 0" {
  setup_aw_unit alice 1 0
  STUB_CURL_FAIL=1 run_selftest --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"[warn] aw-server reachable on 127.0.0.1:5600"* ]]
  [[ "$output" == *"no active user session yet"* ]]
  [[ "$output" == *"self-test passed with warnings"* ]]
}

@test "aw-server unreachable when unit is enabled with linger and inactive on user bus -> warning, exit 0" {
  setup_aw_unit alice 1 1
  STUB_CURL_FAIL=1 STUB_USER_UNIT_STATE=inactive run_selftest --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"[warn] aw-server reachable on 127.0.0.1:5600"* ]]
  [[ "$output" == *"unit inactive"* ]]
  [[ "$output" == *"self-test passed with warnings"* ]]
}

@test "aw-server unreachable when unit is failed or active-yet-unreachable on user bus -> failure" {
  setup_aw_unit alice 1 1
  STUB_CURL_FAIL=1 STUB_USER_UNIT_STATE=failed run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] aw-server reachable on 127.0.0.1:5600"* ]]

  STUB_CURL_FAIL=1 STUB_USER_UNIT_STATE=active run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] aw-server reachable on 127.0.0.1:5600"* ]]
}

@test "aw-server unreachable when linger is missing, wants link is dangling, or one of multiple users lacks linger -> failure" {
  setup_aw_unit alice 0 0
  STUB_CURL_FAIL=1 run_selftest --supervised-user alice
  [ "$status" -eq 1 ]

  # Multi-user mixed: alice has linger, bob does not -> must fail, not warn.
  : >"${PCT_LINGER_DIR}/alice"
  STUB_CURL_FAIL=1 run_selftest --supervised-user alice --supervised-user bob
  [ "$status" -eq 1 ]

  # Dangling wants symlink -> fails closed (SEC-2 / LOGIC-2).
  ln -sfT ../missing.service "${STUB_AGENT_HOME}/.config/systemd/user/default.target.wants/aw-server.service"
  STUB_CURL_FAIL=1 run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
}

@test "aw-server non-JSON body -> failure" {
  STUB_CURL_BADBODY=1 run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"unexpected (non-JSON) response"* ]]
}

@test "inactive e2guardian -> failure" {
  STUB_INACTIVE_UNIT=e2guardian.service run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"[error] e2guardian is active"* ]]
}

@test "missing enrolment record -> failure" {
  rm -f "${PCT_STATE_DIR}/pct-client.env"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing enrolment record"* ]]
}

@test "enrolment record without bearer token -> failure" {
  printf 'PCT_CLIENT_ID=7\n' >"${PCT_STATE_DIR}/pct-client.env"
  chmod 600 "${PCT_STATE_DIR}/pct-client.env"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"no PCT_CLIENT_BEARER_TOKEN"* ]]
}

@test "enrolment record without client id -> failure" {
  printf 'PCT_CLIENT_BEARER_TOKEN=deadbeef\n' >"${PCT_STATE_DIR}/pct-client.env"
  chmod 600 "${PCT_STATE_DIR}/pct-client.env"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"no PCT_CLIENT_ID"* ]]
}

@test "world-readable enrolment record -> failure on perms" {
  chmod 644 "${PCT_STATE_DIR}/pct-client.env"
  run_selftest --supervised-user alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"should be mode 0600"* ]]
}

@test "checks each supervised user from PCT_SUPERVISED_LIST" {
  PCT_SUPERVISED_LIST="alice bob" run_selftest
  [ "$status" -eq 0 ]
  [[ "$output" == *"timekpra reports status for 'alice'"* ]]
  [[ "$output" == *"timekpra reports status for 'bob'"* ]]
}

@test "dry-run previews the checks without probing and exits 0" {
  # Point the probes at a non-existent path: if dry-run actually invoked them
  # the run would error, proving the preview short-circuits before any probe.
  PCT_DRY_RUN=1 PCT_GETENT=/nonexistent PCT_SYSTEMCTL=/nonexistent \
    PCT_CURL=/nonexistent PCT_TIMEKPRA=/nonexistent \
    run env bash "$SCRIPT" --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry-run"* ]]
  [[ "$output" == *"would check: pct-agent service account exists"* ]]
  [[ "$output" == *"would check: timekpra reports status for 'alice'"* ]]
}

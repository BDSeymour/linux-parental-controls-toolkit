#!/usr/bin/env bats
#
# Unit tests for client/install-baseline-tools.sh, exercised through its CLI
# under PCT_DRY_RUN=1 so no root, network, or upstream tools are required.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../install-baseline-tools.sh"
  # Self-managed temp dir: the apt `bats` on ubuntu-22.04 (1.2.x) predates
  # BATS_TEST_TMPDIR, so create our own and clean it up in teardown.
  TMP="$(mktemp -d)"
  # Force the supported-distro check to pass regardless of the host the tests
  # run on, and keep downloads/installs out of real system paths.
  OSREL="${TMP}/os-release"
  printf 'ID=ubuntu\nID_LIKE=debian\nVERSION_CODENAME=jammy\n' >"$OSREL"
  export PCT_OS_RELEASE="$OSREL"
  export PCT_DRY_RUN=1
  export AW_PREFIX="${TMP}/opt-aw"
  export E2G_DIR="${TMP}/etc-e2g"
  export E2G_PCT_DIR="${E2G_DIR}/pct.d"
  # A glob that matches nothing, so the "add PPA" branch runs by default.
  export TIMEKPR_PPA_LIST_GLOB="${TMP}/no-such-*.list"
}

teardown() {
  [ -n "${TMP:-}" ] && rm -rf "$TMP"
}

plan() { # run the script in dry-run with the given args, capture the plan
  run env bash "$SCRIPT" "$@"
}

@test "requires at least one supervised user" {
  plan
  [ "$status" -ne 0 ]
  [[ "$output" == *"no supervised users given"* ]]
}

@test "--help prints usage and exits 0" {
  plan --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: install-baseline-tools.sh"* ]]
}

@test "rejects an unsupported (non-Debian-family) distro" {
  printf 'ID=fedora\nID_LIKE=rhel\n' >"$OSREL"
  plan --supervised-user alice
  [ "$status" -ne 0 ]
  [[ "$output" == *"unsupported distro"* ]]
}

@test "by default installs timekpr-next from the distro repos (no PPA)" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  # Default: no external repository at all — straight apt install.
  [[ "$output" == *"Installing timekpr-next from the distribution repositories"* ]]
  [[ "$output" != *"add-apt-repository"* ]]
  [[ "$output" != *"timekpr-next-ppa.sources"* ]]
  [[ "$output" == *"apt-get install"*"timekpr-next"* ]]
  [[ "$output" == *"e2guardian"* ]]
}

@test "adds the PPA when opted in (PCT_TIMEKPR_USE_PPA=1)" {
  PCT_TIMEKPR_USE_PPA=1 plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"Adding Timekpr-nExT PPA ppa:mjasnik/ppa"* ]]
  # We add the PPA ourselves (not via add-apt-repository) so the launchpad/key
  # fetches use a timeout we control.
  [[ "$output" != *"add-apt-repository"* ]]
  [[ "$output" == *"write /etc/apt/sources.list.d/timekpr-next-ppa.sources"* ]]
}

@test "the PPA fetch timeout is configurable (PCT_PPA_FETCH_TIMEOUT)" {
  PCT_TIMEKPR_USE_PPA=1 PCT_PPA_FETCH_TIMEOUT=120 plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"fetch timeout 120s"* ]]
  [[ "$output" == *"curl --max-time 120"* ]]
}

@test "resolves the PPA suite from UBUNTU_CODENAME (Mint reports its Ubuntu base)" {
  # Mint carries its own VERSION_CODENAME (e.g. virginia) but the PPA is built
  # for the Ubuntu base in UBUNTU_CODENAME — that must win.
  printf 'ID=linuxmint\nID_LIKE="ubuntu debian"\nVERSION_CODENAME=virginia\nUBUNTU_CODENAME=jammy\n' >"$OSREL"
  PCT_TIMEKPR_USE_PPA=1 plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"timekpr-next-ppa.sources (deb https://ppa.launchpadcontent.net/mjasnik/ppa/ubuntu jammy main)"* ]]
}

@test "pins the AW version and checksum-verifies the download" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"activitywatch-v0.13.2-linux-x86_64.zip"* ]]
  [[ "$output" == *"sha256sum --check"* ]]
}

@test "aw-server config binds to loopback only (real write)" {
  local home="${TMP}/home"
  # Generate the config for real (dry-run suppresses file content), then
  # assert the written file pins aw-server to 127.0.0.1:5600.
  run env -u PCT_DRY_RUN bash -c '. "$1"; pct_aw_server_config "$2"' _ "$SCRIPT" "$home"
  [ "$status" -eq 0 ]
  local cfg="${home}/.config/activitywatch/aw-server-rust/config.toml"
  [ -f "$cfg" ]
  grep -q 'host = "127.0.0.1"' "$cfg"
  grep -q 'port = 5600' "$cfg"
}

@test "e2guardian baseline filter group is permissive (real write)" {
  # Generate the filter group for real (dry-run suppresses file content) and
  # assert it is allow-all so installing e2guardian never blocks browsing
  # before the admin pushes real rules.
  run env -u PCT_DRY_RUN E2G_DIR="${TMP}/etc-e2g" \
    bash -c '. "$1"; pct_e2g_baseline_filtergroup' _ "$SCRIPT"
  [ "$status" -eq 0 ]
  local conf="${TMP}/etc-e2g/e2guardianf1.conf"
  [ -f "$conf" ]
  grep -q 'naughtynesslimit = 9999' "$conf"
  grep -q 'PERMISSIVE' "$conf"
}

@test "e2guardian is enabled via /etc/default and the f1 filter group" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"write /etc/default/e2guardian"* ]]
  [[ "$output" == *"/e2guardianf1.conf"* ]]
}

@test "supervised user's home files are written unprivileged as the user (no root chown -R)" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"sudo -u alice write "*"/.config/activitywatch/aw-server-rust/config.toml"* ]]
  [[ "$output" == *"sudo -u alice write "*"/.config/systemd/user/aw-server.service"* ]]
  [[ "$output" == *"sudo -u alice write "*"/Desktop/install-aw-browser-extension.md"* ]]
  [[ "$output" != *"chown -R"* ]]
}

@test "plans enable --now for aw-server and enable for desktop watchers" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemctl --user daemon-reload"* ]]
  [[ "$output" == *"systemctl --user enable --now aw-server.service"* ]]
  [[ "$output" == *"systemctl --user enable aw-watcher-afk.service"* ]]
  [[ "$output" == *"systemctl --user enable aw-watcher-window.service"* ]]
}

@test "configures every supervised user for ActivityWatch and e2guardian" {
  plan --supervised-user alice --supervised-user bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"ActivityWatch units for alice"* ]]
  [[ "$output" == *"ActivityWatch units for bob"* ]]
  [[ "$output" == *"/pct.d/alice.filtergroup"* ]]
  [[ "$output" == *"/pct.d/bob.filtergroup"* ]]
  [[ "$output" == *"enable-linger alice"* ]]
  [[ "$output" == *"enable-linger bob"* ]]
}

@test "enables the timekpr and e2guardian services" {
  plan --supervised-user alice
  [[ "$output" == *"systemctl enable --now timekpr.service"* ]]
  [[ "$output" == *"systemctl enable --now e2guardian.service"* ]]
}

@test "plans a conditional restart/reload so a re-run applies config changes (#347)" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  # The daemons are only bounced if their config actually changed, so the plan
  # shows the conditional apply rather than an unconditional restart.
  [[ "$output" == *"try-restart timekpr.service (only if"* ]]
  [[ "$output" == *"try-reload-or-restart e2guardian.service (only if"* ]]
}

@test "pct_file_checksum reports absent vs a stable content checksum (real)" {
  run env -u PCT_DRY_RUN bash -c '
    source "'"$SCRIPT"'"
    pct_file_checksum "'"$TMP"'/nope"; echo
    printf x >"'"$TMP"'/f"; a="$(pct_file_checksum "'"$TMP"'/f")"
    printf x >"'"$TMP"'/f"; b="$(pct_file_checksum "'"$TMP"'/f")"
    [ "$a" = "$b" ] && echo SAME
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"absent"* ]]
  [[ "$output" == *"SAME"* ]]
}

@test "pct_apply_change restarts only when the file changed (real)" {
  local rec="${TMP}/systemctl-calls" stub="${TMP}/systemctl"
  cat >"$stub" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"${rec}"
EOS
  chmod +x "$stub"
  local f="${TMP}/conf"
  printf 'a\n' >"$f"
  run env -u PCT_DRY_RUN bash -c '
    PCT_SYSTEMCTL="'"$stub"'"
    source "'"$SCRIPT"'"
    before="$(pct_file_checksum "'"$f"'")"
    printf "b\n" >"'"$f"'"                                    # changed -> restart
    pct_apply_change "'"$f"'" "$before" timekpr.service try-restart
    after="$(pct_file_checksum "'"$f"'")"
    pct_apply_change "'"$f"'" "$after" timekpr.service try-restart   # unchanged -> no-op
  '
  [ "$status" -eq 0 ]
  # Exactly one restart was issued — for the real change, not for the no-op re-run.
  [ -f "$rec" ]
  [ "$(grep -c 'try-restart timekpr.service' "$rec")" -eq 1 ]
}

@test "a first ActivityWatch install plans no per-user restart (#347)" {
  # Fresh AW_PREFIX (no version stamp) is a first install: units are enabled
  # fresh and start clean on next login, so there is nothing to restart.
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" != *"ActivityWatch upgraded"* ]]
}

@test "a same-version ActivityWatch re-run plans no restart (#347)" {
  mkdir -p "$AW_PREFIX"
  printf '%s\n' "${AW_VERSION:-v0.13.2}" >"${AW_PREFIX}/.pct-aw-version"
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"already installed"* ]]
  [[ "$output" != *"ActivityWatch upgraded"* ]]
}

@test "an ActivityWatch upgrade plans a best-effort per-user restart (#347)" {
  mkdir -p "$AW_PREFIX"
  # An older version was previously installed -> upgrade -> the running units
  # hold the old binary and must be bounced (best-effort, per reachable user).
  printf 'v0.13.1\n' >"${AW_PREFIX}/.pct-aw-version"
  plan --supervised-user alice --supervised-user bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"upgrade detected (v0.13.1 -> ${AW_VERSION:-v0.13.2})"* ]]
  echo "$output" | grep -q 'ActivityWatch upgraded: try-restart the aw-server/aw-watcher-\* --user units for alice (only if their session is reachable)'
  echo "$output" | grep -q 'ActivityWatch upgraded: try-restart the aw-server/aw-watcher-\* --user units for bob (only if their session is reachable)'
}

@test "installs the openssh-server package (the dashboard connects over SSH)" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  # openssh-server is in the baseline package set. On a host that lacks it the
  # package lands in the apt-get install argv; on one that already has it (e.g. a
  # GitHub runner, which ships openssh-server) the step reports it present.
  # Either branch proves the package is managed — assert host-independently.
  [[ "$output" == *"apt-get install"*"openssh-server"* ]] \
    || [[ "$output" == *"openssh-server already installed"* ]]
}

@test "enables the OpenSSH server so the dashboard can reach the client" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemctl enable --now ssh.service"* ]]
}

@test "the SSH daemon unit name is overridable (PCT_SSHD_SERVICE)" {
  PCT_SSHD_SERVICE=sshd.service plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemctl enable --now sshd.service"* ]]
}

@test "sequences the OpenSSH enable after the package-install step (guards orchestration order)" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  # The package-install and enable asserts above are independent substring
  # matches on one plan, so a refactor that dropped pct_baseline_configure_sshd
  # from pct_install_baseline_tools but left openssh-server in the package list
  # could regress the order/coverage. Pin it: the enable step must run *after*
  # the package-install step (anchored on the step headers so the assertion is
  # robust to whichever packages a given host already has).
  local install_step enable_step
  install_step="$(printf '%s\n' "$output" | grep -n 'Install distro packages' | head -n1 | cut -d: -f1)"
  enable_step="$(printf '%s\n' "$output" | grep -n 'Enable the OpenSSH server' | head -n1 | cut -d: -f1)"
  [ -n "$install_step" ]
  [ -n "$enable_step" ]
  [ "$enable_step" -gt "$install_step" ]
}

@test "tunes Timekpr-nExT warning lead times generously for Alpha-1" {
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"set TIMEKPR_FINAL_NOTIFICATION_TIME = 300"* ]]
  [[ "$output" == *"set TIMEKPR_FINAL_WARNING_TIME = 60"* ]]
}

@test "enables the timekpr client indicator autostart for each supervised user" {
  plan --supervised-user alice --supervised-user bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"enable timekpr client indicator autostart for alice"* ]]
  [[ "$output" == *"enable timekpr client indicator autostart for bob"* ]]
  [[ "$output" == *"timekpr-client.desktop"* ]]
}

@test "client autostart copies the package entry and force-enables it (real write)" {
  # A package autostart entry that is DISABLED by a stale Hidden=true; the copy
  # must keep its Exec but flip it back on.
  local src="${TMP}/timekpr-client.desktop"
  cat >"$src" <<'EOF'
[Desktop Entry]
Type=Application
Name=Timekpr-nExT Client
Exec=timekprc --indicator
Hidden=true
X-GNOME-Autostart-enabled=false
EOF
  local dest="${TMP}/home/.config/autostart/timekpr-client.desktop"
  run env -u PCT_DRY_RUN bash -c \
    '. "$1"; pct_timekpr_write_user_autostart "$2" "$3"' _ "$SCRIPT" "$src" "$dest"
  [ "$status" -eq 0 ]
  [ -f "$dest" ]
  # Exec is preserved from the package entry...
  grep -qxF 'Exec=timekprc --indicator' "$dest"
  # ...and the entry is forced enabled (no leftover disabling lines).
  grep -qxF 'Hidden=false' "$dest"
  grep -qxF 'X-GNOME-Autostart-enabled=true' "$dest"
  ! grep -qiE '^[[:space:]]*Hidden[[:space:]]*=[[:space:]]*true' "$dest"
  ! grep -qiE '^[[:space:]]*X-GNOME-Autostart-enabled[[:space:]]*=[[:space:]]*false' "$dest"
}

@test "does no iptables work (deferred to Phase 6 Ansible)" {
  plan --supervised-user alice
  # No iptables command should appear anywhere in the executed plan.
  run bash -c 'echo "$1" | grep -i "iptables"' _ "$output"
  [ "$status" -ne 0 ]
}

@test "PPA add is skipped when a legacy add-apt-repository list already exists (idempotent)" {
  local listfile="${TMP}/existing-mjasnik.list"
  : >"$listfile"
  PCT_TIMEKPR_USE_PPA=1 TIMEKPR_PPA_LIST_GLOB="${TMP}/existing-*.list" \
    run env bash "$SCRIPT" --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"Timekpr-nExT PPA already present"* ]]
  [[ "$output" != *"timekpr-next-ppa.sources"* ]]
}

@test "PPA add is skipped when our sources file already exists (idempotent re-run)" {
  local sources="${TMP}/timekpr-next-ppa.sources"
  : >"$sources"
  PCT_TIMEKPR_USE_PPA=1 TIMEKPR_PPA_SOURCES="$sources" plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"Timekpr-nExT PPA already present"* ]]
  [[ "$output" != *"Adding Timekpr-nExT PPA"* ]]
}

@test "ActivityWatch download is skipped when the pinned version is present" {
  mkdir -p "$AW_PREFIX"
  printf 'v0.13.2\n' >"${AW_PREFIX}/.pct-aw-version"
  plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"ActivityWatch v0.13.2 already installed"* ]]
  [[ "$output" != *"curl --fail"* ]]
}

@test "accepts supervised users from PCT_SUPERVISED_USERS env" {
  PCT_SUPERVISED_USERS="carol dave" run env bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ActivityWatch units for carol"* ]]
  [[ "$output" == *"ActivityWatch units for dave"* ]]
}

# --- unprivileged per-user home writes & symlink rejection (#351 parity) ---

setup_sudo_stub() {
  SUDO_LOG="${TMP}/sudo.log"
  SUDO_STUB="${TMP}/sudo"
  cat >"$SUDO_STUB" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${SUDO_LOG}"
[ "\$1" = "-u" ] && shift 2
[ "\$1" = "--" ] && shift
exec "\$@"
EOS
  chmod +x "$SUDO_STUB"
}

bind_unix_socket() {
  command -v python3 >/dev/null 2>&1 || skip "python3 needed to bind a UNIX domain socket"
  mkdir -p "$(dirname "$1")"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$1"
}

run_enable_units() {
  local home="$1" run_dir="$2" systemctl_stub="${3:-}"
  local loginctl_stub="${TMP}/loginctl"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s"\n' "${TMP}/loginctl.log" >"$loginctl_stub"
  chmod +x "$loginctl_stub"
  run env -u PCT_DRY_RUN \
    PCT_SUDO="$SUDO_STUB" \
    PCT_LOGINCTL="$loginctl_stub" \
    PCT_SYSTEMCTL="${systemctl_stub:-systemctl}" \
    PCT_RUN_USER_DIR="$run_dir" \
    PCT_USER_BUS_WAIT_ATTEMPTS=0 \
    bash -c 'source "$1"; pct_aw_enable_user_units alice "$2" 1001' _ "$SCRIPT" "$home"
}

@test "per-user home writes drop privileges via sudo -u and write expected files (real)" {
  local home="${TMP}/home/alice" src="${TMP}/timekpr-client.desktop"
  mkdir -p "$home"
  setup_sudo_stub
  printf '[Desktop Entry]\nExec=timekprc --indicator\nHidden=true\n' >"$src"

  run env -u PCT_DRY_RUN PCT_SUDO="$SUDO_STUB" bash -c '
    source "$1"
    pct_aw_server_config "$2" alice
    pct_aw_unit "$2" "aw-server" "/opt/aw/aw-server-rust" "AW server" alice
    pct_timekpr_write_user_autostart "$3" "$2/.config/autostart/timekpr-client.desktop" alice "$2"
  ' _ "$SCRIPT" "$home" "$src"
  [ "$status" -eq 0 ]
  [ -f "${home}/.config/activitywatch/aw-server-rust/config.toml" ]
  [ -f "${home}/.config/systemd/user/aw-server.service" ]
  [ -f "${home}/.config/autostart/timekpr-client.desktop" ]
  [ "$(grep -c '^-u alice ' "$SUDO_LOG")" -eq 3 ]
}

@test "rejects a child-planted leaf symlink without touching the symlink target (real)" {
  local home="${TMP}/home/alice" victim="${TMP}/root-owned-victim"
  printf 'ORIGINAL\n' >"$victim"
  mkdir -p "${home}/.config/activitywatch/aw-server-rust"
  ln -s "$victim" "${home}/.config/activitywatch/aw-server-rust/config.toml"
  setup_sudo_stub

  run env -u PCT_DRY_RUN PCT_SUDO="$SUDO_STUB" bash -c \
    'source "$1"; pct_aw_server_config "$2" alice' _ "$SCRIPT" "$home"
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to follow symlink"* ]]
  [ "$(cat "$victim")" = "ORIGINAL" ]
}

@test "rejects a child-planted intermediate directory symlink even with trailing slash on home (real)" {
  local home="${TMP}/home/alice" outside="${TMP}/outside-etc"
  mkdir -p "${home}/.config" "$outside"
  ln -s "$outside" "${home}/.config/systemd"
  setup_sudo_stub

  # Trailing slash on $home exercises LOGIC-3 base normalization.
  run env -u PCT_DRY_RUN PCT_SUDO="$SUDO_STUB" bash -c \
    'source "$1"; pct_write_user_file alice "$2/.config/systemd/user/aw-server.service" "$2/" <<<"x"' _ "$SCRIPT" "$home"
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to follow symlink"* ]]
  [ ! -e "${outside}/user/aw-server.service" ]
}

@test "fails loudly when a pre-existing directory occupies a target file path (real)" {
  local home="${TMP}/home/alice"
  mkdir -p "${home}/.config/activitywatch/aw-server-rust/config.toml"
  setup_sudo_stub

  run env -u PCT_DRY_RUN PCT_SUDO="$SUDO_STUB" bash -c \
    'source "$1"; pct_aw_server_config "$2" alice' _ "$SCRIPT" "$home"
  [ "$status" -ne 0 ]
}

@test "autostart writer rejects a symlinked ~/.config/autostart directory (real)" {
  local home="${TMP}/home/alice" outside="${TMP}/outside-autostart" src="${TMP}/timekpr-client.desktop"
  mkdir -p "${home}/.config" "$outside"
  ln -s "$outside" "${home}/.config/autostart"
  printf '[Desktop Entry]\nExec=timekprc --indicator\n' >"$src"
  setup_sudo_stub

  run env -u PCT_DRY_RUN PCT_SUDO="$SUDO_STUB" bash -c \
    'source "$1"; pct_timekpr_write_user_autostart "$3" "$2/.config/autostart/timekpr-client.desktop" alice "$2"' \
    _ "$SCRIPT" "$home" "$src"
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to follow symlink"* ]]
  [ ! -e "${outside}/timekpr-client.desktop" ]
}

# --- ActivityWatch systemd --user bus vs fresh-install fallback ------------

@test "pct_aw_enable_user_units starts aw-server when user systemd bus exists (real)" {
  local home="${TMP}/home/alice" run_dir="${TMP}/run-user"
  mkdir -p "$home"
  bind_unix_socket "${run_dir}/1001/bus"
  setup_sudo_stub
  local systemctl_log="${TMP}/systemctl.log" systemctl_stub="${TMP}/systemctl"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s"\n' "$systemctl_log" >"$systemctl_stub"
  chmod +x "$systemctl_stub"

  run_enable_units "$home" "$run_dir" "$systemctl_stub"
  [ "$status" -eq 0 ]
  grep -qxF 'enable-linger alice' "${TMP}/loginctl.log"
  grep -qF "XDG_RUNTIME_DIR=${run_dir}/1001" "$SUDO_LOG"
  grep -qF "DBUS_SESSION_BUS_ADDRESS=unix:path=${run_dir}/1001/bus" "$SUDO_LOG"
  grep -qxF -- '--user daemon-reload' "$systemctl_log"
  grep -qxF -- '--user enable --now aw-server.service' "$systemctl_log"
  grep -qxF -- '--user enable aw-watcher-afk.service' "$systemctl_log"
  grep -qxF -- '--user enable aw-watcher-window.service' "$systemctl_log"
}

@test "pct_aw_enable_user_units creates enable symlinks via sudo -u when no user bus exists (real)" {
  local home="${TMP}/home/alice" run_dir="${TMP}/run-user"
  mkdir -p "$home" "$run_dir"
  setup_sudo_stub

  run_enable_units "$home" "$run_dir"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no active systemd --user bus"* ]]
  [ "$(grep -c '^-u alice ' "$SUDO_LOG")" -eq 3 ]
  [ "$(readlink "${home}/.config/systemd/user/default.target.wants/aw-server.service")" = "../aw-server.service" ]
  [ -L "${home}/.config/systemd/user/default.target.wants/aw-watcher-afk.service" ]
  [ -L "${home}/.config/systemd/user/default.target.wants/aw-watcher-window.service" ]
}

@test "pct_aw_enable_user_units falls back to symlinks if systemctl --user fails (real)" {
  local home="${TMP}/home/alice" run_dir="${TMP}/run-user"
  mkdir -p "$home"
  bind_unix_socket "${run_dir}/1001/bus"
  setup_sudo_stub
  local systemctl_stub="${TMP}/systemctl"
  printf '#!/usr/bin/env bash\nexit 1\n' >"$systemctl_stub"
  chmod +x "$systemctl_stub"

  run_enable_units "$home" "$run_dir" "$systemctl_stub"
  [ "$status" -eq 0 ]
  [[ "$output" == *"did not answer"* ]]
  [ -L "${home}/.config/systemd/user/default.target.wants/aw-server.service" ]
  [ -L "${home}/.config/systemd/user/default.target.wants/aw-watcher-afk.service" ]
  [ -L "${home}/.config/systemd/user/default.target.wants/aw-watcher-window.service" ]
}

run_aw_restart() {
  local run_dir="$1" systemctl_stub="$2"
  run env -u PCT_DRY_RUN \
    PCT_SUDO="${SUDO_STUB:-sudo}" \
    PCT_SYSTEMCTL="$systemctl_stub" \
    PCT_RUN_USER_DIR="$run_dir" \
    bash -c 'source "$1"; pct_aw_restart_user_units alice 4242' _ "$SCRIPT"
}

@test "aw per-user restart is a clean no-op when the --user bus is unreachable (real)" {
  local rec="${TMP}/user-systemctl-calls" stub="${TMP}/user-systemctl"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s"\n' "$rec" >"$stub"
  chmod +x "$stub"
  # Runtime dir exists without a `bus` socket -> still skips cleanly.
  mkdir -p "${TMP}/run/4242"
  run_aw_restart "${TMP}/run" "$stub"
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemd --user bus is absent"* ]]
  [ ! -f "$rec" ]
}

@test "aw per-user restart bounces each --user unit when the session is reachable (real)" {
  local rec="${TMP}/user-systemctl-calls" stub="${TMP}/user-systemctl"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s"\n' "$rec" >"$stub"
  chmod +x "$stub"
  bind_unix_socket "${TMP}/run/4242/bus"
  setup_sudo_stub
  run_aw_restart "${TMP}/run" "$stub"
  [ "$status" -eq 0 ]
  grep -qF -- "-u alice env XDG_RUNTIME_DIR=${TMP}/run/4242 DBUS_SESSION_BUS_ADDRESS=unix:path=${TMP}/run/4242/bus " "$SUDO_LOG"
  [ "$(grep -c 'try-restart aw-server.service' "$rec")" -eq 1 ]
  [ "$(grep -c 'try-restart aw-watcher-afk.service' "$rec")" -eq 1 ]
  [ "$(grep -c 'try-restart aw-watcher-window.service' "$rec")" -eq 1 ]
}

@test "aw per-user restart is best-effort: one unit failing does not abort (real)" {
  local rec="${TMP}/user-systemctl-calls" stub="${TMP}/user-systemctl"
  cat >"$stub" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"${rec}"
if [[ "\$*" == *aw-server.service* ]]; then exit 1; fi
EOS
  chmod +x "$stub"
  bind_unix_socket "${TMP}/run/4242/bus"
  setup_sudo_stub
  run_aw_restart "${TMP}/run" "$stub"
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not restart"*"aw-server.service; it will pick up the ActivityWatch upgrade"* ]]
  [ "$(grep -c 'try-restart aw-server.service' "$rec")" -eq 1 ]
  [ "$(grep -c 'try-restart aw-watcher-afk.service' "$rec")" -eq 1 ]
  [ "$(grep -c 'try-restart aw-watcher-window.service' "$rec")" -eq 1 ]
}

# --- server-hosted timekpr-next mirror (#394) -------------------------------

@test "mirror path downloads manifest + .deb and skips Launchpad PPA (dry-run)" {
  PCT_TIMEKPR_USE_PPA=1 plan --supervised-user alice --timekpr-mirror-url https://dash.lan/apt/timekpr
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://dash.lan/apt/timekpr/manifest.json"* ]]
  [[ "$output" == *"skipping Launchpad PPA"* ]]
  [[ "$output" != *"Adding Timekpr-nExT PPA"* ]]
  [[ "$output" == *"https://dash.lan/apt/timekpr/timekpr-next_0.5.5_all.deb"* ]]
  [[ "$output" == *"apt-get install -y --no-install-recommends"*"/timekpr-next_0.5.5_all.deb"* ]]
}

@test "mirror path supports timekpr-next-beta channel from manifest (dry-run)" {
  PCT_FAKE_MIRROR_MANIFEST='{"package":"timekpr-next-beta","version":"0.6.0~beta1","filename":"timekpr-next-beta_0.6.0~beta1_all.deb"}' \
    PCT_TIMEKPR_MIRROR_URL=https://dash.lan/apt/timekpr \
    plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"timekpr-next-beta 0.6.0~beta1"* ]]
  [[ "$output" == *"timekpr-next-beta_0.6.0~beta1_all.deb"* ]]
}

@test "mirror falls back cleanly to distro/PPA on 404/503 or explicit opt-out" {
  PCT_FAKE_MIRROR_MANIFEST=404 PCT_TIMEKPR_MIRROR_URL=https://dash.lan/apt/timekpr \
    plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"falling back to distro/PPA"* ]]
  [[ "$output" == *"Installing timekpr-next from the distribution repositories"* ]]

  PCT_FAKE_MIRROR_MANIFEST=503 PCT_TIMEKPR_USE_PPA=1 PCT_TIMEKPR_MIRROR_URL=https://dash.lan/apt/timekpr \
    plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"Adding Timekpr-nExT PPA"* ]]

  PCT_TIMEKPR_MIRROR_URL=none plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"mirror disabled"* ]]
  [[ "$output" == *"Installing timekpr-next from the distribution repositories"* ]]
}

@test "rejects unsafe mirror URLs, traversal filenames, bad packages, and bad sha256" {
  local bad_url
  for bad_url in 'file:///etc/passwd' 'https://dash.lan/apt?x=1' 'https://user@dash.lan/apt'; do
    PCT_TIMEKPR_MIRROR_URL="$bad_url" plan --supervised-user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"invalid timekpr mirror URL"* ]]
  done

  local pair manifest expected
  for pair in \
    '{"package":"timekpr-next","version":"0.5.5","filename":"../evil.deb"}|unsafe filename' \
    '{"package":"timekpr-next","version":"0.5.5","filename":"other_0.5.5_all.deb"}|unsafe filename' \
    '{"package":"evilpkg","version":"1.0","filename":"evilpkg_1.0_all.deb"}|invalid package' \
    '{"package":"timekpr-next","version":"0.5.5","filename":"timekpr-next_0.5.5_all.deb","sha256":"bad"}|invalid sha256'; do
    manifest="${pair%%|*}"
    expected="${pair#*|}"
    PCT_FAKE_MIRROR_MANIFEST="$manifest" PCT_TIMEKPR_MIRROR_URL=https://dash.lan/apt/timekpr \
      plan --supervised-user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"$expected"* ]]
  done
}

@test "implicit probe falls back cleanly on non-JSON 200 (reverse-proxy HTML)" {
  PCT_FAKE_MIRROR_MANIFEST='<html>login</html>' PCT_TIMEKPR_MIRROR_PROBE_URL=https://dash.lan/apt/timekpr \
    plan --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"falling back to distro/PPA"* ]]
  [[ "$output" == *"Installing timekpr-next from the distribution repositories"* ]]
}

@test "real-run mirror probes manifest, downloads to private mktemp dir, and installs .deb" {
  local payload="${TMP}/payload.deb"
  printf '!<arch>\nfake-deb-bytes' >"$payload"
  local sha
  sha="$(sha256sum "$payload" | cut -d' ' -f1)"

  local curl_stub="${TMP}/curl" apt_stub="${TMP}/apt" dpkg_stub="${TMP}/dpkg" apt_log="${TMP}/apt.log"
  cat >"$curl_stub" <<EOS
#!/usr/bin/env bash
out="" url="\${@: -1}" prev=""
for a in "\$@"; do [ "\$prev" = "--output" ] && out="\$a"; prev="\$a"; done
case "\$url" in
  */manifest.json)
    printf '{"package":"timekpr-next","version":"0.5.5","filename":"timekpr-next_0.5.5_all.deb"}' >"\$out"
    printf '200' ;;
  */timekpr-next_0.5.5_all.deb)
    cp "${payload}" "\$out" ;;
  *) exit 22 ;;
esac
EOS
  cat >"$apt_stub" <<EOS
#!/usr/bin/env bash
echo "\$*" >>"${apt_log}"
for a in "\$@"; do
  if [[ "\$a" == *.deb ]]; then
    [ -f "\$a" ] || exit 1
    echo "DIR_MODE=\$(stat -c '%a' "\$(dirname "\$a")")" >>"${apt_log}"
  fi
done
EOS
  printf '#!/usr/bin/env bash\nexit 1\n' >"$dpkg_stub"
  chmod +x "$curl_stub" "$apt_stub" "$dpkg_stub"

  # 1. #438 shipped manifest (no sha256 field) via pct_baseline_install_packages -> skips distro timekpr-next.
  run env -u PCT_DRY_RUN PCT_CURL="$curl_stub" PCT_APT_GET="$apt_stub" PCT_DPKG_QUERY="$dpkg_stub" \
    PCT_DPKG_DEB=true PCT_TIMEKPR_MIRROR_URL=https://dash.lan/apt/timekpr bash -c '
      source "$1"
      pct_baseline_probe_timekpr_mirror
      [ "$PCT_TIMEKPR_MIRROR_ACTIVE" = "1" ]
      pct_baseline_install_packages
    ' _ "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q 'install -y --no-install-recommends .*/timekpr-next_0.5.5_all.deb' "$apt_log"
  grep -qx 'DIR_MODE=700' "$apt_log"
  ! grep -q 'install -y --no-install-recommends timekpr-next ' "$apt_log"
  grep -q 'install -y --no-install-recommends e2guardian ' "$apt_log"

  # 2. Mismatched sha256 aborts before apt-get install.
  : >"$apt_log"
  local bad_sha="0000000000000000000000000000000000000000000000000000000000000000"
  run env -u PCT_DRY_RUN PCT_CURL="$curl_stub" PCT_APT_GET="$apt_stub" PCT_DPKG_QUERY="$dpkg_stub" bash -c '
    source "$1"
    pct_baseline_install_timekpr_deb https://dash.lan/apt/timekpr timekpr-next 0.5.5 timekpr-next_0.5.5_all.deb "$2"
  ' _ "$SCRIPT" "$bad_sha"
  [ "$status" -ne 0 ]
  [[ "$output" == *"SHA-256 verification failed"* ]]
  [ ! -s "$apt_log" ]

  # 3. Corrupt / non-deb payload without sha256 aborts before apt-get install.
  printf '<html>error</html>' >"$payload"
  run env -u PCT_DRY_RUN PCT_CURL="$curl_stub" PCT_APT_GET="$apt_stub" PCT_DPKG_QUERY="$dpkg_stub" \
    PCT_DPKG_DEB=true bash -c '
      source "$1"
      pct_baseline_install_timekpr_deb https://dash.lan/apt/timekpr timekpr-next 0.5.5 timekpr-next_0.5.5_all.deb
    ' _ "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a valid Debian package"* ]]
  [ ! -s "$apt_log" ]

  # 4. Matching sha256 succeeds.
  printf '!<arch>\nfake-deb-bytes' >"$payload"
  run env -u PCT_DRY_RUN PCT_CURL="$curl_stub" PCT_APT_GET="$apt_stub" PCT_DPKG_QUERY="$dpkg_stub" bash -c '
    source "$1"
    pct_baseline_install_timekpr_deb https://dash.lan/apt/timekpr timekpr-next 0.5.5 timekpr-next_0.5.5_all.deb "$2"
  ' _ "$SCRIPT" "$sha"
  [ "$status" -eq 0 ]
}

@test "real-run mirror skips download when matching version is already installed" {
  local curl_stub="${TMP}/curl-unused" dpkg_stub="${TMP}/dpkg-installed"
  printf '#!/usr/bin/env bash\necho "SHOULD_NOT_DOWNLOAD"\nexit 99\n' >"$curl_stub"
  printf '#!/usr/bin/env bash\nprintf "install ok installed\\t0.5.5"\n' >"$dpkg_stub"
  chmod +x "$curl_stub" "$dpkg_stub"

  run env -u PCT_DRY_RUN PCT_CURL="$curl_stub" PCT_DPKG_QUERY="$dpkg_stub" bash -c '
    source "$1"
    pct_baseline_install_timekpr_deb https://dash.lan/apt/timekpr timekpr-next 0.5.5 timekpr-next_0.5.5_all.deb
  ' _ "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"timekpr-next 0.5.5 already installed"* ]]
  [[ "$output" != *"SHOULD_NOT_DOWNLOAD"* ]]
}

@test "real-run mirror 404 falls back without activating mirror" {
  local curl_stub="${TMP}/curl-404"
  cat >"$curl_stub" <<'EOS'
#!/usr/bin/env bash
out="" prev=""
for a in "$@"; do [ "$prev" = "--output" ] && out="$a"; prev="$a"; done
printf '{"error":"no timekpr package is cached yet"}' >"$out"
printf '404'
EOS
  chmod +x "$curl_stub"

  run env -u PCT_DRY_RUN PCT_CURL="$curl_stub" PCT_TIMEKPR_MIRROR_URL=https://dash.lan/apt/timekpr bash -c '
    source "$1"
    pct_baseline_probe_timekpr_mirror
    echo "ACTIVE=${PCT_TIMEKPR_MIRROR_ACTIVE}"
  ' _ "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ACTIVE=0"* ]]
  [[ "$output" == *"falling back to distro/PPA"* ]]
}

#!/usr/bin/env bats
#
# Unit tests for client/install-client.sh (the Phase-3 orchestrator, #76),
# exercised through its CLI under PCT_DRY_RUN=1 so no root, network, or upstream
# tools are required. A dry run prints the intended plan and has no side effects;
# the tests assert on that plan and on the parsed enrol response.
#
# The orchestrator sources provision-agent-user.sh and install-baseline-tools.sh;
# those have their own bats suites for the real (side-effecting) behaviour. Here
# we verify the orchestration: arg parsing, pre-flight, sequencing, the enrol
# request/response handling, and graceful degradation.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../install-client.sh"
  TMP="$(mktemp -d)"

  # Force the supported-distro check to pass regardless of the CI host.
  OSREL="${TMP}/os-release"
  printf 'ID=ubuntu\nID_LIKE=debian\nVERSION_CODENAME=jammy\n' >"$OSREL"
  export PCT_OS_RELEASE="$OSREL"

  export PCT_DRY_RUN=1
  # Keep the baseline sub-step's downloads/writes out of real system paths.
  export AW_PREFIX="${TMP}/opt-aw"
  export E2G_DIR="${TMP}/etc-e2g"
  export E2G_PCT_DIR="${E2G_DIR}/pct.d"
  export TIMEKPR_PPA_LIST_GLOB="${TMP}/no-such-*.list"
  # Credential hand-off file goes under the tmpdir, not /etc.
  export PCT_STATE_DIR="${TMP}/etc-pct"
}

teardown() {
  [ -n "${TMP:-}" ] && rm -rf "$TMP"
}

# Run the orchestrator in dry-run with the given args.
plan() {
  run env bash "$SCRIPT" "$@"
}

# A fully-specified, valid invocation used by most happy-path tests.
ok_args() {
  plan --server-url https://parentalcontrols.lan \
    --enrolment-token TESTTOKEN123 \
    --supervised-user alice "$@"
}

# Run with dry-run DISABLED, to exercise the strict (real-run) validation that a
# dry-run preview deliberately relaxes. Used only for negative arg tests, which
# return before any privileged pre-flight work.
plan_strict() {
  run env -u PCT_DRY_RUN bash "$SCRIPT" "$@"
}

# --- argument / usage handling ---------------------------------------------

@test "--help prints usage and exits 0" {
  plan --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: install-client.sh"* ]]
}

@test "a real run requires --server-url" {
  plan_strict --enrolment-token T --supervised-user alice
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing --server-url"* ]]
}

@test "a real run requires --enrolment-token" {
  plan_strict --server-url https://dash.lan --supervised-user alice
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing --enrolment-token"* ]]
}

@test "a real run requires at least one supervised user" {
  plan_strict --server-url https://dash.lan --enrolment-token T
  [ "$status" -ne 0 ]
  [[ "$output" == *"no supervised users given"* ]]
}

@test "a dry-run preview fills placeholders for missing inputs (CI smoke contract)" {
  # Mirrors .github/workflows/integration.yml: a minimal-deps container runs the
  # script with only PCT_SERVER_URL + PCT_DRY_RUN and expects a clean exit.
  PCT_SERVER_URL=http://mock.local run env bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"placeholder"* ]]
  [[ "$output" == *"client enrolment complete for: exampleuser"* ]]
}

@test "rejects an unknown argument" {
  plan --bogus
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown argument: --bogus"* ]]
}

@test "accepts the --flag=value form" {
  plan --server-url=https://dash.lan \
    --enrolment-token=T \
    --supervised-user=alice
  [ "$status" -eq 0 ]
}

@test "accepts the American --enrollment-token spelling" {
  plan --server-url https://dash.lan \
    --enrollment-token T \
    --supervised-user alice
  [ "$status" -eq 0 ]
}

@test "reads configuration from the environment" {
  PCT_SERVER_URL=https://dash.lan \
    PCT_ENROLMENT_TOKEN=ENVTOKEN \
    PCT_SUPERVISED_USERS="carol dave" \
    run env bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"supervising: carol dave"* ]]
}

# --- pre-flight ------------------------------------------------------------

@test "rejects an unsupported (non-Debian-family) distro" {
  printf 'ID=fedora\nID_LIKE=rhel\n' >"$OSREL"
  ok_args
  [ "$status" -ne 0 ]
  [[ "$output" == *"unsupported distro"* ]]
}

@test "plans a reachability probe of the dashboard" {
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"--max-time 10 https://parentalcontrols.lan"* ]]
}

# --- sequencing ------------------------------------------------------------

@test "sequences provision, baseline install, enrol, and self-test" {
  ok_args
  [ "$status" -eq 0 ]
  # The four ordered sub-steps each announce themselves.
  [[ "$output" == *"Provision the pct-agent service account"* ]]
  [[ "$output" == *"Install + baseline-configure the upstream tools"* ]]
  [[ "$output" == *"Register this client with the dashboard"* ]]
  [[ "$output" == *"Run the post-install self-test"* ]]
  [[ "$output" == *"client enrolment complete for: alice"* ]]
}

@test "invokes the baseline tool installer (delegation, not reimplementation)" {
  ok_args
  [ "$status" -eq 0 ]
  # A line only install-baseline-tools.sh emits — proves we delegate to it.
  [[ "$output" == *"Installing timekpr-next from the distribution repositories"* ]]
  [[ "$output" == *"ActivityWatch units for alice"* ]]
}

@test "configures every supervised user via the baseline step" {
  ok_args --supervised-user bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"supervising: alice bob"* ]]
  [[ "$output" == *"ActivityWatch units for alice"* ]]
  [[ "$output" == *"ActivityWatch units for bob"* ]]
}

# --- enrolment request -----------------------------------------------------

@test "POSTs to the dashboard enrol endpoint" {
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"POST https://parentalcontrols.lan/api/clients/enrol"* ]]
}

@test "never prints the enrolment token (redacted in the plan)" {
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"Authorization: Bearer <redacted>"* ]]
  [[ "$output" != *"TESTTOKEN123"* ]]
}

@test "builds an enrol body with the supervised user mapping" {
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"sshUser":"pct-agent"'* ]]
  [[ "$output" == *'"osUsername":"alice"'* ]]
  # osUserRef is the OS-neutral account reference (#230), a JSON string (the
  # numeric uid in decimal-string form on Linux).
  [[ "$output" == *'"osUserRef":"'* ]]
}

@test "--ssh-user overrides the SSH principal in the enrol body" {
  ok_args --ssh-user customagent
  [ "$status" -eq 0 ]
  [[ "$output" == *'"sshUser":"customagent"'* ]]
}

@test "--ssh-user propagates to provision, key authorization, and auth-failure hints" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"customagent","bearerToken":"B","sshPublicKey":"ssh-ed25519 AAAAKEY dashboard@pct","supervisedUsers":[]}'
  export PCT_FAKE_VERIFY_RESPONSE='{"reachable":false,"failureClass":"auth","detail":"auth failed","verifiedAt":"1970-01-01T00:00:00.000Z"}'
  ok_args --ssh-user customagent
  [ "$status" -eq 0 ]
  [[ "$output" == *"Provision the customagent service account"* ]]
  [[ "$output" == *"authorize dashboard ssh key for customagent: ssh-ed25519 AAAAKEY dashboard@pct"* ]]
  [[ "$output" == *"SSH key is not authorized for customagent"* ]]
}

@test "--ssh-user rejects root and malformed usernames" {
  ok_args --ssh-user root
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --ssh-user"* ]]

  ok_args --ssh-user 'bad"user'
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid --ssh-user"* ]]
}

@test "--ssh-user propagates PCT_AGENT_USER to provision-agent-user, authorize_key, and self-test (real wiring)" {
  local rec="${TMP}/ssh-user-rec"
  local fake_selftest="${TMP}/fake-selftest.sh"
  cat >"$fake_selftest" <<EOS
#!/usr/bin/env bash
echo "SELFTEST=\${PCT_AGENT_USER:-unset}" >>"${rec}"
EOS
  chmod +x "$fake_selftest"

  run env -u PCT_DRY_RUN PCT_SELF_TEST="$fake_selftest" REC="$rec" bash -c '
    source "$1"
    pct_orch_require_root() { return 0; }
    pct_orch_require_tools() { return 0; }
    pct_require_supported_client() { return 0; }
    pct_orch_check_reachable() { return 0; }
    pct_orch_resolve_uid() { printf "1001"; }
    pct_install_baseline_tools() { return 0; }
    pct_orch_persist_credentials() { return 0; }
    pct_orch_verify_connection() { return 0; }
    pct_provision_agent_user() { echo "PROVISION=${PCT_AGENT_USER}" >>"$REC"; }
    pct_authorize_ssh_key() { echo "AUTHORIZE=${PCT_AGENT_USER}" >>"$REC"; }
    pct_orch_enrol() {
      printf '\''{"clientId":7,"hostname":"h","sshUser":"customagent","bearerToken":"B","sshPublicKey":"ssh-ed25519 AAAAKEY d@pct","supervisedUsers":[]}'\''
    }
    pct_orch_main --server-url https://dash.lan --enrolment-token TOK --supervised-user alice --ssh-user customagent
  ' _ "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qxF 'PROVISION=customagent' "$rec"
  grep -qxF 'AUTHORIZE=customagent' "$rec"
  grep -qxF 'SELFTEST=customagent' "$rec"
}

# --- version reporting (#164) ----------------------------------------------

@test "reports the detected agent + component versions in the enrol body (#164)" {
  export PCT_AGENT_VERSION=1.4.0
  export PCT_TIMEKPR_VERSION=0.5.3
  export PCT_ACTIVITYWATCH_VERSION=0.13.2
  # e2guardian is intentionally left undetected; pin its probe at a missing
  # binary so the "omitted" assertion stays hermetic on hosts that have it.
  export PCT_E2GUARDIAN=pct-no-such-binary
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"agentVersion":"1.4.0"'* ]]
  [[ "$output" == *'"componentVersions":{'* ]]
  [[ "$output" == *'"timekpr":"0.5.3"'* ]]
  [[ "$output" == *'"activitywatch":"0.13.2"'* ]]
  # e2guardian was not detected, so its key is omitted (not reported as empty).
  [[ "$output" != *'"e2guardian"'* ]]
}

@test "omits the version fields entirely when nothing can be detected (#164)" {
  # Point every probe at a non-existent binary so detection is hermetic
  # regardless of what the test host happens to have installed.
  export PCT_DPKG_QUERY=pct-no-such-binary
  export PCT_TIMEKPRA=pct-no-such-binary
  export PCT_E2GUARDIAN=pct-no-such-binary
  export PCT_AWSERVER=pct-no-such-binary
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" != *'"agentVersion"'* ]]
  [[ "$output" != *'"componentVersions"'* ]]
}

@test "reduces a tool's version output to a plain dotted token, dropping unsafe text (#164)" {
  # A version carrying a quote + shell metacharacters is reduced to just the
  # dotted token, so nothing can break out of the JSON string.
  export PCT_AGENT_VERSION='1.4.0"; rm -rf /'
  # A tool whose name contains a digit must still resolve to the version, not
  # the name (the dot requirement guards this).
  export PCT_E2GUARDIAN_VERSION='e2guardian 5.5.8'
  # Pin the un-overridden probes at a missing binary so the body is hermetic.
  export PCT_TIMEKPRA=pct-no-such-binary
  export PCT_AWSERVER=pct-no-such-binary
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"agentVersion":"1.4.0"'* ]]
  [[ "$output" == *'"e2guardian":"5.5.8"'* ]]
  [[ "$output" != *'rm -rf'* ]]
  # The digit in the tool name must not be mistaken for the version value.
  [[ "$output" != *':"2guardian"'* ]]
}

disable_non_aw_probes() {
  export PCT_DPKG_QUERY=pct-no-such-binary
  export PCT_TIMEKPRA=pct-no-such-binary
  export PCT_E2GUARDIAN=pct-no-such-binary
  unset PCT_AWSERVER
}

@test "detects componentVersions.activitywatch from AW_PREFIX/.pct-aw-version" {
  mkdir -p "$AW_PREFIX"
  printf 'v0.13.2\n' >"${AW_PREFIX}/.pct-aw-version"
  disable_non_aw_probes
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"componentVersions":{"activitywatch":"0.13.2"}'* ]]
}

@test "detects componentVersions.activitywatch from installed aw-server-rust binary when stamp is absent" {
  local aw_bin="${AW_PREFIX}/activitywatch/aw-server-rust/aw-server-rust"
  mkdir -p "$(dirname "$aw_bin")"
  printf '#!/usr/bin/env bash\necho "aw-server-rust 0.13.2"\n' >"$aw_bin"
  chmod +x "$aw_bin"
  disable_non_aw_probes
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"componentVersions":{"activitywatch":"0.13.2"}'* ]]
}

@test "explicit PCT_AWSERVER overrides AW_PREFIX stamp and binary" {
  mkdir -p "$AW_PREFIX"
  printf 'v0.13.2\n' >"${AW_PREFIX}/.pct-aw-version"
  local aw_stub="${TMP}/aw-server-stub"
  printf '#!/usr/bin/env bash\necho "aw-server 0.14.0"\n' >"$aw_stub"
  chmod +x "$aw_stub"
  disable_non_aw_probes
  export PCT_AWSERVER="$aw_stub"
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"componentVersions":{"activitywatch":"0.14.0"}'* ]]
}

# --- address reporting (#355) ----------------------------------------------

@test "reports self-reported IPs in the enrol body (#355)" {
  export PCT_REPORTED_IPS="192.168.1.42 fe80::1"
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"reportedIps":["192.168.1.42","fe80::1"]'* ]]
}

@test "omits reportedIps entirely when no address can be determined (#355)" {
  # No explicit override and the hostname probe points at a missing binary, so
  # the field is omitted rather than reported empty — hermetic on any host.
  export PCT_HOSTNAME=pct-no-such-binary
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" != *'"reportedIps"'* ]]
}

@test "drops loopback and non-IP-charset tokens from reportedIps (#355)" {
  # Loopback is noise; a token carrying shell metacharacters must never reach
  # the hand-rolled JSON body — only bare IPv4/IPv6 literals survive.
  export PCT_REPORTED_IPS="127.0.0.1 10.0.0.5 bad;host 2001:db8::1"
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *'"reportedIps":['* ]]
  [[ "$output" == *'"10.0.0.5"'* ]]
  [[ "$output" == *'"2001:db8::1"'* ]]
  [[ "$output" != *"127.0.0.1"* ]]
  [[ "$output" != *"bad;host"* ]]
}

# --- enrol response handling ----------------------------------------------

@test "authorizes the dashboard SSH key when the response carries one" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"BEARER-XYZ","sshPublicKey":"ssh-ed25519 AAAAKEY dashboard@pct","supervisedUsers":[]}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"enrolled as client #7"* ]]
  [[ "$output" == *"authorize dashboard ssh key for pct-agent: ssh-ed25519 AAAAKEY dashboard@pct"* ]]
}

@test "degrades gracefully when the dashboard has no SSH key yet" {
  # Default dry-run response has sshPublicKey: null.
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"returned no SSH public key yet"* ]]
  [[ "$output" == *"authorize it for pct-agent later"* ]]
}

@test "persists the per-client bearer token credential (0600 from birth)" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"BEARER-XYZ","sshPublicKey":null,"supervisedUsers":[]}'
  ok_args
  [ "$status" -eq 0 ]
  # The plan creates the file 0600 before writing the secret (no world-readable
  # window), not a post-hoc chmod.
  [[ "$output" == *"install -m 0600 ${PCT_STATE_DIR}/pct-client.env"* ]]
  [[ "$output" == *"client credentials stored at ${PCT_STATE_DIR}/pct-client.env"* ]]
}

# --- verify-connection (#354) ----------------------------------------------

@test "runs the post-enrol connectivity self-test after authorizing the key (#354)" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"BEARER-XYZ","sshPublicKey":null,"supervisedUsers":[]}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"Verify the dashboard can reach this client over SSH"* ]]
  # POSTs to the per-client verify endpoint with the id from the enrol response.
  [[ "$output" == *"POST https://parentalcontrols.lan/api/clients/7/verify-connection"* ]]
  # Default fake response is reachable → the loud pass verdict.
  [[ "$output" == *"the dashboard reached this client over SSH"* ]]
}

@test "never prints the client bearer token in the verify step (#354)" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"SECRET-BEARER","sshPublicKey":null,"supervisedUsers":[]}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"Authorization: Bearer <redacted>"* ]]
  [[ "$output" != *"SECRET-BEARER"* ]]
}

@test "warns loudly with a DNS remediation hint on an unreachable verify (#354)" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"alice-pc.local","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[]}'
  export PCT_FAKE_VERIFY_RESPONSE='{"reachable":false,"failureClass":"dns","detail":"getaddrinfo ENOTFOUND alice-pc.local","verifiedAt":"1970-01-01T00:00:00.000Z"}'
  ok_args
  # A failed verify is a warning, not a rollback: the install still exits 0.
  [ "$status" -eq 0 ]
  [[ "$output" == *"could NOT reach this client over SSH (dns)"* ]]
  # The DNS hint names the client's own hostname (what the dashboard tried to
  # resolve) — non-deterministic in CI — so assert the stable remediation text.
  [[ "$output" == *"cannot resolve"* ]]
  [[ "$output" == *"add extra_hosts/dns to the dashboard's compose file"* ]]
  [[ "$output" == *"client enrolment complete"* ]]
}

@test "prints the auth-class remediation hint on an auth failure (#354)" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[]}'
  export PCT_FAKE_VERIFY_RESPONSE='{"reachable":false,"failureClass":"auth","detail":"auth failed","verifiedAt":"1970-01-01T00:00:00.000Z"}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"could NOT reach this client over SSH (auth)"* ]]
  [[ "$output" == *"SSH key is not authorized for pct-agent"* ]]
}

@test "does not run the verify step under --skip-enrol (#354)" {
  PCT_STATE_DIR="${TMP}/etc-pct" plan --skip-enrol --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" != *"Verify the dashboard can reach this client over SSH"* ]]
}

@test "soft-warns (no abort) when the dashboard has no SSH key yet: verify 503 (real run)" {
  local stub="${TMP}/curl-503"
  # First call (enrol) → 200 with a body; second (verify) → 503. Distinguish by URL.
  cat >"$stub" <<'EOS'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *"/verify-connection") out=""; for a in "$@"; do [ "$prev" = "--output" ] && out="$a"; prev="$a"; done
    : >"$out"; printf '503' ;;
  *"/enrol") out=""; for a in "$@"; do [ "$prev" = "--output" ] && out="$a"; prev="$a"; done
    printf '{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[]}' >"$out"; printf '200' ;;
  *) printf '200' ;;
esac
EOS
  chmod +x "$stub"
  run env -u PCT_DRY_RUN bash -c '
    PCT_CURL="'"$stub"'"
    PCT_OS_RELEASE="'"$OSREL"'"
    PCT_STATE_DIR="'"${TMP}"'/etc-pct"
    export PCT_CURL PCT_OS_RELEASE PCT_STATE_DIR
    source "'"$SCRIPT"'"
    pct_orch_verify_connection https://parentalcontrols.lan 7 BEARER h
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"can't run the SSH self-test yet"* ]]
}

# --- self-test hook --------------------------------------------------------

@test "notes the self-test is pending when it is not installed" {
  # Point at a guaranteed-absent path: now that the self-test (#80) lives at
  # the orchestrator's default ${PCT_INSTALL_DIR}/self-test.sh, the "pending"
  # branch must be exercised deterministically rather than relying on the repo
  # not shipping one.
  PCT_SELF_TEST="${TMP}/no-such-self-test.sh" ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"self-test not installed yet (tracked as #80)"* ]]
}

@test "invokes the self-test when one is installed" {
  local selftest="${TMP}/self-test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$selftest"
  chmod +x "$selftest"
  PCT_SELF_TEST="$selftest" ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"${selftest}"* ]]
}

# --- real enrol request (function-level, with a curl stub) -----------------

@test "a failed enrol request aborts with a clear error (real run)" {
  local stub="${TMP}/curl-fail"
  printf '#!/usr/bin/env bash\nexit 22\n' >"$stub"
  chmod +x "$stub"
  # Source the (guarded) orchestrator and drive pct_orch_enrol directly so we
  # exercise the real-run path without needing root for the earlier steps.
  run env -u PCT_DRY_RUN bash -c '
    PCT_CURL="'"$stub"'"
    source "'"$SCRIPT"'"
    pct_orch_enrol https://dash.lan TOK host pct-agent alice 1000
  '
  [ "$status" -ne 0 ]
  [[ "$output" == *"enrolment request to https://dash.lan/api/clients/enrol failed"* ]]
}

@test "the enrolment token is sent via stdin config, never on the curl argv" {
  local stub="${TMP}/curl-echo"
  # Emulate the slice of curl pct_orch_enrol relies on: honour --output by
  # writing a fake 2xx body there and print the status code for --write-out, so
  # the captured stdout is just the code. ARGV/STDIN go to stderr so they don't
  # pollute the captured status but are still visible in the merged test output.
  cat >"$stub" <<'EOS'
#!/usr/bin/env bash
out="" prev=""
for a in "$@"; do
  [ "$prev" = "--output" ] && out="$a"
  prev="$a"
done
echo "ARGV: $*" >&2
echo "STDIN: $(cat)" >&2
[ -n "$out" ] && printf '{"clientId":1,"bearerToken":"b","sshPublicKey":null,"supervisedUsers":[]}' >"$out"
printf '201'
EOS
  chmod +x "$stub"
  run env -u PCT_DRY_RUN bash -c '
    PCT_CURL="'"$stub"'"
    source "'"$SCRIPT"'"
    pct_orch_enrol https://dash.lan SECRETTOKEN host pct-agent alice 1000
  '
  [ "$status" -eq 0 ]
  local argv_line stdin_line
  argv_line="$(printf '%s\n' "$output" | grep '^ARGV:')"
  stdin_line="$(printf '%s\n' "$output" | grep '^STDIN:')"
  # The secret must not appear in the argv curl received (ps-visibility) ...
  [[ "$argv_line" != *SECRETTOKEN* ]]
  # ... but must be delivered through the stdin config file.
  [[ "$stdin_line" == *"Authorization: Bearer SECRETTOKEN"* ]]
}

@test "an already-enrolled host (409) is tolerated, not a hard failure" {
  local stub="${TMP}/curl-409"
  # Emulate curl returning the dashboard's 409: write the (conflict) body to the
  # --output path and print 409 for --write-out.
  cat >"$stub" <<'EOS'
#!/usr/bin/env bash
out="" prev=""
for a in "$@"; do
  [ "$prev" = "--output" ] && out="$a"
  prev="$a"
done
[ -n "$out" ] && printf '{"error":{"code":"conflict"}}' >"$out"
printf '409'
EOS
  chmod +x "$stub"
  run env -u PCT_DRY_RUN bash -c '
    PCT_CURL="'"$stub"'"
    source "'"$SCRIPT"'"
    rc=0
    pct_orch_enrol https://dash.lan TOK host pct-agent alice 1000 || rc=$?
    echo "RC=${rc}"
  '
  # pct_orch_enrol signals the distinct already-enrolled code (PCT_ENROL_ALREADY_CODE=3),
  # not a hard failure (1), so the orchestrator can carry on to the self-test.
  [[ "$output" == *"already enrolled"* ]]
  [[ "$output" == *"RC=3"* ]]
}

# --- upgrade-in-place (--skip-enrol) ---------------------------------------

@test "with --skip-enrol, re-runs provision + baseline + self-test and skips enrol (no token needed)" {
  # No --enrolment-token and no --server-url: --skip-enrol must require neither.
  run env bash "$SCRIPT" --skip-enrol --supervised-user alice
  [ "$status" -eq 0 ]
  # The enrolment exchange and its dependents are skipped ...
  [[ "$output" == *"--skip-enrol"* ]]
  [[ "$output" != *"/api/clients/enrol"* ]]
  [[ "$output" != *"authorize dashboard ssh key"* ]]
  # ... but provision + baseline still run.
  [[ "$output" == *"Provision the pct-agent service account"* ]]
  [[ "$output" == *"Install + baseline-configure the upstream tools"* ]]
}

@test "PCT_SKIP_ENROL=1 is equivalent to --skip-enrol" {
  PCT_SKIP_ENROL=1 run env bash "$SCRIPT" --supervised-user alice
  [ "$status" -eq 0 ]
  [[ "$output" != *"/api/clients/enrol"* ]]
  [[ "$output" == *"Install + baseline-configure the upstream tools"* ]]
}

# The two dry-run tests above can't pin the validation relaxation: under dry-run
# pct_orch_main fills placeholders for a missing token/server-url *before* the
# --skip-enrol branch is reached, so a regression that re-imposed the token
# requirement for a real --skip-enrol run would still pass them. These exercise
# the REAL-run validation path (env -u PCT_DRY_RUN) and stub pct_install_client
# so the assertion is "validation passed" without doing privileged work.
@test "--skip-enrol relaxes the token + server-url requirement on a real run" {
  run env -u PCT_DRY_RUN bash -c '
    source "'"$SCRIPT"'"
    pct_install_client() { echo "VALIDATION_PASSED"; }
    pct_orch_main --skip-enrol --supervised-user alice
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALIDATION_PASSED"* ]]
  [[ "$output" != *"missing --enrolment-token"* ]]
  [[ "$output" != *"missing --server-url"* ]]
}

@test "PCT_SKIP_ENROL=1 relaxes the same requirements on a real run" {
  run env -u PCT_DRY_RUN PCT_SKIP_ENROL=1 bash -c '
    source "'"$SCRIPT"'"
    pct_install_client() { echo "VALIDATION_PASSED"; }
    pct_orch_main --supervised-user alice
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALIDATION_PASSED"* ]]
  [[ "$output" != *"missing --enrolment-token"* ]]
}

@test "without --skip-enrol a real run STILL requires the token (guard is real)" {
  # The negative control for the relaxation: same real-run path, no skip-enrol,
  # must abort on the missing token (proves the tests above pass because of the
  # relaxation, not because validation is toothless on this path).
  run env -u PCT_DRY_RUN bash -c '
    source "'"$SCRIPT"'"
    pct_install_client() { echo "VALIDATION_PASSED"; }
    pct_orch_main --server-url https://dash.lan --supervised-user alice
  '
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing --enrolment-token"* ]]
  [[ "$output" != *"VALIDATION_PASSED"* ]]
}

# --- dry-run guarantee -----------------------------------------------------

@test "a dry run reports that nothing was changed" {
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"(dry-run: nothing was changed)"* ]]
}

@test "a dry run writes nothing under the state dir" {
  ok_args
  [ "$status" -eq 0 ]
  [ ! -e "${PCT_STATE_DIR}/pct-client.env" ]
}

# --- server-hosted timekpr-next mirror plumbing (#394) ---------------------

@test "orchestrator auto-probes dashboard mirror and skips PPA when cached (#394)" {
  export PCT_TIMEKPR_USE_PPA=1
  export PCT_FAKE_MIRROR_MANIFEST='{"package":"timekpr-next","version":"0.5.5","filename":"timekpr-next_0.5.5_all.deb"}'
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[],"timekprMirror":{"mode":"managed","aptPath":"/apt/timekpr","package":"timekpr-next","version":"0.5.5","debFilename":"timekpr-next_0.5.5_all.deb"}}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://parentalcontrols.lan/apt/timekpr/manifest.json"* ]]
  [[ "$output" == *"https://parentalcontrols.lan/apt/timekpr/timekpr-next_0.5.5_all.deb"* ]]
  [[ "$output" != *"Adding Timekpr-nExT PPA"* ]]
  # Installed during baseline -> enrol advertisement must not install a second time.
  [ "$(printf '%s\n' "$output" | grep -c 'timekpr-next_0.5.5_all.deb --output\|--output .*/timekpr-next_0.5.5_all.deb')" -eq 1 ]
}

@test "orchestrator respects --timekpr-mirror-url=none opt-out" {
  ok_args --timekpr-mirror-url=none
  [ "$status" -eq 0 ]
  [[ "$output" != *"/apt/timekpr/manifest.json"* ]]
  [[ "$output" == *"Installing timekpr-next from the distribution repositories"* ]]
}

@test "orchestrator installs from enrol timekprMirror advertisement when baseline missed it" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[],"timekprMirror":{"mode":"managed","aptPath":"/custom/apt","package":"timekpr-next","version":"0.5.5","debFilename":"timekpr-next_0.5.5_all.deb"}}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://parentalcontrols.lan/custom/apt/timekpr-next_0.5.5_all.deb"* ]]
  [[ "$output" == *"apt-get install -y --no-install-recommends"*"/timekpr-next_0.5.5_all.deb"* ]]
}

@test "orchestrator rejects unsafe aptPath and handles external/disabled/bounded mirror JSON" {
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[],"timekprMirror":{"mode":"managed","aptPath":"/../etc","package":"timekpr-next","version":"0.5.5","debFilename":"timekpr-next_0.5.5_all.deb"}}'
  ok_args
  [ "$status" -ne 0 ]
  [[ "$output" == *"unsafe timekpr mirror aptPath"* ]]

  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[],"timekprMirror":{"mode":"managed","aptPath":"/apt/timekpr","package":"timekpr-next","version":null,"debFilename":"timekpr-next_0.5.5_all.deb"}}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"no cached package yet"* ]]

  # Outer/later fields after timekprMirror's closing brace must not match.
  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"timekprMirror":{"mode":"disabled"},"extra":{"mode":"managed","aptPath":"/evil","package":"timekpr-next","version":"0.5.5","debFilename":"timekpr-next_0.5.5_all.deb"}}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" != *"/evil/"* ]]

  export PCT_FAKE_ENROL_RESPONSE='{"clientId":7,"hostname":"h","sshUser":"pct-agent","bearerToken":"B","sshPublicKey":null,"supervisedUsers":[],"timekprMirror":{"mode":"external","url":"https://apt.lan/timekpr"}}'
  ok_args
  [ "$status" -eq 0 ]
  [[ "$output" == *"advertised external timekpr mirror (https://apt.lan/timekpr)"* ]]
}

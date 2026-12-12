#!/usr/bin/env bats
# Offline tests for client/agent/build-deb.sh (#106) using a stub Node tarball
# via PCT_NODE_TARBALL + PCT_NODE_SHA256.

make_stub_tarball() {
	local node_arch="$1" dest_dir="$2" out_tarball="$3"
	local root="${dest_dir}/node-v${NODE_VER}-linux-${node_arch}"
	mkdir -p "${root}/bin"
	printf '#!/bin/sh\necho stub-node\n' >"${root}/bin/node"
	chmod +x "${root}/bin/node"
	printf 'stub license\n' >"${root}/LICENSE"
	tar -C "$dest_dir" -cJf "$out_tarball" "node-v${NODE_VER}-linux-${node_arch}"
}

setup_file() {
	AGENT_DIR="$(cd "${BATS_TEST_DIRNAME}/../agent" && pwd)"
	export AGENT_DIR

	if [ ! -d "${AGENT_DIR}/node_modules" ]; then
		(cd "$AGENT_DIR" && npm ci --no-audit --no-fund) >/dev/null 2>&1
	fi

	WORKDIR="$(mktemp -d)"
	export WORKDIR

	NODE_VER="$(. "${AGENT_DIR}/NODE_VERSION" && printf '%s' "$NODE_VERSION")"
	export NODE_VER
	STUB_TARBALL="${WORKDIR}/node-stub.tar.xz"
	export STUB_TARBALL
	make_stub_tarball x64 "$WORKDIR" "$STUB_TARBALL"
	STUB_SHA="$(sha256sum "$STUB_TARBALL" | cut -d' ' -f1)"
	export STUB_SHA

	DEB="${WORKDIR}/pct-client_9.9.9_amd64.deb"
	export DEB
	(cd "$AGENT_DIR" &&
		PCT_NODE_TARBALL="$STUB_TARBALL" PCT_NODE_SHA256="$STUB_SHA" \
			./build-deb.sh --output "$DEB" --version 9.9.9) >/dev/null

	EXTRACT="${WORKDIR}/extract"
	export EXTRACT
	mkdir -p "$EXTRACT"
	dpkg-deb -x "$DEB" "$EXTRACT"

	CTRL="${WORKDIR}/control"
	export CTRL
	mkdir -p "$CTRL"
	dpkg-deb -e "$DEB" "$CTRL"
}

teardown_file() {
	[ -n "${WORKDIR:-}" ] && rm -rf "$WORKDIR"
}

# --- Build + control metadata ----------------------------------------------

@test "produces a .deb" {
	[ -f "$DEB" ]
}

@test "control declares package name, version, and architecture" {
	run dpkg-deb --field "$DEB" Package Version Architecture
	[ "$status" -eq 0 ]
	[[ "$output" == *"pct-client"* ]]
	[[ "$output" == *"9.9.9"* ]]
	[[ "$output" == *"amd64"* ]]
}

@test "control depends on systemd and recommends the desktop stack" {
	run dpkg-deb --field "$DEB" Depends
	[[ "$output" == *"systemd"* ]]
	run dpkg-deb --field "$DEB" Recommends
	[[ "$output" == *"libnotify-bin"* ]]
	[[ "$output" == *"libcanberra-gtk3-module"* ]]
}

# --- Payload layout ---------------------------------------------------------

@test "bundles both daemon entry points" {
	[ -f "${EXTRACT}/usr/lib/pct-client/dist/main.js" ]
	[ -f "${EXTRACT}/usr/lib/pct-client/dist/agent/main.js" ]
}

@test "bundles the Node runtime binary and its LICENSE" {
	[ -x "${EXTRACT}/usr/lib/pct-client/node/bin/node" ]
	[ -f "${EXTRACT}/usr/lib/pct-client/node/LICENSE" ]
}

@test "bundles the production dependencies (ws, zod)" {
	[ -d "${EXTRACT}/usr/lib/pct-client/node_modules/ws" ]
	[ -d "${EXTRACT}/usr/lib/pct-client/node_modules/zod" ]
}

@test "bundle package.json marks the tree as ESM" {
	run cat "${EXTRACT}/usr/lib/pct-client/package.json"
	[[ "$output" == *'"type": "module"'* ]]
	[[ "$output" == *'"version": "9.9.9"'* ]]
}

# --- systemd units ----------------------------------------------------------

@test "ships the bridge as a system unit wired to the bundled runtime" {
	local unit="${EXTRACT}/usr/lib/systemd/system/pct-client-bridge.service"
	[ -f "$unit" ]
	run cat "$unit"
	[[ "$output" == *"User=pct-agent"* ]]
	[[ "$output" == *"Environment=PCT_BRIDGE_AGENT_VERSION=9.9.9"* ]]
	[[ "$output" == *"EnvironmentFile=/etc/default/pct-client-bridge"* ]]
	[[ "$output" == *"ExecStart=/usr/lib/pct-client/node/bin/node /usr/lib/pct-client/dist/main.js"* ]]
	[[ "$output" == *"WantedBy=multi-user.target"* ]]
}

@test "ships the agent as a systemd --user unit with a uid-derived socket" {
	local unit="${EXTRACT}/usr/lib/systemd/user/pct-client-agent.service"
	[ -f "$unit" ]
	run cat "$unit"
	[[ "$output" == *"ExecStart=/usr/lib/pct-client/node/bin/node /usr/lib/pct-client/dist/agent/main.js"* ]]
	[[ "$output" == *"PCT_AGENT_SOCKET=/run/pct/%U.sock"* ]]
	[[ "$output" == *"WantedBy=default.target"* ]]
}

@test "ships a tmpfiles.d entry creating /run/pct for pct-agent" {
	local conf="${EXTRACT}/usr/lib/tmpfiles.d/pct-client.conf"
	[ -f "$conf" ]
	run cat "$conf"
	[[ "$output" == *"/run/pct"* ]]
	[[ "$output" == *"pct-agent pct-agent"* ]]
}

# --- Config / conffiles -----------------------------------------------------

@test "ships the bridge EnvironmentFile as a conffile" {
	[ -f "${EXTRACT}/etc/default/pct-client-bridge" ]
	run cat "${CTRL}/conffiles"
	[[ "$output" == *"/etc/default/pct-client-bridge"* ]]
}

# --- Maintainer scripts -----------------------------------------------------

@test "maintainer scripts are present, executable, and syntactically valid" {
	for script in postinst prerm postrm; do
		[ -x "${CTRL}/${script}" ]
		run sh -n "${CTRL}/${script}"
		[ "$status" -eq 0 ]
	done
}

@test "postinst creates pct-agent with an SSH-capable shell and home" {
	# Must match client/lib/provision-agent-user.sh: pct-agent is the SSH
	# principal the dashboard execs timekpra as, so it needs /bin/bash + a home.
	run cat "${CTRL}/postinst"
	[[ "$output" == *"useradd --system --create-home --shell /bin/bash pct-agent"* ]]
	[[ "$output" != *"nologin"* ]]
}

@test "postinst enables and (on upgrade) restarts the bridge via systemd" {
	run cat "${CTRL}/postinst"
	[[ "$output" == *"systemd-tmpfiles --create"* ]]
	[[ "$output" == *"systemctl daemon-reload"* ]]
	[[ "$output" == *"systemctl enable pct-client-bridge.service"* ]]
	[[ "$output" == *"systemctl try-restart pct-client-bridge.service"* ]]
}

@test "prerm stops and disables the bridge on removal" {
	run cat "${CTRL}/prerm"
	[[ "$output" == *"systemctl disable --now pct-client-bridge.service"* ]]
}

@test "postrm removes the config conffile on purge" {
	run cat "${CTRL}/postrm"
	[[ "$output" == *"purge"* ]]
	[[ "$output" == *"rm -f /etc/default/pct-client-bridge"* ]]
}

# --- Guard rails ------------------------------------------------------------

@test "rejects a Node tarball whose SHA-256 does not match" {
	run env PCT_NODE_TARBALL="$STUB_TARBALL" PCT_NODE_SHA256="deadbeef" \
		bash "${AGENT_DIR}/build-deb.sh" --output "${WORKDIR}/bad.deb" --version 0.0.1
	[ "$status" -ne 0 ]
	[[ "$output" == *"SHA-256 mismatch"* ]]
}

@test "rejects an unsupported architecture" {
	run bash "${AGENT_DIR}/build-deb.sh" --arch ppc64 --output "${WORKDIR}/bad.deb"
	[ "$status" -ne 0 ]
	[[ "$output" == *"unsupported --arch"* ]]
}

@test "rejects an invalid Debian version" {
	run bash "${AGENT_DIR}/build-deb.sh" --version '1.0/bad' --output "${WORKDIR}/bad.deb"
	[ "$status" -ne 0 ]
	[[ "$output" == *"invalid Debian version"* ]]
}

@test "--help prints usage and exits 0" {
	run bash "${AGENT_DIR}/build-deb.sh" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"build-deb.sh"* ]]
	[[ "$output" == *"--output"* ]]
}

@test "builds an arm64 package from the arm64 stub + SHA" {
	local arm_dir="${WORKDIR}/arm64"
	mkdir -p "$arm_dir"
	local tarball="${arm_dir}/node-arm64.tar.xz"
	make_stub_tarball arm64 "$arm_dir" "$tarball"
	local sha
	sha="$(sha256sum "$tarball" | cut -d' ' -f1)"
	local deb="${WORKDIR}/pct-client_9.9.9_arm64.deb"

	run env PCT_NODE_TARBALL="$tarball" PCT_NODE_SHA256="$sha" \
		bash "${AGENT_DIR}/build-deb.sh" --arch arm64 --version 9.9.9 --output "$deb"
	[ "$status" -eq 0 ]
	run dpkg-deb --field "$deb" Architecture
	[[ "$output" == *"arm64"* ]]
}

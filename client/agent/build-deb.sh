#!/usr/bin/env bash
# build-deb.sh — assemble the pct-client Debian package (#106) with a pinned,
# SHA-256-verified bundled Node.js runtime under /usr/lib/pct-client/node.
#
# Usage:
#   client/agent/build-deb.sh [--output PATH] [--version VER] [--arch ARCH]
#
#   --output PATH   Destination .deb (default: dist/pct-client_<ver>_<arch>.deb)
#   --version VER   Debian version (default: $PCT_DEB_VERSION, git describe, else 0.0.0+...)
#   --arch ARCH     amd64 (default) or arm64
#
# Env: PCT_NODE_TARBALL (offline tarball), PCT_NODE_SHA256 (hash override), PCT_DEB_VERSION.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODE_DOWNLOAD_BASE="${PCT_NODE_DOWNLOAD_BASE:-https://nodejs.org/dist}"

die() {
	echo "build-deb.sh: $*" >&2
	exit 1
}

usage() {
	sed -n '/^# Usage:/,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# --- Parse arguments --------------------------------------------------------
OUTPUT=""
VERSION="${PCT_DEB_VERSION:-}"
ARCH="amd64"

while [ $# -gt 0 ]; do
	case "$1" in
	--output)
		OUTPUT="${2:?--output needs a path}"
		shift 2
		;;
	--version)
		VERSION="${2:?--version needs a value}"
		shift 2
		;;
	--arch)
		ARCH="${2:?--arch needs a value}"
		shift 2
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		die "unknown argument: $1 (try --help)"
		;;
	esac
done

# --- Resolve architecture ---------------------------------------------------
case "$ARCH" in
amd64) NODE_ARCH="x64" ;;
arm64) NODE_ARCH="arm64" ;;
*) die "unsupported --arch: $ARCH (want amd64 or arm64)" ;;
esac

# --- Load the pinned Node runtime descriptor --------------------------------
[ -f "${SCRIPT_DIR}/NODE_VERSION" ] || die "missing ${SCRIPT_DIR}/NODE_VERSION"
# shellcheck source=/dev/null
. "${SCRIPT_DIR}/NODE_VERSION"
[ -n "${NODE_VERSION:-}" ] || die "NODE_VERSION not set in NODE_VERSION file"

if [ "$NODE_ARCH" = "x64" ]; then
	EXPECTED_SHA="${PCT_NODE_SHA256:-${SHA256_LINUX_X64:-}}"
else
	EXPECTED_SHA="${PCT_NODE_SHA256:-${SHA256_LINUX_ARM64:-}}"
fi
[ -n "$EXPECTED_SHA" ] || die "no expected SHA-256 for arch $ARCH"

# --- Resolve version --------------------------------------------------------
if [ -z "$VERSION" ]; then
	VERSION="$(git -C "$SCRIPT_DIR" describe --tags --always 2>/dev/null || true)"
	VERSION="${VERSION#v}"
fi
# Debian upstream versions must start with a digit and use [0-9A-Za-z.+:~-].
case "$VERSION" in
[0-9]*) : ;;
*) VERSION="0.0.0+${VERSION:-unknown}" ;;
esac
if [[ ! "$VERSION" =~ ^[0-9][0-9A-Za-z.+:~-]*$ ]]; then
	die "invalid Debian version: $VERSION"
fi

: "${OUTPUT:=${SCRIPT_DIR}/dist/pct-client_${VERSION}_${ARCH}.deb}"

echo "build-deb.sh: building pct-client ${VERSION} (${ARCH}) with Node ${NODE_VERSION}"

# --- Staging area -----------------------------------------------------------
STAGE="$(mktemp -d)"
WORK="$(mktemp -d)"
cleanup() { rm -rf -- "$STAGE" "$WORK"; }
trap cleanup EXIT

PKG_ROOT="${STAGE}/usr/lib/pct-client"
mkdir -p "$PKG_ROOT" \
	"${STAGE}/usr/lib/systemd/system" \
	"${STAGE}/usr/lib/systemd/user" \
	"${STAGE}/usr/lib/tmpfiles.d" \
	"${STAGE}/etc/default" \
	"${STAGE}/DEBIAN"

# --- Compile the TypeScript -------------------------------------------------
# Emit directly into the stage so prior .deb artifacts in dist/ are never copied.
echo "build-deb.sh: compiling TypeScript -> staged dist/"
(cd "$SCRIPT_DIR" && npm run --silent build -- --outDir "${PKG_ROOT}/dist")

# --- Stage production node_modules ------------------------------------------
# ws and zod are dependency-free, so copying the named production deps from the
# already-installed tree is correct and fully offline. If a future prod dep
# pulls transitive deps, switch this to `npm ci --omit=dev` into a staging dir.
echo "build-deb.sh: staging production node_modules"
mkdir -p "${PKG_ROOT}/node_modules"
PROD_DEPS="$(node -e 'const p=require(process.argv[1]);process.stdout.write(Object.keys(p.dependencies||{}).join("\n"))' "${SCRIPT_DIR}/package.json")"
while IFS= read -r dep; do
	[ -n "$dep" ] || continue
	src="${SCRIPT_DIR}/node_modules/${dep}"
	[ -d "$src" ] || die "production dependency '${dep}' not installed (run npm ci first)"
	cp -r "$src" "${PKG_ROOT}/node_modules/${dep}"
done <<EOF
$PROD_DEPS
EOF

# A minimal package.json so Node treats the bundle as ESM and resolves the
# bundled node_modules; the source uses "type": "module" + .js import specifiers.
cat >"${PKG_ROOT}/package.json" <<EOF
{
  "name": "pct-client",
  "version": "${VERSION}",
  "private": true,
  "type": "module"
}
EOF
printf '%s\n' "$VERSION" >"${PKG_ROOT}/VERSION"

# --- Bundle the Node runtime ------------------------------------------------
TARBALL_NAME="node-v${NODE_VERSION}-linux-${NODE_ARCH}.tar.xz"
if [ -n "${PCT_NODE_TARBALL:-}" ]; then
	TARBALL="$PCT_NODE_TARBALL"
	[ -f "$TARBALL" ] || die "PCT_NODE_TARBALL not found: $TARBALL"
	echo "build-deb.sh: using provided Node tarball: $TARBALL"
else
	TARBALL="${WORK}/${TARBALL_NAME}"
	echo "build-deb.sh: downloading ${TARBALL_NAME}"
	curl -fsSL --retry 3 -o "$TARBALL" -- "${NODE_DOWNLOAD_BASE}/v${NODE_VERSION}/${TARBALL_NAME}" ||
		die "failed to download ${TARBALL_NAME}"
fi

echo "build-deb.sh: verifying Node tarball SHA-256"
ACTUAL_SHA="$(sha256sum -- "$TARBALL" | cut -d' ' -f1)"
[ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] ||
	die "Node tarball SHA-256 mismatch: got ${ACTUAL_SHA}, expected ${EXPECTED_SHA}"

echo "build-deb.sh: extracting Node runtime"
tar -xJf "$TARBALL" -C "$WORK"
NODE_SRC="${WORK}/node-v${NODE_VERSION}-linux-${NODE_ARCH}"
[ -x "${NODE_SRC}/bin/node" ] || die "extracted tarball has no bin/node at ${NODE_SRC}"
mkdir -p "${PKG_ROOT}/node/bin"
cp "${NODE_SRC}/bin/node" "${PKG_ROOT}/node/bin/node"
if [ -f "${NODE_SRC}/LICENSE" ]; then
	cp "${NODE_SRC}/LICENSE" "${PKG_ROOT}/node/LICENSE"
fi

# --- Static package files ---------------------------------------------------
PKG="${SCRIPT_DIR}/packaging"
sed -e "s/@VERSION@/${VERSION}/" \
	"${PKG}/systemd/pct-client-bridge.service" >"${STAGE}/usr/lib/systemd/system/pct-client-bridge.service"
cp "${PKG}/systemd/pct-client-agent.service" "${STAGE}/usr/lib/systemd/user/"
cp "${PKG}/tmpfiles.d/pct-client.conf" "${STAGE}/usr/lib/tmpfiles.d/"
cp "${PKG}/default/pct-client-bridge" "${STAGE}/etc/default/pct-client-bridge"

# --- DEBIAN control + maintainer scripts ------------------------------------
sed -e "s/@VERSION@/${VERSION}/" -e "s/@ARCH@/${ARCH}/" \
	"${PKG}/debian/control.in" >"${STAGE}/DEBIAN/control"
cp "${PKG}/debian/conffiles" "${STAGE}/DEBIAN/conffiles"
for script in postinst prerm postrm; do
	cp "${PKG}/debian/${script}" "${STAGE}/DEBIAN/${script}"
	chmod 0755 "${STAGE}/DEBIAN/${script}"
done

# Deterministic file modes: dirs 0755, files 0644, then re-arm executables.
find "$STAGE" -path "${STAGE}/DEBIAN" -prune -o -type d -exec chmod 0755 {} +
find "$STAGE" -path "${STAGE}/DEBIAN" -prune -o -type f -exec chmod 0644 {} +
chmod 0755 "${PKG_ROOT}/node/bin/node"

# --- Build the .deb ---------------------------------------------------------
mkdir -p "$(dirname "$OUTPUT")"
dpkg-deb --build --root-owner-group "$STAGE" "$OUTPUT" >/dev/null
echo "build-deb.sh: wrote $OUTPUT"

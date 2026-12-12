# Plan — Issue #106: Package the client agent as a `.deb` bundling its own Node runtime

Phase 8b. Ships the `pct-client` Debian package installing `pct-client-bridge`
(system unit) and `pct-client-agent` (`systemd --user` unit) with a pinned,
bundled Node.js 22 runtime under `/usr/lib/pct-client/node`
([`docs/client-install.md`](../../docs/client-install.md) §5a,
[`docs/client-notifications.md`](../../docs/client-notifications.md)).

## Boundary posture

- **License**: Packages only this repo's MIT-licensed TypeScript, its MIT deps
  (`ws`, `zod`), and the official Node runtime on the client only. The dashboard
  Docker image's GPL-free invariant (`license-guard.yml`) is untouched.
- **Tamper resistance**: Standard systemd sandboxing (`NoNewPrivileges`,
  `PrivateTmp`, `ProtectHome`). No anti-tamper hooks, no `/etc`/`/usr` lockdown,
  and no privileged `sudoers` drop-ins ship here.

## Package layout

```
/usr/lib/pct-client/node/bin/node                    bundled Node 22 runtime (+ LICENSE)
/usr/lib/pct-client/dist/main.js                     pct-client-bridge entry
/usr/lib/pct-client/dist/agent/main.js               pct-client-agent entry
/usr/lib/pct-client/node_modules/{ws,zod}            production deps
/usr/lib/pct-client/{package.json,VERSION}           ESM marker + version string
/usr/lib/systemd/system/pct-client-bridge.service    system unit (User=pct-agent)
/usr/lib/systemd/user/pct-client-agent.service       user unit (socket /run/pct/%U.sock)
/usr/lib/tmpfiles.d/pct-client.conf                  creates /run/pct (0755 pct-agent)
/etc/default/pct-client-bridge                       EnvironmentFile conffile
```

## Build pipeline (`client/agent/build-deb.sh`)

Runs unprivileged (`dpkg-deb --build --root-owner-group`):

1. Validates `--arch` (`amd64` / `arm64`) and Debian `--version`.
2. Emits compiled JS directly into staged `dist/` via
   `npm run build -- --outDir <stage>/usr/lib/pct-client/dist`.
3. Stages production deps (`ws`, `zod`) from installed `node_modules/`.
4. Fetches (or accepts `PCT_NODE_TARBALL`) and SHA-256-verifies the Node tarball
   pinned in `client/agent/NODE_VERSION`.
5. Stamps `@VERSION@` into `DEBIAN/control` and `pct-client-bridge.service`
   (`PCT_BRIDGE_AGENT_VERSION`), and installs `conffiles` + `postinst`/`prerm`/`postrm`:
   - `control`: `Depends: systemd`, `Recommends: libnotify-bin, libcanberra-gtk3-module`.
   - `postinst`: creates `pct-agent` identically to `client/lib/provision-agent-user.sh`
     (`useradd --system --create-home --shell /bin/bash pct-agent`), runs
     `systemd-tmpfiles --create`, `systemctl daemon-reload`, `systemctl enable`,
     and `systemctl try-restart` (picks up upgrades without starting unconfigured installs).
   - `prerm`: `systemctl disable --now pct-client-bridge.service` on remove/deconfigure.
   - `postrm`: removes `/etc/default/pct-client-bridge` and reloads systemd on `purge`;
     leaves `pct-agent` and `/home/pct-agent` intact.

## Verification & docs

- `client/tests/build-deb.bats`: offline Bats suite using a stub Node tarball
  (`PCT_NODE_TARBALL` + `PCT_NODE_SHA256`), covering `amd64` + `arm64`, layout,
  units, maintainer scripts, SHA-256 mismatch, and invalid version/arch guards.
- `client/agent/README.md` & `docs/client-install.md` §5a updated.

## Deferred (tracked)

- **Installer fetch/install hook**: `#443` (wires `install-client.sh` once publish channel `#168` / `#167` is settled).
- **Publishing `.deb` in `release.yml`**: `#168`.
- **Narrow bridge `sudoers` drop-in**: Phase 8c (`#107` / `#108`, following `#345`).

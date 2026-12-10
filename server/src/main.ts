/**
 * Process entrypoint: build the Fastify app and bind it to a socket.
 *
 * The build (`server/Dockerfile`, #6) runs the compiled output as
 * `node dist/main.js`. Listening on 0.0.0.0 makes the dashboard reachable
 * from outside the container. The bind host/port stay constants for now;
 * 8000 is the documented default.
 *
 * This file is excluded from the coverage gate (vitest.config.ts): it is a
 * thin bootstrap whose only job is to validate settings, build the app,
 * install shutdown signal handlers, and listen.
 */
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

import type { FastifyInstance } from "fastify";

import { loadSettings, type Settings } from "./config.js";
import { ensureServerSshKeyPair } from "./setup/ssh-keys.js";
import { startAdGuardHealthPoll } from "./transport/adguard/index.js";
import { startTimekprMirrorRefresh } from "./transport/timekpr-mirror/index.js";
import { buildApp, type BuildAppOptions } from "./web/app.js";

const HOST = "0.0.0.0";
const PORT = 8000;

/** Options for {@link bootstrapApp}. */
export interface BootstrapAppOptions {
  /** Parsed settings; defaults to {@link loadSettings} reading `process.env`. */
  settings?: Settings;
  /** Additional options forwarded to {@link buildApp} (e.g. `loggerStream` or `db` in tests). */
  appOptions?: Omit<BuildAppOptions, "settings">;
}

interface BufferedKeyLogEntry {
  obj: unknown;
  msg: string | undefined;
}

/**
 * Run the pre-listen boot sequence: ensure the server's SSH key pair exists
 * before constructing the Fastify app so `buildAppServices()` loads the live
 * credentials on the very first boot of a fresh `/data` volume.
 *
 * Keygen failures (e.g. an unwritable data volume) are caught, buffered until
 * `app.log` exists, and logged at error level while the dashboard still starts
 * in keyless fallback mode rather than crashing.
 */
export function bootstrapApp(options: BootstrapAppOptions = {}): FastifyInstance {
  const settings = options.settings ?? loadSettings();

  // Generate the server's SSH key pair on first run if absent (#39, Phase-4
  // step) BEFORE `buildApp({ settings })` runs. `buildAppServices()` reads the
  // private key via `loadSshCredentials()` to wire the live SSH policy-push
  // transport (`verifier`, `prober`, `adjustTimeToday`, `pushPolicyNow`) and
  // the Phase-8 enforcement pipeline; running keygen after `buildApp` leaves
  // them permanently stuck on the keyless fallback until container restart.
  //
  // In-process at boot like the migrator (#49), so the image ships no
  // ssh-keygen binary. Log calls and any keygen failure (e.g. an unwritable
  // data volume) are buffered and flushed through `app.log` once Fastify's
  // pino logger exists, keeping all startup output structured and allowing the
  // dashboard to degrade gracefully instead of crashing
  // (docs/server-deployment.md → "First-run setup").
  const bufferedInfo: BufferedKeyLogEntry[] = [];
  let keygenError: unknown;
  let keygenFailed = false;
  try {
    ensureServerSshKeyPair({
      privateKeyPath: settings.sshPrivateKeyPath,
      publicKeyPath: settings.sshPublicKeyPath,
      log: {
        info: (obj, msg) => {
          bufferedInfo.push({ obj, msg });
        },
      },
    });
  } catch (err) {
    keygenFailed = true;
    keygenError = err;
  }

  const app = buildApp({ ...options.appOptions, settings });

  for (const entry of bufferedInfo) {
    if (entry.msg !== undefined) {
      app.log.info(entry.obj, entry.msg);
    } else {
      app.log.info(entry.obj);
    }
  }
  if (keygenFailed) {
    app.log.error(keygenError, "server SSH key bootstrap failed; continuing without a key");
  }

  return app;
}

async function main(): Promise<void> {
  // Fail fast on a bad environment before touching disk or binding a socket.
  // The parsed settings feed SSH keygen, the logger (#11), and transports.
  const settings = loadSettings();
  const app = bootstrapApp({ settings });

  // On `docker stop` (SIGTERM) or Ctrl-C (SIGINT), close the app so Fastify's
  // onClose hooks run — notably closing the policy-store handle the app owns
  // (#49), flushing the WAL cleanly rather than leaning on crash recovery.
  for (const signal of ["SIGTERM", "SIGINT"] as const) {
    process.once(signal, () => {
      void app.close().then(
        () => process.exit(0),
        (err: unknown) => {
          app.log.error(err);
          process.exit(1);
        },
      );
    });
  }

  try {
    await app.listen({ host: HOST, port: PORT });
  } catch (err) {
    app.log.error(err);
    process.exit(1);
  }

  // Bootstrap the first-run Ansible venv (#39, Phase-6 step) in the background,
  // after listen so a slow `pip install ansible-core` never delays the dashboard
  // becoming reachable. `bootstrap()` never throws — a network-less first run
  // records `unavailable` and the reason is surfaced at GET /api/system/ansible
  // (docs/server-deployment.md → "First-run setup") — so a bare `void` is safe.
  void app.ansibleVenv.bootstrap(app.log);

  // Bootstrap the managed AdGuard Home instance (#96, Phase-7 step) in the
  // background too, for the same reason — a first-run release download must not
  // delay startup. Present only when PCT_ADGUARD_MODE=managed; `bootstrap()`
  // never throws (a failed fetch records `failed`, surfaced at
  // GET /api/system/adguard-managed), so a bare `void` is safe. It is stopped
  // on shutdown by the onClose hook in buildApp.
  if (app.adguardManaged !== null) {
    void app.adguardManaged.bootstrap(app.log);
    // Poll the supervised instance's health on a cadence (#283) so a crash/
    // restart surfaces at GET /api/dns. Wired here (not in buildApp) so building
    // the app starts no timer; buildApp's onClose hook stops it on shutdown.
    app.adguardHealthPoll = startAdGuardHealthPoll({ service: app.adguard, log: app.log });
  }

  // Start the Phase-8 enforcement loop (#327): the telemetry pull → #88 usage
  // rollup → per-activity enforcement sweep, on the telemetry cadence. Wired
  // here (not in buildApp) so building the app starts no timer; buildApp's
  // onClose hook stops it. `null` only when SSH key bootstrap failed (nothing
  // to reach), so the `?.` keeps a degraded keyless boot a no-op.
  app.enforcementPipeline?.start();

  // Start the Phase-11 scheduled retention purge (#137) on its cron cadence.
  // Wired here (not in buildApp) so building the app starts no timer; buildApp's
  // onClose teardown stops it. Always present — a purge needs no SSH.
  app.retentionPurge.start();

  // Start the managed-mode timekpr-next mirror refresh scheduler (#392, epic
  // #389) after listen — a first refresh must not delay the dashboard becoming
  // reachable, and the whole point is to keep the fetch off every client's
  // install/enrol critical path. Only in `managed` mode: `external` points
  // clients at a repo the homelab already hosts and `disabled` does nothing.
  // The scheduler's tick never throws (a failed fetch is logged + backed off),
  // and buildApp's onClose hook stops it on shutdown. We kick one tick now to
  // warm the cache immediately.
  const mirror = settings.timekprMirror;
  if (mirror.mode === "managed") {
    app.timekprMirrorRefresh = startTimekprMirrorRefresh({
      config: {
        dataDir: mirror.dataDir,
        package: mirror.package,
        ...(mirror.version !== undefined ? { version: mirror.version } : {}),
      },
      pattern: mirror.refreshCron,
      log: app.log,
    });
    void app.timekprMirrorRefresh.tick();
  }
}

// Guard entrypoint execution so tests can import `bootstrapApp` without
// binding a socket or installing process signal handlers.
if (
  process.argv[1] !== undefined &&
  import.meta.url === pathToFileURL(resolve(process.argv[1])).href
) {
  void main();
}

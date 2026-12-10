import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("$service-worker", () => ({
  build: ["/_app/immutable/entry/app.abc123.js"],
  files: ["/app.webmanifest"],
  prerendered: ["/app", "/admin"],
  version: "test-v1",
}));

type SwEventListener = (event: unknown) => void;

interface FakeFetchEvent {
  request: Request;
  respondWith: ReturnType<typeof vi.fn>;
}

function makeCacheStore(initial: Record<string, Response> = {}) {
  const entries = new Map<string, Response>(Object.entries(initial));
  return {
    addAll: vi.fn(async (paths: string[]) => {
      for (const path of paths) {
        if (!entries.has(path)) {
          entries.set(path, new Response(`precached:${path}`, { status: 200 }));
        }
      }
    }),
    match: vi.fn(async (key: string) => entries.get(key)),
    put: vi.fn(async (key: string, response: Response) => {
      entries.set(key, response);
    }),
    entries,
  };
}

function makeFetchEvent(url: string, options: { method?: string; mode?: RequestMode } = {}): FakeFetchEvent {
  const { mode, method = "GET" } = options;
  const request = new Request(url, { method });
  // Fetch spec forbids passing `mode: "navigate"` to the Request constructor;
  // override the property when simulating a browser navigation request.
  if (mode !== undefined) {
    Object.defineProperty(request, "mode", { value: mode });
  }
  return {
    request,
    respondWith: vi.fn(),
  };
}

describe("service-worker", () => {
  const listeners = new Map<string, SwEventListener>();
  let cacheStore: ReturnType<typeof makeCacheStore>;
  let fetchMock: ReturnType<typeof vi.fn>;
  let claimMock: ReturnType<typeof vi.fn>;
  let deleteCacheMock: ReturnType<typeof vi.fn>;

  beforeEach(async () => {
    vi.resetModules();
    listeners.clear();
    cacheStore = makeCacheStore({
      "/app": new Response("<html>cached app</html>", { status: 200 }),
      "/_app/immutable/entry/app.abc123.js": new Response("cached-js", { status: 200 }),
    });
    fetchMock = vi.fn();
    claimMock = vi.fn(async () => {});
    deleteCacheMock = vi.fn(async () => true);

    vi.stubGlobal("self", {
      location: { origin: "https://parent.local" },
      addEventListener: (type: string, cb: SwEventListener) => {
        listeners.set(type, cb);
      },
      skipWaiting: vi.fn(async () => {}),
      clients: { claim: claimMock },
    });
    vi.stubGlobal("caches", {
      open: vi.fn(async () => cacheStore),
      keys: vi.fn(async () => ["pct-app-shell-old", "pct-app-shell-test-v1"]),
      delete: deleteCacheMock,
    });
    vi.stubGlobal("fetch", fetchMock);

    await import("../src/service-worker.js");
  });

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("precaches build, files, and /app shell (excluding /admin) on install", async () => {
    const install = listeners.get("install")!;
    let pending: Promise<unknown> | undefined;
    install({
      waitUntil: (promise: Promise<unknown>) => {
        pending = promise;
      },
    });
    await pending;

    expect(cacheStore.addAll).toHaveBeenCalledWith([
      "/_app/immutable/entry/app.abc123.js",
      "/app.webmanifest",
      "/app",
    ]);
  });

  it("prunes stale caches and claims clients on activate", async () => {
    const activate = listeners.get("activate")!;
    let pending: Promise<unknown> | undefined;
    activate({
      waitUntil: (promise: Promise<unknown>) => {
        pending = promise;
      },
    });
    await pending;

    expect(deleteCacheMock).toHaveBeenCalledTimes(1);
    expect(deleteCacheMock).toHaveBeenCalledWith("pct-app-shell-old");
    expect(claimMock).toHaveBeenCalledOnce();
  });

  it("serves /app navigation network-first when online", async () => {
    const networkResponse = new Response("<html>fresh app</html>", { status: 200 });
    fetchMock.mockResolvedValue(networkResponse);

    const event = makeFetchEvent("https://parent.local/app", { mode: "navigate" });
    listeners.get("fetch")!(event);

    expect(event.respondWith).toHaveBeenCalledOnce();
    const response = await event.respondWith.mock.calls[0]![0];
    expect(fetchMock).toHaveBeenCalledWith(event.request);
    expect(await response.text()).toBe("<html>fresh app</html>");
  });

  it.each(["https://parent.local/app", "https://parent.local/app/settings"])(
    "falls back to precached /app shell when %s navigation is offline",
    async (url) => {
      fetchMock.mockRejectedValue(new TypeError("NetworkError"));

      const event = makeFetchEvent(url, { mode: "navigate" });
      listeners.get("fetch")!(event);

      expect(event.respondWith).toHaveBeenCalledOnce();
      const response = await event.respondWith.mock.calls[0]![0];
      expect(cacheStore.match).toHaveBeenCalledWith("/app");
      expect(await response.text()).toBe("<html>cached app</html>");
    },
  );

  it("passes /admin and /api/* requests through without SW interception", () => {
    for (const url of [
      "https://parent.local/admin",
      "https://parent.local/api/app/status",
    ]) {
      const event = makeFetchEvent(url, { mode: "navigate" });
      listeners.get("fetch")!(event);

      expect(event.respondWith).not.toHaveBeenCalled();
    }
    expect(cacheStore.match).not.toHaveBeenCalled();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("serves hashed static assets in PRECACHE_PATHS cache-first", async () => {
    const event = makeFetchEvent("https://parent.local/_app/immutable/entry/app.abc123.js");
    listeners.get("fetch")!(event);

    expect(event.respondWith).toHaveBeenCalledOnce();
    const response = await event.respondWith.mock.calls[0]![0];
    expect(cacheStore.match).toHaveBeenCalledWith("/_app/immutable/entry/app.abc123.js");
    expect(fetchMock).not.toHaveBeenCalled();
    expect(await response.text()).toBe("cached-js");
  });
});

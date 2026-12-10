import { afterEach, describe, expect, it, vi } from "vitest";

import {
  USER_PIN_PATTERN,
  clearUserPin,
  getUserPinStatus,
  setUserPin,
} from "../../src/lib/api/user-pins.js";

function jsonResponse(status: number, body: unknown): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    text: async () => (body === undefined ? "" : JSON.stringify(body)),
  } as unknown as Response;
}

afterEach(() => {
  vi.restoreAllMocks();
});

describe("user-pins API", () => {
  it("getUserPinStatus GETs /api/users/:userId/pin", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValue(jsonResponse(200, { pinSet: true }));

    const result = await getUserPinStatus(7);

    expect(result).toEqual({ pinSet: true });
    expect(fetchMock.mock.calls[0]![0]).toBe("/api/users/7/pin");
    expect((fetchMock.mock.calls[0]![1] as RequestInit).method).toBe("GET");
  });

  it("setUserPin PUTs { pin } to /api/users/:userId/pin", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValue(jsonResponse(200, { pinSet: true }));

    const result = await setUserPin(7, { pin: "1234" });

    expect(result).toEqual({ pinSet: true });
    const [url, init] = fetchMock.mock.calls[0]!;
    expect(url).toBe("/api/users/7/pin");
    expect((init as RequestInit).method).toBe("PUT");
    expect((init as RequestInit).body).toBe(JSON.stringify({ pin: "1234" }));
  });

  it("clearUserPin DELETEs /api/users/:userId/pin", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValue(jsonResponse(200, { pinSet: false }));

    const result = await clearUserPin(7);

    expect(result).toEqual({ pinSet: false });
    const [url, init] = fetchMock.mock.calls[0]!;
    expect(url).toBe("/api/users/7/pin");
    expect((init as RequestInit).method).toBe("DELETE");
  });

  it("USER_PIN_PATTERN accepts 4 to 10 digits and rejects invalid PINs", () => {
    expect(USER_PIN_PATTERN.test("1234")).toBe(true);
    expect(USER_PIN_PATTERN.test("0123456789")).toBe(true);
    expect(USER_PIN_PATTERN.test("123")).toBe(false);
    expect(USER_PIN_PATTERN.test("12345678901")).toBe(false);
    expect(USER_PIN_PATTERN.test("12ab")).toBe(false);
    expect(USER_PIN_PATTERN.test(" 1234 ")).toBe(false);
  });
});

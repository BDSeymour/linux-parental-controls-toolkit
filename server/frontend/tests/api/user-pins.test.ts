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
  it.each([
    {
      name: "getUserPinStatus GETs /api/users/:userId/pin",
      call: () => getUserPinStatus(7),
      method: "GET",
      body: undefined,
      response: { pinSet: true },
    },
    {
      name: "setUserPin PUTs { pin } to /api/users/:userId/pin",
      call: () => setUserPin(7, { pin: "1234" }),
      method: "PUT",
      body: JSON.stringify({ pin: "1234" }),
      response: { pinSet: true },
    },
    {
      name: "clearUserPin DELETEs /api/users/:userId/pin",
      call: () => clearUserPin(7),
      method: "DELETE",
      body: undefined,
      response: { pinSet: false },
    },
  ])("$name", async ({ call, method, body, response }) => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValue(jsonResponse(200, response));

    await expect(call()).resolves.toEqual(response);
    const [url, init] = fetchMock.mock.calls[0]!;
    expect(url).toBe("/api/users/7/pin");
    expect((init as RequestInit).method).toBe(method);
    expect((init as RequestInit).body).toBe(body);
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

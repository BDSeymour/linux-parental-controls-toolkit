/**
 * Focused component tests for `UsersView` user ID display and admin PIN
 * management (#112).
 */
import { fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { ApiError } from "../../src/lib/api/client.js";
import type {
  SetUserPinRequest,
  UserPinStatusResponse,
  UserResponse,
} from "../../src/lib/api/contract.js";
import { resetResources } from "../../src/lib/data/resources.svelte.js";

const listUsers = vi.fn<() => Promise<UserResponse[]>>();
const getUserPinStatus = vi.fn<(userId: number) => Promise<UserPinStatusResponse>>();
const setUserPin =
  vi.fn<(userId: number, input: SetUserPinRequest) => Promise<UserPinStatusResponse>>();
const clearUserPin = vi.fn<(userId: number) => Promise<UserPinStatusResponse>>();

vi.mock("$lib/api/users", () => ({
  listUsers: () => listUsers(),
  createUser: vi.fn(),
  updateUser: vi.fn(),
  deleteUser: vi.fn(),
}));

vi.mock("$lib/api/user-groups", () => ({
  listUserGroups: () => Promise.resolve([]),
  createUserGroup: vi.fn(),
  updateUserGroup: vi.fn(),
  deleteUserGroup: vi.fn(),
  listGroupMembers: vi.fn(),
  addUserToGroup: vi.fn(),
  removeUserFromGroup: vi.fn(),
}));

vi.mock("$lib/api/user-pins", () => ({
  USER_PIN_PATTERN: /^\d{4,10}$/,
  getUserPinStatus: (userId: number) => getUserPinStatus(userId),
  setUserPin: (userId: number, input: SetUserPinRequest) => setUserPin(userId, input),
  clearUserPin: (userId: number) => clearUserPin(userId),
}));

const { default: UsersView } = await import("../../src/lib/views/UsersView.svelte");

function user(overrides: Partial<UserResponse> = {}): UserResponse {
  return {
    id: 1,
    displayName: "Alice",
    tz: "Europe/London",
    createdAt: "2026-01-01T00:00:00.000Z",
    ...overrides,
  } as UserResponse;
}

beforeEach(() => {
  resetResources();
  listUsers.mockReset();
  getUserPinStatus.mockReset();
  setUserPin.mockReset();
  clearUserPin.mockReset();
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe("UsersView user ID & PIN controls", () => {
  it("displays each user's numeric id alongside their name and PIN status", async () => {
    listUsers.mockResolvedValue([
      user({ id: 7, displayName: "Alice" }),
      user({ id: 12, displayName: "Bob" }),
    ]);
    getUserPinStatus.mockImplementation(async (id) => ({ pinSet: id === 12 }));

    render(UsersView);

    const aliceRow = (await screen.findByText("Alice")).closest("tr")!;
    const bobRow = screen.getByText("Bob").closest("tr")!;

    expect(within(aliceRow).getByText("7")).toBeInTheDocument();
    expect(await within(aliceRow).findByRole("button", { name: "Set PIN" })).toBeInTheDocument();
    expect(within(aliceRow).getByText("Not set")).toBeInTheDocument();

    expect(within(bobRow).getByText("12")).toBeInTheDocument();
    expect(await within(bobRow).findByRole("button", { name: "Change PIN" })).toBeInTheDocument();
    expect(within(bobRow).getByRole("button", { name: "Clear PIN" })).toBeInTheDocument();
    expect(within(bobRow).getByText("Set")).toBeInTheDocument();
  });

  it("validates PIN format client-side and saves a valid PIN", async () => {
    listUsers.mockResolvedValue([user({ id: 7, displayName: "Alice" })]);
    getUserPinStatus.mockResolvedValue({ pinSet: false });
    setUserPin.mockResolvedValue({ pinSet: true });

    render(UsersView);
    const setBtn = await screen.findByRole("button", { name: "Set PIN" });
    await fireEvent.click(setBtn);

    const pinInput = screen.getByLabelText("PIN for Alice");
    await fireEvent.input(pinInput, { target: { value: "12a" } });
    await fireEvent.submit(pinInput.closest("form")!);

    expect(await screen.findByRole("alert")).toHaveTextContent("PIN must be 4 to 10 digits.");
    expect(setUserPin).not.toHaveBeenCalled();

    await fireEvent.input(pinInput, { target: { value: "2468" } });
    await fireEvent.submit(pinInput.closest("form")!);

    await waitFor(() => expect(setUserPin).toHaveBeenCalledWith(7, { pin: "2468" }));
    expect(await screen.findByText("Set")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Change PIN" })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Clear PIN" })).toBeInTheDocument();
  });

  it("clears an existing PIN and updates the row back to Not set", async () => {
    listUsers.mockResolvedValue([user({ id: 7, displayName: "Alice" })]);
    getUserPinStatus.mockResolvedValue({ pinSet: true });
    clearUserPin.mockResolvedValue({ pinSet: false });

    render(UsersView);
    const clearBtn = await screen.findByRole("button", { name: "Clear PIN" });
    await fireEvent.click(clearBtn);

    await waitFor(() => expect(clearUserPin).toHaveBeenCalledWith(7));
    expect(await screen.findByText("Not set")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Set PIN" })).toBeInTheDocument();
  });

  it("surfaces API errors from PIN mutations inline", async () => {
    listUsers.mockResolvedValue([user({ id: 7, displayName: "Alice" })]);
    getUserPinStatus.mockResolvedValue({ pinSet: true });
    clearUserPin.mockRejectedValue(new ApiError(500, "internal", "Unable to clear PIN."));

    render(UsersView);
    const clearBtn = await screen.findByRole("button", { name: "Clear PIN" });
    await fireEvent.click(clearBtn);

    expect(await screen.findByRole("alert")).toHaveTextContent("Unable to clear PIN.");
    expect(screen.getByText("Set")).toBeInTheDocument();
  });
});

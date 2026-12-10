/**
 * Admin per-user PIN management calls (#112).
 *
 * Wraps the `/api/users/:userId/pin` endpoints (admin-guarded server-side):
 * read whether a PIN is configured, set/replace a 4–10 digit PIN, or clear it.
 * The plaintext PIN is never returned by the API — only `{ pinSet: boolean }`.
 *
 * License boundary: none — JSON API only.
 */
import { apiFetch } from "./client.js";
import type { SetUserPinRequest, UserPinStatusResponse } from "./contract.js";

/** Matches the server `setUserPinSchema` rule: 4 to 10 ASCII digits. */
export const USER_PIN_PATTERN = /^\d{4,10}$/;

/** Check whether a supervised user currently has a PIN configured. */
export function getUserPinStatus(userId: number): Promise<UserPinStatusResponse> {
  return apiFetch<UserPinStatusResponse>(`/users/${userId}/pin`);
}

/** Set or replace a supervised user's PIN; resolves to `{ pinSet: true }`. */
export function setUserPin(
  userId: number,
  input: SetUserPinRequest,
): Promise<UserPinStatusResponse> {
  return apiFetch<UserPinStatusResponse>(`/users/${userId}/pin`, { method: "PUT", body: input });
}

/** Clear a supervised user's PIN; resolves to `{ pinSet: false }`. */
export function clearUserPin(userId: number): Promise<UserPinStatusResponse> {
  return apiFetch<UserPinStatusResponse>(`/users/${userId}/pin`, { method: "DELETE" });
}

<!--
  Users editor (#53): the first full CRUD surface, the pattern the deferred
  editors repeat. Loads `/api/users` on mount (browser only — the page is
  prerendered to a static shell), displays each user's numeric `User #`, and
  supports create, inline edit, delete, and per-user `/app` PIN management
  (#112). All calls go through the typed `$lib/api/users` and
  `$lib/api/user-pins` wrappers; errors are surfaced inline rather than thrown
  away.

  UI consolidation: the User Groups editor used to be its own top-level nav
  section. It is closely related (groups bundle the users managed here), so it
  now lives below the users CRUD as a second section of this view. It is still
  the self-contained `UserGroupsView` component — unchanged and independently
  testable — just composed in here rather than reached via its own nav entry.
-->
<script lang="ts">
  import { onMount } from "svelte";
  import { ApiError } from "$lib/api/client.js";
  import type { UserResponse } from "$lib/api/contract.js";
  import { createUser, deleteUser, updateUser } from "$lib/api/users.js";
  import {
    USER_PIN_PATTERN,
    clearUserPin,
    getUserPinStatus,
    setUserPin,
  } from "$lib/api/user-pins.js";
  import { usersResource } from "$lib/data/resources.svelte.js";
  import UserGroupsView from "./UserGroupsView.svelte";

  // The user list is a shared resource (so the composed UserGroupsView reads the
  // same copy rather than re-fetching). This view owns the list, so it shows the
  // resource's load error; `error` below is for this view's own mutations.
  let error = $state<string | null>(null);
  // Surface a mutation error if there is one, otherwise the shared load error.
  let displayError = $derived(error ?? usersResource.error);

  // Create form.
  let newName = $state("");
  let newTz = $state("");
  let creating = $state(false);

  // Inline edit.
  let editingId = $state<number | null>(null);
  let editName = $state("");
  let editTz = $state("");
  let saving = $state(false);

  // Per-user /app PIN status & inline editor (#112).
  type PinState =
    | { status: "loading" }
    | { status: "ready"; pinSet: boolean }
    | { status: "error" };
  let pinStates = $state<Record<number, PinState>>({});
  const fetchedPinIds = new Set<number>();
  let pinEditingId = $state<number | null>(null);
  let pinDraft = $state("");
  let pinValidationError = $state<string | null>(null);
  let pinPendingIds = $state<Record<number, boolean>>({});

  onMount(() => usersResource.load());

  $effect(() => {
    const users = usersResource.items;
    const currentIds = new Set(users.map((u) => u.id));
    for (const id of fetchedPinIds) {
      if (!currentIds.has(id)) {
        fetchedPinIds.delete(id);
        delete pinStates[id];
      }
    }
    for (const user of users) {
      if (!fetchedPinIds.has(user.id)) {
        fetchedPinIds.add(user.id);
        void loadPinStatus(user.id);
      }
    }
  });

  async function loadPinStatus(userId: number): Promise<void> {
    pinStates[userId] = { status: "loading" };
    try {
      const res = await getUserPinStatus(userId);
      if (fetchedPinIds.has(userId)) {
        pinStates[userId] = { status: "ready", pinSet: res.pinSet };
      }
    } catch {
      if (fetchedPinIds.has(userId)) {
        pinStates[userId] = { status: "error" };
      }
    }
  }

  async function handleCreate(event: SubmitEvent): Promise<void> {
    event.preventDefault();
    creating = true;
    error = null;
    try {
      const tz = newTz.trim();
      const created = await createUser({
        displayName: newName.trim(),
        ...(tz === "" ? {} : { tz }),
      });
      usersResource.set([...usersResource.items, created]);
      newName = "";
      newTz = "";
    } catch (err) {
      error = messageOf(err);
    } finally {
      creating = false;
    }
  }

  function startEdit(user: UserResponse): void {
    editingId = user.id;
    editName = user.displayName;
    editTz = user.tz ?? "";
    error = null;
  }

  function cancelEdit(): void {
    editingId = null;
  }

  async function saveEdit(id: number): Promise<void> {
    saving = true;
    error = null;
    try {
      const tz = editTz.trim();
      const updated = await updateUser(id, { displayName: editName, tz: tz === "" ? null : tz });
      usersResource.set(usersResource.items.map((u) => (u.id === id ? updated : u)));
      editingId = null;
    } catch (err) {
      error = messageOf(err);
    } finally {
      saving = false;
    }
  }

  async function handleDelete(user: UserResponse): Promise<void> {
    if (!confirm(`Delete user "${user.displayName}"? This cannot be undone.`)) {
      return;
    }
    error = null;
    try {
      await deleteUser(user.id);
      if (pinEditingId === user.id) {
        cancelPinEdit();
      }
      delete pinPendingIds[user.id];
      usersResource.set(usersResource.items.filter((u) => u.id !== user.id));
    } catch (err) {
      error = messageOf(err);
    }
  }

  function startPinEdit(userId: number): void {
    pinEditingId = userId;
    pinDraft = "";
    pinValidationError = null;
    error = null;
  }

  function cancelPinEdit(): void {
    pinEditingId = null;
    pinDraft = "";
    pinValidationError = null;
  }

  async function handleSavePin(event: SubmitEvent, userId: number): Promise<void> {
    event.preventDefault();
    if (!USER_PIN_PATTERN.test(pinDraft)) {
      pinValidationError = "PIN must be 4 to 10 digits.";
      return;
    }
    pinValidationError = null;
    pinPendingIds[userId] = true;
    error = null;
    try {
      const res = await setUserPin(userId, { pin: pinDraft });
      pinStates[userId] = { status: "ready", pinSet: res.pinSet };
      pinEditingId = null;
      pinDraft = "";
    } catch (err) {
      error = messageOf(err);
    } finally {
      delete pinPendingIds[userId];
    }
  }

  async function handleClearPin(userId: number): Promise<void> {
    pinPendingIds[userId] = true;
    error = null;
    try {
      const res = await clearUserPin(userId);
      pinStates[userId] = { status: "ready", pinSet: res.pinSet };
      if (pinEditingId === userId) {
        cancelPinEdit();
      }
    } catch (err) {
      error = messageOf(err);
    } finally {
      delete pinPendingIds[userId];
    }
  }

  /** Render any thrown value as a UI-safe message. */
  function messageOf(err: unknown): string {
    if (err instanceof ApiError) {
      return err.message;
    }
    return err instanceof Error ? err.message : "Something went wrong";
  }

  /** Format an ISO-8601 UTC timestamp as a short local date. */
  function formatDate(iso: string): string {
    const date = new Date(iso);
    return Number.isNaN(date.getTime()) ? iso : date.toLocaleDateString();
  }
</script>

<section>
  <header class="head">
    <h1>Users</h1>
    <p class="hint">Supervised user accounts. Time and content limits attach to these.</p>
  </header>

  {#if displayError}
    <p class="error" role="alert">{displayError}</p>
  {/if}

  <form class="create" onsubmit={handleCreate}>
    <input
      type="text"
      placeholder="Display name"
      bind:value={newName}
      disabled={creating}
      required
      aria-label="New user display name"
    />
    <input
      type="text"
      placeholder="Timezone (optional, e.g. Europe/London)"
      bind:value={newTz}
      disabled={creating}
      aria-label="New user timezone"
    />
    <button type="submit" disabled={creating || newName.trim() === ""}>
      {creating ? "Adding…" : "Add user"}
    </button>
  </form>

  {#if usersResource.loading}
    <p class="muted">Loading users…</p>
  {:else if usersResource.items.length === 0}
    <p class="muted">No users yet. Add one above.</p>
  {:else}
    <table>
      <thead>
        <tr>
          <th title="User number used to sign in at /app">User #</th>
          <th>Display name</th>
          <th>Timezone</th>
          <th>PIN</th>
          <th>Created</th>
          <th class="actions-col">Actions</th>
        </tr>
      </thead>
      <tbody>
        {#each usersResource.items as user (user.id)}
          {@const pinState = pinStates[user.id]}
          {@const pinPending = Boolean(pinPendingIds[user.id])}
          <tr>
            <td class="muted num">{user.id}</td>
            {#if editingId === user.id}
              <td><input bind:value={editName} aria-label="Edit display name" /></td>
              <td>
                <input
                  bind:value={editTz}
                  placeholder="(server default)"
                  aria-label="Edit timezone"
                />
              </td>
            {:else}
              <td>{user.displayName}</td>
              <td class="muted">{user.tz ?? "—"}</td>
            {/if}
            <td class="pin-cell">
              {#if pinEditingId === user.id}
                <form class="pin-form" onsubmit={(e) => handleSavePin(e, user.id)} novalidate>
                  <input
                    type="password"
                    inputmode="numeric"
                    pattern={"\\d{4,10}"}
                    minlength="4"
                    maxlength="10"
                    placeholder="4–10 digits"
                    bind:value={pinDraft}
                    disabled={pinPending}
                    aria-label="PIN for {user.displayName}"
                    autocomplete="new-password"
                  />
                  <button type="submit" disabled={pinPending}>
                    {pinPending ? "Saving…" : "Save PIN"}
                  </button>
                  <button
                    type="button"
                    class="ghost"
                    onclick={cancelPinEdit}
                    disabled={pinPending}
                  >
                    Cancel
                  </button>
                </form>
                {#if pinValidationError}
                  <p class="pin-error" role="alert">{pinValidationError}</p>
                {/if}
              {:else}
                <div class="pin-row">
                  {#if !pinState || pinState.status === "loading"}
                    <span class="muted">Checking…</span>
                  {:else if pinState.status === "error"}
                    <span class="muted">Unavailable</span>
                  {:else if pinState.pinSet}
                    <span class="pin-badge set">Set</span>
                    <button
                      type="button"
                      class="ghost"
                      onclick={() => startPinEdit(user.id)}
                      disabled={pinPending}
                    >
                      Change PIN
                    </button>
                    <button
                      type="button"
                      class="ghost"
                      onclick={() => handleClearPin(user.id)}
                      disabled={pinPending}
                    >
                      {pinPending ? "Clearing…" : "Clear PIN"}
                    </button>
                  {:else}
                    <span class="pin-badge">Not set</span>
                    <button
                      type="button"
                      class="ghost"
                      onclick={() => startPinEdit(user.id)}
                      disabled={pinPending}
                    >
                      Set PIN
                    </button>
                  {/if}
                </div>
              {/if}
            </td>
            <td class="muted">{formatDate(user.createdAt)}</td>
            {#if editingId === user.id}
              <td class="actions">
                <button onclick={() => saveEdit(user.id)} disabled={saving || editName.trim() === ""}>
                  {saving ? "Saving…" : "Save"}
                </button>
                <button class="ghost" onclick={cancelEdit} disabled={saving}>Cancel</button>
              </td>
            {:else}
              <td class="actions">
                <button class="ghost" onclick={() => startEdit(user)}>Edit</button>
                <button class="danger" onclick={() => handleDelete(user)}>Delete</button>
              </td>
            {/if}
          </tr>
        {/each}
      </tbody>
    </table>
  {/if}
</section>

<div class="subview">
  <UserGroupsView />
</div>

<style>
  h1 {
    margin: 0;
    font-size: 1.3rem;
  }
  .subview {
    margin-top: 2.5rem;
    padding-top: 1.75rem;
    border-top: 1px solid #e5e7eb;
  }
  .hint {
    margin: 0.25rem 0 1rem;
    color: #6b7280;
    font-size: 0.9rem;
  }
  .create {
    display: flex;
    gap: 0.5rem;
    margin-bottom: 1.25rem;
    flex-wrap: wrap;
  }
  .create input {
    flex: 1 1 12rem;
    padding: 0.5rem 0.6rem;
    border: 1px solid #d1d5db;
    border-radius: 0.4rem;
  }
  table {
    width: 100%;
    border-collapse: collapse;
    background: #fff;
    border-radius: 0.5rem;
    overflow: hidden;
    box-shadow: 0 1px 2px rgb(0 0 0 / 0.06);
  }
  th,
  td {
    text-align: left;
    padding: 0.6rem 0.75rem;
    border-bottom: 1px solid #f3f4f6;
    font-size: 0.9rem;
  }
  th {
    background: #f9fafb;
    font-weight: 600;
    color: #374151;
  }
  td input {
    width: 100%;
    padding: 0.35rem 0.5rem;
    border: 1px solid #d1d5db;
    border-radius: 0.3rem;
  }
  .actions {
    display: flex;
    gap: 0.4rem;
  }
  .actions-col {
    width: 1%;
    white-space: nowrap;
  }
  button {
    padding: 0.4rem 0.7rem;
    border: none;
    border-radius: 0.4rem;
    background: #2563eb;
    color: #fff;
    cursor: pointer;
    font-size: 0.85rem;
  }
  button:disabled {
    opacity: 0.6;
    cursor: not-allowed;
  }
  button.ghost {
    background: #e5e7eb;
    color: #374151;
  }
  button.danger {
    background: #dc2626;
  }
  .muted {
    color: #6b7280;
  }
  .num {
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .pin-row,
  .pin-form {
    display: flex;
    align-items: center;
    gap: 0.4rem;
    flex-wrap: wrap;
  }
  .pin-form input {
    width: 8rem;
  }
  .pin-badge {
    font-size: 0.8rem;
    color: #6b7280;
  }
  .pin-badge.set {
    color: #047857;
    font-weight: 600;
  }
  .pin-error {
    margin: 0.25rem 0 0;
    color: #b91c1c;
    font-size: 0.8rem;
  }
  .error {
    margin: 0 0 1rem;
    padding: 0.5rem 0.6rem;
    border-radius: 0.4rem;
    background: #fef2f2;
    color: #b91c1c;
    font-size: 0.85rem;
  }
</style>

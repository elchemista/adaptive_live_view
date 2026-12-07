import { randomUUID } from "node:crypto";
import { expect, test } from "@playwright/test";
import {
  canonicalState,
  demo,
  demoURL,
  openDemo,
  operations,
  parseFrame,
  saveProfile,
  sendMessage,
  syncRequests,
  watchLiveSocket
} from "./demo.js";
import { receivedMode } from "./profile_workload.js";

test("validates locally and keeps native LiveComponent events working", async ({ page }) => {
  const frames = watchLiveSocket(page);
  const ui = await openDemo(page);
  await ui.setCapacity("normal");
  const start = frames.length;

  await ui.profileInput.fill("Valid");
  await ui.profileInput.fill("");
  await expect(ui.profileError).not.toBeEmpty();
  await ui.profileInput.fill("Valid");
  await expect(ui.profileError).toBeEmpty();
  expect(frames.slice(start).filter(({ direction, event }) =>
    direction === "sent" && event === "event"
  )).toHaveLength(0);

  await ui.setCapacity("degraded");
  await expect(ui.pings).toHaveText("0");
  await ui.ping.click();
  await expect(ui.pings).toHaveText("1");
  await ui.setCapacity("normal");
});

test("journals offline, then reloads and reconciles in recovery", async ({ browser, page, context }) => {
  const run = randomUUID().slice(0, 8);
  const latestProfile = `Latest ${run}`;
  const messages = [`First ${run}`, `Second ${run}`];
  const frames = watchLiveSocket(page);
  const ui = await openDemo(page);
  await ui.setCapacity("degraded");
  const otherContext = await browser.newContext({ baseURL: demoURL });

  try {
    const observer = await otherContext.newPage();
    const other = await openDemo(observer, "/baseline");
    const start = frames.length;

    await context.setOffline(true);
    await expect(ui.mode).toHaveAttribute("data-mode", "offline");
    expect(await page.evaluate(async () => {
      try {
        await fetch(location.href, { cache: "no-store" });
        return "network available";
      } catch {
        return "network unavailable";
      }
    })).toBe("network unavailable");

    await saveProfile(ui, `First ${run}`);
    await expect(ui.pending).toHaveText("1");
    await saveProfile(ui, latestProfile);
    await expect(ui.pending).toHaveText("1");
    for (const pressed of ["true", "false", "true"]) {
      await ui.like.click();
      await expect(ui.like).toHaveAttribute("aria-pressed", pressed);
    }
    for (const message of messages) await sendMessage(ui, message);
    await expect(ui.status).toHaveAttribute("data-status", "saved");
    await expect(ui.pending).toHaveText("4");
    expect(syncRequests(frames.slice(start))).toHaveLength(0);
    for (const message of messages) await expect(other.message(message)).toHaveCount(0);

    await context.setOffline(false);
    const restored = await openDemo(page);
    await expect(restored.mode).toHaveAttribute("data-mode", "degraded");
    await expect(restored.profile).toHaveText(latestProfile);
    await expect(restored.like).toHaveAttribute("aria-pressed", "true");
    for (const message of messages) await expect(restored.message(message)).toHaveCount(1);
    await expect(restored.pending).toHaveText("4");
    expect(await canonicalState(page)).toMatchObject({ profile: "Guest", liked: false });

    const unrelated = `Remote ${run}`;
    await sendMessage(other, unrelated);
    await expect(restored.message(unrelated)).toHaveCount(0);
    for (const message of messages) await expect(restored.message(message)).toHaveCount(1);
    await expect(restored.profile).toHaveText(latestProfile);

    const beforeRecovery = Number(await other.version.textContent());
    const recovery = frames.length;
    await restored.setCapacity("recovery");
    await expect(restored.pending).toHaveText("0");
    await expect(restored.status).toHaveAttribute("data-status", "confirmed");
    await expect.poll(() => canonicalState(page)).toMatchObject({
      version: beforeRecovery + 4,
      profile: latestProfile,
      liked: true
    });
    for (const message of messages) {
      await expect(other.message(message)).toHaveCount(1);
    }
    await expect(restored.message(unrelated)).toHaveCount(1);

    const sent = frames.slice(recovery);
    const unique = new Map(operations(sent).map((operation) => [operation.op_id, operation]));
    expect(Array.from(unique.values(), ({ payload }) => payload.value)).toEqual([
      latestProfile,
      true,
      ...messages
    ]);
    expect(syncRequests(sent).every(({ body }) => body.value.operations.length <= 2)).toBe(true);
    await restored.setCapacity("normal");
  } finally {
    await context.setOffline(false);
    await otherContext.close();
  }
});

test("broadcasts pressure and recovery to already connected clients", async ({ browser, page }) => {
  const secondContext = await browser.newContext({ baseURL: demoURL });
  const secondPage = await secondContext.newPage();
  const firstWire = watchLiveSocket(page);
  const secondWire = watchLiveSocket(secondPage);
  const first = await openDemo(page);
  const second = await openDemo(secondPage);
  const firstLoad = await page.evaluate(() => performance.timeOrigin);
  const secondLoad = await secondPage.evaluate(() => performance.timeOrigin);
  const run = randomUUID().slice(0, 8);

  try {
    await page.locator("#pressure-low").click();
    await expect(first.mode).toHaveAttribute("data-mode", "normal");
    await expect(second.mode).toHaveAttribute("data-mode", "normal");
    const firstOffset = firstWire.length;
    const secondOffset = secondWire.length;
    await page.locator("#pressure-high").click();
    await expect(first.mode).toHaveAttribute("data-mode", "degraded");
    await expect(second.mode).toHaveAttribute("data-mode", "degraded");
    expect(receivedMode(firstWire.slice(firstOffset), "degraded")).toBe(true);
    expect(receivedMode(secondWire.slice(secondOffset), "degraded")).toBe(true);

    await Promise.all([saveProfile(first, `First ${run}`), saveProfile(second, `Second ${run}`)]);
    await expect(first.pending).toHaveText("1");
    await expect(second.pending).toHaveText("1");
    expect(syncRequests(firstWire.slice(firstOffset))).toHaveLength(0);
    expect(syncRequests(secondWire.slice(secondOffset))).toHaveLength(0);

    await page.locator("#pressure-low").click();
    await expect(first.pending).toHaveText("0");
    await expect(second.pending).toHaveText("0");
    await expect(first.mode).toHaveAttribute("data-mode", "normal");
    await expect(second.mode).toHaveAttribute("data-mode", "normal");
    expect(receivedMode(firstWire.slice(firstOffset), "recovery")).toBe(true);
    expect(receivedMode(secondWire.slice(secondOffset), "recovery")).toBe(true);
    expect(await page.evaluate(() => performance.timeOrigin)).toBe(firstLoad);
    expect(await secondPage.evaluate(() => performance.timeOrigin)).toBe(secondLoad);
    expect(await canonicalState(page)).toMatchObject({ profile: `First ${run}` });
    expect(await canonicalState(secondPage)).toMatchObject({ profile: `Second ${run}` });
  } finally {
    await page.locator("#pressure-low").click();
    await secondContext.close();
  }
});

test("shares the journal between tabs and isolates a new demo identity", async ({ page, context }) => {
  const run = randomUUID().slice(0, 8);
  const ui = await openDemo(page);
  await ui.setCapacity("degraded");

  const secondPage = await context.newPage();
  const second = await openDemo(secondPage);
  await expect(second.mode).toHaveAttribute("data-mode", "degraded");
  const name = `Shared ${run}`;
  await saveProfile(ui, name);
  await expect(second.profile).toHaveText(name);
  await expect(second.pending).toHaveText("1");
  await page.close();

  await second.setCapacity("recovery");
  await expect(second.pending).toHaveText("0");
  await expect.poll(() => canonicalState(secondPage)).toMatchObject({ profile: name });
  await second.setCapacity("degraded");

  await saveProfile(second, `Private ${run}`);
  await expect(second.pending).toHaveText("1");
  await second.rotateSession.click();
  const newIdentity = demo(secondPage);
  await expect(newIdentity.profile).toHaveText("Guest");
  await expect(newIdentity.pending).toHaveText("0");
  await newIdentity.setCapacity("normal");
  expect(await canonicalState(secondPage)).toMatchObject({ profile: "Guest" });
});

test("keeps local feedback available when sync stalls on a connected socket", async ({ page }) => {
  let blocked = 0;
  let stalled = true;

  await page.routeWebSocket(/\/live\/websocket(?:\?|$)/, (socket) => {
    const server = socket.connectToServer();
    socket.onMessage((wire) => {
      const [, , , event, body] = parseFrame(wire) || [];
      if (stalled && event === "event" && body.event === "adaptive:sync") {
        blocked += 1;
        return;
      }
      server.send(wire);
    });
  });

  const ui = await openDemo(page);
  await ui.setCapacity("normal");
  const name = `Stalled ${randomUUID().slice(0, 8)}`;
  await saveProfile(ui, name);
  await expect.poll(() => blocked).toBeGreaterThan(0);
  await expect(ui.pending).toHaveText("1");
  expect(await canonicalState(page)).toMatchObject({ profile: "Guest" });

  await page.waitForFunction(() => document.getElementById("adaptive-mode").dataset.mode === "degraded");
  await expect(page.locator("[data-phx-main].phx-connected")).toBeAttached();
  await expect(ui.profile).toHaveText(name);
  await ui.ping.click();
  await expect(ui.pings).toHaveText("1");

  stalled = false;
  await expect(ui.pending).toHaveText("0");
  await expect.poll(() => canonicalState(page)).toMatchObject({ profile: name });
});

test("retries a committed operation with the same ID when the ACK is lost", async ({ page }) => {
  const message = `Lost ACK ${randomUUID().slice(0, 8)}`;
  const sentIDs = [];
  const lostIDs = [];

  await page.routeWebSocket(/\/live\/websocket(?:\?|$)/, (socket) => {
    const server = socket.connectToServer();
    const refs = new Map();

    socket.onMessage((wire) => {
      const [, ref, , event, body] = parseFrame(wire) || [];
      if (event === "event" && body.event === "adaptive:sync") {
        const operation = body.value.operations.find(({ payload }) => payload.value === message);
        if (operation) {
          refs.set(ref, operation.op_id);
          sentIDs.push(operation.op_id);
        }
      }
      server.send(wire);
    });

    server.onMessage((wire) => {
      const [, ref, , event, body] = parseFrame(wire) || [];
      const id = refs.get(ref);
      if (id && event === "phx_reply" && lostIDs.length === 0) {
        const results = body.response.diff?.r?.results;
        if (results?.some(({ op_id, status }) => op_id === id && status === "committed")) {
          lostIDs.push(id);
          void socket.close({ code: 1012, reason: "Test dropped committed ACK" });
          return;
        }
      }
      socket.send(wire);
    });
  });

  const ui = await openDemo(page);
  await ui.setCapacity("normal");
  const before = (await canonicalState(page)).version;
  await sendMessage(ui, message);

  await expect.poll(() => lostIDs.length).toBe(1);
  await expect.poll(() => sentIDs.length).toBeGreaterThanOrEqual(2);
  expect(new Set(sentIDs)).toEqual(new Set(lostIDs));
  await expect(ui.pending).toHaveText("0");
  await expect(ui.message(message)).toHaveCount(1);
  await expect.poll(async () => (await canonicalState(page)).version).toBe(before + 1);
});

test("does not claim persistence when IndexedDB rejects a write", async ({ page }) => {
  const ui = await openDemo(page);
  await ui.setCapacity("degraded");
  await page.evaluate(() => {
    const failWrite = () => { throw new DOMException("Test quota failure", "QuotaExceededError"); };
    IDBObjectStore.prototype.add = failWrite;
    IDBObjectStore.prototype.put = failWrite;
  });

  await ui.profileInput.fill("Storage unavailable");
  await ui.profileSave.click();
  await expect(ui.status).toHaveAttribute("data-status", "error");
  await expect(ui.pending).toHaveText("0");
  await expect(ui.profile).toHaveText("Guest");
  await ui.setCapacity("normal");
});

test("rolls back a rejected message and restores its draft", async ({ page }) => {
  const ui = await openDemo(page);
  await ui.setCapacity("degraded");
  const message = `Rejected ${randomUUID().slice(0, 8)}`;
  await page.locator("#message-form").evaluate((form) => {
    form.dataset.adaptiveTarget = "unknown-room";
  });
  await sendMessage(ui, message);
  await expect(ui.pending).toHaveText("1");
  await ui.setCapacity("recovery");
  await expect(ui.pending).toHaveText("0");
  await expect(ui.status).toHaveAttribute("data-status", "error");
  await expect(ui.status).toHaveAttribute("data-reason", "invalid_target_or_payload");
  await expect(ui.status).toHaveText("This room does not accept messages.");
  await expect(ui.message(message)).toHaveCount(0);
  await expect(ui.messageInput).toHaveValue(message);
  await ui.setCapacity("normal");
});

test("exposes reasons as codes and renders the configured labels", async ({ page }) => {
  const ui = await openDemo(page);
  await ui.setCapacity("normal");
  const region = page.locator('[phx-hook="AdaptiveLiveView"]');
  await expect(region).toHaveAttribute("data-mode", "normal");
  await expect(region).toHaveAttribute("data-storage", "indexeddb");
  await expect(ui.mode).toHaveText("Online");

  await ui.profileInput.fill("x".repeat(61));
  await expect(ui.profileError).toHaveAttribute("data-reason", "too_long");
  await expect(ui.profileError).toHaveText("Use at most 60 characters.");
  await ui.profileInput.fill("");
  await expect(ui.profileError).toHaveAttribute("data-reason", "required");
  await ui.profileInput.fill("Valid");
  await expect(ui.profileError).not.toHaveAttribute("data-reason");
  await expect(ui.profileError).toBeEmpty();

  await ui.setCapacity("degraded");
  await expect(ui.mode).toHaveText("Limited");
  await ui.setCapacity("normal");
});

test("keeps deferred actions working in memory when IndexedDB is unavailable", async ({ page }) => {
  await page.addInitScript(() => {
    IDBFactory.prototype.open = () => {
      throw new DOMException("Test: storage disabled", "SecurityError");
    };
  });
  const ui = await openDemo(page);
  await ui.setCapacity("degraded");
  const region = page.locator('[phx-hook="AdaptiveLiveView"]');
  const name = `Memory ${randomUUID().slice(0, 8)}`;

  await saveProfile(ui, name);
  await expect(region).toHaveAttribute("data-storage", "memory");
  await expect(ui.pending).toHaveText("1");
  await expect(ui.status).toHaveAttribute("data-status", "saved");
  await expect(ui.status).toHaveText("Saved in this tab");

  await ui.setCapacity("recovery");
  await expect(ui.pending).toHaveText("0");
  await expect.poll(() => canonicalState(page)).toMatchObject({ profile: name });
  await ui.setCapacity("normal");
});

test("LiveView keeps patching the page while pending values stay on screen", async ({ page }) => {
  const ui = await openDemo(page);
  await ui.setCapacity("degraded");
  const name = `Pending ${randomUUID().slice(0, 8)}`;
  await saveProfile(ui, name);
  await expect(ui.pending).toHaveText("1");

  // A parent re-render: LiveView diffs the whole view, including the profile.
  await page.locator("#pressure-high").click();
  await expect(page.locator("#server-pressure")).toHaveText("95%");
  await expect(ui.profile).toHaveText(name);
  const pings = Number(await ui.pings.textContent());
  await ui.ping.click();
  await expect(ui.pings).toHaveText(String(pings + 1));
  await expect(ui.profile).toHaveText(name);
  await expect(ui.pending).toHaveText("1");
  await expect(ui.mode).toHaveAttribute("data-mode", "degraded");
  await expect(ui.profileSave).toBeEnabled();
  await expect(page.locator('[phx-hook="AdaptiveLiveView"]')).toHaveAttribute("data-adaptive-ready", "true");

  await page.locator("#pressure-low").click();
  await ui.setCapacity("recovery");
  await expect(ui.pending).toHaveText("0");
  await expect.poll(() => canonicalState(page)).toMatchObject({ profile: name });
  await ui.setCapacity("normal");
});

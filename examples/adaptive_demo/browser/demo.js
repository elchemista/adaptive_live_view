import { expect } from "@playwright/test";

export const demoURL = process.env.ADAPTIVE_DEMO_URL || "http://localhost:4000";

export function demo(page) {
  const element = (id) => page.locator(`#${id}`);

  return {
    profileInput: element("profile-input"),
    profileSave: element("profile-save"),
    profile: element("profile-value"),
    profileError: element("profile-error"),
    like: element("like-button"),
    messageInput: element("message-input"),
    sendMessage: element("message-send"),
    message: (value) => element("message-list").locator("li").filter({ hasText: value }),
    mode: element("adaptive-mode"),
    pending: element("adaptive-pending"),
    status: element("adaptive-status"),
    ping: element("server-ping"),
    pings: element("server-pings"),
    version: element("canonical-version"),
    rotateSession: element("new-demo-session"),
    async setCapacity(mode) {
      await element(`capacity-${mode}`).click();
      await expect(this.mode).toHaveAttribute("data-mode", mode);
    }
  };
}

export async function openDemo(page, route = "/") {
  await page.goto(route);
  await expect(page.locator("[data-phx-main].phx-connected")).toBeAttached();
  if (route === "/") {
    await expect(page.locator('[phx-hook="AdaptiveLiveView"]'))
      .toHaveAttribute("data-adaptive-ready", "true");
  }
  return demo(page);
}

export function canonicalState(page) {
  return page.locator("[phx-hook=AdaptiveLiveView]").evaluate((element) =>
    element.adaptiveState ?? JSON.parse(element.dataset.adaptiveState)
  );
}

export async function saveProfile(ui, name) {
  await ui.profileInput.fill(name);
  await ui.profileSave.click();
  await expect(ui.profile).toHaveText(name);
}

export async function sendMessage(ui, value) {
  await ui.messageInput.fill(value);
  await ui.sendMessage.click();
  await expect(ui.message(value)).toHaveCount(1);
}

export function parseFrame(payload) {
  if (typeof payload !== "string") return null;

  try {
    const frame = JSON.parse(payload);
    return Array.isArray(frame) && frame.length === 5 ? frame : null;
  } catch {
    return null;
  }
}

export function watchLiveSocket(page) {
  const frames = [];

  page.on("websocket", (socket) => {
    if (!new URL(socket.url()).pathname.endsWith("/live/websocket")) return;
    socket.on("framesent", ({ payload }) => frames.push(record("sent", payload)));
    socket.on("framereceived", ({ payload }) => frames.push(record("received", payload)));
  });

  return frames;
}

function record(direction, payload) {
  const [, ref, topic, event, body] = parseFrame(payload) || [];
  return { direction, ref, topic, event, body, bytes: Buffer.byteLength(payload) };
}

export function syncRequests(frames) {
  return frames.filter(({ direction, event, body }) =>
    direction === "sent" && event === "event" && body.event === "adaptive:sync"
  );
}

export function operations(frames) {
  return syncRequests(frames).flatMap(({ body }) => body.value.operations);
}

import { randomUUID } from "node:crypto";
import { performance } from "node:perf_hooks";
import { expect, test } from "@playwright/test";
import { demoURL, openDemo, operations, syncRequests, watchLiveSocket } from "./demo.js";

const saves = Number(process.env.ADAPTIVE_BENCHMARK_SAVES || 24);

test("compares native submits with degraded submits and recovery", async ({ page, browser }) => {
  expect(Number.isInteger(saves) && saves >= 2 && saves <= 100).toBe(true);

  const baselineFrames = watchLiveSocket(page);
  const baseline = await openDemo(page, "/baseline");
  const adaptiveContext = await browser.newContext({ baseURL: demoURL });
  const adaptivePage = await adaptiveContext.newPage();
  const adaptiveFrames = watchLiveSocket(adaptivePage);
  const adaptive = await openDemo(adaptivePage);
  const controlContext = await browser.newContext({ baseURL: demoURL });
  const controls = await openDemo(await controlContext.newPage());

  try {
    const run = randomUUID().slice(0, 8);
    const values = Array.from({ length: saves }, (_, index) =>
      `Profile ${run} ${String(index + 1).padStart(3, "0")}`
    );
    await controls.setCapacity("normal");
    const baselineVersion = Number(await baseline.version.textContent());
    const baselineStart = baselineFrames.length;
    const baselineTiming = await submitProfiles(page, values);
    await expect(baseline.version).toHaveText(String(baselineVersion + saves));
    const baselineWorkload = baselineFrames.slice(baselineStart);
    await expect(adaptive.version).toHaveText(String(baselineVersion + saves));

    await controls.setCapacity("degraded");
    await expect(adaptive.mode).toHaveAttribute("data-mode", "degraded");
    const adaptiveVersion = Number(await adaptive.version.textContent());
    const adaptiveStart = adaptiveFrames.length;
    const adaptiveTiming = await submitProfiles(adaptivePage, values);
    await expect(adaptive.pending).toHaveText("1");
    const degradedEnd = adaptiveFrames.length;
    const degradedWorkload = adaptiveFrames.slice(adaptiveStart, degradedEnd);
    expect(syncRequests(degradedWorkload)).toHaveLength(0);
    await expect(adaptive.version).toHaveText(String(adaptiveVersion));

    const recoveryStart = performance.now();
    await controls.setCapacity("recovery");
    await expect(adaptive.pending).toHaveText("0");
    await expect(adaptive.version).toHaveText(String(adaptiveVersion + 1));
    const recoveryTime = performance.now() - recoveryStart;
    const recoveryWorkload = adaptiveFrames.slice(degradedEnd);
    const committed = operations(recoveryWorkload);
    expect(committed.map(({ payload }) => payload.value)).toEqual([values.at(-1)]);

    const total = [...degradedWorkload, ...recoveryWorkload];
    console.log(JSON.stringify({
      chromium: browser.version(),
      saves,
      baseline: {
        ...summarize(baselineWorkload),
        domainMutations: saves,
        feedbackMs: percentiles(baselineTiming)
      },
      degraded: {
        ...summarize(degradedWorkload),
        domainMutations: 0,
        feedbackMs: percentiles(adaptiveTiming)
      },
      recovery: {
        ...summarize(recoveryWorkload),
        domainMutations: committed.length,
        drainMs: rounded(recoveryTime)
      },
      adaptiveTotal: { ...summarize(total), domainMutations: committed.length }
    }, null, 2));
  } finally {
    await controls.setCapacity("normal");
    await adaptiveContext.close();
    await controlContext.close();
  }
});

async function submitProfiles(page, values) {
  return page.evaluate(async (names) => {
    const input = document.getElementById("profile-input");
    const button = document.getElementById("profile-save");
    const timings = [];

    for (const name of names) {
      input.value = name;
      input.dispatchEvent(new Event("input", { bubbles: true }));

      const elapsed = await new Promise((resolve, reject) => {
        const displayed = document.getElementById("profile-value");
        const start = performance.now();
        const timeout = setTimeout(() => {
          observer.disconnect();
          reject(new Error(`Profile update timed out for ${name}`));
        }, 5000);
        const observer = new MutationObserver(() => {
          if (displayed.textContent.trim() !== name) return;
          observer.disconnect();
          clearTimeout(timeout);
          resolve(performance.now() - start);
        });

        observer.observe(displayed, { childList: true, characterData: true, subtree: true });
        button.click();
      });

      timings.push(elapsed);
    }

    return timings;
  }, values);
}

function summarize(frames) {
  const sent = frames.filter(({ direction }) => direction === "sent");
  const received = frames.filter(({ direction }) => direction === "received");
  return {
    sentFrames: sent.length,
    receivedFrames: received.length,
    sentPayloadBytes: sent.reduce((sum, { bytes }) => sum + bytes, 0),
    receivedPayloadBytes: received.reduce((sum, { bytes }) => sum + bytes, 0),
    eventPushes: sent.filter(({ event }) => event === "event").length,
    domDiffFrames: received.filter(containsDOMDiff).length
  };
}

function containsDOMDiff({ event, body }) {
  const diff = event === "diff" ? body : body?.response?.diff;
  return diff && Object.keys(diff).some((key) => key === "s" || key === "c" || /^\d+$/.test(key));
}

function percentiles(samples) {
  const sorted = [...samples].sort((a, b) => a - b);
  const percentile = (fraction) => rounded(sorted[Math.ceil(sorted.length * fraction) - 1]);
  return { p50: percentile(0.5), p95: percentile(0.95), p99: percentile(0.99) };
}

function rounded(value) {
  return Number(value.toFixed(2));
}

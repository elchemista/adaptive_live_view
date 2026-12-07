import { randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { expect, test } from "@playwright/test";
import { demoURL, openDemo, saveProfile, syncRequests, watchLiveSocket } from "./demo.js";
import { receivedMode } from "./profile_workload.js";

const metricsURL = process.env.ADAPTIVE_BENCH_METRICS_URL || "http://127.0.0.1:4122";
const count = Number(process.env.ADAPTIVE_SCHEDULER_USERS || 2);

if (!Number.isInteger(count) || count < 2 || count > 20) {
  throw new Error("ADAPTIVE_SCHEDULER_USERS deve essere un intero fra 2 e 20");
}

test("sustained BEAM scheduler utilization switches already connected clients", async ({
  browser, page
}, testInfo) => {
  const contexts = await Promise.all(Array.from({ length: count - 1 }, () =>
    browser.newContext({ baseURL: demoURL })));
  const pages = [page, ...await Promise.all(contexts.map((context) => context.newPage()))];
  const frames = pages.map(watchLiveSocket);
  let phaseStarted = false;

  try {
    const subjects = await Promise.all(pages.map((target) => openDemo(target)));
    await Promise.all(subjects.map(({ mode }) => expect(mode).toHaveAttribute("data-mode", "normal")));
    const before = await Promise.all(pages.map((target) => target.evaluate(() => performance.timeOrigin)));
    const offsets = frames.map((wire) => wire.length);

    await request("/phase/start", "POST");
    phaseStarted = true;
    const start = performance.now();
    await request("/pressure/start?workers=32&duration_ms=6500", "POST");
    await Promise.all(subjects.map(({ mode }) => expect(mode).toHaveAttribute("data-mode", "degraded")));
    const allDegradedMs = performance.now() - start;
    expect(frames.every((wire, index) => receivedMode(wire.slice(offsets[index]), "degraded"))).toBe(true);

    const diagnostic = await request("/diagnostics");
    const observed = diagnostic.measurements.scheduler_utilization;
    expect(diagnostic.manual).toBe(false);
    expect(diagnostic.reported_pressure).toEqual({});
    expect(observed.high).toBe(0.9);
    expect(observed.value).toBeGreaterThanOrEqual(observed.high);

    const names = pages.map(() => `Scheduler ${randomUUID().slice(0, 8)}`);
    await Promise.all(subjects.map((ui, index) => saveProfile(ui, names[index])));
    await Promise.all(subjects.map(({ pending }) => expect(pending).toHaveText("1")));
    expect(frames.every((wire, index) => syncRequests(wire.slice(offsets[index])).length === 0)).toBe(true);

    const stressed = await request("/phase/finish", "POST");
    phaseStarted = false;
    await request("/pressure/stop", "POST");
    await Promise.all(subjects.map(async ({ pending, mode }) => {
      await expect(pending).toHaveText("0");
      await expect(mode).toHaveAttribute("data-mode", "normal");
    }));
    expect(frames.every((wire, index) => receivedMode(wire.slice(offsets[index]), "recovery"))).toBe(true);
    const after = await Promise.all(pages.map((target) => target.evaluate(() => performance.timeOrigin)));
    expect(after).toEqual(before);

    const report = { clients: count, allDegradedMs, observed, stressed, recovered: true };
    await writeFile(testInfo.outputPath("scheduler-summary.json"), JSON.stringify(report, null, 2));
    console.log(JSON.stringify({
      clients: count,
      allDegradedMs: Math.round(allDegradedMs),
      sampledSchedulerPct: observed.value * 100,
      phaseCpuMs: stressed.cpu_ms,
      phaseAverageSchedulerPct: stressed.scheduler_utilization_percent,
      recovered: true
    }));
  } finally {
    if (phaseStarted) await request("/phase/finish", "POST").catch(() => {});
    await request("/pressure/stop", "POST").catch(() => {});
    await Promise.all(contexts.map((context) => context.close()));
  }
});

async function request(path, method = "GET") {
  const response = await fetch(new URL(path, metricsURL), {
    method,
    signal: AbortSignal.timeout(10_000)
  });
  if (!response.ok) throw new Error(`${method} ${path}: ${response.status} ${await response.text()}`);
  return response.json();
}

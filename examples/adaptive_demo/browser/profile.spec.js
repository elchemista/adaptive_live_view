import { randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { cpus } from "node:os";
import { expect, test } from "@playwright/test";
import {
  connectProfiler,
  localStorageMetrics,
  percentiles,
  round,
  sampleClient,
  scriptFootprint,
  startupMetrics,
  summarizeClients
} from "./client_profile.js";
import { demoURL, openDemo, operations, watchLiveSocket } from "./demo.js";
import { receivedMode, submitWorkload, summarizeFrames } from "./profile_workload.js";

const userCount = setting("ADAPTIVE_PROFILE_USERS", 4, 2, 20);
const saveCount = setting("ADAPTIVE_PROFILE_SAVES", 24, 1, 100);
const messageCount = setting("ADAPTIVE_PROFILE_MESSAGES", 0, 0, 12);
const backgroundCount = setting("ADAPTIVE_PROFILE_BACKGROUND", 8, 1, 40);
const rounds = setting("ADAPTIVE_PROFILE_ROUNDS", 3, 1, 10);
const metricsURL = process.env.ADAPTIVE_BENCH_METRICS_URL || "http://127.0.0.1:4122";
const recordServer = process.env.ADAPTIVE_PROFILE_SERVER !== "0";
const stacks = process.env.ADAPTIVE_PROFILE_CPU === "1";

function setting(name, fallback, min, max) {
  const raw = process.env[name];
  const number = raw === undefined ? fallback : Number(raw);
  if (!Number.isInteger(number) || number < min || number > max) {
    throw new Error(`${name} deve essere un intero fra ${min} e ${max}`);
  }
  return number;
}

test("profiles concurrent native and adaptive LiveView clients", async ({ browser }, testInfo) => {
  const controlsContext = await browser.newContext({ baseURL: demoURL });
  const controls = await controlsContext.newPage();
  const publisherContext = await browser.newContext({ baseURL: demoURL });
  const publisher = await publisherContext.newPage();
  const sessions = new Set([controlsContext, publisherContext]);
  const measurements = [];
  const artifact = {
    chromium: browser.version(),
    node: process.version,
    hostCPU: cpus()[0]?.model,
    settings: { userCount, saveCount, messageCount, backgroundCount, rounds, recordServer, stacks },
    scriptFootprint: {},
    measurements
  };
  const run = randomUUID().slice(0, 8);

  try {
    const controlsUI = await openDemo(controls);
    const publisherUI = await openDemo(publisher, "/baseline");
    const publisherVersion = async () => Number(await publisherUI.version.textContent());
    await controls.locator("#pressure-low").click();
    await expectMode(controlsUI, "normal");

    for (let iteration = 1; iteration <= rounds; iteration += 1) {
      const current = [];
      measurements.push({ iteration, phases: current });

      const phase = async (name, subjects, fn) => {
        const stats = await measurePhase(name, subjects, fn, testInfo, iteration);
        current.push(stats);
        return stats;
      };

      const launch = async (route, name) => {
        const subjects = await Promise.all(Array.from({ length: userCount }, async () => {
          const context = await browser.newContext({ baseURL: demoURL });
          sessions.add(context);
          const page = await context.newPage();
          return { context, page, wire: watchLiveSocket(page), profiler: await connectProfiler(page) };
        }));

        const data = await phase(`${name}_cold_start`, subjects, async () => {
          await Promise.all(subjects.map(async (subject) => {
            subject.ui = await openDemo(subject.page, route);
            if (route === "/") await expectMode(subject.ui, "normal");
          }));

          return { startup: await Promise.all(subjects.map(({ page }) => startupMetrics(page))) };
        });

        if (iteration === 1) {
          artifact.scriptFootprint[name] = await scriptFootprint(demoURL, data.startup);
        }
        return subjects;
      };

      const foreground = (subjects, label, deferred = false, waitForCommit = false) =>
        phase(label, subjects, async () => {
          const before = await publisherVersion();
          const latencies = (await Promise.all(subjects.map(({ page }, user) =>
            submitWorkload(page, clientWorkload(run, iteration, label, user, waitForCommit))
          ))).flat();
          const expected = before + (deferred ? 0 : userCount * (saveCount + messageCount));
          await expect.poll(publisherVersion, { timeout: 15_000 }).toBe(expected);

          await Promise.all(subjects.map(({ ui }) => deferred
            ? expect(ui.pending).toHaveText(String(1 + messageCount))
            : expect(ui.version).toHaveText(String(expected))));

          return { latencies, domainMutations: expected - before };
        });

      const background = (subjects, label, paused = false) =>
        phase(label, subjects, async () => {
          const before = await publisherVersion();
          const viewVersions = await Promise.all(subjects.map(({ ui }) => ui.version.textContent()));
          const names = makeNames(`External ${run} ${iteration} ${label}`, backgroundCount);
          await submitWorkload(publisher, { names, messages: [], waitForCommit: false });
          const expected = before + backgroundCount;
          await expect.poll(publisherVersion, { timeout: 15_000 }).toBe(expected);

          await Promise.all(subjects.map(({ ui }, index) =>
            expect(ui.version).toHaveText(paused ? viewVersions[index] : String(expected))));

          return { publisherMutations: backgroundCount, refreshPaused: paused };
        });

      const baseline = await launch("/baseline", "native");
      try {
        await foreground(baseline, "native_normal");
        await controls.locator("#pressure-high").click();
        await expectMode(controlsUI, "degraded");
        await foreground(baseline, "native_under_pressure");
        await background(baseline, "native_background_under_pressure");
      } finally {
        await closeSubjects(baseline, sessions);
      }

      await controls.locator("#pressure-low").click();
      await expectMode(controlsUI, "normal");
      const adaptive = await launch("/", "adaptive");
      try {
        await foreground(adaptive, "adaptive_normal", false, true);
        await phase("pressure_fanout", adaptive, async (frameOffsets, started) => {
          await controls.locator("#pressure-high").click();
          const arrivals = await Promise.all(adaptive.map(async ({ ui, wire }, user) => {
            await expectMode(ui, "degraded");
            expect(receivedMode(wire.slice(frameOffsets[user]), "degraded")).toBe(true);
            return performance.now() - started;
          }));

          return { observedByAllMs: round(Math.max(...arrivals)), observationMs: percentiles(arrivals) };
        });

        const deferred = await foreground(adaptive, "adaptive_degraded", true);
        expect(deferred.wire.syncRequests).toBe(0);
        const storageQueued = await Promise.all(adaptive.map(({ page }) => localStorageMetrics(page)));
        await background(adaptive, "adaptive_degraded_background", true);
        const recovery = await phase("automatic_recovery", adaptive, async (frameOffsets, started) => {
          const before = await publisherVersion();
          await controls.locator("#pressure-low").click();
          await Promise.all(adaptive.map(async ({ ui }) => {
            await expect(ui.pending).toHaveText("0", { timeout: 45_000 });
          }));
          const drainMs = round(performance.now() - started);
          const expected = before + userCount * (1 + messageCount);
          await expect.poll(publisherVersion, { timeout: 20_000 }).toBe(expected);
          await Promise.all(adaptive.map(async ({ ui, wire }, user) => {
            expect(receivedMode(wire.slice(frameOffsets[user]), "recovery")).toBe(true);
            await expectMode(ui, "normal");
            await expect(ui.version).toHaveText(String(expected));
          }));
          const uniqueIDs = new Set(adaptive.flatMap(({ wire }, user) =>
            operations(wire.slice(frameOffsets[user])).map(({ op_id }) => op_id)));
          expect(uniqueIDs.size).toBe(expected - before);

          return { drainMs, domainMutations: expected - before, uniqueOperations: uniqueIDs.size };
        });

        expect(recovery.domainMutations).toBe(userCount * (1 + messageCount));
        const storageDrained = await Promise.all(adaptive.map(({ page }) => localStorageMetrics(page)));
        measurements.at(-1).persistentStorage = { queued: storageQueued, drained: storageDrained };
      } finally {
        await closeSubjects(adaptive, sessions);
      }
    }

    console.table(measurements.flatMap(({ iteration, phases }) => phases.map((phase) => ({
      iteration,
      phase: phase.name,
      ms: phase.elapsedMs,
      feedbackP95Ms: phase.feedbackMs?.p95,
      canonicalP95Ms: phase.canonicalMs?.p95,
      scriptCpuMs: phase.clients.threadTimeMs.ScriptDuration,
      beamCpuMs: phase.server?.cpu_ms,
      websocketBytes: phase.wire.inboundPayloadBytes + phase.wire.outboundPayloadBytes,
      domainMutations: phase.domainMutations ?? phase.publisherMutations
    }))));
  } finally {
    await writeFile(testInfo.outputPath("profile-summary.json"), JSON.stringify(artifact, null, 2));
    if (!controls.isClosed()) await controls.locator("#pressure-low").click({ timeout: 2_000 }).catch(() => {});
    await Promise.all([...sessions].map((context) => context.close()));
  }
});

function makeNames(prefix, count) {
  return Array.from({ length: count }, (_, index) => `${prefix} ${index + 1}`);
}

function clientWorkload(run, iteration, label, user, waitForCommit) {
  return {
    names: makeNames(`Profile ${run} ${iteration} ${label} ${user}`, saveCount),
    messages: makeNames(`Message ${run} ${iteration} ${label} ${user}`, messageCount),
    waitForCommit
  };
}

async function closeSubjects(subjects, sessions) {
  await Promise.all(subjects.map(async ({ context }) => {
    await context.close();
    sessions.delete(context);
  }));
}

async function expectMode(ui, mode) {
  await expect(ui.mode).toHaveAttribute("data-mode", mode, { timeout: 20_000 });
}

async function serverPhase(command) {
  if (!recordServer) return null;
  const response = await fetch(new URL(`/phase/${command}`, metricsURL), {
    method: "POST",
    signal: AbortSignal.timeout(10_000)
  });
  if (!response.ok) throw new Error(`Metric phase ${command}: ${response.status} ${await response.text()}`);
  return response.json();
}

async function measurePhase(name, subjects, work, testInfo, iteration) {
  const offsets = subjects.map(({ wire }) => wire.length);
  const before = await Promise.all(subjects.map(({ profiler }) => sampleClient(profiler)));
  const profiler = subjects[0]?.profiler;
  if (stacks) {
    await profiler.send("Profiler.enable");
    await profiler.send("Profiler.start");
  }

  await serverPhase("start");
  const start = performance.now();
  let result;
  let server;
  let elapsedMs;
  try {
    result = await work(offsets, start);
    elapsedMs = round(performance.now() - start);
  } finally {
    server = await serverPhase("finish");
    if (stacks) {
      const { profile } = await profiler.send("Profiler.stop");
      await writeFile(testInfo.outputPath(`${iteration}-${name}.cpuprofile`), JSON.stringify(profile));
      await profiler.send("Profiler.disable");
    }
  }

  const { latencies, ...details } = result;
  const after = await Promise.all(subjects.map(({ profiler }) => sampleClient(profiler)));
  return {
    name,
    elapsedMs,
    clients: summarizeClients(before, after),
    server,
    wire: summarizeFrames(subjects.flatMap(({ wire }, user) => wire.slice(offsets[user]))),
    feedbackMs: latencies ? percentiles(latencies.map(({ feedbackMs }) => feedbackMs)) : null,
    canonicalMs: latencies ? percentiles(latencies.flatMap(({ canonicalMs }) => canonicalMs ?? [])) : null,
    latencies,
    ...details
  };
}

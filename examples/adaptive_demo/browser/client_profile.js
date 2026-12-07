import { gzipSync } from "node:zlib";

const durationNames = ["TaskDuration", "ScriptDuration", "LayoutDuration", "RecalcStyleDuration"];

export async function connectProfiler(page) {
  const session = await page.context().newCDPSession(page);
  await session.send("Performance.enable", { timeDomain: "threadTicks" });
  await page.addInitScript(() => {
    const observations = { connectedMs: null, adaptiveReadyMs: null };
    window.adaptiveBenchmark = observations;

    const observe = () => {
      if (observations.connectedMs === null &&
          document.querySelector("[data-phx-main].phx-connected")) {
        observations.connectedMs = performance.now();
        if (location.pathname === "/baseline") observer.disconnect();
      }

      if (observations.adaptiveReadyMs === null &&
          document.querySelector('[data-adaptive-ready="true"]') &&
          document.querySelector('[data-adaptive-mode][data-mode="normal"]')) {
        observations.adaptiveReadyMs = performance.now();
        observer.disconnect();
      }
    };

    const observer = new MutationObserver(observe);
    observer.observe(document, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: ["class", "data-adaptive-ready", "data-mode"]
    });
  });

  return session;
}

export async function sampleClient(session) {
  const [{ metrics }, dom] = await Promise.all([
    session.send("Performance.getMetrics"),
    session.send("Memory.getDOMCounters")
  ]);
  const values = Object.fromEntries(metrics.map(({ name, value }) => [name, value]));

  return { values, dom };
}

export function summarizeClients(before, after) {
  const afterAverage = (sample) => round(mean(after.map(sample)));
  const taskMs = Object.fromEntries(durationNames.map((name) => {
    const deltas = after.map(({ values }, index) => values[name] - before[index].values[name]);
    return [name, round(deltas.reduce((sum, seconds) => sum + seconds, 0) * 1000)];
  }));

  return {
    threadTimeMs: taskMs,
    averageUsedJSHeapBytes: {
      before: round(mean(before.map(({ values }) => values.JSHeapUsedSize))),
      after: afterAverage(({ values }) => values.JSHeapUsedSize)
    },
    averageDOMNodesAfter: afterAverage(({ dom }) => dom.nodes),
    averageEventListenersAfter: afterAverage(({ dom }) => dom.jsEventListeners)
  };
}

export async function startupMetrics(page) {
  return page.evaluate(() => {
    const navigation = performance.getEntriesByType("navigation")[0];
    const scripts = performance.getEntriesByType("resource")
      .filter(({ initiatorType }) => initiatorType === "script")
      .map(({ name, encodedBodySize, decodedBodySize, transferSize }) => ({
        path: new URL(name).pathname, encodedBodySize, decodedBodySize, transferSize
      }));

    return {
      ...window.adaptiveBenchmark,
      domContentLoadedMs: navigation.domContentLoadedEventEnd,
      documentBytes: navigation.decodedBodySize,
      scripts
    };
  });
}

export async function scriptFootprint(base, startup) {
  const scriptPaths = [...new Set(startup.flatMap(({ scripts }) => scripts.map(({ path }) => path)))];

  return Promise.all(scriptPaths.map(async (path) => {
    const response = await fetch(new URL(path, base));
    if (!response.ok) throw new Error(`Could not read ${path}: ${response.status}`);
    const body = Buffer.from(await response.arrayBuffer());

    return {
      path,
      bytes: body.byteLength,
      gzipBytes: gzipSync(body, { level: 9 }).byteLength
    };
  }));
}

export async function localStorageMetrics(page) {
  return page.evaluate(async () => {
    const { usage, usageDetails } = await navigator.storage.estimate();
    const snapshot = await new Promise((resolve, reject) => {
      const request = indexedDB.open("adaptive-live-view", 1);
      request.onerror = () => reject(request.error);
      request.onsuccess = () => {
        const db = request.result;
        const scope = document.querySelector("[data-adaptive-scope]").dataset.adaptiveScope;
        const transaction = db.transaction("journals");
        const result = transaction.objectStore("journals").get(scope);
        result.onerror = () => reject(result.error);
        result.onsuccess = () => resolve(result.result);
        transaction.oncomplete = () => db.close();
      };
    });

    return {
      originBytes: usage,
      indexedDBBytes: usageDetails?.indexedDB ?? null,
      pendingOperations: snapshot?.records.length ?? 0,
      logicalJournalBytes: snapshot ? new TextEncoder().encode(JSON.stringify(snapshot)).length : 0
    };
  });
}

export function percentiles(samples) {
  if (!samples.length) return null;
  const sorted = [...samples].sort((a, b) => a - b);
  const quantile = (fraction) => round(sorted[Math.ceil(sorted.length * fraction) - 1]);
  return {
    observations: sorted.length,
    p50: quantile(0.5),
    p95: quantile(0.95),
    p99: quantile(0.99)
  };
}

export function round(value) {
  return Number(value.toFixed(2));
}

function mean(values) {
  return values.reduce((sum, value) => sum + value, 0) / values.length;
}

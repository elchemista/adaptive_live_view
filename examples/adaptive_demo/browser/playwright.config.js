import { defineConfig } from "@playwright/test";

export default defineConfig({
  testMatch: "adaptive.spec.js",
  workers: 1,
  timeout: 45_000,
  expect: { timeout: 10_000 },
  use: {
    browserName: "chromium",
    baseURL: process.env.ADAPTIVE_DEMO_URL || "http://localhost:4000",
    launchOptions: { executablePath: process.env.CHROMIUM_PATH },
    trace: "retain-on-failure"
  }
});

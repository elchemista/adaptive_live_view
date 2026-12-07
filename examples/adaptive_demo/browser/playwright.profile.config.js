import { defineConfig } from "@playwright/test";

export default defineConfig({
  testMatch: "profile.spec.js",
  outputDir: "profile-results",
  workers: 1,
  timeout: 600_000,
  expect: { timeout: 15_000 },
  use: {
    browserName: "chromium",
    baseURL: process.env.ADAPTIVE_DEMO_URL || "http://localhost:4121",
    launchOptions: { executablePath: process.env.CHROMIUM_PATH },
    trace: "off"
  }
});

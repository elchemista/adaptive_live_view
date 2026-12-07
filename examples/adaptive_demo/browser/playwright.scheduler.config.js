import { defineConfig } from "@playwright/test";
import profileConfig from "./playwright.profile.config.js";

export default defineConfig({
  ...profileConfig,
  testMatch: "scheduler.spec.js",
  outputDir: "scheduler-results",
  timeout: 60_000
});

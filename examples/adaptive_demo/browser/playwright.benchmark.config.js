import { defineConfig } from "@playwright/test";
import config from "./playwright.config.js";

export default defineConfig({
  ...config,
  testMatch: "benchmark.spec.js",
  timeout: 90_000
});

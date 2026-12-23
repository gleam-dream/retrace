import { defineConfig } from "./examples/advanced/node_modules/@playwright/test/index.mjs";

export default defineConfig({
  testDir: "./dev",
  testMatch: ["*browser-check.mjs", "opaque-frame-check.mjs"],
  workers: 1,
  timeout: 60000,
  reporter: "list",
  outputDir: ".artifacts/playwright",
  use: {
    launchOptions: process.env.CHROME_BIN
      ? { executablePath: process.env.CHROME_BIN }
      : {},
  },
});

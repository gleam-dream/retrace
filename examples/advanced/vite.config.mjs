import { defineConfig } from "vite";
import { developmentBuild } from "./dev/identity.mjs";
export default defineConfig({
  clearScreen: false,
  define: {
    __RETRACE_BUILD__: JSON.stringify(
      process.env.RETRACE_BUILD_ID || developmentBuild,
    ),
  },
  server: { watch: { ignored: ["**/src-tauri/**"] }, fs: { allow: ["../.."] } },
  build: { target: "es2022" },
});

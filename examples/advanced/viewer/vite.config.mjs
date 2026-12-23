import { resolve } from "node:path";
import { developmentBuild } from "../dev/identity.mjs";
export default {
  define: { __RETRACE_BUILD__: JSON.stringify(developmentBuild) },
  server: { fs: { allow: [resolve("../../..")] } },
};

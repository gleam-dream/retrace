import { main } from "./build/dev/javascript/retrace_viewer_example/retrace_viewer_example.mjs";
const dispose = main();
if (import.meta.hot) import.meta.hot.dispose(dispose);

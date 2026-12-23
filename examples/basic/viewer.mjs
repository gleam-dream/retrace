import { main } from "./build/dev/javascript/retrace_inventory/retrace_inventory/viewer.mjs";
const dispose = main();
window.disposeViewer = dispose;
if (import.meta.hot) import.meta.hot.dispose(dispose);

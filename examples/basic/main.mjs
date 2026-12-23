import { main } from "./build/dev/javascript/retrace_inventory/retrace_inventory.mjs";
const dispose = main();
if (import.meta.hot) import.meta.hot.dispose(dispose);

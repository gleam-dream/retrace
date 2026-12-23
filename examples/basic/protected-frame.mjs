import { mount } from "./build/dev/javascript/retrace_inventory/protected_example/frame.mjs";
const dispose = mount();
if (import.meta.hot) import.meta.hot.dispose(dispose);

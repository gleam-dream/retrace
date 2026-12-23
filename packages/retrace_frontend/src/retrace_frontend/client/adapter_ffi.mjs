import { runTask } from "../../task.mjs";
import { Row } from "./adapter.mjs";

// The client owns request deadlines. Storage has no cancellation signal because
// admitted writes/deletions must settle, even after client shutdown.
const request = (task, explain, signal, rejected) =>
  runTask(task, {
    signal,
    cancelled: "Upload cancelled",
    failure: (reason) => {
      const error = Error(explain(reason));
      error.rejected = rejected?.(reason) === true;
      return error;
    },
  });

export const storage = (open, explain) => async (name, items, bytes) => {
  const store = await request(open(name, items, bytes), explain);
  return {
    all: async () => Array.from(await request(store.all(), explain)),
    put: (key, body) => request(store.put(new Row(key, body)), explain),
    remove: (key) => request(store.remove(key), explain),
  };
};

export const transport = (open, send, explain, rejected) => {
  const call = (operation) => async (body, signal) => {
    // Do not even ask the provider to construct work after a prior abort.
    if (signal.aborted) throw Error("Upload cancelled");
    return request(operation(body), explain, signal, rejected);
  };
  return { open: call(open), send: call(send) };
};

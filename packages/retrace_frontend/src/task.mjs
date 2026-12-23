// Turn a typed cold task into a promise. The first reply settles it, an abort
// cancels pending work, and later replies are ignored. The application owns each
// task's resources; `cancelled` and `failure` give the two rejections.
export function runTask(task, { signal, cancelled, failure }) {
  return new Promise((resolve, reject) => {
    let settled = false;
    let cancel;
    let cancellationPending = false;
    const cleanup = () => signal?.removeEventListener("abort", abort);
    const cancelWork = () => {
      if (!cancellationPending || !cancel) return;
      cancellationPending = false;
      try {
        cancel();
      } catch {
        // Cancellation must settle even when provider cleanup throws.
      }
    };
    const abort = () => {
      if (settled) return;
      settled = true;
      cancellationPending = true;
      cleanup();
      cancelWork();
      reject(Error(cancelled));
    };
    if (signal?.aborted) {
      reject(Error(cancelled));
      return;
    }
    signal?.addEventListener("abort", abort, { once: true });
    try {
      cancel = task((result) => {
        if (settled) return;
        settled = true;
        cleanup();
        try {
          if (result.isOk()) resolve(result[0]);
          else reject(failure(result[0]));
        } catch (error) {
          reject(error);
        }
      });
      // Abort can occur synchronously inside task, before it returns cleanup.
      cancelWork();
    } catch (error) {
      if (!settled) {
        settled = true;
        cleanup();
        reject(error);
      }
    }
  });
}

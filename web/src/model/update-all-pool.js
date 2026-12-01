export const UPDATE_ALL_CONCURRENCY = 4;

/**
 * Run async work over items with a fixed concurrency limit and cancel support.
 *
 * @param {object} options
 * @param {Array} options.items
 * @param {number} [options.concurrency]
 * @param {(item: any, signal: AbortSignal) => Promise<'success'|'failure'|'aborted'>} options.runItem
 * @param {(progress: object) => void} [options.onProgress]
 * @returns {{ cancel: () => void, done: Promise<{ cancelled: boolean }> }}
 */
export const runWithConcurrency = ({
  items,
  concurrency = UPDATE_ALL_CONCURRENCY,
  runItem,
  onProgress,
}) => {
  const queue = items.slice();
  const active = new Map(); // item key -> display name or item
  const controllers = new Set();
  let cancelled = false;
  let completed = 0;
  const total = items.length;
  let resolveDone;
  const done = new Promise((resolve) => {
    resolveDone = resolve;
  });

  const emitProgress = (extra = {}) => {
    if (!onProgress) {
      return;
    }
    onProgress({
      total,
      completed,
      active: Array.from(active.values()),
      cancelled,
      ...extra,
    });
  };

  const finishIfIdle = () => {
    if (active.size === 0 && (cancelled || queue.length === 0)) {
      resolveDone({ cancelled });
    }
  };

  const startNext = () => {
    while (!cancelled && active.size < concurrency && queue.length > 0) {
      const item = queue.shift();
      const controller = new AbortController();
      controllers.add(controller);
      const key = item;
      active.set(key, item.name != null ? item.name : item);

      emitProgress();

      Promise.resolve()
        .then(() => runItem(item, controller.signal))
        .then((outcome) => {
          controllers.delete(controller);
          active.delete(key);
          if (outcome !== 'aborted') {
            completed += 1;
          }
          emitProgress();
          startNext();
          finishIfIdle();
        })
        .catch(() => {
          controllers.delete(controller);
          active.delete(key);
          completed += 1;
          emitProgress();
          startNext();
          finishIfIdle();
        });
    }
    finishIfIdle();
  };

  const cancel = () => {
    if (cancelled) {
      return;
    }
    cancelled = true;
    queue.length = 0;
    controllers.forEach((controller) => controller.abort());
    emitProgress();
    finishIfIdle();
  };

  if (total === 0) {
    emitProgress();
    resolveDone({ cancelled: false });
  } else {
    startNext();
  }

  return { cancel, done };
};

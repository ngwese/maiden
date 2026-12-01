import { describe, expect, it } from 'vitest';
import { runWithConcurrency } from './update-all-pool';

const deferred = () => {
  let resolve;
  const promise = new Promise((r) => {
    resolve = r;
  });
  return { promise, resolve };
};

const flush = async () => {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
};

describe('runWithConcurrency', () => {
  it('never runs more than the concurrency limit and completes every item', async () => {
    const items = [1, 2, 3, 4, 5, 6];
    const started = [];
    const maxInFlight = { value: 0 };
    let inFlight = 0;
    const gates = new Map(items.map((item) => [item, deferred()]));
    const startedFifth = deferred();

    const { done } = runWithConcurrency({
      items,
      concurrency: 4,
      runItem: async (item) => {
        started.push(item);
        inFlight += 1;
        maxInFlight.value = Math.max(maxInFlight.value, inFlight);
        if (item === 5) {
          startedFifth.resolve();
        }
        await gates.get(item).promise;
        inFlight -= 1;
        return 'success';
      },
    });

    await flush();
    expect(started).toEqual([1, 2, 3, 4]);
    expect(maxInFlight.value).toBe(4);

    gates.get(1).resolve();
    gates.get(2).resolve();
    await startedFifth.promise;
    await flush();
    expect(started).toEqual([1, 2, 3, 4, 5, 6]);

    items.forEach((item) => gates.get(item).resolve());
    const result = await done;
    expect(result.cancelled).toBe(false);
    expect(maxInFlight.value).toBe(4);
    expect(started).toEqual([1, 2, 3, 4, 5, 6]);
  });

  it('reports failures without stopping remaining work', async () => {
    const items = [{ name: 'a' }, { name: 'b' }, { name: 'c' }];
    const outcomes = [];
    const { done } = runWithConcurrency({
      items,
      concurrency: 2,
      runItem: async (item) => {
        if (item.name === 'b') {
          outcomes.push('failure');
          return 'failure';
        }
        outcomes.push('success');
        return 'success';
      },
    });

    await done;
    expect(outcomes).toEqual(['success', 'failure', 'success']);
  });

  it('cancel stops further starts, aborts in-flight work, and keeps finished results', async () => {
    const items = [
      { name: 'a' },
      { name: 'b' },
      { name: 'c' },
      { name: 'd' },
      { name: 'e' },
      { name: 'f' },
    ];
    const started = [];
    const finished = [];
    const aborted = [];
    const gates = {
      a: deferred(),
      b: deferred(),
      c: deferred(),
      d: deferred(),
      e: deferred(),
      f: deferred(),
    };

    const { cancel, done } = runWithConcurrency({
      items,
      concurrency: 4,
      runItem: (item, signal) =>
        new Promise((resolve) => {
          let settled = false;
          started.push(item.name);

          const settle = (outcome) => {
            if (settled) {
              return;
            }
            settled = true;
            if (outcome === 'aborted') {
              aborted.push(item.name);
            } else if (outcome === 'success') {
              finished.push(item.name);
            }
            resolve(outcome);
          };

          const onAbort = () => settle('aborted');
          if (signal.aborted) {
            onAbort();
            return;
          }
          signal.addEventListener('abort', onAbort, { once: true });
          gates[item.name].promise.then(() => {
            signal.removeEventListener('abort', onAbort);
            settle('success');
          });
        }),
    });

    await flush();
    expect(started).toEqual(['a', 'b', 'c', 'd']);

    // Finish one item before cancel so completed work is retained.
    gates.a.resolve();
    await flush();
    expect(finished).toEqual(['a']);
    // Replacing the free slot may start `e` synchronously; cancel must still
    // prevent anything after the current wave and abort whatever is in flight.
    cancel();
    const result = await done;

    expect(result.cancelled).toBe(true);
    expect(finished).toEqual(['a']);
    expect(aborted.includes('b')).toBe(true);
    expect(aborted.includes('c')).toBe(true);
    expect(aborted.includes('d')).toBe(true);
    expect(started.includes('f')).toBe(false);
    expect(finished.includes('e')).toBe(false);
  });

  it('cancel while the first wave is in flight aborts all active work', async () => {
    const items = [{ name: 'a' }, { name: 'b' }, { name: 'c' }, { name: 'd' }, { name: 'e' }];
    const started = [];
    const aborted = [];
    const gates = {
      a: deferred(),
      b: deferred(),
      c: deferred(),
      d: deferred(),
      e: deferred(),
    };

    const { cancel, done } = runWithConcurrency({
      items,
      concurrency: 4,
      runItem: (item, signal) =>
        new Promise((resolve) => {
          started.push(item.name);
          const onAbort = () => {
            aborted.push(item.name);
            resolve('aborted');
          };
          if (signal.aborted) {
            onAbort();
            return;
          }
          signal.addEventListener('abort', onAbort, { once: true });
          gates[item.name].promise.then(() => resolve('success'));
        }),
    });

    await flush();
    expect(started).toEqual(['a', 'b', 'c', 'd']);
    cancel();
    const result = await done;

    expect(result.cancelled).toBe(true);
    expect(aborted.sort()).toEqual(['a', 'b', 'c', 'd']);
    expect(started.includes('e')).toBe(false);
  });
});


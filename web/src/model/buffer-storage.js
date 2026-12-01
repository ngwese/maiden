const localStorageKeyPrefix = 'maiden-buffer-recovery:';

const storageKey = (resource) => `${localStorageKeyPrefix}${resource}`;

export const saveModifiedBuffer = (resource, payload) => {
  if (!resource || !payload || typeof payload.value !== 'string') {
    return;
  }
  try {
    window.localStorage.setItem(
      storageKey(resource),
      JSON.stringify({
        value: payload.value,
        contentType: payload.contentType || 'text/utf-8',
        lastModified: payload.lastModified || null,
        virtual: Boolean(payload.virtual),
        name: payload.name || '',
      }),
    );
  } catch (e) {
    // Quota or private-mode failures should not break editing.
  }
};

export const loadModifiedBuffer = (resource) => {
  if (!resource) {
    return null;
  }
  try {
    const raw = window.localStorage.getItem(storageKey(resource));
    if (!raw) {
      return null;
    }
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed.value !== 'string') {
      return null;
    }
    return {
      value: parsed.value,
      contentType: parsed.contentType || 'text/utf-8',
      lastModified: parsed.lastModified || null,
      virtual: Boolean(parsed.virtual),
      name: parsed.name || '',
    };
  } catch (e) {
    return null;
  }
};

export const clearModifiedBuffer = (resource) => {
  if (!resource) {
    return;
  }
  try {
    window.localStorage.removeItem(storageKey(resource));
  } catch (e) {
    // ignore
  }
};

export const listModifiedBuffers = () => {
  const entries = [];
  try {
    const { localStorage } = window;
    for (let i = 0; i < localStorage.length; i += 1) {
      const key = localStorage.key(i);
      if (!key || !key.startsWith(localStorageKeyPrefix)) {
        continue;
      }
      const resource = key.slice(localStorageKeyPrefix.length);
      const payload = loadModifiedBuffer(resource);
      if (payload) {
        entries.push({ resource, ...payload });
      }
    }
  } catch (e) {
    return [];
  }
  return entries;
};

export const renameModifiedBuffer = (fromResource, toResource, newName) => {
  if (!fromResource || !toResource || fromResource === toResource) {
    return;
  }
  const payload = loadModifiedBuffer(fromResource);
  if (!payload) {
    return;
  }
  clearModifiedBuffer(fromResource);
  saveModifiedBuffer(toResource, {
    ...payload,
    name: newName || payload.name,
  });
};

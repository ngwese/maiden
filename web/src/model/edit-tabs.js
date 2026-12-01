import { List, Map } from 'immutable';

import { resourceIsBelow, rewriteResourceBelow } from './buffer-project';

export const makeTab = (resource, pinned = false) => new Map({ resource, pinned: Boolean(pinned) });

export const tabIndexForResource = (tabs, resource) => {
  if (!tabs || !resource) {
    return -1;
  }
  return tabs.findIndex((tab) => tab.get('resource') === resource);
};

export const ephemeralTabIndex = (tabs) => {
  if (!tabs) {
    return -1;
  }
  return tabs.findIndex((tab) => !tab.get('pinned'));
};

// Open or select a resource as a tab. Existing tabs are selected; otherwise
// replace the ephemeral tab or append a new ephemeral one.
export const openOrReplaceTab = (tabs, resource) => {
  if (!resource) {
    return { tabs: tabs || new List(), activeBuffer: undefined };
  }
  const current = tabs || new List();
  const existing = tabIndexForResource(current, resource);
  if (existing >= 0) {
    return { tabs: current, activeBuffer: resource };
  }
  const ephemeral = ephemeralTabIndex(current);
  if (ephemeral >= 0) {
    return {
      tabs: current.set(ephemeral, makeTab(resource, false)),
      activeBuffer: resource,
    };
  }
  return {
    tabs: current.push(makeTab(resource, false)),
    activeBuffer: resource,
  };
};

export const pinTab = (tabs, resource) => {
  const current = tabs || new List();
  const index = tabIndexForResource(current, resource);
  if (index < 0) {
    return current;
  }
  return current.setIn([index, 'pinned'], true);
};

export const closeTab = (tabs, resource, activeBuffer) => {
  const current = tabs || new List();
  const index = tabIndexForResource(current, resource);
  if (index < 0) {
    return { tabs: current, activeBuffer };
  }
  const nextTabs = current.delete(index);
  if (activeBuffer !== resource) {
    return { tabs: nextTabs, activeBuffer };
  }
  if (nextTabs.size === 0) {
    return { tabs: nextTabs, activeBuffer: undefined };
  }
  const nextIndex = Math.min(index, nextTabs.size - 1);
  return {
    tabs: nextTabs,
    activeBuffer: nextTabs.getIn([nextIndex, 'resource']),
  };
};

export const removeTabResource = (tabs, resource, activeBuffer) =>
  closeTab(tabs, resource, activeBuffer);

export const rewriteTabsBelow = (tabs, fromResource, toResource) => {
  const current = tabs || new List();
  if (!fromResource || !toResource) {
    return current;
  }
  return current.map((tab) => {
    const resource = tab.get('resource');
    if (resource === fromResource) {
      return tab.set('resource', toResource);
    }
    if (resourceIsBelow(resource, fromResource)) {
      return tab.set('resource', rewriteResourceBelow(resource, fromResource, toResource));
    }
    return tab;
  });
};

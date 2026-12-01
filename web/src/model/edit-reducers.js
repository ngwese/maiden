import { Map, List, Set, fromJS } from 'immutable';

import {
  keyPathForResource,
  keyPathParent,
  nodeForResource,
  spliceDirInfo,
  spliceFileInfo,
  generateNodeName,
  virtualNode,
  collectVirtualNodes,
  spliceNodes,
  sortDir,
  rootCategoryIndex,
  childrenOfRoot,
  directoryNode,
  nodeIsDir,
} from './listing';

import {
  ROOT_LIST_SUCCESS,
  BUFFER_READ_SUCCESS,
  BUFFER_READ_FAILURE,
  BUFFER_REHYDRATE,
  DIRECTORY_READ_SUCCESS,
  BUFFER_SAVE_SUCCESS,
  BUFFER_SELECT,
  BUFFER_CHANGE,
  BUFFER_MARK_STALE,
  BUFFER_DISMISS_STALE,
  BUFFER_CLEAR_STALE,
  TAB_PIN,
  TAB_CLOSE,
  BUFFER_DISCARD,
  PLAY_SCRIPT_SELECT,
  SCRIPT_NEW,
  RESOURCE_DELETE_SUCCESS,
  SCRIPT_DUPLICATE,
  DIRECTORY_CREATE_SUCCESS,
  RESOURCE_RENAME_SUCCESS,
  TOOL_INVOKE,
  EXPLORER_ACTIVE_NODE,
  EXPLORER_TOGGLE_NODE,
  EXPLORER_REVEAL_NODE_BY_URL,
  EXPLORER_EXPAND_URLS,
  scriptNew,
} from './edit-actions';
import {
  openOrReplaceTab,
  pinTab,
  closeTab,
  removeTabResource,
  rewriteTabsBelow,
} from './edit-tabs';

import { bufferIsEditable } from './edit-helpers';
import {
  projectForResource,
  renameLoadedResourcesBelow,
  rewriteListingUrlsBelow,
  rewriteExpandedNodesBelow,
  rewriteResourceBelow,
  resourceIsBelow,
  resourceBasename,
} from './buffer-project';
import {
  saveModifiedBuffer,
  loadModifiedBuffer,
  clearModifiedBuffer,
  renameModifiedBuffer,
} from './buffer-storage';

import api, { DUST_CODE_RESOURCE } from '../api';
import { UNTITLED_SCRIPT } from '../constants';

const persistBufferRecovery = (resource, buffer, name) => {
  if (!resource || !buffer || !buffer.get('modified')) {
    clearModifiedBuffer(resource);
    return;
  }
  const value = buffer.get('value');
  if (typeof value !== 'string') {
    return;
  }
  saveModifiedBuffer(resource, {
    value,
    contentType: buffer.get('contentType') || 'text/utf-8',
    lastModified: buffer.get('lastModified') || null,
    virtual: Boolean(buffer.get('virtual')),
    name: name || resourceBasename(resource),
  });
};

/*

edit: {
    activeNode: <url>,
    expandedNodes: Set(),
    rootNodes: [
        { name: ..., url: ... },
        { name: ..., url:... , children: [
            <more rootNodes>
        ]}
    ]
    activeBuffer: <url>,
    buffers: Map({
        <url>: {
            value: <string>,
            modified: <bool>,
            contentType: <string>,
            lastModified: <string|null>,
            stale: <bool>,
            staleDismissed: <bool>,
            project: <string|null>,
            error: <string|undefined>,
        }
    })
}

*/

const handleScriptNew = (action, state) => {
  if (action.name === undefined && action.siblingResource === undefined) {
    console.log('ignoring script new request, neither name nor placement specified');
    return state;
  }

  const category = action.category || 'dust';
  const categoryIndex = rootCategoryIndex(state.rootNodes, category);

  // assume script will be placed at the top of the hierarchy (by default)
  let siblings = childrenOfRoot(state.rootNodes, categoryIndex);
  let siblingIsDir = false;

  const childPath = keyPathForResource(state.rootNodes, action.siblingResource);

  if (childPath) {
    // a sibling exists, use that level of hierarchy for name computation
    const siblingNode = state.rootNodes.getIn(childPath);
    siblingIsDir = nodeIsDir(siblingNode);
    if (siblingIsDir) {
      // "selected" sibling is dirtoJS so use the directories children as the "siblings" for name generation and placement
      siblings = state.rootNodes.getIn(childPath.push('children'));
    } else {
      // "selected" sibling is file so use its parent directory's children as the "siblings" for name generation and placement
      siblings = state.rootNodes.getIn(childPath.pop());
    }
  }

  const newName = generateNodeName(siblings, action.name || UNTITLED_SCRIPT);

  let newResource;
  if (siblingIsDir) {
    newResource = api.childResourceForName(newName, action.siblingResource, category);
  } else {
    newResource = api.siblingResourceForName(newName, action.siblingResource, category);
  }

  const newBuffer = new Map({
    modified: true,
    virtual: true,
    value: action.value || '',
    contentType: 'text/utf-8',
    project: projectForResource(newResource),
  });

  const newNode = virtualNode(newName, newResource);
  const newRootNodes = spliceFileInfo(
    state.rootNodes,
    newNode,
    action.siblingResource,
    categoryIndex,
  );

  persistBufferRecovery(newResource, newBuffer, newName);

  const opened = openOrReplaceTab(state.tabs, newResource);
  return {
    ...state,
    rootNodes: newRootNodes,
    tabs: opened.tabs,
    activeBuffer: opened.activeBuffer,
    activeNode: newResource,
    buffers: state.buffers.set(newResource, newBuffer),
  };
};

const handleBufferChange = (action, state) => {
  if (action.resource === undefined) {
    console.log('implicitly creating new script');
    return handleScriptNew(scriptNew(DUST_CODE_RESOURCE, action.value, undefined, 'dust'), state);
  }

  const buffer = state.buffers.get(action.resource);
  if (buffer === undefined) {
    console.log('ignoring change for missing buffer (possibly deleted):', action.resource);
    return state;
  }

  // FIXME: super janky hack to prevent marking binary buffers dirty, this needs to be removed when proper alt ui is in place for the editor when binary files are selected
  if (!bufferIsEditable(buffer)) {
    console.log('ignoring buffer change for binary buffer');
    return state;
  }

  const modified = buffer.get('modified') || buffer.get('value') !== action.value; // FIXME: inefficient?
  const changes = new Map({
    value: action.value,
    modified,
    contentType: buffer.get('contentType'),
  });
  const nextBuffer = buffer.merge(changes);
  persistBufferRecovery(action.resource, nextBuffer);
  return { ...state, buffers: state.buffers.set(action.resource, nextBuffer) };
};

// Re-attach virtual file nodes from modified buffers after a listing refresh.
// Ancestor directoryReads replace child dir nodes and would otherwise drop
// nested virtuals (muxInVirtualNodes only preserves direct virtual children).
const ensureVirtualNodesFromBuffers = (rootNodes, buffers) => {
  let next = rootNodes;
  buffers.forEach((buffer, resource) => {
    if (!buffer || !buffer.get('virtual')) {
      return;
    }
    if (nodeForResource(next, resource)) {
      return;
    }
    const parentResource = resource.replace(/\/[^/]+$/, '');
    const parentNode = nodeForResource(next, parentResource);
    if (!parentNode || !nodeIsDir(parentNode)) {
      return;
    }
    const name = resourceBasename(resource);
    const category = api.categoryFromResource(resource) || 'dust';
    const categoryIndex = rootCategoryIndex(next, category);
    if (categoryIndex < 0) {
      return;
    }
    next = spliceFileInfo(next, virtualNode(name, resource), parentResource, categoryIndex);
  });
  return next;
};

const handleRootList = (action, state) => {
  // FIXME: change the virtualNode resource to be the api path
  let rootNode = directoryNode(action.name, action.value.url, fromJS(action.value.entries));

  const existingRootIndex = state.rootNodes.findIndex((n) => n.get('name') === action.name);
  if (existingRootIndex >= 0) {
    const virtuals = collectVirtualNodes(state.rootNodes.getIn([existingRootIndex, 'children']));
    const rootChildren = rootNode.get('children');
    rootNode = rootNode.set('children', spliceNodes(rootChildren, virtuals));
  }

  let rootNodes;
  if (existingRootIndex >= 0) {
    rootNodes = sortDir(
      state.rootNodes.set(existingRootIndex, rootNode),
      new List([existingRootIndex]),
    );
  } else {
    rootNodes = state.rootNodes.push(rootNode);
    rootNodes = sortDir(rootNodes, new List([rootNodes.size - 1]));
  }

  return {
    ...state,
    rootNodes: ensureVirtualNodesFromBuffers(rootNodes, state.buffers),
  };
};

// IDEA: might be cool if this copied 'template.lua' as a starting point

const handleResourceDeleteSuccess = (action, state) => {
  console.log('in handleResourceDelete()', action);
  const childPath = keyPathForResource(state.rootNodes, action.resource);
  const newRootNodes = state.rootNodes.removeIn(childPath);
  const closed = removeTabResource(state.tabs, action.resource, state.activeBuffer);

  clearModifiedBuffer(action.resource);

  return {
    ...state,
    rootNodes: newRootNodes,
    tabs: closed.tabs,
    activeBuffer: closed.activeBuffer,
    buffers: state.buffers.delete(action.resource),
  };
};

const handleScriptDuplicate = (action, state) => {
  if (!action.resource) {
    // can't duplicate without a resource
    return state;
  }

  const sourceNode = nodeForResource(state.rootNodes, action.resource);
  if (!sourceNode) {
    console.log('cannot find existing resource to duplicate');
    return state;
  }

  const sourceBuffer = state.buffers.get(action.resource);
  const newAction = scriptNew(action.resource, sourceBuffer.get('value'), sourceNode.get('name'));

  return handleScriptNew(newAction, state);
};

const handleDirectoryCreateSuccess = (action, state) => {
  // console.log('dir success:', action.category, action.resource);
  const newNode = directoryNode(action.name, action.resource);
  const newRootNodes = spliceNodes(state.rootNodes, new List([newNode]));

  return {
    ...state,
    rootNodes: newRootNodes,
  };
};

const handleResourceRenameSuccess = (action, state) => {
  console.log('rename success: ', action);

  let newResource = action.newResource;
  if (!newResource) {
    // assume this is virtual; fabricate new url
    newResource = api.siblingResourceForName(action.newName, action.resource);
    console.log(action.resource, ' => ', newResource);
  }

  const oldNode = nodeForResource(state.rootNodes, action.resource);
  const newNode = oldNode.set('url', newResource).set('name', action.newName);

  const keyPath = keyPathForResource(state.rootNodes, action.resource);
  let rootNodes = state.rootNodes.setIn(keyPath, newNode);

  // sort parent dir of node
  const dirPath = keyPathParent(keyPath);

  rootNodes = sortDir(rootNodes, dirPath);

  // Rewrite descendant listing URLs under the renamed path.
  rootNodes = rewriteListingUrlsBelow(rootNodes, action.resource, newResource);

  // Move the renamed resource's own buffer only when that key exists.
  let buffers = state.buffers;
  const ownBuffer = buffers.get(action.resource);
  if (ownBuffer !== undefined) {
    buffers = buffers
      .set(newResource, ownBuffer.set('project', projectForResource(newResource)))
      .delete(action.resource);
  }

  // Rebuild URIs for any loaded buffers strictly below the renamed path.
  buffers = renameLoadedResourcesBelow(buffers, action.resource, newResource);

  let activeBuffer = state.activeBuffer;
  if (activeBuffer === action.resource) {
    activeBuffer = newResource;
  } else if (resourceIsBelow(activeBuffer, action.resource)) {
    activeBuffer = rewriteResourceBelow(activeBuffer, action.resource, newResource);
  }

  const tabs = rewriteTabsBelow(state.tabs, action.resource, newResource);

  const expandedNodes = rewriteExpandedNodesBelow(
    state.expandedNodes,
    action.resource,
    newResource,
  );

  renameModifiedBuffer(action.resource, newResource, action.newName);

  return {
    ...state,
    activeBuffer,
    tabs,
    rootNodes,
    buffers,
    expandedNodes,
    activeNode: newResource,
  };
};

const handleBufferRehydrate = (action, state) => {
  const { resource, payload } = action;
  if (!resource || !payload || typeof payload.value !== 'string') {
    return state;
  }

  const nextBuffer = new Map({
    value: payload.value,
    modified: true,
    contentType: payload.contentType || 'text/utf-8',
    lastModified: payload.lastModified || null,
    stale: false,
    staleDismissed: false,
    project: projectForResource(resource),
    ...(payload.virtual ? { virtual: true } : {}),
  });

  let { rootNodes } = state;
  if (payload.virtual) {
    const name = payload.name || resourceBasename(resource);
    const parentResource = resource.replace(/\/[^/]+$/, '');
    const parentPath = keyPathForResource(rootNodes, parentResource);
    const parentNode = parentPath ? rootNodes.getIn(parentPath) : undefined;

    // Only splice once the parent directory is in the listing. Falling back to
    // the category root would create a "loose" dust child above the sections.
    if (parentPath && parentNode && nodeIsDir(parentNode)) {
      const existingPath = keyPathForResource(rootNodes, resource);
      const existingParentPath = existingPath ? keyPathParent(existingPath) : undefined;
      const underCorrectParent =
        existingParentPath && existingParentPath.equals(parentPath);

      if (existingPath && !underCorrectParent) {
        rootNodes = rootNodes.removeIn(existingPath);
      }

      if (!underCorrectParent) {
        const category = api.categoryFromResource(resource) || 'dust';
        const categoryIndex = rootCategoryIndex(rootNodes, category);
        rootNodes = spliceFileInfo(
          rootNodes,
          virtualNode(name, resource),
          parentResource,
          categoryIndex,
        );
      }
    }
  }

  return {
    ...state,
    rootNodes,
    buffers: state.buffers.set(resource, nextBuffer),
  };
};

const initialEditState = {
  activeBuffer: undefined,
  tabs: new List(),
  playScripts: new Map(),
  rootNodes: new List(),
  buffers: new Map(),
  activeNode: undefined,
  expandedNodes: new Set(),
};

const edit = (state = initialEditState, action) => {
  switch (action.type) {
    case ROOT_LIST_SUCCESS:
      return handleRootList(action, state);

    case BUFFER_READ_SUCCESS: {
      const recovered = loadModifiedBuffer(action.resource);
      if (recovered && recovered.value === action.value) {
        clearModifiedBuffer(action.resource);
      }
      const useRecovery = recovered && recovered.value !== action.value;
      return {
        ...state,
        buffers: state.buffers.set(
          action.resource,
          new Map({
            value: useRecovery ? recovered.value : action.value,
            modified: Boolean(useRecovery),
            contentType: action.contentType,
            lastModified: action.lastModified || null,
            stale: false,
            staleDismissed: false,
            project: projectForResource(action.resource),
            ...(useRecovery && recovered.virtual ? { virtual: true } : {}),
          }),
        ),
      };
    }

    case BUFFER_READ_FAILURE: {
      const recovered = loadModifiedBuffer(action.resource);
      if (recovered) {
        return handleBufferRehydrate(
          {
            resource: action.resource,
            payload: recovered,
          },
          state,
        );
      }
      const error =
        (action.error && action.error.message) || action.error || 'file not found';
      return {
        ...state,
        buffers: state.buffers.set(
          action.resource,
          new Map({
            error: String(error),
            modified: false,
            project: projectForResource(action.resource),
          }),
        ),
      };
    }

    case BUFFER_REHYDRATE:
      return handleBufferRehydrate(action, state);

    case DIRECTORY_READ_SUCCESS:
      // console.log("splice", state.rootNodes, action.resource, action.value)
      return {
        ...state,
        rootNodes: ensureVirtualNodesFromBuffers(
          spliceDirInfo(state.rootNodes, action.resource, fromJS(action.value.entries)),
          state.buffers,
        ),
      };

    case BUFFER_SAVE_SUCCESS: {
      const existing = state.buffers.get(action.resource);
      if (!existing) {
        return state;
      }
      let savedBuffer = existing
        .set('modified', false)
        .set('stale', false)
        .set('staleDismissed', false);
      if (action.lastModified) {
        savedBuffer = savedBuffer.set('lastModified', action.lastModified);
      }
      if (savedBuffer.has('virtual')) {
        savedBuffer = savedBuffer.delete('virtual');
      }
      clearModifiedBuffer(action.resource);
      return {
        ...state,
        buffers: state.buffers.set(action.resource, savedBuffer),
      };
    }

    case BUFFER_MARK_STALE: {
      const buffer = state.buffers.get(action.resource);
      if (!buffer) {
        return state;
      }
      return {
        ...state,
        buffers: state.buffers.set(
          action.resource,
          buffer.set('stale', true).set('staleDismissed', false),
        ),
      };
    }

    case BUFFER_DISMISS_STALE: {
      const buffer = state.buffers.get(action.resource);
      if (!buffer) {
        return state;
      }
      return {
        ...state,
        buffers: state.buffers.set(action.resource, buffer.set('staleDismissed', true)),
      };
    }

    case BUFFER_CLEAR_STALE: {
      const buffer = state.buffers.get(action.resource);
      if (!buffer) {
        return state;
      }
      return {
        ...state,
        buffers: state.buffers.set(
          action.resource,
          buffer.set('stale', false).set('staleDismissed', false),
        ),
      };
    }

    case BUFFER_SELECT: {
      const opened = openOrReplaceTab(state.tabs, action.resource);
      return {
        ...state,
        tabs: opened.tabs,
        activeBuffer: opened.activeBuffer,
        activeNode: opened.activeBuffer,
      };
    }

    case TAB_PIN:
      return {
        ...state,
        tabs: pinTab(state.tabs, action.resource),
      };

    case TAB_CLOSE: {
      const closed = closeTab(state.tabs, action.resource, state.activeBuffer);
      return {
        ...state,
        tabs: closed.tabs,
        activeBuffer: closed.activeBuffer,
        // Keep explorer selection aligned when the closed tab was the active node.
        activeNode:
          state.activeNode === action.resource ? closed.activeBuffer : state.activeNode,
      };
    }

    case BUFFER_DISCARD: {
      const resource = action.resource;
      const buffer = state.buffers.get(resource);
      clearModifiedBuffer(resource);
      const closed = closeTab(state.tabs, resource, state.activeBuffer);
      let { rootNodes } = state;
      if (buffer && buffer.get('virtual')) {
        const childPath = keyPathForResource(rootNodes, resource);
        if (childPath) {
          rootNodes = rootNodes.removeIn(childPath);
        }
      }
      return {
        ...state,
        rootNodes,
        tabs: closed.tabs,
        activeBuffer: closed.activeBuffer,
        activeNode: state.activeNode === resource ? closed.activeBuffer : state.activeNode,
        buffers: state.buffers.delete(resource),
      };
    }

    case PLAY_SCRIPT_SELECT: {
      if (!action.project) {
        return state;
      }
      if (!action.resource) {
        return {
          ...state,
          playScripts: state.playScripts.delete(action.project),
        };
      }
      return {
        ...state,
        playScripts: state.playScripts.set(action.project, action.resource),
      };
    }

    case BUFFER_CHANGE:
      return handleBufferChange(action, state);

    case SCRIPT_NEW:
      return handleScriptNew(action, state);

    case SCRIPT_DUPLICATE:
      return handleScriptDuplicate(action, state);

    case RESOURCE_DELETE_SUCCESS:
      return handleResourceDeleteSuccess(action, state);

    case RESOURCE_RENAME_SUCCESS:
      return handleResourceRenameSuccess(action, state);

    case DIRECTORY_CREATE_SUCCESS:
      return handleDirectoryCreateSuccess(action, state);

    case TOOL_INVOKE:
      console.log('tool invoke => ', action.name);
      return state;

    case EXPLORER_ACTIVE_NODE:
      return { ...state, activeNode: action.node.url };

    case EXPLORER_TOGGLE_NODE:
      if (action.toggled) {
        return { ...state, expandedNodes: state.expandedNodes.add(action.node.url) };
      }
      return { ...state, expandedNodes: state.expandedNodes.delete(action.node.url) };

    case EXPLORER_REVEAL_NODE_BY_URL:
      return { ...state, expandedNodes: state.expandedNodes.add(action.url) };

    case EXPLORER_EXPAND_URLS: {
      const urls = action.urls || [];
      if (urls.length === 0) {
        return state;
      }
      return {
        ...state,
        expandedNodes: state.expandedNodes.union(urls),
      };
    }

    default:
      return state;
  }
};

export default edit;

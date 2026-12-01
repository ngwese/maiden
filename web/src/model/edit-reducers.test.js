// import rewire from 'rewire';
import { List, Map, Set, fromJS } from 'immutable';
import scripts from './edit-reducers';
import {
  BUFFER_READ_SUCCESS,
  BUFFER_READ_FAILURE,
  BUFFER_REHYDRATE,
  BUFFER_SAVE_SUCCESS,
  BUFFER_MARK_STALE,
  BUFFER_DISMISS_STALE,
  BUFFER_CLEAR_STALE,
  BUFFER_CHANGE,
  BUFFER_SELECT,
  TAB_PIN,
  TAB_CLOSE,
  BUFFER_DISCARD,
  SCRIPT_NEW,
  RESOURCE_RENAME_SUCCESS,
  RESOURCE_DELETE_SUCCESS,
  DIRECTORY_READ_SUCCESS,
  EXPLORER_EXPAND_URLS,
} from './edit-actions';
import { loadModifiedBuffer, saveModifiedBuffer } from './buffer-storage';

beforeEach(() => {
  window.localStorage.clear();
});

it('initial state should have empty list', () => {
  const state = scripts(undefined, { type: '@@INIT' });
  expect(state.rootNodes).toEqual(new List());
  expect(state.buffers).toEqual(new Map());
  expect(state.tabs).toEqual(new List());
  expect(state.expandedNodes).toEqual(new Set());
});

it('BUFFER_SELECT opens an ephemeral tab and replaces it on the next select', () => {
  let state = scripts(undefined, { type: '@@INIT' });
  state = scripts(state, { type: BUFFER_SELECT, resource: '/api/v1/dust/code/a.lua' });
  expect(state.tabs.size).toBe(1);
  expect(state.tabs.getIn([0, 'pinned'])).toBe(false);
  expect(state.activeBuffer).toBe('/api/v1/dust/code/a.lua');
  expect(state.activeNode).toBe('/api/v1/dust/code/a.lua');

  state = scripts(state, { type: BUFFER_SELECT, resource: '/api/v1/dust/code/b.lua' });
  expect(state.tabs.size).toBe(1);
  expect(state.tabs.getIn([0, 'resource'])).toBe('/api/v1/dust/code/b.lua');
  expect(state.activeBuffer).toBe('/api/v1/dust/code/b.lua');
  expect(state.activeNode).toBe('/api/v1/dust/code/b.lua');
});

it('TAB_PIN and TAB_CLOSE keep the buffer map intact', () => {
  const resource = '/api/v1/dust/code/a.lua';
  let state = scripts(undefined, { type: '@@INIT' });
  state = scripts(state, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  state = scripts(state, { type: BUFFER_SELECT, resource });
  state = scripts(state, { type: TAB_PIN, resource });
  expect(state.tabs.getIn([0, 'pinned'])).toBe(true);

  state = scripts(state, { type: TAB_CLOSE, resource });
  expect(state.tabs.size).toBe(0);
  expect(state.activeBuffer).toBeUndefined();
  expect(state.buffers.has(resource)).toBe(true);
});

it('TAB_CLOSE moves explorer selection to the next active buffer', () => {
  const closed = '/api/v1/dust/code/a.lua';
  const remaining = '/api/v1/dust/code/b.lua';
  let state = scripts(undefined, { type: '@@INIT' });
  state = {
    ...state,
    tabs: new List([
      new Map({ resource: closed, pinned: true }),
      new Map({ resource: remaining, pinned: true }),
    ]),
    activeBuffer: closed,
    activeNode: closed,
  };

  state = scripts(state, { type: TAB_CLOSE, resource: closed });
  expect(state.activeBuffer).toBe(remaining);
  expect(state.activeNode).toBe(remaining);
});

it('BUFFER_DISCARD reverts modified buffer and clears recovery', () => {
  const resource = '/api/v1/dust/code/a.lua';
  const remaining = '/api/v1/dust/code/b.lua';
  saveModifiedBuffer(resource, { value: 'dirty', name: 'a.lua' });
  let state = scripts(undefined, { type: '@@INIT' });
  state = {
    ...state,
    tabs: new List([
      new Map({ resource, pinned: true }),
      new Map({ resource: remaining, pinned: true }),
    ]),
    activeBuffer: resource,
    activeNode: resource,
    buffers: new Map({
      [resource]: new Map({ value: 'dirty', modified: true }),
      [remaining]: new Map({ value: 'ok', modified: false }),
    }),
  };

  state = scripts(state, { type: BUFFER_DISCARD, resource });
  expect(state.buffers.has(resource)).toBe(false);
  expect(state.tabs.size).toBe(1);
  expect(state.activeBuffer).toBe(remaining);
  expect(state.activeNode).toBe(remaining);
  expect(loadModifiedBuffer(resource)).toBeNull();
});

it('BUFFER_DISCARD removes virtual explorer nodes', () => {
  const resource = '/api/v1/dust/code/awake/draft.lua';
  let state = scripts(undefined, { type: '@@INIT' });
  state = {
    ...state,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [{ name: 'draft.lua', url: resource, virtual: true }],
              },
            ],
          },
        ],
      },
    ]),
    tabs: new List([new Map({ resource, pinned: false })]),
    activeBuffer: resource,
    buffers: new Map({
      [resource]: new Map({ value: '-- draft', modified: true, virtual: true }),
    }),
  };

  state = scripts(state, { type: BUFFER_DISCARD, resource });
  expect(state.buffers.has(resource)).toBe(false);
  expect(state.tabs.size).toBe(0);
  const awake = state.rootNodes.getIn([0, 'children', 0, 'children', 0, 'children']);
  expect(awake.some((n) => n.get('url') === resource)).toBe(false);
});

it('EXPLORER_EXPAND_URLS unions urls into expandedNodes in one update', () => {
  let state = scripts(undefined, { type: '@@INIT' });
  state = scripts(state, {
    type: EXPLORER_EXPAND_URLS,
    urls: ['/api/v1/dust', '/api/v1/dust/code'],
  });
  expect(state.expandedNodes.has('/api/v1/dust')).toBe(true);
  expect(state.expandedNodes.has('/api/v1/dust/code')).toBe(true);
});

it('BUFFER_READ_SUCCESS stores lastModified and clears stale flags', () => {
  const resource = '/api/v1/dust/code/a.lua';
  const state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  const buffer = state.buffers.get(resource);
  expect(buffer.get('lastModified')).toBe('Sun, 06 Nov 1994 08:49:37 GMT');
  expect(buffer.get('stale')).toBe(false);
  expect(buffer.get('staleDismissed')).toBe(false);
  expect(buffer.get('modified')).toBe(false);
  expect(buffer.get('project')).toBe('a');
});

it('BUFFER_READ_SUCCESS tags project for nested project paths', () => {
  const resource = '/api/v1/dust/code/awake/lib/x.lua';
  const state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  expect(state.buffers.get(resource).get('project')).toBe('awake');
});

it('BUFFER_READ_FAILURE stores an error buffer so loading can end', () => {
  const resource = '/api/v1/dust/code/missing.lua';
  const state = scripts(undefined, {
    type: BUFFER_READ_FAILURE,
    resource,
    error: 'Not Found',
  });
  const buffer = state.buffers.get(resource);
  expect(buffer.get('error')).toBe('Not Found');
  expect(buffer.get('modified')).toBe(false);
  expect(buffer.get('project')).toBe('missing');
});

it('stale mark, dismiss, and clear update buffer flags', () => {
  const resource = '/api/v1/dust/code/a.lua';
  let state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  state = scripts(state, { type: BUFFER_MARK_STALE, resource });
  expect(state.buffers.get(resource).get('stale')).toBe(true);
  expect(state.buffers.get(resource).get('staleDismissed')).toBe(false);

  state = scripts(state, { type: BUFFER_DISMISS_STALE, resource });
  expect(state.buffers.get(resource).get('staleDismissed')).toBe(true);

  state = scripts(state, { type: BUFFER_CLEAR_STALE, resource });
  expect(state.buffers.get(resource).get('stale')).toBe(false);
  expect(state.buffers.get(resource).get('staleDismissed')).toBe(false);
});

it('BUFFER_SAVE_SUCCESS updates lastModified and clears stale', () => {
  const resource = '/api/v1/dust/code/a.lua';
  let state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  state = scripts(state, { type: BUFFER_MARK_STALE, resource });
  state = scripts(state, {
    type: BUFFER_SAVE_SUCCESS,
    resource,
    lastModified: 'Mon, 07 Nov 1994 08:49:37 GMT',
  });
  const buffer = state.buffers.get(resource);
  expect(buffer.get('lastModified')).toBe('Mon, 07 Nov 1994 08:49:37 GMT');
  expect(buffer.get('stale')).toBe(false);
  expect(buffer.get('modified')).toBe(false);
});

it('SCRIPT_NEW beside a project file tags the new buffer with that project', () => {
  const sibling = '/api/v1/dust/code/awake/awake.lua';
  const initial = {
    activeBuffer: sibling,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [{ name: 'awake.lua', url: sibling }],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map(),
    activeNode: sibling,
    expandedNodes: new Set(),
  };

  const state = scripts(initial, {
    type: SCRIPT_NEW,
    siblingResource: sibling,
    value: '-- new',
    name: 'helper.lua',
    category: 'dust',
  });

  const newResource = '/api/v1/dust/code/awake/helper.lua';
  expect(state.buffers.has(newResource)).toBe(true);
  expect(state.buffers.get(newResource).get('project')).toBe('awake');
  expect(state.buffers.get(newResource).get('virtual')).toBe(true);
  expect(state.activeBuffer).toBe(newResource);
  expect(state.activeNode).toBe(newResource);
  expect(loadModifiedBuffer(newResource).value).toBe('-- new');
  expect(loadModifiedBuffer(newResource).virtual).toBe(true);
});

it('BUFFER_CHANGE keeps the existing project tag', () => {
  const resource = '/api/v1/dust/code/awake/awake.lua';
  let state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  expect(state.buffers.get(resource).get('project')).toBe('awake');

  state = scripts(state, {
    type: BUFFER_CHANGE,
    resource,
    value: 'print(2)',
  });
  expect(state.buffers.get(resource).get('project')).toBe('awake');
  expect(state.buffers.get(resource).get('modified')).toBe(true);
});

it('RESOURCE_RENAME_SUCCESS on a directory rewrites descendants and retags project', () => {
  const oldDir = '/api/v1/dust/code/awake';
  const newDir = '/api/v1/dust/code/awake2';
  const oldMain = `${oldDir}/awake.lua`;
  const oldLib = `${oldDir}/lib/x.lua`;
  const oldLibDir = `${oldDir}/lib`;
  const sibling = '/api/v1/dust/code/other/y.lua';
  const samePrefix = '/api/v1/dust/code/awake-extra/file.lua';

  const initial = {
    activeBuffer: oldLib,
    activeNode: oldDir,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: oldDir,
                children: [
                  { name: 'awake.lua', url: oldMain },
                  {
                    name: 'lib',
                    url: oldLibDir,
                    children: [{ name: 'x.lua', url: oldLib }],
                  },
                ],
              },
              {
                name: 'awake-extra',
                url: '/api/v1/dust/code/awake-extra',
                children: [{ name: 'file.lua', url: samePrefix }],
              },
              {
                name: 'other',
                url: '/api/v1/dust/code/other',
                children: [{ name: 'y.lua', url: sibling }],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map({
      [oldMain]: new Map({ project: 'awake', value: 'main' }),
      [oldLib]: new Map({ project: 'awake', value: 'lib' }),
      [sibling]: new Map({ project: 'other', value: 'y' }),
      [samePrefix]: new Map({ project: 'awake-extra', value: 'extra' }),
    }),
    expandedNodes: new Set([oldDir, oldLibDir]),
  };

  const state = scripts(initial, {
    type: RESOURCE_RENAME_SUCCESS,
    resource: oldDir,
    newName: 'awake2',
    newResource: newDir,
  });

  expect(state.buffers.has(oldMain)).toBe(false);
  expect(state.buffers.has(oldLib)).toBe(false);
  expect(state.buffers.get(`${newDir}/awake.lua`).get('project')).toBe('awake2');
  expect(state.buffers.get(`${newDir}/lib/x.lua`).get('project')).toBe('awake2');
  expect(state.buffers.get(sibling).get('project')).toBe('other');
  expect(state.buffers.get(samePrefix).get('project')).toBe('awake-extra');

  expect(state.activeBuffer).toBe(`${newDir}/lib/x.lua`);
  expect(state.expandedNodes.has(newDir)).toBe(true);
  expect(state.expandedNodes.has(`${newDir}/lib`)).toBe(true);
  expect(state.expandedNodes.has(oldDir)).toBe(false);

  const awakeNode = state.rootNodes
    .getIn([0, 'children', 0, 'children'])
    .find((n) => n.get('name') === 'awake2');
  expect(awakeNode.get('url')).toBe(newDir);
  const mainNode = awakeNode.get('children').find((n) => n.get('name') === 'awake.lua');
  expect(mainNode.get('url')).toBe(`${newDir}/awake.lua`);
  const libNode = awakeNode.get('children').find((n) => n.get('name') === 'lib');
  expect(libNode.get('url')).toBe(`${newDir}/lib`);
  expect(libNode.getIn(['children', 0, 'url'])).toBe(`${newDir}/lib/x.lua`);

  // Directory rename must not insert an undefined buffer at the directory URL.
  expect(state.buffers.has(newDir)).toBe(false);
});

it('RESOURCE_RENAME_SUCCESS on a file moves only that buffer', () => {
  const resource = '/api/v1/dust/code/awake/old.lua';
  const newResource = '/api/v1/dust/code/awake/new.lua';
  const other = '/api/v1/dust/code/awake/other.lua';

  const initial = {
    activeBuffer: resource,
    activeNode: resource,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [
                  { name: 'old.lua', url: resource },
                  { name: 'other.lua', url: other },
                ],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map({
      [resource]: new Map({ project: 'awake', value: 'old' }),
      [other]: new Map({ project: 'awake', value: 'other' }),
    }),
    expandedNodes: new Set(['/api/v1/dust/code/awake']),
  };

  const state = scripts(initial, {
    type: RESOURCE_RENAME_SUCCESS,
    resource,
    newName: 'new.lua',
    newResource,
  });

  expect(state.buffers.has(resource)).toBe(false);
  expect(state.buffers.get(newResource).get('project')).toBe('awake');
  expect(state.buffers.get(newResource).get('value')).toBe('old');
  expect(state.buffers.get(other).get('value')).toBe('other');
  expect(state.activeBuffer).toBe(newResource);
  expect(state.expandedNodes.has('/api/v1/dust/code/awake')).toBe(true);
});

it('BUFFER_CHANGE persists modified buffer contents to localStorage', () => {
  const resource = '/api/v1/dust/code/awake/a.lua';
  let state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  state = scripts(state, {
    type: BUFFER_CHANGE,
    resource,
    value: 'print(2)',
  });
  expect(state.buffers.get(resource).get('modified')).toBe(true);
  expect(loadModifiedBuffer(resource).value).toBe('print(2)');
});

it('BUFFER_SAVE_SUCCESS clears localStorage recovery', () => {
  const resource = '/api/v1/dust/code/awake/a.lua';
  let state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });
  state = scripts(state, { type: BUFFER_CHANGE, resource, value: 'print(2)' });
  expect(loadModifiedBuffer(resource)).not.toBeNull();

  state = scripts(state, {
    type: BUFFER_SAVE_SUCCESS,
    resource,
    lastModified: 'Mon, 07 Nov 1994 08:49:37 GMT',
  });
  expect(loadModifiedBuffer(resource)).toBeNull();
  expect(state.buffers.get(resource).get('modified')).toBe(false);
});

it('BUFFER_READ_SUCCESS reconnects recovered edits over server content', () => {
  const resource = '/api/v1/dust/code/awake/a.lua';
  saveModifiedBuffer(resource, {
    value: 'print("local")',
    contentType: 'text/utf-8',
    name: 'a.lua',
  });

  const state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print("server")',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });

  expect(state.buffers.get(resource).get('value')).toBe('print("local")');
  expect(state.buffers.get(resource).get('modified')).toBe(true);
  expect(state.buffers.get(resource).get('lastModified')).toBe('Sun, 06 Nov 1994 08:49:37 GMT');
});

it('BUFFER_READ_SUCCESS clears recovery when it matches server content', () => {
  const resource = '/api/v1/dust/code/awake/a.lua';
  saveModifiedBuffer(resource, {
    value: 'print(1)',
    contentType: 'text/utf-8',
    name: 'a.lua',
  });

  const state = scripts(undefined, {
    type: BUFFER_READ_SUCCESS,
    resource,
    value: 'print(1)',
    contentType: 'text/plain',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
  });

  expect(state.buffers.get(resource).get('modified')).toBe(false);
  expect(loadModifiedBuffer(resource)).toBeNull();
});

it('BUFFER_READ_FAILURE restores recovered virtual buffer instead of error', () => {
  const resource = '/api/v1/dust/code/awake/untitled.lua';
  saveModifiedBuffer(resource, {
    value: '-- draft',
    contentType: 'text/utf-8',
    virtual: true,
    name: 'untitled.lua',
  });

  const initial = {
    activeBuffer: undefined,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map(),
    activeNode: undefined,
    expandedNodes: new Set(),
  };

  const state = scripts(initial, {
    type: BUFFER_READ_FAILURE,
    resource,
    error: 'Not Found',
  });

  expect(state.buffers.get(resource).get('value')).toBe('-- draft');
  expect(state.buffers.get(resource).get('modified')).toBe(true);
  expect(state.buffers.get(resource).get('virtual')).toBe(true);
  expect(state.buffers.get(resource).has('error')).toBe(false);
});

it('BUFFER_REHYDRATE inserts virtual node and modified buffer', () => {
  const resource = '/api/v1/dust/code/awake/draft.lua';
  const initial = {
    activeBuffer: undefined,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map(),
    activeNode: undefined,
    expandedNodes: new Set(),
  };

  const state = scripts(initial, {
    type: BUFFER_REHYDRATE,
    resource,
    payload: {
      value: '-- recovered',
      contentType: 'text/utf-8',
      virtual: true,
      name: 'draft.lua',
      lastModified: null,
    },
  });

  expect(state.buffers.get(resource).get('value')).toBe('-- recovered');
  expect(state.buffers.get(resource).get('modified')).toBe(true);
  expect(state.buffers.get(resource).get('virtual')).toBe(true);
  const awakeChildren = state.rootNodes.getIn([0, 'children', 0, 'children', 0, 'children']);
  expect(awakeChildren.some((n) => n.get('url') === resource && n.get('virtual'))).toBe(true);
});

it('BUFFER_REHYDRATE does not insert a loose dust child when parent is missing', () => {
  const resource = '/api/v1/dust/code/awake/draft.lua';
  const initial = {
    activeBuffer: undefined,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [],
          },
        ],
      },
    ]),
    buffers: new Map(),
    activeNode: undefined,
    expandedNodes: new Set(),
  };

  const state = scripts(initial, {
    type: BUFFER_REHYDRATE,
    resource,
    payload: {
      value: '-- recovered',
      contentType: 'text/utf-8',
      virtual: true,
      name: 'draft.lua',
      lastModified: null,
    },
  });

  expect(state.buffers.get(resource).get('value')).toBe('-- recovered');
  const dustChildren = state.rootNodes.getIn([0, 'children']);
  expect(dustChildren.some((n) => n.get('url') === resource)).toBe(false);
  expect(dustChildren.every((n) => n.has('children'))).toBe(true);
});

it('BUFFER_REHYDRATE moves a misplaced loose virtual node under its parent', () => {
  const resource = '/api/v1/dust/code/awake/draft.lua';
  const initial = {
    activeBuffer: undefined,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [],
              },
            ],
          },
          { name: 'draft.lua', url: resource, virtual: true },
        ],
      },
    ]),
    buffers: new Map(),
    activeNode: undefined,
    expandedNodes: new Set(),
  };

  const state = scripts(initial, {
    type: BUFFER_REHYDRATE,
    resource,
    payload: {
      value: '-- recovered',
      contentType: 'text/utf-8',
      virtual: true,
      name: 'draft.lua',
      lastModified: null,
    },
  });

  const dustChildren = state.rootNodes.getIn([0, 'children']);
  expect(dustChildren.some((n) => n.get('url') === resource)).toBe(false);
  const awakeChildren = state.rootNodes.getIn([0, 'children', 0, 'children', 0, 'children']);
  expect(awakeChildren.some((n) => n.get('url') === resource && n.get('virtual'))).toBe(true);
});

it('DIRECTORY_READ_SUCCESS reattaches nested virtual nodes wiped by ancestor refresh', () => {
  const resource = '/api/v1/dust/code/awake/draft.lua';
  const code = '/api/v1/dust/code';
  const awake = '/api/v1/dust/code/awake';
  const initial = {
    activeBuffer: resource,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: code,
            children: [
              {
                name: 'awake',
                url: awake,
                children: [{ name: 'draft.lua', url: resource, virtual: true }],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map({
      [resource]: new Map({
        value: '-- recovered',
        modified: true,
        virtual: true,
        contentType: 'text/utf-8',
      }),
    }),
    activeNode: resource,
    expandedNodes: new Set(),
  };

  // Refreshing `code` replaces the awake dir node and would drop nested virtuals.
  const state = scripts(initial, {
    type: DIRECTORY_READ_SUCCESS,
    resource: code,
    value: {
      entries: [{ name: 'awake', url: awake, children: [{ name: 'awake.lua', url: `${awake}/awake.lua` }] }],
    },
  });

  const awakeChildren = state.rootNodes.getIn([0, 'children', 0, 'children', 0, 'children']);
  expect(awakeChildren.some((n) => n.get('url') === `${awake}/awake.lua`)).toBe(true);
  expect(awakeChildren.some((n) => n.get('url') === resource && n.get('virtual'))).toBe(true);
});

it('RESOURCE_DELETE_SUCCESS clears localStorage recovery for real files', () => {
  const resource = '/api/v1/dust/code/awake/a.lua';
  saveModifiedBuffer(resource, { value: 'x', name: 'a.lua' });

  const initial = {
    activeBuffer: resource,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [{ name: 'a.lua', url: resource }],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map({
      [resource]: new Map({ value: 'x', modified: true }),
    }),
    activeNode: resource,
    expandedNodes: new Set(),
  };

  scripts(initial, { type: RESOURCE_DELETE_SUCCESS, resource });
  expect(loadModifiedBuffer(resource)).toBeNull();
});

it('RESOURCE_DELETE_SUCCESS clears localStorage recovery for virtual files', () => {
  const resource = '/api/v1/dust/code/awake/untitled.lua';
  saveModifiedBuffer(resource, {
    value: '-- draft',
    name: 'untitled.lua',
    virtual: true,
  });

  const initial = {
    activeBuffer: resource,
    rootNodes: fromJS([
      {
        name: 'dust',
        url: '/api/v1/dust',
        children: [
          {
            name: 'code',
            url: '/api/v1/dust/code',
            children: [
              {
                name: 'awake',
                url: '/api/v1/dust/code/awake',
                children: [{ name: 'untitled.lua', url: resource, virtual: true }],
              },
            ],
          },
        ],
      },
    ]),
    buffers: new Map({
      [resource]: new Map({
        value: '-- draft',
        modified: true,
        virtual: true,
      }),
    }),
    activeNode: resource,
    expandedNodes: new Set(),
  };

  const state = scripts(initial, { type: RESOURCE_DELETE_SUCCESS, resource });
  expect(loadModifiedBuffer(resource)).toBeNull();
  expect(state.buffers.has(resource)).toBe(false);
});

// TODO: figure out how to test the internal functions

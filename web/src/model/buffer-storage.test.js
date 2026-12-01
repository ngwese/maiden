import {
  saveModifiedBuffer,
  loadModifiedBuffer,
  clearModifiedBuffer,
  listModifiedBuffers,
  renameModifiedBuffer,
} from './buffer-storage';

beforeEach(() => {
  window.localStorage.clear();
});

it('saveModifiedBuffer and loadModifiedBuffer round-trip payload', () => {
  const resource = '/api/v1/dust/code/awake/a.lua';
  saveModifiedBuffer(resource, {
    value: 'print(1)',
    contentType: 'text/utf-8',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
    virtual: false,
    name: 'a.lua',
  });

  expect(loadModifiedBuffer(resource)).toEqual({
    value: 'print(1)',
    contentType: 'text/utf-8',
    lastModified: 'Sun, 06 Nov 1994 08:49:37 GMT',
    virtual: false,
    name: 'a.lua',
  });
});

it('clearModifiedBuffer removes the recovery entry', () => {
  const resource = '/api/v1/dust/code/awake/a.lua';
  saveModifiedBuffer(resource, { value: 'x', name: 'a.lua' });
  clearModifiedBuffer(resource);
  expect(loadModifiedBuffer(resource)).toBeNull();
});

it('listModifiedBuffers returns all recovery entries', () => {
  saveModifiedBuffer('/api/v1/dust/code/a.lua', { value: 'a', name: 'a.lua' });
  saveModifiedBuffer('/api/v1/dust/code/b.lua', {
    value: 'b',
    name: 'b.lua',
    virtual: true,
  });

  const listed = listModifiedBuffers().sort((x, y) => x.resource.localeCompare(y.resource));
  expect(listed).toHaveLength(2);
  expect(listed[0].resource).toBe('/api/v1/dust/code/a.lua');
  expect(listed[0].value).toBe('a');
  expect(listed[1].resource).toBe('/api/v1/dust/code/b.lua');
  expect(listed[1].virtual).toBe(true);
});

it('renameModifiedBuffer moves recovery to the new resource', () => {
  const from = '/api/v1/dust/code/awake/old.lua';
  const to = '/api/v1/dust/code/awake/new.lua';
  saveModifiedBuffer(from, { value: 'body', name: 'old.lua', virtual: true });

  renameModifiedBuffer(from, to, 'new.lua');

  expect(loadModifiedBuffer(from)).toBeNull();
  expect(loadModifiedBuffer(to)).toEqual({
    value: 'body',
    contentType: 'text/utf-8',
    lastModified: null,
    virtual: true,
    name: 'new.lua',
  });
});

it('saveModifiedBuffer ignores non-string values', () => {
  saveModifiedBuffer('/api/v1/dust/code/a.lua', { value: { nope: true } });
  expect(loadModifiedBuffer('/api/v1/dust/code/a.lua')).toBeNull();
});

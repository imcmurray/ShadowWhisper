import { describe, it, beforeEach, afterEach, mock } from 'node:test';
import assert from 'node:assert/strict';

import worker, { SignalingRoom } from './worker.js';

const KEY_ID = 'key-id-123';
const API_TOKEN = 'SECRET-API-TOKEN-zzz';
const USERNAME = 'SECRET-USERNAME-abc';
const CREDENTIAL = 'SECRET-CREDENTIAL-def';
const BODY_MARKER = 'SECRET-BODY-MARKER';
const URLS = ['turn:turn.example.test:3478?transport=udp', 'turns:turn.example.test:5349'];
const HOUR = 3_600_000;
const START = 1_800_000_000_000;

const ENV = { TURN_KEY_ID: KEY_ID, TURN_KEY_API_TOKEN: API_TOKEN };

const goodBody = () => ({
  iceServers: { urls: [...URLS], username: USERNAME, credential: CREDENTIAL, extra: BODY_MARKER },
  other: BODY_MARKER,
});

const json = (body, status = 200) =>
  new Response(typeof body === 'string' ? body : JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });

class FakeStorage {
  constructor() {
    this.map = new Map();
    this.alarmAt = null;
    this.failGet = false;
    this.failPut = false;
  }
  async get(key) {
    if (this.failGet) throw new Error('get failed');
    const v = this.map.get(key);
    return v === undefined ? undefined : structuredClone(v);
  }
  async put(key, value) {
    if (this.failPut) throw new Error('put failed');
    this.map.set(key, structuredClone(value));
  }
  async setAlarm(t) {
    this.alarmAt = t instanceof Date ? t.getTime() : t;
  }
  async deleteAll() {
    this.map.clear();
  }
}

const makeRoom = (storage = new FakeStorage(), env = ENV) => new SignalingRoom({ storage }, env);

function makePeer() {
  const sent = [];
  const ws = { sent, send: (data) => sent.push(JSON.parse(data)) };
  return { id: null, ws };
}

const types = (peer) => peer.ws.sent.map((m) => m.type);
const msg = (peer, type) => peer.ws.sent.find((m) => m.type === type);
const join = (room, peer, peerId) => room.handleMessage(peer, { type: 'join', peerId });

// Lets all pending microtasks and already-due I/O callbacks run.
async function flush() {
  for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r));
}

let originalFetch;
let fetchCalls;
let fetchImpl;
let logged;
const consoleMethods = ['log', 'error', 'warn', 'info', 'debug', 'trace'];

beforeEach(() => {
  originalFetch = globalThis.fetch;
  fetchCalls = [];
  fetchImpl = async () => json(goodBody(), 201);
  globalThis.fetch = (url, init) => {
    fetchCalls.push({ url: String(url), init });
    return fetchImpl(url, init);
  };
  logged = [];
  for (const m of consoleMethods) {
    mock.method(console, m, (...args) => {
      logged.push(
        args
          .map((a) => (a instanceof Error ? `${a.message}\n${a.stack}` : typeof a === 'string' ? a : JSON.stringify(a)))
          .join(' '),
      );
    });
  }
});

afterEach(() => {
  mock.timers.reset();
  mock.restoreAll();
  globalThis.fetch = originalFetch;
});

function assertNoSecrets() {
  const all = logged.join('\n');
  for (const s of [USERNAME, CREDENTIAL, API_TOKEN, BODY_MARKER]) {
    assert.ok(!all.includes(s), `console output contains ${s}: ${all}`);
  }
}

function assertNullJoin(peer) {
  assert.deepEqual(types(peer), ['ice-servers', 'peers']);
  assert.deepEqual(peer.ws.sent[0], { type: 'ice-servers', iceServers: null });
}

describe('AC1 /turn-credentials is gone', () => {
  for (const method of ['GET', 'POST', 'OPTIONS', 'PUT', 'DELETE', 'HEAD']) {
    it(`${method} returns 410 without calling fetch`, async () => {
      const res = await worker.fetch(new Request('https://w.example.test/turn-credentials', { method }), ENV);
      assert.equal(res.status, 410);
      assert.equal(res.headers.get('Content-Type'), 'application/json');
      assert.equal(res.headers.get('Access-Control-Allow-Origin'), '*');
      if (method !== 'HEAD') {
        const body = await res.json();
        assert.deepEqual(body, { error: 'Gone' });
      }
      assert.equal(fetchCalls.length, 0);
    });
  }
});

describe('AC2-5 joining', () => {
  it('AC2 sends exactly ice-servers then peers, forwarding only three fields', async () => {
    const room = makeRoom();
    const a = makePeer();
    await join(room, a, 'a');
    assert.deepEqual(types(a), ['ice-servers', 'peers']);
    assert.deepEqual(a.ws.sent[0], {
      type: 'ice-servers',
      iceServers: { urls: URLS, username: USERNAME, credential: CREDENTIAL },
    });
    assert.deepEqual(msg(a, 'peers').peers, []);
  });

  it('AC3 makes exactly one POST with bearer token and ttl 7200', async () => {
    await join(makeRoom(), makePeer(), 'a');
    assert.equal(fetchCalls.length, 1);
    const { url, init } = fetchCalls[0];
    assert.equal(url, `https://rtc.live.cloudflare.com/v1/turn/keys/${KEY_ID}/credentials/generate`);
    assert.equal(init.method, 'POST');
    assert.equal(new Headers(init.headers).get('Authorization'), `Bearer ${API_TOKEN}`);
    assert.equal(new Headers(init.headers).get('Content-Type'), 'application/json');
    assert.deepEqual(JSON.parse(init.body), { ttl: 7200 });
  });

  it('AC4 others get peer-joined but never another join\'s ice-servers', async () => {
    const room = makeRoom();
    const a = makePeer();
    const b = makePeer();
    await join(room, a, 'a');
    a.ws.sent.length = 0;
    await join(room, b, 'b');
    assert.deepEqual(types(a), ['peer-joined']);
    assert.equal(a.ws.sent[0].peerId, 'b');
    assert.deepEqual(types(b), ['ice-servers', 'peers']);
    assert.deepEqual(msg(b, 'peers').peers, ['a']);
  });

  it('AC5 join without peerId gets Missing peerId and no request', async () => {
    const storage = new FakeStorage();
    const p = makePeer();
    await makeRoom(storage).handleMessage(p, { type: 'join' });
    await flush();
    assert.deepEqual(p.ws.sent, [{ type: 'error', message: 'Missing peerId' }]);
    assert.equal(fetchCalls.length, 0);
    assert.equal(storage.map.size, 0);
  });

  it('AC5 second join on a joined socket gets Already joined, state unchanged', async () => {
    const room = makeRoom();
    const a = makePeer();
    await join(room, a, 'a');
    a.ws.sent.length = 0;
    await join(room, a, 'other');
    await flush();
    assert.deepEqual(a.ws.sent, [{ type: 'error', message: 'Already joined' }]);
    assert.equal(fetchCalls.length, 1);
    const b = makePeer();
    await join(room, b, 'b');
    assert.deepEqual(msg(b, 'peers').peers, ['a']);
  });

  it('AC5 second join on a waiting socket gets Already joined, first join still completes', async () => {
    let release;
    fetchImpl = () => new Promise((r) => { release = r; });
    const room = makeRoom();
    const a = makePeer();
    const first = join(room, a, 'a');
    await flush();
    await join(room, a, 'a2');
    assert.deepEqual(a.ws.sent, [{ type: 'error', message: 'Already joined' }]);
    assert.equal(fetchCalls.length, 1);
    release(json(goodBody()));
    await first;
    assert.deepEqual(types(a), ['error', 'ice-servers', 'peers']);
    fetchImpl = async () => json(goodBody());
    const b = makePeer();
    await join(room, b, 'b');
    assert.deepEqual(msg(b, 'peers').peers, ['a']);
  });

  it('Behaviour 4: a waiting socket is not in the room and does not block others', async () => {
    let release;
    fetchImpl = () => new Promise((r) => { release = r; });
    const room = makeRoom();
    const a = makePeer();
    const first = join(room, a, 'a');
    await flush();

    fetchImpl = async () => json(goodBody());
    const b = makePeer();
    await join(room, b, 'b');
    assert.deepEqual(msg(b, 'peers').peers, []);
    assert.deepEqual(types(a), []);

    b.ws.sent.length = 0;
    await room.handleMessage(b, { type: 'offer', targetPeerId: 'a', payload: {} });
    assert.ok(!types(a).includes('offer'));
    assert.deepEqual(types(b), ['error']);
    b.ws.sent.length = 0;

    await room.handleMessage(a, { type: 'offer', targetPeerId: 'b', payload: {} });
    assert.deepEqual(a.ws.sent, [{ type: 'error', message: 'Not joined yet' }]);
    assert.ok(!types(b).includes('offer'));

    release(json(goodBody()));
    await first;
    assert.deepEqual(msg(a, 'peers').peers, ['b']);
    assert.ok(types(b).includes('peer-joined'));
  });
});

describe('AC6 Cloudflare failures still join', () => {
  const ice = (over) => ({ iceServers: { urls: URLS, username: USERNAME, credential: CREDENTIAL, ...over } });
  const cases = {
    'fetch rejects': async () => { throw new Error(`boom ${API_TOKEN} ${BODY_MARKER}`); },
    'fetch throws synchronously': () => { throw new Error(`boom ${API_TOKEN}`); },
    'status 500': async () => json(`${BODY_MARKER} ${CREDENTIAL}`, 500),
    'status 401 with a valid body': async () => json(goodBody(), 401),
    'invalid JSON': async () => json(`{"${BODY_MARKER}": `),
    'body null': async () => json('null'),
    'no iceServers': async () => json({ x: BODY_MARKER }),
    'iceServers is an array': async () => json({ iceServers: [ice().iceServers] }),
    'urls is a string': async () => json(ice({ urls: 'turn:x' })),
    'urls is empty': async () => json(ice({ urls: [] })),
    'urls has a number': async () => json(ice({ urls: ['turn:x', 5] })),
    'username missing': async () => json(ice({ username: undefined })),
    'username empty': async () => json(ice({ username: '' })),
    'username number': async () => json(ice({ username: 7 })),
    'credential missing': async () => json(ice({ credential: undefined })),
    'credential empty': async () => json(ice({ credential: '' })),
    'credential object': async () => json(ice({ credential: {} })),
  };
  for (const [name, impl] of Object.entries(cases)) {
    it(`${name}: null credentials, peers, visible to later joiners, no secrets logged`, async () => {
      fetchImpl = impl;
      const room = makeRoom();
      const a = makePeer();
      await join(room, a, 'a');
      assertNullJoin(a);
      assert.equal(fetchCalls.length, 1, 'no retry');
      const b = makePeer();
      await join(room, b, 'b');
      assert.deepEqual(msg(b, 'peers').peers, ['a']);
      assertNoSecrets();
    });
  }
});

describe('AC7 five second timeout', () => {
  const cases = {
    'fetch never settles (ignores the signal)': () => new Promise(() => {}),
    'body never settles': async () => ({
      ok: true,
      status: 201,
      json: () => new Promise(() => {}),
      text: () => new Promise(() => {}),
      arrayBuffer: () => new Promise(() => {}),
    }),
  };
  for (const [name, impl] of Object.entries(cases)) {
    it(`${name}: null after 5 s and not before`, async () => {
      mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
      fetchImpl = impl;
      const room = makeRoom();
      const a = makePeer();
      let done = false;
      const p = join(room, a, 'a').then(() => { done = true; });
      await flush();
      assert.equal(fetchCalls.length, 1);
      mock.timers.tick(4999);
      await flush();
      assert.equal(done, false);
      assert.deepEqual(a.ws.sent, []);
      mock.timers.tick(1);
      await flush();
      assert.equal(done, true);
      await p;
      assertNullJoin(a);
      assertNoSecrets();
    });
  }
});

describe('AC8-10 rate limit', () => {
  async function joinMany(room, n, prefix, concurrent) {
    const peers = Array.from({ length: n }, makePeer);
    if (concurrent) {
      await Promise.all(peers.map((p, i) => join(room, p, `${prefix}${i}`)));
    } else {
      for (let i = 0; i < n; i++) await join(room, peers[i], `${prefix}${i}`);
    }
    return peers;
  }

  for (const concurrent of [false, true]) {
    it(`AC8 45 ${concurrent ? 'concurrent' : 'sequential'} joins make exactly 40 requests`, async () => {
      mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
      const storage = new FakeStorage();
      const peers = await joinMany(makeRoom(storage), 45, 'p', concurrent);
      assert.equal(fetchCalls.length, 40);
      for (const p of peers) assert.ok(types(p).includes('peers'));
      const nulls = peers.filter((p) => msg(p, 'ice-servers').iceServers === null);
      assert.equal(nulls.length, 5);
      assert.equal(storage.map.get('turnRequests').length, 40);
      assert.ok(storage.map.get('turnRequests').every((t) => t === START));
      assert.equal(storage.alarmAt, START + HOUR);
    });
  }

  it('AC9 limit holds for a new room on the same storage and slides after an hour', async () => {
    mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
    const storage = new FakeStorage();
    await joinMany(makeRoom(storage), 40, 'a', false);
    assert.equal(fetchCalls.length, 40);

    mock.timers.tick(HOUR - 1);
    const [late] = await joinMany(makeRoom(storage), 1, 'b', false);
    assert.equal(fetchCalls.length, 40);
    assertNullJoin(late);

    mock.timers.tick(2);
    const [fresh] = await joinMany(makeRoom(storage), 1, 'c', false);
    assert.equal(fetchCalls.length, 41);
    assert.notEqual(msg(fresh, 'ice-servers').iceServers, null);
  });

  it('Behaviour 10: the window slides per request, on one instance', async () => {
    mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
    const room = makeRoom();
    await joinMany(room, 20, 'a', false);
    mock.timers.tick(HOUR / 2);
    await joinMany(room, 20, 'b', false);
    mock.timers.tick(HOUR / 2 + 1);
    await joinMany(room, 25, 'c', false);
    assert.equal(fetchCalls.length, 60);
  });

  it('Behaviour 10: failed requests count', async () => {
    fetchImpl = async () => { throw new Error('down'); };
    await joinMany(makeRoom(), 45, 'p', false);
    assert.equal(fetchCalls.length, 40);
  });

  it('Behaviour 11: the times are stored before Cloudflare is called', async () => {
    const storage = new FakeStorage();
    let storedAtCall;
    fetchImpl = async () => {
      storedAtCall = storage.map.get('turnRequests')?.length;
      return json(goodBody());
    };
    await join(makeRoom(storage), makePeer(), 'a');
    assert.equal(storedAtCall, 1);
  });

  it('AC10 another room with its own storage is unaffected', async () => {
    await joinMany(makeRoom(), 41, 'a', false);
    assert.equal(fetchCalls.length, 40);
    const [p] = await joinMany(makeRoom(), 1, 'b', false);
    assert.equal(fetchCalls.length, 41);
    assert.notEqual(msg(p, 'ice-servers').iceServers, null);
  });
});

describe('AC11-12 storage and secrets', () => {
  for (const flag of ['failGet', 'failPut']) {
    it(`AC11 ${flag}: null credentials, no fetch, join works`, async () => {
      const storage = new FakeStorage();
      storage[flag] = true;
      const a = makePeer();
      await join(makeRoom(storage), a, 'a');
      assertNullJoin(a);
      assert.equal(fetchCalls.length, 0);
      assertNoSecrets();
    });
  }

  it('Behaviour 11: a failed load can be retried by a later join', async () => {
    const storage = new FakeStorage();
    const room = makeRoom(storage);
    storage.failGet = true;
    await join(room, makePeer(), 'a');
    storage.failGet = false;
    const b = makePeer();
    await join(room, b, 'b');
    assert.equal(fetchCalls.length, 1);
    assert.notEqual(msg(b, 'ice-servers').iceServers, null);
  });

  for (const [name, env] of Object.entries({
    'no TURN_KEY_ID': { TURN_KEY_API_TOKEN: API_TOKEN },
    'no TURN_KEY_API_TOKEN': { TURN_KEY_ID: KEY_ID },
    'neither secret': {},
  })) {
    it(`AC12 ${name}: null, no fetch, nothing counted`, async () => {
      const storage = new FakeStorage();
      const a = makePeer();
      await join(makeRoom(storage, env), a, 'a');
      assertNullJoin(a);
      assert.equal(fetchCalls.length, 0);
      assert.equal((storage.map.get('turnRequests') ?? []).length, 0);
      assertNoSecrets();
    });
  }
});

describe('AC13-14 pending joins', () => {
  const abandon = {
    disconnect: (room, peer) => room.handleDisconnect(peer),
    leave: (room, peer) => room.handleMessage(peer, { type: 'leave' }),
  };
  for (const [name, fn] of Object.entries(abandon)) {
    it(`AC13 ${name} while waiting abandons the join`, async () => {
      const room = makeRoom();
      const other = makePeer();
      await join(room, other, 'other');
      other.ws.sent.length = 0;

      let release;
      fetchImpl = () => new Promise((r) => { release = r; });
      const a = makePeer();
      const pending = join(room, a, 'a');
      await flush();
      await fn(room, a);
      const sentBefore = a.ws.sent.length;
      release(json(goodBody()));
      await pending;
      await flush();
      assert.equal(a.ws.sent.length, sentBefore);
      assert.ok(!types(a).includes('ice-servers'));
      assert.ok(!types(a).includes('peers'));
      assert.deepEqual(other.ws.sent, []);

      fetchImpl = async () => json(goodBody());
      const b = makePeer();
      await join(room, b, 'b');
      assert.deepEqual(msg(b, 'peers').peers, ['other']);
    });
  }

  it('Behaviour 5: leave then join again; the abandoned join does not complete the new one', async () => {
    const releases = [];
    fetchImpl = () => new Promise((r) => releases.push(r));
    const room = makeRoom();
    const a = makePeer();
    const first = join(room, a, 'a');
    await flush();
    await room.handleMessage(a, { type: 'leave' });
    const second = join(room, a, 'a');
    await flush();
    assert.equal(fetchCalls.length, 2);

    releases[0](json(goodBody()));
    await first;
    await flush();
    assert.ok(!types(a).includes('ice-servers'));
    assert.ok(!types(a).includes('peers'));

    releases[1](json(goodBody()));
    await second;
    assert.equal(a.ws.sent.filter((m) => m.type === 'ice-servers').length, 1);
    assert.equal(a.ws.sent.filter((m) => m.type === 'peers').length, 1);
  });

  for (const order of [[0, 1], [1, 0]]) {
    it(`AC14 two waiting joins resolving in order ${order}: exactly one lists the other`, async () => {
      const releases = [];
      fetchImpl = () => new Promise((r) => releases.push(r));
      const room = makeRoom();
      const peers = [makePeer(), makePeer()];
      const joins = [join(room, peers[0], 'p0'), join(room, peers[1], 'p1')];
      await flush();
      assert.equal(releases.length, 2);
      for (const i of order) {
        releases[i](json(goodBody()));
        await joins[i];
      }
      const listing = peers.filter((p) => msg(p, 'peers').peers.length === 1);
      assert.equal(listing.length, 1);
      assert.equal(listing[0], peers[order[1]]);
      assert.ok(types(peers[order[0]]).includes('peer-joined'));
      assert.ok(!types(peers[order[1]]).includes('peer-joined'));
    });
  }
});

describe('AC15 alarm', () => {
  it('empties storage once all times have expired', async () => {
    mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
    const storage = new FakeStorage();
    const room = makeRoom(storage);
    await join(room, makePeer(), 'a');
    mock.timers.tick(HOUR + 1);
    await room.alarm();
    assert.equal(storage.map.size, 0);
  });

  it('works on a fresh instance (evicted room)', async () => {
    mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
    const storage = new FakeStorage();
    await join(makeRoom(storage), makePeer(), 'a');
    mock.timers.tick(HOUR);
    await makeRoom(storage).alarm();
    assert.equal(storage.map.size, 0);
  });

  it('keeps valid times and sets an alarm an hour after the newest', async () => {
    mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
    const storage = new FakeStorage();
    const room = makeRoom(storage);
    await join(room, makePeer(), 'a');
    mock.timers.tick(1000);
    await join(room, makePeer(), 'b');
    mock.timers.tick(1000);
    await join(room, makePeer(), 'c');
    assert.equal(storage.alarmAt, START + 2000 + HOUR);
    mock.timers.tick(HOUR - 2000); // only the first has expired
    storage.alarmAt = null;
    await makeRoom(storage).alarm();
    assert.deepEqual(storage.map.get('turnRequests'), [START + 1000, START + 2000]);
    assert.equal(storage.alarmAt, START + 2000 + HOUR);
  });
});

describe('AC16 / Behaviour 14-15 logging', () => {
  it('success logs no secrets', async () => {
    const room = makeRoom();
    const a = makePeer();
    await join(room, a, 'a');
    room.handleDisconnect(a);
    assertNoSecrets();
  });

  // The listener is only reachable through handleWebSocket, which needs
  // WebSocketPair and a 101 Response; both are stubbed here.
  function openSocket(room) {
    const listeners = {};
    const server = {
      sent: [],
      failSend: false,
      accept() {},
      send(data) {
        if (this.failSend) throw new Error(`closed ${CREDENTIAL}`);
        this.sent.push(JSON.parse(data));
      },
      addEventListener(type, fn) { listeners[type] = fn; },
      close() {},
    };
    const hadPair = 'WebSocketPair' in globalThis;
    const OldPair = globalThis.WebSocketPair;
    const OldResponse = globalThis.Response;
    globalThis.WebSocketPair = function () { return { 0: {}, 1: server }; };
    globalThis.Response = class { constructor(body, init) { Object.assign(this, init); } };
    try {
      room.handleWebSocket(new Request('https://w.example.test/room/x', { headers: { Upgrade: 'websocket' } }));
    } finally {
      globalThis.Response = OldResponse;
      if (hadPair) globalThis.WebSocketPair = OldPair;
      else delete globalThis.WebSocketPair;
    }
    return { server, listeners };
  }

  it('an invalid message is logged without quoting the input', async () => {
    const { listeners } = openSocket(makeRoom());
    await listeners.message({ data: `${BODY_MARKER} {not json` });
    await flush();
    assert.ok(logged.length > 0);
    assert.ok(!logged.join('\n').includes('SECRET'), logged.join('\n'));
  });

  it('send to a closed socket during a join causes no unhandled rejection and logs no error object', async () => {
    const unhandled = [];
    const onUnhandled = (e) => unhandled.push(e);
    process.on('unhandledRejection', onUnhandled);
    try {
      const { server, listeners } = openSocket(makeRoom());
      server.failSend = true;
      listeners.message({ data: JSON.stringify({ type: 'join', peerId: 'a' }) });
      await flush();
      assert.deepEqual(unhandled, []);
      assertNoSecrets();
    } finally {
      process.off('unhandledRejection', onUnhandled);
    }
  });
});

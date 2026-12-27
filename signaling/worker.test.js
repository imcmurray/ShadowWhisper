import { describe, it, beforeEach, afterEach, mock } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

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

// `ws.fails(message)` returning true makes that send throw.
function makePeer() {
  const ws = {
    sent: [],
    closes: [],
    fails: () => false,
    send(data) {
      const message = JSON.parse(data);
      if (this.fails(message)) throw new Error('send failed');
      this.sent.push(message);
    },
    close(code, reason) {
      this.closes.push({ code, reason });
    },
  };
  return { id: null, ws };
}

// The listeners are only reachable through handleWebSocket, which needs
// WebSocketPair and a 101 Response; both are stubbed here.
function openSocket(room, url = 'https://w.example.test/room/x') {
  const listeners = {};
  const server = {
    sent: [],
    closes: [],
    failSend: false,
    accept() {},
    send(data) {
      if (this.failSend) throw new Error(`closed ${CREDENTIAL}`);
      this.sent.push(JSON.parse(data));
    },
    addEventListener(type, fn) { listeners[type] = fn; },
    close(code, reason) { this.closes.push({ code, reason }); },
  };
  const hadPair = 'WebSocketPair' in globalThis;
  const OldPair = globalThis.WebSocketPair;
  const OldResponse = globalThis.Response;
  globalThis.WebSocketPair = function () { return { 0: {}, 1: server }; };
  globalThis.Response = class { constructor(body, init) { Object.assign(this, init); } };
  try {
    room.handleWebSocket(new Request(url, { headers: { Upgrade: 'websocket' } }));
  } finally {
    globalThis.Response = OldResponse;
    if (hadPair) globalThis.WebSocketPair = OldPair;
    else delete globalThis.WebSocketPair;
  }
  return { server, listeners };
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
      for (let i = 0; i < n; i++) {
        await join(room, peers[i], `${prefix}${i}`);
        room.handleDisconnect(peers[i]);
      }
    }
    return peers;
  }

  for (const concurrent of [false, true]) {
    it(`AC8 45 ${concurrent ? 'concurrent' : 'sequential'} joins make exactly 40 requests`, async () => {
      mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
      const storage = new FakeStorage();
      const peers = await joinMany(makeRoom(storage), 45, 'p', concurrent);
      assert.equal(fetchCalls.length, 40);
      // Concurrent joins stay in the room, which holds 20
      const admitted = peers.filter((p) => types(p).includes('peers'));
      assert.equal(admitted.length, concurrent ? 20 : 45);
      const refused = peers.filter((p) => msg(p, 'error')?.message === 'Room is full');
      assert.equal(refused.length, concurrent ? 25 : 0);
      const nulls = admitted.filter((p) => msg(p, 'ice-servers').iceServers === null);
      // Joins over the request limit settle first, so they are among those admitted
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

const errorReply = (message) => ({ type: 'error', message });
const peerLeft = (peerId) => ({ type: 'peer-left', peerId });
const peerJoined = (peerId) => ({ type: 'peer-joined', peerId });
const offer = (room, from, targetPeerId, payload = {}) =>
  room.handleMessage(from, { type: 'offer', targetPeerId, payload });
const tokenOf = (peer) => msg(peer, 'peers').rejoinToken;
const rejoin = (room, peer, peerId, rejoinToken) =>
  room.handleMessage(peer, { type: 'join', peerId, rejoinToken });
const count = (peer, type) => peer.ws.sent.filter((m) => m.type === type).length;
const clear = (...peers) => peers.forEach((p) => { p.ws.sent.length = 0; });

async function joined(room, ...ids) {
  const peers = [];
  for (const id of ids) {
    const p = makePeer();
    await join(room, p, id);
    assert.ok(msg(p, 'peers'), `${id} did not join`);
    peers.push(p);
  }
  return peers;
}

const ids = (n) => Array.from({ length: n }, (_, i) => `m${i}`);

// The peer IDs a newcomer is told about. The newcomer leaves again.
async function roster(room) {
  const probe = makePeer();
  await join(room, probe, 'roster-probe');
  const list = msg(probe, 'peers').peers;
  room.handleDisconnect(probe);
  return [...list].sort();
}

// Holds every later credential request until its release function is called
function holdRequests() {
  const releases = [];
  fetchImpl = () => new Promise((r) => releases.push(() => r(json(goodBody()))));
  return releases;
}

// A connection driven through the real socket listeners
function connect(room, url) {
  const socket = openSocket(room, url);
  socket.raw = async (data) => {
    socket.listeners.message({ data });
    await flush();
  };
  socket.say = (message) => socket.raw(JSON.stringify(message));
  socket.got = (type) => socket.server.sent.filter((m) => m.type === type);
  return socket;
}

async function connected(room, peerId, url) {
  const socket = connect(room, url);
  await socket.say({ type: 'join', peerId });
  assert.equal(socket.got('peers').length, 1);
  return socket;
}

// An offer to `target` whose UTF-8 encoding is exactly `bytes` long
function offerOfSize(target, bytes, unit = 'x') {
  const make = (payload) => JSON.stringify({ type: 'offer', targetPeerId: target, payload });
  const room = bytes - Buffer.byteLength(make(''));
  const size = Buffer.byteLength(unit);
  const data = make(unit.repeat(Math.floor(room / size)) + 'x'.repeat(room % size));
  assert.equal(Buffer.byteLength(data), bytes);
  return data;
}

async function withNoUnhandled(fn) {
  const unhandled = [];
  const onUnhandled = (e) => unhandled.push(e);
  process.on('unhandledRejection', onUnhandled);
  try {
    await fn();
    await flush();
    assert.deepEqual(unhandled, []);
  } finally {
    process.off('unhandledRejection', onUnhandled);
  }
}

describe('SPEC 1-2 peer ID format', () => {
  for (const id of ['a', '7', '-', 'Ab-9', 'x'.repeat(64), '0b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d']) {
    it(`accepts ${id}`, async () => {
      const room = makeRoom();
      await joined(room, id);
      assert.deepEqual(await roster(room), [id]);
    });
  }

  const refused = [
    ['Invalid peerId', ['x'.repeat(65), 'a b', 'a_b', 'a/b', 'é', 'abc\n', 'abc\r\n', 5, 0, true, false, ['a'], { a: 1 }]],
    ['Missing peerId', [undefined, null, '']],
  ];
  for (const [text, values] of refused) {
    for (const value of values) {
      it(`${JSON.stringify(value) ?? 'an absent value'} gets ${text}, then a valid ID joins`, async () => {
        const storage = new FakeStorage();
        const room = makeRoom(storage);
        const p = makePeer();
        await join(room, p, value);
        await flush();
        assert.deepEqual(p.ws.sent, [errorReply(text)]);
        assert.deepEqual(p.ws.closes, []);
        assert.equal(fetchCalls.length, 0);
        assert.equal(storage.map.size, 0);
        await join(room, p, 'valid-1');
        assert.ok(msg(p, 'peers'));
      });
    }
  }
});

describe('SPEC 3-5 one entry per peer ID', () => {
  it('a held ID is refused without a request and without telling anyone', async () => {
    const storage = new FakeStorage();
    const room = makeRoom(storage);
    const [a, b] = await joined(room, 'a', 'b');
    clear(a, b);
    const c = makePeer();
    await join(room, c, 'a');
    await flush();
    assert.deepEqual(c.ws.sent, [errorReply('Peer ID already in use')]);
    assert.deepEqual(c.ws.closes, []);
    assert.deepEqual([a.ws.sent, b.ws.sent, a.ws.closes], [[], [], []]);
    assert.equal(fetchCalls.length, 2);
    assert.equal(storage.map.get('turnRequests').length, 2);
    await offer(room, b, 'a');
    assert.equal(count(a, 'offer'), 1);
    await join(room, c, 'c');
    assert.ok(msg(c, 'peers'));
  });

  for (const order of [[0, 1], [1, 0]]) {
    it(`two waiting joins for one ID settling in order ${order}: the first gets the place`, async () => {
      const room = makeRoom();
      const [watcher] = await joined(room, 'w');
      clear(watcher);
      const releases = holdRequests();
      const peers = [makePeer(), makePeer()];
      const joins = peers.map((p) => join(room, p, 'same'));
      await flush();
      assert.equal(releases.length, 2);
      for (const i of order) {
        releases[i]();
        await joins[i];
      }
      const [winner, loser] = [peers[order[0]], peers[order[1]]];
      assert.deepEqual(types(winner), ['ice-servers', 'peers']);
      assert.deepEqual(loser.ws.sent, [errorReply('Peer ID already in use')]);
      assert.deepEqual(loser.ws.closes, []);
      assert.deepEqual(watcher.ws.sent, [peerJoined('same')]);
      fetchImpl = async () => json(goodBody());
      await join(room, loser, 'other');
      assert.ok(msg(loser, 'peers'));
    });
  }

  it('a second join with the same ID on a joined socket gets Already joined', async () => {
    const room = makeRoom();
    const [a, b] = await joined(room, 'a', 'b');
    const token = tokenOf(a);
    clear(a, b);
    await join(room, a, 'a');
    await rejoin(room, a, 'b', 'nope');
    assert.deepEqual(a.ws.sent, [errorReply('Already joined'), errorReply('Already joined')]);
    assert.deepEqual(b.ws.sent, []);
    const c = makePeer();
    await rejoin(room, c, 'a', token);
    assert.ok(msg(c, 'peers'), 'the first token still works');
  });
});

describe('SPEC 6-7 room size', () => {
  it('the 21st join gets Room is full and is closed; a place frees up on leave', async () => {
    const room = makeRoom();
    const peers = await joined(room, ...ids(20));
    clear(...peers);
    const extra = makePeer();
    const order = [];
    const { send, close } = extra.ws;
    extra.ws.send = (data) => { order.push('send'); send.call(extra.ws, data); };
    extra.ws.close = (code, reason) => { order.push('close'); close.call(extra.ws, code, reason); };
    const before = fetchCalls.length;
    await join(room, extra, 'extra');
    assert.deepEqual(extra.ws.sent, [errorReply('Room is full')]);
    assert.deepEqual(extra.ws.closes, [{ code: 1008, reason: 'Room is full' }]);
    assert.deepEqual(order, ['send', 'close']);
    assert.equal(fetchCalls.length, before);
    assert.ok(peers.every((p) => p.ws.sent.length === 0));

    await room.handleMessage(peers[0], { type: 'leave' });
    await join(room, extra, 'extra');
    assert.equal(count(extra, 'peers'), 0, 'a socket the server closed cannot join');
    const next = makePeer();
    await join(room, next, 'next');
    assert.equal(msg(next, 'peers').peers.length, 19);
  });

  for (const order of [[0, 1], [1, 0]]) {
    it(`19 peers and two waiting joins settling in order ${order}: one is accepted`, async () => {
      const room = makeRoom();
      const peers = await joined(room, ...ids(19));
      clear(...peers);
      const releases = holdRequests();
      const waiting = [makePeer(), makePeer()];
      const joins = waiting.map((p, i) => join(room, p, `w${i}`));
      await flush();
      for (const i of order) {
        releases[i]();
        await joins[i];
      }
      const [winner, loser] = [waiting[order[0]], waiting[order[1]]];
      assert.equal(msg(winner, 'peers').peers.length, 19);
      assert.deepEqual(loser.ws.sent, [errorReply('Room is full')]);
      assert.deepEqual(loser.ws.closes, [{ code: 1008, reason: 'Room is full' }]);
      assert.ok(peers.every((p) => count(p, 'peer-joined') === 1 && p.ws.sent.length === 1));
    });
  }
});

describe('SPEC 8-13 rejoin token', () => {
  it('each join gets a new token that nobody else receives and storage does not hold', async () => {
    const storage = new FakeStorage();
    const room = makeRoom(storage);
    const peers = await joined(room, 'a', 'b', 'c');
    room.handleDisconnect(peers[0]);
    peers.push(...(await joined(room, 'a')));
    const tokens = peers.map(tokenOf);
    assert.ok(tokens.every((t) => typeof t === 'string' && t !== ''));
    assert.equal(new Set(tokens).size, tokens.length);
    peers.forEach((p, i) => {
      for (const [j, token] of tokens.entries()) {
        if (i !== j) assert.ok(!JSON.stringify(p.ws.sent).includes(token));
      }
    });
    const stored = JSON.stringify([...storage.map]);
    assert.ok(tokens.every((t) => !stored.includes(t)));
  });

  it('the matching token replaces the old socket: peer-left, then peer-joined', async () => {
    const room = makeRoom();
    const [a, b, c] = await joined(room, 'a', 'b', 'c');
    const token = tokenOf(a);
    clear(a, b, c);
    const a2 = makePeer();
    await rejoin(room, a2, 'a', token);
    assert.deepEqual(types(a2), ['ice-servers', 'peers']);
    assert.deepEqual([...msg(a2, 'peers').peers].sort(), ['b', 'c']);
    assert.notEqual(tokenOf(a2), token);
    assert.deepEqual(a.ws.closes, [{ code: 1000, reason: 'Replaced by a newer connection' }]);
    assert.deepEqual(a.ws.sent, []);
    assert.deepEqual(b.ws.sent, [peerLeft('a'), peerJoined('a')]);
    assert.deepEqual(c.ws.sent, [peerLeft('a'), peerJoined('a')]);
    clear(a2);
    await offer(room, b, 'a');
    assert.equal(count(a2, 'offer'), 1);
    assert.deepEqual(a.ws.sent, []);
  });

  const wrong = {
    'no token': () => undefined,
    'an empty string': () => '',
    'a wrong string': () => 'nope',
    'null': () => null,
    'a number': () => 1,
    'an object': () => ({}),
    'the token inside an array': ({ current }) => [current],
    'a replaced token': ({ old }) => old,
    "another peer's token": ({ other }) => other,
  };
  for (const [name, pick] of Object.entries(wrong)) {
    it(`a held ID with ${name} is refused`, async () => {
      const room = makeRoom();
      const [first, b] = await joined(room, 'a', 'b');
      const a = makePeer();
      await rejoin(room, a, 'a', tokenOf(first));
      const tokens = { old: tokenOf(first), current: tokenOf(a), other: tokenOf(b) };
      clear(a, b);
      const before = fetchCalls.length;
      const c = makePeer();
      await rejoin(room, c, 'a', pick(tokens));
      assert.deepEqual(c.ws.sent, [errorReply('Peer ID already in use')]);
      assert.deepEqual([a.ws.sent, b.ws.sent, a.ws.closes], [[], [], []]);
      assert.equal(fetchCalls.length, before);
      await offer(room, b, 'a');
      assert.equal(count(a, 'offer'), 1);
    });
  }

  it('the token is checked again after the wait', async () => {
    const room = makeRoom();
    const [a, b] = await joined(room, 'a', 'b');
    const token = tokenOf(a);
    clear(b);
    const releases = holdRequests();
    const [x, y] = [makePeer(), makePeer()];
    const jx = rejoin(room, x, 'a', token);
    const jy = rejoin(room, y, 'a', token);
    await flush();
    releases[0]();
    await jx;
    releases[1]();
    await jy;
    assert.ok(msg(x, 'peers'));
    assert.deepEqual(y.ws.sent, [errorReply('Peer ID already in use')]);
    assert.deepEqual(x.ws.closes, []);
    assert.deepEqual(b.ws.sent, [peerLeft('a'), peerJoined('a')]);
  });

  it('a free ID joins whatever rejoinToken holds, also when it frees up during the wait', async () => {
    const room = makeRoom();
    const p = makePeer();
    await rejoin(room, p, 'free', { any: 'thing' });
    assert.ok(msg(p, 'peers'));
    const releases = holdRequests();
    const q = makePeer();
    const pending = rejoin(room, q, 'free', tokenOf(p));
    await flush();
    room.handleDisconnect(p);
    releases[0]();
    await pending;
    assert.ok(msg(q, 'peers'));
  });

  it('a takeover works in a full room and leaves 20 peers', async () => {
    const room = makeRoom();
    const peers = await joined(room, ...ids(20));
    const next = makePeer();
    await rejoin(room, next, 'm5', tokenOf(peers[5]));
    assert.equal(msg(next, 'peers').peers.length, 19);
    const extra = makePeer();
    await join(room, extra, 'extra');
    assert.deepEqual(extra.ws.sent, [errorReply('Room is full')]);
    room.handleDisconnect(peers[0]);
    assert.equal((await roster(room)).length, 19);
  });

  for (const event of ['close', 'error']) {
    it(`a ${event} event from a replaced socket sends nothing`, async () => {
      const room = makeRoom();
      const old = await connected(room, 'a');
      const [b] = await joined(room, 'b');
      const next = connect(room);
      await next.say({ type: 'join', peerId: 'a', rejoinToken: old.got('peers')[0].rejoinToken });
      assert.equal(next.got('peers').length, 1);
      assert.equal(old.server.closes[0].code, 1000);
      clear(b);
      old.listeners[event]({});
      await old.say({ type: 'leave' });
      assert.deepEqual(b.ws.sent, []);
      await offer(room, b, 'a');
      assert.equal(next.got('offer').length, 1);
    });
  }

  for (const [name, leave] of Object.entries({
    leave: (room, p) => room.handleMessage(p, { type: 'leave' }),
    disconnect: (room, p) => room.handleDisconnect(p),
  })) {
    it(`after ${name} the ID can be joined without a token; a repeat sends nothing`, async () => {
      const room = makeRoom();
      const [a, b] = await joined(room, 'a', 'b');
      clear(b);
      await leave(room, a);
      await leave(room, a);
      assert.deepEqual(b.ws.sent, [peerLeft('a')]);
      await joined(room, 'a');
    });
  }
});

describe('SPEC 14 message size', () => {
  for (const [name, unit] of [['ASCII', 'x'], ['two-byte characters', 'é'], ['four-byte characters', '😀']]) {
    it(`${name}: 65,536 bytes are relayed, 65,537 close the socket with 1009`, async () => {
      const room = makeRoom();
      const a = await connected(room, 'a');
      const [b] = await joined(room, 'b');
      clear(b);
      await a.raw(offerOfSize('b', 65536, unit));
      assert.equal(count(b, 'offer'), 1);
      assert.deepEqual(a.server.closes, []);
      const over = offerOfSize('b', 65537, unit);
      if (unit !== 'x') assert.ok(over.length < 65536);
      await a.raw(over);
      assert.equal(count(b, 'offer'), 1);
      assert.deepEqual(a.server.closes, [{ code: 1009, reason: 'Message too large' }]);
    });
  }

  it('binary data is measured in bytes; small binary data is an invalid message', async () => {
    const room = makeRoom();
    const a = connect(room);
    await a.raw(new TextEncoder().encode(JSON.stringify({ type: 'join', peerId: 'a' })).buffer);
    await a.raw(new ArrayBuffer(65536));
    assert.deepEqual(a.server.sent, []);
    assert.deepEqual(a.server.closes, []);
    assert.equal(fetchCalls.length, 0);
    await a.raw(new ArrayBuffer(65537));
    assert.deepEqual(a.server.closes, [{ code: 1009, reason: 'Message too large' }]);
  });
});

describe('SPEC 15-16 message rate', () => {
  const tooMany = [{ code: 1008, reason: 'Too many messages' }];
  const times = async (n, fn) => { for (let i = 0; i < n; i++) await fn(); };

  async function setup() {
    mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
    const room = makeRoom();
    const a = await connected(room, 'a');
    const [b] = await joined(room, 'b');
    clear(b);
    mock.timers.tick(10000); // the join has left the window
    const send = () => a.say({ type: 'offer', targetPeerId: 'b', payload: {} });
    return { room, a, b, send };
  }

  it('1000 are handled; the 1001st closes the socket and is not handled', async () => {
    const { a, b, send } = await setup();
    await times(1000, send);
    assert.deepEqual(a.server.closes, []);
    mock.timers.tick(9999);
    await send();
    assert.deepEqual(a.server.closes, tooMany);
    assert.equal(count(b, 'offer'), 1000);
  });

  it('1000, a 10 second wait and 1000 more are all handled', async () => {
    const { a, b, send } = await setup();
    await times(1000, send);
    mock.timers.tick(10000);
    await times(1000, send);
    assert.deepEqual(a.server.closes, []);
    assert.equal(count(b, 'offer'), 2000);
  });

  it('the window slides', async () => {
    const { a, b, send } = await setup();
    await times(500, send);
    mock.timers.tick(5000);
    await times(500, send);
    mock.timers.tick(5000);
    await times(500, send);
    assert.deepEqual(a.server.closes, []);
    await send();
    assert.deepEqual(a.server.closes, tooMany);
    assert.equal(count(b, 'offer'), 1500);
  });

  it('each socket has its own count', async () => {
    const room = makeRoom();
    const [a, c] = [connect(room), connect(room)];
    await times(1000, () => a.say({ type: 'nope' }));
    await times(1000, () => c.say({ type: 'nope' }));
    assert.deepEqual([a.server.closes, c.server.closes], [[], []]);
  });

  it('invalid and unknown messages count, joined or not', async () => {
    const a = connect(makeRoom());
    const kinds = ['{bad', 'null', '5', '{"type":"nope"}', '{}', new ArrayBuffer(1)];
    for (let i = 0; i < 1000; i++) await a.raw(kinds[i % kinds.length]);
    assert.deepEqual(a.server.closes, []);
    await a.raw('{bad');
    assert.deepEqual(a.server.closes, tooMany);
  });

  // A joiner sends an offer and 30 candidates to each of 19 others at once
  async function fillRoom(room) {
    mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
    const others = await joined(room, ...ids(19));
    const joiner = await connected(room, 'joiner');
    clear(...others);
    const expected = others.map(() => []);
    let total = 0;
    others.forEach((other, i) => {
      for (let n = 0; n <= 30; n++) {
        const type = n === 0 ? 'offer' : 'ice-candidate';
        const payload = { to: other.id, n };
        expected[i].push({ type, fromPeerId: 'joiner', payload });
        joiner.listeners.message({ data: JSON.stringify({ type, targetPeerId: other.id, payload }) });
        total++;
      }
    });
    await flush();
    assert.equal(total, 589);
    return { others, joiner, expected };
  }

  it('a joiner reaches all 19 others of a full room with an offer and 30 candidates each', async () => {
    const { others, joiner, expected } = await fillRoom(makeRoom());
    assert.deepEqual(joiner.server.closes, []);
    assert.deepEqual(joiner.got('error'), []);
    others.forEach((other, i) => assert.deepEqual(other.ws.sent, expected[i], other.id));
  });

  // Control for the test above: the same messages do not fit under the old limit
  it('the full-room messages close the socket when the limit is 100', async () => {
    const source = readFileSync(new URL('./worker.js', import.meta.url), 'utf8');
    const old = source.replace(/const MESSAGE_LIMIT = \d+;/, 'const MESSAGE_LIMIT = 100;');
    assert.ok(old.includes('const MESSAGE_LIMIT = 100;'));
    const { SignalingRoom: OldRoom } = await import(`data:text/javascript,${encodeURIComponent(old)}`);
    const { others, joiner } = await fillRoom(new OldRoom({ storage: new FakeStorage() }, ENV));
    assert.deepEqual(joiner.server.closes, tooMany);
    const relayed = others.reduce((sum, p) => sum + count(p, 'offer') + count(p, 'ice-candidate'), 0);
    assert.equal(relayed, 99); // the join was the first of the 100
  });
});

describe('SPEC 17 after a limit close', () => {
  const limits = {
    size: (socket) => socket.raw('x'.repeat(65537)),
    rate: async (socket) => { for (let i = 0; i < 1001; i++) await socket.say({ type: 'nope' }); },
  };
  for (const [name, exceed] of Object.entries(limits)) {
    it(`${name}: one peer-left, later messages are ignored`, async () => {
      const room = makeRoom();
      const a = await connected(room, 'a');
      const [b] = await joined(room, 'b');
      clear(b);
      await exceed(a);
      assert.deepEqual(b.ws.sent, [peerLeft('a')]);
      const sent = a.server.sent.length;
      const before = fetchCalls.length;
      await a.say({ type: 'join', peerId: 'a2' });
      await a.say({ type: 'offer', targetPeerId: 'b', payload: {} });
      a.listeners.close({});
      a.listeners.error({});
      await flush();
      assert.deepEqual(b.ws.sent, [peerLeft('a')]);
      assert.equal(a.server.sent.length, sent);
      assert.equal(a.server.closes.length, 1);
      assert.equal(fetchCalls.length, before);
      assert.deepEqual(await roster(room), ['b']);
    });

    it(`${name}: a waiting join is abandoned`, async () => {
      const room = makeRoom();
      const [b] = await joined(room, 'b');
      clear(b);
      const releases = holdRequests();
      const a = connect(room);
      await a.say({ type: 'join', peerId: 'a' });
      await exceed(a);
      releases[0]();
      await flush();
      assert.equal(a.got('peers').length, 0);
      assert.equal(a.got('ice-servers').length, 0);
      assert.deepEqual(b.ws.sent, []);
    });
  }

  for (const event of ['close', 'error']) {
    it(`a join after a ${event} event is ignored`, async () => {
      const room = makeRoom();
      const a = connect(room);
      a.listeners[event]({});
      await a.say({ type: 'join', peerId: 'a' });
      assert.deepEqual(a.server.sent, []);
      assert.equal(fetchCalls.length, 0);
    });
  }
});

describe('SPEC 18-20 failing sends', () => {
  for (const failing of [[0], [2], [3], [0, 3], [1, 2], [0, 1]]) {
    for (const during of ['join', 'leave']) {
      it(`peers ${failing} of 4 fail during a ${during}: each is removed and announced once`, async () => {
        const room = makeRoom();
        // The extra peer is last, so it can leave without moving the others
        const peers = await joined(room, 'm0', 'm1', 'm2', 'm3', 'extra');
        const extra = peers.pop();
        clear(...peers);
        failing.forEach((i) => { peers[i].ws.fails = () => true; });
        const survivors = peers.filter((_, i) => !failing.includes(i));
        let event;
        if (during === 'join') {
          survivors.push(...(await joined(room, 'new')));
          event = peerJoined('new');
        } else {
          room.handleDisconnect(extra);
          event = peerLeft('extra');
        }
        const gone = failing.map((i) => peerLeft(`m${i}`));
        for (const p of survivors) {
          const got = p.ws.sent.filter((m) => m.type === 'peer-left' || m.type === 'peer-joined');
          const expected = p.id === 'new' ? gone : [event, ...gone];
          assert.deepEqual(got.map((m) => JSON.stringify(m)).sort(), expected.map((m) => JSON.stringify(m)).sort());
        }
        const left = await roster(room);
        assert.ok(failing.every((i) => !left.includes(`m${i}`)));
      });
    }
  }

  it('a peer that fails on the resulting peer-left is also removed and announced once', async () => {
    const room = makeRoom();
    const [a, b, c] = await joined(room, 'a', 'b', 'c');
    clear(a, b, c);
    a.ws.fails = (m) => m.type === 'peer-joined';
    b.ws.fails = (m) => m.type === 'peer-left';
    await joined(room, 'd');
    assert.deepEqual(c.ws.sent, [peerJoined('d'), peerLeft('a'), peerLeft('b')]);
    assert.deepEqual(await roster(room), ['c', 'd']);
  });

  for (const type of ['ice-servers', 'peers']) {
    it(`a joiner whose ${type} send fails is not in the room`, async () => {
      const room = makeRoom();
      const [b] = await joined(room, 'b');
      clear(b);
      const a = makePeer();
      a.ws.fails = (m) => m.type === type;
      await join(room, a, 'a');
      assert.deepEqual(b.ws.sent, []);
      assert.deepEqual(await roster(room), ['b']);
    });

    it(`a takeover whose ${type} send fails keeps the holder`, async () => {
      const room = makeRoom();
      const [a, b] = await joined(room, 'a', 'b');
      const token = tokenOf(a);
      clear(a, b);
      const x = makePeer();
      x.ws.fails = (m) => m.type === type;
      await rejoin(room, x, 'a', token);
      assert.deepEqual([a.ws.sent, b.ws.sent, a.ws.closes], [[], [], []]);
      await offer(room, b, 'a');
      assert.equal(count(a, 'offer'), 1);
      const y = makePeer();
      await rejoin(room, y, 'a', token);
      assert.ok(msg(y, 'peers'));
    });
  }

  it('a failing relay removes the target: peer-left, then Peer not found', async () => {
    const room = makeRoom();
    const [a, b, c] = await joined(room, 'a', 'b', 'c');
    clear(a, b, c);
    b.ws.fails = () => true;
    await offer(room, a, 'b');
    assert.deepEqual(a.ws.sent, [peerLeft('b'), errorReply('Peer not found')]);
    assert.deepEqual(c.ws.sent, [peerLeft('b')]);
    assert.deepEqual(await roster(room), ['a', 'c']);
  });

  it('a close that throws does not stop the others from being told', async () => {
    const room = makeRoom();
    const [a, b] = await joined(room, 'a', 'b');
    const token = tokenOf(a);
    clear(b);
    a.ws.close = () => { throw new Error('close failed'); };
    const next = makePeer();
    await rejoin(room, next, 'a', token);
    assert.deepEqual(b.ws.sent, [peerLeft('a'), peerJoined('a')]);
  });
});

describe('SPEC 21 unexpected input', () => {
  it('handleMessage neither throws nor rejects', async () => {
    const room = makeRoom();
    const [a, b] = await joined(room, 'a', 'b');
    clear(a, b);
    await withNoUnhandled(async () => {
      for (const value of [null, 5, 'str', [], true, undefined, {}, { type: 'nope' }, { type: 5 }]) {
        await room.handleMessage(a, value);
      }
      assert.deepEqual(a.ws.sent, []);
      for (const targetPeerId of [{ toString: null }, {}, ['b'], 5, null]) {
        await offer(room, a, targetPeerId);
        assert.deepEqual(a.ws.sent.pop(), errorReply('Peer not found'));
      }
      await room.handleMessage(a, { type: 'join', peerId: { toString: null } });
      assert.deepEqual(a.ws.sent.pop(), errorReply('Invalid peerId'));
    });
    await offer(room, a, 'b');
    assert.equal(count(b, 'offer'), 1);
    assert.deepEqual(a.ws.closes, []);
  });

  it('raw input through the socket gets no reply and the socket still works', async () => {
    const a = connect(makeRoom());
    await withNoUnhandled(async () => {
      for (const data of ['{bad', '', 'null', '5', '"s"', '[]', '{}', '{"type":"nope"}']) await a.raw(data);
    });
    assert.deepEqual([a.server.sent, a.server.closes], [[], []]);
    await a.say({ type: 'join', peerId: 'a' });
    assert.equal(a.got('peers').length, 1);
  });
});

describe('SPEC 22 logs', () => {
  it('hold room sizes and no room code, peer ID, token or message content', async () => {
    const url = 'https://w.example.test/room/CODE-marker-771';
    const room = makeRoom();
    const content = 'CONTENT-marker-883';
    const one = await connected(room, 'PEER-marker-one', url);
    const two = await connected(room, 'PEER-marker-two', url);
    const tokens = [one, two].map((s) => s.got('peers')[0].rejoinToken);

    await one.say({ type: 'offer', targetPeerId: 'PEER-marker-two', payload: content });
    await one.say({ type: 'offer', targetPeerId: content, payload: content });
    await one.say({ type: content });
    await one.raw(`${content} {bad`);
    await one.say({ type: 'join', peerId: 'PEER-marker-two' });
    const refused = connect(room, url);
    await refused.say({ type: 'join', peerId: 'PEER-marker-one' });
    await refused.say({ type: 'join', peerId: 'PEER_marker_bad' });
    const next = connect(room, url);
    await next.say({ type: 'join', peerId: 'PEER-marker-one', rejoinToken: tokens[0] });
    tokens.push(next.got('peers')[0].rejoinToken);
    two.server.failSend = true;
    await next.say({ type: 'offer', targetPeerId: 'PEER-marker-two', payload: content });
    await next.raw(content.repeat(5000));
    const last = await connected(room, 'PEER-marker-last', url);
    await last.say({ type: 'leave' });

    const all = logged.join('\n');
    for (const secret of ['marker', ...tokens]) {
      assert.ok(!all.includes(secret), `console output contains ${secret}: ${all}`);
    }
    assert.ok(logged.includes('Peer joined. Room size: 2'), all);
    assert.ok(logged.includes('Peer left. Room size: 0'), all);
    assertNoSecrets();
  });
});

describe('SPEC 24 documentation', () => {
  const read = (path) => readFileSync(new URL(path, import.meta.url), 'utf8');

  it('README.md states the logging rule and the four server limits', () => {
    const text = read('../README.md');
    const row = text.split('\n').find((l) => l.startsWith('|') && l.includes('Signaling server'));
    assert.ok(row, 'Signaling server row');
    assert.match(row, /room size/i);
    for (const part of ['20 peers', '64 KB', '1000 messages per 10 seconds', '40 relay credential requests per hour']) {
      assert.ok(text.includes(part), part);
    }
    assert.ok(!text.includes('100 messages per 10 seconds'));
  });

  it('signaling/README.md documents the limits, errors, close codes and rejoinToken', () => {
    const text = read('./README.md');
    for (const part of [
      '64 KB', '1000 messages in any 10 seconds', '20 peers', 'Missing peerId', 'Invalid peerId', 'Already joined',
      'Peer ID already in use', 'Room is full', 'Not joined yet', 'Peer not found', 'Too many messages',
      'Message too large', 'Replaced by a newer connection', '1000', '1008', '1009', 'rejoinToken',
    ]) {
      assert.ok(text.includes(part), part);
    }
    assert.ok(!text.includes('100 messages'));
  });
});

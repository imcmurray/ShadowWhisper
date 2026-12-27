/**
 * ShadowWhisper Signaling Server
 *
 * A WebSocket relay for WebRTC signaling using Durable Objects.
 * Each room is a Durable Object instance ensuring all peers share state.
 */

const TURN_TTL_SECONDS = 7200;
const TURN_TIMEOUT_MS = 5000;
const TURN_REQUEST_LIMIT = 40;
const TURN_REQUEST_WINDOW_MS = 3600000;
const TURN_REQUESTS_KEY = 'turnRequests';
// Limits on relay credential requests that all rooms share
const RELAY_ADDRESS_LIMIT = 20;
const RELAY_ADDRESS_WINDOW_MS = 3600000;
const RELAY_TOTAL_LIMIT = 500;
const RELAY_TOTAL_WINDOW_MS = 86400000;
const RELAY_SALT_LIFETIME_MS = 86400000;
const RELAY_LIMITER_TIMEOUT_MS = 1000;
const RELAY_LIMITER_NAME = 'global';
const RELAY_STATE_KEY = 'relayRequests';
const MAX_PEERS = 20;
const MAX_MESSAGE_BYTES = 65536;
// A joiner sends one offer and its network candidates to each of up to
// MAX_PEERS - 1 = 19 others. 1000 allows about 50 candidates per peer:
// 19 * (1 + 50) + 1 join = 970. A simple network has about 10 per peer.
const MESSAGE_LIMIT = 1000;
const MESSAGE_WINDOW_MS = 10000;
const PEER_ID_PATTERN = /^[A-Za-z0-9-]{1,64}$/;

// Main worker - routes requests to the appropriate room Durable Object
export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    // Health check endpoint
    if (url.pathname === '/health') {
      return new Response(JSON.stringify({ status: 'ok' }), {
        headers: { 'Content-Type': 'application/json' }
      });
    }

    // Removed endpoint: the room now sends credentials to joined peers
    if (url.pathname === '/turn-credentials') {
      return new Response(JSON.stringify({ error: 'Gone' }), {
        status: 410,
        headers: {
          'Content-Type': 'application/json',
          'Access-Control-Allow-Origin': '*',
        },
      });
    }

    // CORS preflight
    if (request.method === 'OPTIONS') {
      return new Response(null, {
        headers: {
          'Access-Control-Allow-Origin': '*',
          'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
          'Access-Control-Allow-Headers': 'Content-Type',
        }
      });
    }

    // WebSocket connections must include room code in path: /room/{roomCode}
    if (url.pathname.startsWith('/room/')) {
      const roomCode = url.pathname.split('/room/')[1];
      if (!roomCode) {
        return new Response('Missing room code', { status: 400 });
      }

      // Get or create the Durable Object for this room
      const roomId = env.ROOMS.idFromName(roomCode);
      const room = env.ROOMS.get(roomId);

      // Forward the request to the Durable Object
      return room.fetch(request);
    }

    return new Response('ShadowWhisper Signaling Server. Connect via WebSocket to /room/{roomCode}', {
      headers: { 'Content-Type': 'text/plain' }
    });
  }
};

/**
 * SignalingRoom Durable Object
 *
 * Each instance handles one room. All WebSocket connections to the same room
 * connect to the same Durable Object instance, ensuring shared state.
 */
export class SignalingRoom {
  constructor(state, env) {
    this.state = state;
    this.env = env;
    this.peers = new Map(); // peerId -> { id, ws, address, pending, closed, token, messageTimes }
    this.turnRequests = []; // start times of credential requests, epoch ms
    this.turnRequestsLoad = null;
  }

  async fetch(request) {
    // Handle WebSocket upgrade
    if (request.headers.get('Upgrade') === 'websocket') {
      return this.handleWebSocket(request);
    }

    return new Response('Expected WebSocket', { status: 400 });
  }

  handleWebSocket(request) {
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);

    server.accept();

    const peer = {
      id: null,
      ws: server,
      // Set by Cloudflare; kept in memory only
      address: request.headers.get('CF-Connecting-IP')
    };

    server.addEventListener('message', (event) => {
      this.receive(peer, event.data);
    });

    server.addEventListener('close', () => {
      this.drop(peer);
    });

    server.addEventListener('error', () => {
      console.error('WebSocket error');
      this.drop(peer);
    });

    return new Response(null, {
      status: 101,
      webSocket: client,
    });
  }

  // Raw socket data: rate, size, parse, then handle
  receive(peer, data) {
    if (peer.closed) return;

    // Sliding window; the socket closes on overflow, so the list stays short
    const now = Date.now();
    const times = (peer.messageTimes ?? []).filter((time) => now - time < MESSAGE_WINDOW_MS);
    times.push(now);
    peer.messageTimes = times;
    if (times.length > MESSAGE_LIMIT) {
      this.closePeer(peer, 1008, 'Too many messages');
      return;
    }

    if (isTooLarge(data)) {
      this.closePeer(peer, 1009, 'Message too large');
      return;
    }

    let message;
    try {
      if (typeof data !== 'string') throw new TypeError();
      message = JSON.parse(data);
    } catch {
      // No error object: JSON parse errors quote the input
      console.error('Invalid message');
      return;
    }

    Promise.resolve(this.handleMessage(peer, message)).catch(() => {
      console.error('Message handling failed');
    });
  }

  handleMessage(peer, message) {
    if (peer.closed) return;
    if (message === null || typeof message !== 'object' || Array.isArray(message)) {
      console.log('Invalid message');
      return;
    }

    switch (message.type) {
      case 'join':
        return this.handleJoin(peer, message);
      case 'offer':
      case 'answer':
      case 'ice-candidate':
        this.handleSignaling(peer, message);
        break;
      case 'leave':
        this.handleDisconnect(peer);
        break;
      default:
        console.log('Unknown message type');
    }
  }

  async handleJoin(peer, message) {
    const { peerId, rejoinToken } = message;

    if (peerId === undefined || peerId === null || peerId === '') {
      this.sendError(peer, 'Missing peerId');
      return;
    }

    if (typeof peerId !== 'string' || !PEER_ID_PATTERN.test(peerId)) {
      this.sendError(peer, 'Invalid peerId');
      return;
    }

    if (peer.id || peer.pending) {
      this.sendError(peer, 'Already joined');
      return;
    }

    if (this.refuseJoin(peer, peerId, rejoinToken)) return;

    // The peer is not in the room until the credentials are settled
    const attempt = {};
    peer.pending = attempt;
    const iceServers = await this.getIceServers(peer);

    // Abandoned by a disconnect or leave while waiting
    if (peer.pending !== attempt) return;
    peer.pending = null;

    // The room may have changed while waiting
    if (this.refuseJoin(peer, peerId, rejoinToken)) return;

    // No await from here on
    const token = crypto.randomUUID();
    const others = [...this.peers.keys()].filter((id) => id !== peerId);

    if (!this.send(peer, { type: 'ice-servers', iceServers }) ||
        !this.send(peer, { type: 'peers', peers: others, rejoinToken: token })) {
      this.drop(peer);
      return;
    }

    const holder = this.peers.get(peerId);
    if (holder) {
      this.closePeer(holder, 1000, 'Replaced by a newer connection');

      // The joiner also hears about listed peers removed during the replacement
      for (const id of others) {
        if (!this.peers.has(id) && !this.send(peer, { type: 'peer-left', peerId: id })) {
          this.drop(peer);
          return;
        }
      }
    }

    peer.id = peerId;
    peer.token = token;
    this.peers.set(peerId, peer);
    console.log(`Peer joined. Room size: ${this.peers.size}`);

    this.broadcast({ type: 'peer-joined', peerId }, peer);
  }

  // Sends the error and returns true if the room cannot take this join
  refuseJoin(peer, peerId, rejoinToken) {
    const holder = this.peers.get(peerId);

    if (holder) {
      if (typeof rejoinToken === 'string' && rejoinToken === holder.token) return false;
      this.sendError(peer, 'Peer ID already in use');
      return true;
    }

    if (this.peers.size >= MAX_PEERS) {
      this.sendError(peer, 'Room is full');
      this.closePeer(peer, 1008, 'Room is full');
      return true;
    }

    return false;
  }

  handleSignaling(peer, message) {
    if (!peer.id) {
      this.sendError(peer, 'Not joined yet');
      return;
    }

    const targetPeer = this.peers.get(message.targetPeerId);
    if (!targetPeer) {
      this.sendError(peer, 'Peer not found');
      return;
    }

    // Relay the message to the target peer
    let delivered;
    try {
      delivered = this.send(targetPeer, {
        type: message.type,
        fromPeerId: peer.id,
        payload: message.payload
      });
    } catch {
      // The payload is nested too deeply to serialize
      console.error('Invalid message');
      return;
    }

    if (!delivered) {
      this.drop(targetPeer);
      this.sendError(peer, 'Peer not found');
    }
  }

  handleDisconnect(peer) {
    // Abandon a join that is still waiting
    peer.pending = null;

    const { id } = peer;
    if (!id) return;
    peer.id = null;

    // The entry for this ID may belong to another socket
    if (this.peers.get(id) !== peer) return;

    this.peers.delete(id);
    console.log(`Peer left. Room size: ${this.peers.size}`);
    this.broadcast({ type: 'peer-left', peerId: id });
  }

  // False if the socket's send throws
  send(peer, message) {
    const data = JSON.stringify(message);
    try {
      peer.ws.send(data);
      return true;
    } catch {
      return false;
    }
  }

  sendError(peer, message) {
    if (!this.send(peer, { type: 'error', message })) this.drop(peer);
  }

  // Sends to all, then removes the peers whose send failed
  broadcast(message, exceptPeer) {
    const failed = [];
    for (const peer of this.peers.values()) {
      if (peer !== exceptPeer && !this.send(peer, message)) failed.push(peer);
    }
    for (const peer of failed) this.drop(peer);
  }

  // For a socket that is closed: marks it and removes it from the room
  drop(peer) {
    peer.closed = true;
    this.handleDisconnect(peer);
  }

  closePeer(peer, code, reason) {
    this.drop(peer);
    try {
      peer.ws.close(code, reason);
    } catch {
      console.error('WebSocket close failed');
    }
  }

  // Credentials for one join, or null. Never rejects.
  async getIceServers(peer) {
    if (!this.env.TURN_KEY_ID || !this.env.TURN_KEY_API_TOKEN) return null;

    try {
      if (!(await this.reserveTurnRequest())) return null;
    } catch {
      console.error('TURN request limit storage failed');
      return null;
    }

    if (!(await this.askRelayLimiter(peer.address))) return null;

    return requestIceServers(this.env);
  }

  // True only if the shared limiter allowed the request. Never rejects.
  async askRelayLimiter(address) {
    let timer;
    // Covers the whole exchange, including reading the body
    const timeout = new Promise((resolve) => {
      timer = setTimeout(resolve, RELAY_LIMITER_TIMEOUT_MS);
    });

    try {
      const allowed = await Promise.race([fetchRelayAnswer(this.env, address), timeout]);
      if (typeof allowed === 'boolean') return allowed;
    } catch {
      // Logged below, without the error
    } finally {
      clearTimeout(timer);
    }

    console.error('Relay limiter failed');
    return false;
  }

  // Loads the stored request times once; concurrent callers share the load
  loadTurnRequests() {
    if (!this.turnRequestsLoad) {
      this.turnRequestsLoad = this.state.storage.get(TURN_REQUESTS_KEY).then(
        (stored) => {
          this.turnRequests = stored || [];
        },
        (error) => {
          this.turnRequestsLoad = null; // a later join may try again
          throw error;
        }
      );
    }
    return this.turnRequestsLoad;
  }

  // Records a request if the sliding window allows one
  async reserveTurnRequest() {
    await this.loadTurnRequests();

    // No await between the check and the recording
    const now = Date.now();
    const recent = this.turnRequests.filter((time) => now - time < TURN_REQUEST_WINDOW_MS);
    if (recent.length >= TURN_REQUEST_LIMIT) return false;
    recent.push(now);
    this.turnRequests = recent;

    await this.state.storage.put(TURN_REQUESTS_KEY, recent);
    await this.state.storage.setAlarm(now + TURN_REQUEST_WINDOW_MS);
    return true;
  }

  async alarm() {
    await this.loadTurnRequests();

    const now = Date.now();
    this.turnRequests = this.turnRequests.filter((time) => now - time < TURN_REQUEST_WINDOW_MS);

    if (this.turnRequests.length === 0) {
      await this.state.storage.deleteAll();
      return;
    }

    await this.state.storage.put(TURN_REQUESTS_KEY, this.turnRequests);
    // Read again: a join may have recorded a request during the put
    await this.state.storage.setAlarm(Math.max(...this.turnRequests) + TURN_REQUEST_WINDOW_MS);
  }
}

/**
 * RelayLimiter Durable Object
 *
 * One instance counts the relay credential requests of all rooms, in sliding
 * windows: per client network and in total. It stores request times and, for
 * the address window, a salted hash of the network.
 */
export class RelayLimiter {
  constructor(state, env) {
    this.state = state;
    this.queue = Promise.resolve(); // settles when the last operation is done
  }

  async fetch(request) {
    try {
      const { address } = await request.json();
      const network = networkOf(address);
      const allowed = network !== null && await this.run(() => this.record(network));
      return new Response(JSON.stringify({ allowed }), {
        headers: { 'Content-Type': 'application/json' }
      });
    } catch {
      console.error('Relay limiter request failed');
      return new Response('Relay limiter error', { status: 500 });
    }
  }

  alarm() {
    return this.run(() => this.expire());
  }

  // Runs operations one after another; a failed one does not affect the next
  run(operation) {
    const result = this.queue.then(operation);
    this.queue = result.catch(() => {});
    return result;
  }

  // Records a request if both limits allow one
  async record(network) {
    const now = Date.now();
    const data = await this.load(now);
    if (data.requests.length >= RELAY_TOTAL_LIMIT) return false;

    // The network's hash differs under each salt that is still kept
    const hashes = await Promise.all(data.salts.map((salt) => hashNetwork(salt.value, network)));
    const fromNetwork = data.requests.filter((entry) => hashes.includes(entry.hash));
    if (fromNetwork.length >= RELAY_ADDRESS_LIMIT) return false;

    let salt = data.salts.find((s) => now - s.createdAt < RELAY_SALT_LIFETIME_MS);
    if (!salt) {
      salt = { value: toHex(crypto.getRandomValues(new Uint8Array(16))), createdAt: now };
      data.salts.push(salt);
    }
    data.requests.push({ time: now, hash: await hashNetwork(salt.value, network) });

    await this.save(data);
    return true;
  }

  async expire() {
    const data = await this.load(Date.now());

    if (data.salts.length === 0 && data.requests.length === 0) {
      await this.state.storage.deleteAll();
      return;
    }

    await this.save(data);
  }

  // The stored record without its expired parts
  async load(now) {
    const stored = await this.state.storage.get(RELAY_STATE_KEY);
    const { salts = [], requests = [] } = stored ?? {};

    return {
      // A salt outlives its use by one address window, as its hashes do
      salts: salts.filter(
        (salt) => now - salt.createdAt < RELAY_SALT_LIFETIME_MS + RELAY_ADDRESS_WINDOW_MS
      ),
      requests: requests
        .filter((entry) => now - entry.time < RELAY_TOTAL_WINDOW_MS)
        .map(({ time, hash }) => ({ time, hash: now - time < RELAY_ADDRESS_WINDOW_MS ? hash : null })),
    };
  }

  // The alarm is set first, so stored data always has one
  async save(data) {
    await this.state.storage.setAlarm(nextExpiry(data));
    await this.state.storage.put(RELAY_STATE_KEY, data);
  }
}

// When the first hash, entry or salt of a non-empty record expires
function nextExpiry({ salts, requests }) {
  return Math.min(
    ...salts.map((salt) => salt.createdAt + RELAY_SALT_LIFETIME_MS + RELAY_ADDRESS_WINDOW_MS),
    ...requests.map(
      ({ time, hash }) => time + (hash === null ? RELAY_TOTAL_WINDOW_MS : RELAY_ADDRESS_WINDOW_MS)
    )
  );
}

function toHex(bytes) {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
}

async function hashNetwork(salt, network) {
  const data = new TextEncoder().encode(salt + network);
  return toHex(new Uint8Array(await crypto.subtle.digest('SHA-256', data)));
}

// The network an address is counted under: an IPv4 address, or the first
// 64 bits of an IPv6 address. Null if it is not one valid IP address.
function networkOf(address) {
  if (typeof address !== 'string') return null;
  if (!address.includes(':')) return parseIPv4(address)?.join('.') ?? null;

  const groups = parseIPv6(address);
  if (!groups) return null;

  // IPv4-mapped (::ffff:0:0/96)
  if (groups.slice(0, 5).every((group) => group === 0) && groups[5] === 0xffff) {
    return [groups[6] >> 8, groups[6] & 0xff, groups[7] >> 8, groups[7] & 0xff].join('.');
  }

  return `${groups.slice(0, 4).map((group) => group.toString(16)).join(':')}::/64`;
}

// Four numbers, or null
function parseIPv4(text) {
  const parts = text.split('.');
  const valid = parts.length === 4 &&
    parts.every((part) => /^[0-9]{1,3}$/.test(part) && Number(part) <= 255);
  return valid ? parts.map(Number) : null;
}

// Eight 16-bit numbers, or null
function parseIPv6(text) {
  let hex = text;

  // A dotted IPv4 ending stands for the last two groups
  if (text.includes('.')) {
    const start = text.lastIndexOf(':') + 1;
    const v4 = parseIPv4(text.slice(start));
    if (!v4) return null;
    const [a, b, c, d] = v4;
    hex = `${text.slice(0, start)}${(a * 256 + b).toString(16)}:${(c * 256 + d).toString(16)}`;
  }

  const halves = hex.split('::');
  if (halves.length > 2) return null;
  const [head, tail] = halves.map((half) => (half === '' ? [] : half.split(':')));

  // "::" stands for at least one zero group
  const missing = 8 - head.length - (tail?.length ?? 0);
  if (tail ? missing < 1 : missing !== 0) return null;

  const groups = [...head, ...Array(missing).fill('0'), ...(tail ?? [])];
  if (!groups.every((group) => /^[0-9a-f]{1,4}$/i.test(group))) return null;
  return groups.map((group) => parseInt(group, 16));
}

// The limiter's `allowed` value; undefined if its status is not OK.
// The address travels only in the body.
async function fetchRelayAnswer(env, address) {
  const limiter = env.RELAY_LIMITER.get(env.RELAY_LIMITER.idFromName(RELAY_LIMITER_NAME));
  const response = await limiter.fetch('https://relay-limiter/', {
    method: 'POST',
    body: JSON.stringify({ address }),
  });
  if (!response.ok) return undefined;
  return (await response.json())?.allowed;
}

// Strings are measured in UTF-8 bytes, which are never fewer than their length
function isTooLarge(data) {
  if (typeof data !== 'string') return (data?.byteLength ?? data?.size) > MAX_MESSAGE_BYTES;
  return data.length > MAX_MESSAGE_BYTES ||
    new TextEncoder().encode(data).length > MAX_MESSAGE_BYTES;
}

/**
 * Request short-lived TURN credentials from Cloudflare.
 * Resolves to { urls, username, credential } or null; never rejects.
 */
async function requestIceServers(env) {
  const controller = new AbortController();
  let timer;
  // Raced, so the limit holds even if fetch ignores the signal
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => {
      controller.abort();
      resolve(null);
    }, TURN_TIMEOUT_MS);
  });

  try {
    return await Promise.race([fetchIceServers(env, controller.signal), timeout]);
  } finally {
    clearTimeout(timer);
  }
}

async function fetchIceServers(env, signal) {
  try {
    const response = await fetch(
      `https://rtc.live.cloudflare.com/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate`,
      {
        method: 'POST',
        headers: {
          'Authorization': `Bearer ${env.TURN_KEY_API_TOKEN}`,
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({ ttl: TURN_TTL_SECONDS }),
        signal,
      }
    );

    if (!response.ok) {
      console.error('TURN API error:', response.status);
      return null;
    }

    const data = await response.json();
    const { urls, username, credential } = data?.iceServers ?? {};
    const isText = (value) => typeof value === 'string' && value !== '';

    if (!Array.isArray(urls) || urls.length === 0 || !urls.every(isText) ||
        !isText(username) || !isText(credential)) {
      console.error('TURN API returned unusable credentials');
      return null;
    }

    return { urls, username, credential };
  } catch {
    console.error('TURN credentials request failed');
    return null;
  }
}

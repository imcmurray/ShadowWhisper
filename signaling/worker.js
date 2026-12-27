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
    this.peers = new Map(); // peerId -> { id, ws, pending, closed, token, messageTimes }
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
      ws: server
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
    const iceServers = await this.getIceServers();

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
  async getIceServers() {
    if (!this.env.TURN_KEY_ID || !this.env.TURN_KEY_API_TOKEN) return null;

    try {
      if (!(await this.reserveTurnRequest())) return null;
    } catch {
      console.error('TURN request limit storage failed');
      return null;
    }

    return requestIceServers(this.env);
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

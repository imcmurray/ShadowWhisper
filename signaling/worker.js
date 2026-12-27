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
    this.peers = new Map(); // peerId -> { ws, id }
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
      try {
        const message = JSON.parse(event.data);
        Promise.resolve(this.handleMessage(peer, message)).catch(() => {
          console.error('Message handling failed');
        });
      } catch {
        // No error object: JSON parse errors quote the input
        console.error('Invalid message');
      }
    });

    server.addEventListener('close', () => {
      this.handleDisconnect(peer);
    });

    server.addEventListener('error', () => {
      console.error('WebSocket error');
      this.handleDisconnect(peer);
    });

    return new Response(null, {
      status: 101,
      webSocket: client,
    });
  }

  handleMessage(peer, message) {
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
    const { peerId } = message;

    if (!peerId) {
      peer.ws.send(JSON.stringify({ type: 'error', message: 'Missing peerId' }));
      return;
    }

    if (peer.id || peer.pending) {
      peer.ws.send(JSON.stringify({ type: 'error', message: 'Already joined' }));
      return;
    }

    // The peer is not in the room until the credentials are settled
    const attempt = {};
    peer.pending = attempt;
    const iceServers = await this.getIceServers();

    // Abandoned by a disconnect or leave while waiting
    if (peer.pending !== attempt) return;
    peer.pending = null;

    // No await from here on
    peer.id = peerId;

    // Get existing peers before adding new one
    const existingPeers = Array.from(this.peers.keys());

    // Add peer to room
    this.peers.set(peerId, peer);

    peer.ws.send(JSON.stringify({ type: 'ice-servers', iceServers }));

    // Send list of existing peers to the new joiner
    peer.ws.send(JSON.stringify({
      type: 'peers',
      peers: existingPeers
    }));

    // Notify existing peers about the new joiner
    for (const [existingPeerId, existingPeer] of this.peers) {
      if (existingPeerId !== peerId) {
        existingPeer.ws.send(JSON.stringify({
          type: 'peer-joined',
          peerId: peerId
        }));
      }
    }

    console.log(`Peer ${peerId} joined. Room size: ${this.peers.size}`);
  }

  handleSignaling(peer, message) {
    if (!peer.id) {
      peer.ws.send(JSON.stringify({ type: 'error', message: 'Not joined yet' }));
      return;
    }

    const targetPeer = this.peers.get(message.targetPeerId);
    if (!targetPeer) {
      peer.ws.send(JSON.stringify({
        type: 'error',
        message: `Peer ${message.targetPeerId} not found`
      }));
      return;
    }

    // Relay the message to the target peer
    targetPeer.ws.send(JSON.stringify({
      type: message.type,
      fromPeerId: peer.id,
      payload: message.payload
    }));
  }

  handleDisconnect(peer) {
    // Abandon a join that is still waiting
    peer.pending = null;

    if (!peer.id) return;

    // Remove peer from room
    this.peers.delete(peer.id);

    // Notify remaining peers
    for (const [, remainingPeer] of this.peers) {
      remainingPeer.ws.send(JSON.stringify({
        type: 'peer-left',
        peerId: peer.id
      }));
    }

    console.log(`Peer ${peer.id} left. Room size: ${this.peers.size}`);

    peer.id = null;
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

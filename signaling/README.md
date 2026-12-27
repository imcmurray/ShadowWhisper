# ShadowWhisper Signaling Server

A minimal WebSocket relay for WebRTC signaling. Deployed as a Cloudflare Worker.

## What It Does

- Lets peers join rooms using room codes
- Relays WebRTC offers, answers, and ICE candidates between peers
- **Does NOT store messages** - purely for connection establishment

## Deploy to Cloudflare

1. Install Wrangler CLI:
   ```bash
   npm install -g wrangler
   ```

2. Login to Cloudflare:
   ```bash
   wrangler login
   ```

3. Deploy:
   ```bash
   cd signaling
   wrangler deploy
   ```

4. Note the URL (e.g., `https://shadowwhisper-signaling.YOUR_SUBDOMAIN.workers.dev`)

### Deploy Order

Deploy the worker first, then the site. A push to `main` deploys the site automatically once the
tests pass (`.github/workflows/deploy.yml`), so run `wrangler deploy` **before** merging or pushing
to `main`.

- Old clients on the new worker get 410 from `/turn-credentials` and use STUN only until the page
  is reloaded with the new site.
- New clients on the old worker wait 3 seconds and then use STUN only.

### TURN Secrets

The worker reads the secrets `TURN_KEY_ID` and `TURN_KEY_API_TOKEN`. Without them rooms work with
STUN only.

## Relay Credentials

The room sends TURN credentials only to a socket that has joined.

- Credentials last 2 hours.
- Each room makes at most 40 credential requests to Cloudflare per hour. Failed requests count.
  The times of these requests are stored for about an hour.
- A request that takes longer than 5 seconds is given up.
- Missing credentials do not stop a join.

All rooms also share one limiter:

- It allows at most 20 requests per hour per client network address (IPv6 addresses are grouped by
  /64), and at most 500 requests in any 24 hours across all rooms. Failed requests count.
- The room waits at most 1 second for its answer.
- Over a limit, or without an answer, the join works and `iceServers` is null.
- The room's own limit is checked first. A join that the shared limiter refuses still counts for
  its room.
- The address is the one Cloudflare reports in `CF-Connecting-IP`. Without a valid one, no
  credentials are requested.

The shared limiter stores:

- a hash of the network address made with a random salt that changes daily, for about an hour;
- the time of each request, for about 24 hours;
- each salt, for about 25 hours.

`/turn-credentials` no longer exists. Every request to it gets status 410 with `{"error":"Gone"}`.

## Limits

- A peer ID is 1 to 64 letters (A-Z, a-z), digits or hyphens.
- A room holds at most 20 peers, with one entry per peer ID.
- A message is at most 64 KB (65,536 bytes of UTF-8).
- Each connection may send 1000 messages in any 10 seconds. Every message counts. This leaves room for a joiner to send an offer and about 50 candidates to each of 19 others.

Errors are sent as `{ "type": "error", "message": "..." }`:

| Message | When | Connection |
|---|---|---|
| `Missing peerId` | `join` has no `peerId`, or it is null or empty | stays open |
| `Invalid peerId` | `peerId` is not in the format above | stays open |
| `Already joined` | the connection has joined, or its join is waiting | stays open |
| `Peer ID already in use` | the ID is in the room and `rejoinToken` does not match | stays open |
| `Room is full` | the room has 20 peers | closed |
| `Not joined yet` | signaling before joining | stays open |
| `Peer not found` | the target is not in the room or cannot be reached | stays open |

The server closes connections with these codes:

| Code | Reason | When |
|---|---|---|
| 1008 | `Room is full` | after the error message of the same text |
| 1008 | `Too many messages` | over the message rate |
| 1009 | `Message too large` | over the message size |
| 1000 | `Replaced by a newer connection` | another connection rejoined with the token |

Logs contain fixed text, counts and HTTP status codes.

## Test

From the repository root:

```bash
node --test signaling/worker.test.js
```

## Protocol

### Join Room
```json
{ "type": "join", "roomCode": "shadow-7x9k2mq4w8zt", "peerId": "uuid-here" }
```

### Receive ICE Servers
Sent once per accepted join, immediately before `peers`:
```json
{ "type": "ice-servers", "iceServers": { "urls": ["turn:..."], "username": "...", "credential": "..." } }
```
When no credentials are available, `iceServers` is null and the client uses STUN only:
```json
{ "type": "ice-servers", "iceServers": null }
```

A second `join` on the same socket gets `{ "type": "error", "message": "Already joined" }`.

### Receive Peer List
```json
{ "type": "peers", "peers": ["peer-id-1", "peer-id-2"], "rejoinToken": "random-string" }
```

### Rejoin
Each accepted join gets a new `rejoinToken`, sent only to the peer that joined. While a peer ID is
in the room, a new connection can take its place by sending the token:
```json
{ "type": "join", "peerId": "uuid-here", "rejoinToken": "random-string" }
```
The old connection is closed, the others get `peer-left` and then `peer-joined`, and the old token
stops working. Once the ID has left the room, it can be joined without a token.

The web client does not send `rejoinToken`. A page reload joins with a new peer ID.

### Send Offer/Answer
```json
{ "type": "offer", "targetPeerId": "peer-id", "payload": { "sdp": "..." } }
{ "type": "answer", "targetPeerId": "peer-id", "payload": { "sdp": "..." } }
```

### Send ICE Candidate
```json
{ "type": "ice-candidate", "targetPeerId": "peer-id", "payload": { "candidate": "..." } }
```

### Peer Events
```json
{ "type": "peer-joined", "peerId": "new-peer-id" }
{ "type": "peer-left", "peerId": "left-peer-id" }
```

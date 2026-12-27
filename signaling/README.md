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

Deploy the worker first, then the site. A push to `main` deploys the site automatically
(`.github/workflows/deploy.yml`), so run `wrangler deploy` **before** merging or pushing to `main`.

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
- A join always succeeds, with or without credentials.

`/turn-credentials` no longer exists. Every request to it gets status 410 with `{"error":"Gone"}`.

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
{ "type": "peers", "peers": ["peer-id-1", "peer-id-2"] }
```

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

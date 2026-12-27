# 🔒 ShadowWhisper

**Ephemeral Peer-to-Peer Group Chat**

ShadowWhisper is a browser group chat built with Flutter and WebRTC. A signaling server connects participants, chat messages then travel between their browsers, and messages are kept in memory only.

> **Do not use it if you need anonymity.** The signaling server sees your room code, and participants can see each other's IP address. See [Security Model](#-security-model) for the other limits.

---

## ✨ Features

- **Room codes** - Create a room and share its code; anyone with the code can join
- **In-memory messages** - The app does not save messages to disk or browser storage
- **Hidden on leave** - When you leave, other participants' apps hide your messages
- **Peer-to-peer** - Messages use WebRTC data channels, encrypted in transit by WebRTC
- **Emoji reactions** - React to any message
- **Typing indicators** - See when others are typing
- **Screen blur** - The chat is blurred when the window loses focus

---

## 🚀 Quick Start

### Prerequisites

- **Flutter SDK** >= 3.16.5
- **Dart SDK** >= 3.2.3
- Modern web browser with WebRTC support

### Setup

```bash
# Clone the repository
git clone <repository-url>
cd ShadowWhisper

# Run the setup script
./init.sh
```

The app will be available at `http://localhost:8080`

### Manual Setup

```bash
# Install dependencies
flutter pub get

# Enable web platform
flutter config --enable-web

# Run the development server
flutter run -d chrome --web-port=8080
```

---

## 📱 Usage

### Creating a Room

1. Click **"Create Room"** on the landing page
2. Enter a room name
3. Optionally enable **Approval Mode** (not enforced between browsers: anyone with the code can join)
4. Share the generated room code with others

### Joining a Room

1. Click **"Join Room"** on the landing page
2. Enter the room code shared with you
3. Click **"Join Room"** to connect

### In the Chat

- **Send messages** - Up to 500 characters each
- **Add emoji reactions** - React to any message
- **View participants** - Click the people icon
- **Change display name** - Via settings gear icon
- **Leave room** - Click logout icon (your messages are hidden for the others)

---

## 🏗️ Architecture

```
lib/
├── main.dart                 # App entry point
├── app.dart                  # Root widget with Riverpod
├── core/
│   ├── networking/          # Signaling client and WebRTC connections
│   ├── theme/               # App theme and colors
│   └── routing/             # Navigation configuration
└── features/
    ├── landing/             # Landing page
    ├── room/                # Room creation/joining
    ├── chat/                # Chat interface
    └── settings/            # Settings screen
signaling/                    # Signaling server (Cloudflare Worker)
```

### Technology Stack

| Layer | Technology |
|-------|------------|
| Frontend | Flutter Web |
| State Management | Riverpod |
| Styling | Material (Dark Theme) |
| P2P Networking | WebRTC data channels (`flutter_webrtc`) |
| Signaling | Cloudflare Worker with Durable Objects, over WebSocket |
| NAT Traversal | STUN (Google) and TURN (Cloudflare) |
| Transport Encryption | WebRTC DTLS |

---

## 🔐 Security Model

### How a Connection Is Made

1. Your browser sends the room code to the signaling server over a WebSocket.
2. The server relays WebRTC offers, answers and ICE candidates between the participants.
3. The browsers open data channels to each other, one connection per pair. Chat messages travel over these and do not pass through the signaling server.

Google STUN servers are always configured. A Cloudflare TURN relay is added when credentials are available. Credentials are given only after joining a room and last 2 hours.

### Who Can See What

| Who | What they can see |
|-----|-------------------|
| Signaling server | Your room code, peer IDs and connection details, including IP addresses. Its logs contain the room size, and no room codes or peer IDs. It keeps the times of relay credential requests for about 24 hours, and for about an hour a hash of your network address, made with a random salt that changes daily. |
| STUN and TURN servers | Your IP address. A TURN relay also carries the encrypted traffic. |
| Participants | Your messages and your IP address. Participants can see each other's IP address. |

### Limits

- There is no app-level encryption. Messages are encrypted only by WebRTC while in transit.
- Connection fingerprints are not verified, so you must trust the signaling server not to interfere with connection setup.
- Room codes are generated at random, and anyone who has one can join.
- Approval mode, removing a participant and ending a room are not enforced between browsers.
- Hidden messages are not securely erased, and participants can copy or screenshot them.
- Screen blur does not stop screenshots or screen recording.
- Shadow mode is only a badge. It adds no protection.

### Abuse Limits

- Messages are limited to 500 characters
- Messages are limited to 5 per second per sender

Each receiving browser applies both limits. The signaling server accepts at most 20 peers per room, messages up to 64 KB, 1000 messages per 10 seconds per connection, and 40 relay credential requests per hour per room. Across all rooms, relay credential requests are also limited to 20 per hour per network address and 500 in any 24 hours in total. Over a relay credential limit, people can still join, without the relay.

---

## 🗺️ Planned, not built

- Kyber (post-quantum) encryption
- Onion routing
- Zero-knowledge room join
- Proof-of-work on join

---

## 🧪 Testing

- `test/honest_claims_test.dart` - checks that the app's claims match what it does. Run with `flutter test`.
- `test/p2p_manager_ice_servers_test.dart` - checks how the client gets and uses relay credentials. Run with `flutter test`.
- `test/room_code_test.dart` - checks the room code format and how the create and join screens use it. Run with `flutter test`.
- `signaling/worker.test.js` - tests for the signaling worker. Run with `node --test signaling/worker.test.js`.
- `test/signaling_worker_test.dart` - runs the worker tests as part of `flutter test`, which therefore needs Node.js.
- `test/deploy_workflow_test.dart` - checks that the site is deployed only after the tests pass. Run with `flutter test`.
- 10 dual-browser Playwright specs in `tests/e2e/dual-browser/specs/`. Run with `./tests/e2e/run-dual-tests.sh` against a running app.
- Older one-off `test-*.js` scripts in the repository root.

The Flutter tests and the signaling worker tests run on pull requests to `main` and before each deploy.

---

## 📄 License

This project is proprietary and confidential.

---

## ⚠️ Disclaimer

ShadowWhisper is designed for legitimate privacy needs. Users are responsible for complying with applicable laws and regulations in their jurisdiction.

---

<p align="center">
  <strong>Built with 🔒 by the ShadowWhisper Team</strong>
</p>

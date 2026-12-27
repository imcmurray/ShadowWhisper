import 'dart:async';
import 'dart:collection';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'p2p_message.dart';
import 'peer_connection.dart';
import 'signaling_client.dart';

/// Creates the signaling client for a room.
typedef SignalingClientFactory = SignalingClient Function(String serverUrl);

/// Creates the connection to one peer.
typedef PeerConnectionFactory = PeerConnection Function({
  required String peerId,
  required String localPeerId,
  required OnMessageCallback onMessage,
  required OnIceCandidateCallback onIceCandidate,
  OnConnectionStateCallback? onConnectionState,
  OnDataChannelOpenCallback? onDataChannelOpen,
  Map<String, dynamic>? iceServers,
});

/// Manages P2P connections for a room.
class P2PManager {
  final String signalingServerUrl;

  SignalingClient? _signalingClient;
  final Map<String, PeerConnection> _peers = {};
  String? _localPeerId;
  String? _localDisplayName;
  String? _localRoomName;
  bool _isCreator = false;
  Map<String, dynamic>? _iceServersConfig;

  // Typing indicator debounce - PERF FIX 2.3
  Timer? _typingDebounceTimer;
  bool _lastTypingState = false;
  static const int _typingDebounceMs = 300;

  final _messageController = StreamController<P2PMessage>.broadcast();
  final _connectionStateController = StreamController<P2PConnectionEvent>.broadcast();
  StreamSubscription<SignalingMessage>? _signalingSubscription;

  /// How long to wait for relay credentials before using STUN only.
  static const Duration iceServersTimeout = Duration(seconds: 3);

  final SignalingClientFactory _signalingClientFactory;
  final PeerConnectionFactory _peerConnectionFactory;

  // Signaling messages are kept until the credential wait ends, then handled
  // one at a time.
  final Queue<SignalingMessage> _signalingQueue = Queue<SignalingMessage>();
  Timer? _iceServersTimer;
  bool _iceServersWaitOver = false;
  bool _handlingQueue = false;
  int _session = 0; // changes on join and leave, so old work stops

  P2PManager({
    required this.signalingServerUrl,
    SignalingClientFactory? signalingClientFactory,
    PeerConnectionFactory? peerConnectionFactory,
  })  : _signalingClientFactory = signalingClientFactory ??
            ((serverUrl) => SignalingClient(serverUrl: serverUrl)),
        _peerConnectionFactory = peerConnectionFactory ?? PeerConnection.new;

  /// Build the ICE configuration, or null (STUN only) if the credentials are
  /// missing or malformed.
  Map<String, dynamic>? _buildIceServersConfig(Map<String, dynamic>? iceServers) {
    final urls = iceServers?['urls'];
    final username = iceServers?['username'];
    final credential = iceServers?['credential'];

    if (urls is! List ||
        urls.isEmpty ||
        urls.any((url) => url is! String) ||
        username is! String ||
        credential is! String) {
      return null;
    }

    return {
      'iceServers': [
        // Keep STUN servers as fallback
        {'urls': 'stun:stun.l.google.com:19302'},
        {'urls': 'stun:stun1.l.google.com:19302'},
        // Add TURN servers with credentials
        {
          'urls': urls.cast<String>(),
          'username': username,
          'credential': credential,
        },
      ],
    };
  }

  /// Stream of P2P messages from all peers. Each `senderId` has been checked
  /// against the connection the message arrived on.
  Stream<P2PMessage> get messages => _messageController.stream;

  /// Stream of connection events.
  Stream<P2PConnectionEvent> get connectionEvents => _connectionStateController.stream;

  /// Our local peer ID.
  String? get localPeerId => _localPeerId;

  /// List of connected peer IDs.
  List<String> get connectedPeers => _peers.keys.toList();

  /// Join a room and start connecting to peers.
  Future<void> joinRoom({
    required String roomCode,
    required String peerId,
    required String displayName,
    String? roomName,
    bool isCreator = false,
  }) async {
    _localPeerId = peerId;
    _localDisplayName = displayName;
    _localRoomName = roomName;
    _isCreator = isCreator;

    _resetSignalingState();
    final session = _session;

    _signalingClient = _signalingClientFactory(signalingServerUrl);

    _signalingSubscription = _signalingClient!.messages.listen(_onSignalingMessage);

    await _signalingClient!.connect(roomCode, peerId);

    // The room sends relay credentials after the join; don't wait for long
    if (session != _session || _iceServersWaitOver) return;
    _iceServersTimer = Timer(iceServersTimeout, _endIceServersWait);
  }

  void _resetSignalingState() {
    _session++;
    _iceServersTimer?.cancel();
    _iceServersTimer = null;
    _iceServersWaitOver = false;
    _iceServersConfig = null;
    _signalingQueue.clear();
    _handlingQueue = false;
  }

  /// Send a chat message to all connected peers.
  void sendChatMessage({
    required String messageId,
    required String content,
  }) {
    if (_localPeerId == null || _localDisplayName == null) return;

    final message = P2PMessage.chat(
      senderId: _localPeerId!,
      messageId: messageId,
      content: content,
      displayName: _localDisplayName!,
    );

    _broadcast(message);
  }

  /// Send a typing indicator to all connected peers.
  /// Uses debouncing to reduce network traffic - PERF FIX 2.3
  void sendTypingIndicator(bool isTyping) {
    if (_localPeerId == null) return;

    // Cancel any pending debounce timer
    _typingDebounceTimer?.cancel();

    // If stopping typing, send immediately (no delay for responsiveness)
    if (!isTyping && _lastTypingState) {
      _lastTypingState = false;
      final message = P2PMessage.typing(
        senderId: _localPeerId!,
        isTyping: false,
      );
      _broadcast(message);
      return;
    }

    // If starting typing, debounce to avoid spam from rapid keystrokes
    if (isTyping && !_lastTypingState) {
      _typingDebounceTimer = Timer(
        Duration(milliseconds: _typingDebounceMs),
        () {
          if (_localPeerId == null) return;
          _lastTypingState = true;
          final message = P2PMessage.typing(
            senderId: _localPeerId!,
            isTyping: true,
          );
          _broadcast(message);
        },
      );
    }
  }

  /// Send a reaction to a message to all connected peers.
  void sendReaction({
    required String messageId,
    required String emoji,
  }) {
    if (_localPeerId == null) return;

    final message = P2PMessage.reaction(
      senderId: _localPeerId!,
      messageId: messageId,
      emoji: emoji,
    );

    _broadcast(message);
  }

  /// Leave the room and disconnect from all peers.
  Future<void> leaveRoom() async {
    // Before any await: nothing kept is handled after leaving
    _resetSignalingState();

    // Clean up typing debounce timer - PERF FIX 2.3
    _typingDebounceTimer?.cancel();
    _typingDebounceTimer = null;
    _lastTypingState = false;

    if (_localPeerId != null) {
      final goodbye = P2PMessage.goodbye(senderId: _localPeerId!);
      _broadcast(goodbye);
    }

    await _signalingSubscription?.cancel();
    _signalingClient?.disconnect();
    _signalingClient?.dispose();
    _signalingClient = null;

    final peers = _peers.values.toList();
    _peers.clear();
    for (final peer in peers) {
      await peer.close();
    }

    _localPeerId = null;
    _localDisplayName = null;
  }

  void _onSignalingMessage(SignalingMessage message) {
    if (message.type == SignalingMessageType.iceServers) {
      // Too late once the wait has ended: the session keeps its configuration
      if (_iceServersWaitOver) return;
      _iceServersConfig = _buildIceServersConfig(message.iceServers);
      _endIceServersWait();
      return;
    }

    _signalingQueue.add(message);
    _handleSignalingQueue();
  }

  void _endIceServersWait() {
    _iceServersTimer?.cancel();
    _iceServersTimer = null;
    _iceServersWaitOver = true;
    _handleSignalingQueue();
  }

  Future<void> _handleSignalingQueue() async {
    if (!_iceServersWaitOver || _handlingQueue) return;
    _handlingQueue = true;
    final session = _session;

    while (session == _session && _signalingQueue.isNotEmpty) {
      try {
        await _handleSignalingMessage(_signalingQueue.removeFirst());
      } catch (_) {
        // One bad message must not stop the ones after it
      }
    }

    if (session == _session) _handlingQueue = false;
  }

  Future<void> _handleSignalingMessage(SignalingMessage message) async {
    final session = _session;

    switch (message.type) {
      case SignalingMessageType.peers:
        // We received the list of existing peers - initiate connections to them
        if (message.peers != null) {
          for (final peerId in message.peers!) {
            if (session != _session) return;
            await _initiateConnection(peerId);
          }
        }
        break;

      case SignalingMessageType.peerJoined:
        // A new peer joined - they will initiate connection to us
        if (message.peerId != null) {
          _connectionStateController.add(P2PConnectionEvent(
            peerId: message.peerId!,
            type: P2PConnectionEventType.peerDiscovered,
          ));
        }
        break;

      case SignalingMessageType.peerLeft:
        // A peer left - clean up their connection
        if (message.peerId != null) {
          await _removePeer(message.peerId!);
        }
        break;

      case SignalingMessageType.offer:
        // Received an offer - handle it
        if (message.peerId != null && message.payload != null) {
          await _handleOffer(message.peerId!, message.payload!);
        }
        break;

      case SignalingMessageType.answer:
        // Received an answer - handle it
        if (message.peerId != null && message.payload != null) {
          await _handleAnswer(message.peerId!, message.payload!);
        }
        break;

      case SignalingMessageType.iceCandidate:
        // Received an ICE candidate - add it
        if (message.peerId != null && message.payload != null) {
          await _handleIceCandidate(message.peerId!, message.payload!);
        }
        break;

      case SignalingMessageType.iceServers:
        // Handled on arrival, never queued
        break;

      case SignalingMessageType.error:
        // Signaling error - connection may fail but no logging in production
        break;
    }
  }

  Future<void> _initiateConnection(String peerId) async {
    // Don't connect to self or existing peers
    if (peerId == _localPeerId || _peers.containsKey(peerId) || _localPeerId == null) return;

    final session = _session;
    final peerConnection = _peerConnectionFactory(
      peerId: peerId,
      localPeerId: _localPeerId!,
      onMessage: (text) => _handlePeerMessage(peerId, text),
      onIceCandidate: (candidate) {
        _signalingClient?.sendIceCandidate(peerId, candidate);
      },
      onConnectionState: (state) {
        _handleConnectionStateChange(peerId, state);
      },
      onDataChannelOpen: () {
        _sendHelloMessage(peerId);
      },
      iceServers: _iceServersConfig,
    );

    _peers[peerId] = peerConnection;
    await peerConnection.initialize();
    if (session != _session) {
      // Left while initializing: close what initialize() has just created
      await peerConnection.close();
      return;
    }

    // Create and send offer
    final offer = await peerConnection.createOffer();
    if (session != _session) return;
    _signalingClient?.sendOffer(peerId, offer);

    _connectionStateController.add(P2PConnectionEvent(
      peerId: peerId,
      type: P2PConnectionEventType.connecting,
    ));
  }

  Future<void> _handleOffer(String peerId, Map<String, dynamic> payload) async {
    // Don't handle offers from self
    if (_localPeerId == null || peerId == _localPeerId) return;

    final session = _session;

    // Glare resolution: if we already have a connection to this peer, use tie-breaker
    // The peer with the lexicographically lower ID becomes the initiator
    if (_peers.containsKey(peerId)) {
      if (_localPeerId!.compareTo(peerId) < 0) {
        // We have lower ID, we should be initiator - ignore their offer
        return;
      } else {
        // They have lower ID, they should be initiator - abandon our connection
        await _peers[peerId]?.close();
        if (session != _session) return;
        _peers.remove(peerId);
      }
    }

    // Create peer connection if it doesn't exist
    if (!_peers.containsKey(peerId)) {
      final peerConnection = _peerConnectionFactory(
        peerId: peerId,
        localPeerId: _localPeerId!,
        onMessage: (text) => _handlePeerMessage(peerId, text),
        onIceCandidate: (candidate) {
          _signalingClient?.sendIceCandidate(peerId, candidate);
        },
        onConnectionState: (state) {
          _handleConnectionStateChange(peerId, state);
        },
        onDataChannelOpen: () {
          _sendHelloMessage(peerId);
        },
        iceServers: _iceServersConfig,
      );

      _peers[peerId] = peerConnection;
      await peerConnection.initialize();
      if (session != _session) {
        await peerConnection.close();
        return;
      }
    }

    final offer = RTCSessionDescription(
      payload['sdp'] as String?,
      payload['type'] as String?,
    );

    final answer = await _peers[peerId]!.handleOffer(offer);
    if (session != _session) return;
    _signalingClient?.sendAnswer(peerId, answer);
  }

  Future<void> _handleAnswer(String peerId, Map<String, dynamic> payload) async {
    final peerConnection = _peers[peerId];
    if (peerConnection == null) return;

    final answer = RTCSessionDescription(
      payload['sdp'] as String?,
      payload['type'] as String?,
    );

    await peerConnection.handleAnswer(answer);
  }

  Future<void> _handleIceCandidate(String peerId, Map<String, dynamic> payload) async {
    final peerConnection = _peers[peerId];
    if (peerConnection == null) return;

    final candidate = RTCIceCandidate(
      payload['candidate'] as String?,
      payload['sdpMid'] as String?,
      payload['sdpMLineIndex'] as int?,
    );

    await peerConnection.addIceCandidate(candidate);
  }

  void _handlePeerMessage(String connectionPeerId, String text) {
    if (_messageController.isClosed) return;

    // A peer may only speak for itself
    final message = P2PMessage.tryParse(text);
    if (message == null || message.senderId != connectionPeerId) return;

    _messageController.add(message);
  }

  void _handleConnectionStateChange(String peerId, RTCPeerConnectionState state) {
    P2PConnectionEventType eventType;

    switch (state) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        eventType = P2PConnectionEventType.connected;
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        eventType = P2PConnectionEventType.disconnected;
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        eventType = P2PConnectionEventType.failed;
        break;
      case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        eventType = P2PConnectionEventType.disconnected;
        break;
      default:
        return;
    }

    _connectionStateController.add(P2PConnectionEvent(
      peerId: peerId,
      type: eventType,
    ));
  }

  /// Send hello message to a specific peer when data channel opens.
  void _sendHelloMessage(String peerId) {
    if (_localPeerId == null || _localDisplayName == null) return;

    final hello = P2PMessage.hello(
      senderId: _localPeerId!,
      displayName: _localDisplayName!,
      roomName: _localRoomName,
      isCreator: _isCreator,
    );
    _peers[peerId]?.sendMessage(hello);
  }

  Future<void> _removePeer(String peerId) async {
    final peerConnection = _peers.remove(peerId);
    await peerConnection?.close();

    _connectionStateController.add(P2PConnectionEvent(
      peerId: peerId,
      type: P2PConnectionEventType.disconnected,
    ));
  }

  void _broadcast(P2PMessage message) {
    for (final peer in _peers.values) {
      peer.sendMessage(message);
    }
  }

  /// Clean up resources.
  void dispose() {
    leaveRoom();
    _messageController.close();
    _connectionStateController.close();
  }
}

/// Types of P2P connection events.
enum P2PConnectionEventType {
  peerDiscovered,
  connecting,
  connected,
  disconnected,
  failed,
}

/// A P2P connection event.
class P2PConnectionEvent {
  final String peerId;
  final P2PConnectionEventType type;

  P2PConnectionEvent({
    required this.peerId,
    required this.type,
  });
}

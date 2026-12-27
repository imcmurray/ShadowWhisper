import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/room/providers/room_provider.dart';
import '../constants/app_constants.dart';
import 'p2p_manager.dart';
import 'p2p_message.dart';

/// Signaling server URL
const String signalingServerUrl = 'wss://shadowwhisper-signaling.ianmc.workers.dev';

/// P2P connection state
enum P2PState {
  disconnected,
  connecting,
  connected,
  error,
}

/// P2P provider state
class P2PProviderState {
  final P2PState state;
  final String? errorMessage;
  final List<String> connectedPeers;

  const P2PProviderState({
    this.state = P2PState.disconnected,
    this.errorMessage,
    this.connectedPeers = const [],
  });

  P2PProviderState copyWith({
    P2PState? state,
    String? errorMessage,
    List<String>? connectedPeers,
  }) {
    return P2PProviderState(
      state: state ?? this.state,
      errorMessage: errorMessage ?? this.errorMessage,
      connectedPeers: connectedPeers ?? this.connectedPeers,
    );
  }
}

/// Creates the manager for a room. Overridden in tests.
final p2pManagerFactoryProvider = Provider<P2PManager Function()>(
  (ref) => () => P2PManager(signalingServerUrl: signalingServerUrl),
);

/// P2P state notifier provider
final p2pProvider = StateNotifierProvider<P2PNotifier, P2PProviderState>((ref) {
  return P2PNotifier(ref);
});

/// P2P state notifier
class P2PNotifier extends StateNotifier<P2PProviderState> {
  final Ref _ref;
  P2PManager? _manager;
  StreamSubscription<P2PMessage>? _messageSubscription;
  StreamSubscription<P2PConnectionEvent>? _connectionSubscription;
  bool _isDisposed = false;

  static const int _maxDisplayNameLength = 50; // in code points
  final Map<String, String> _helloNames = {}; // peer ID -> name from its hello
  String? _creatorPeerId; // first peer that claimed to be creator
  bool _connectedAsCreator = false;
  String? _roomCode;

  P2PNotifier(this._ref) : super(const P2PProviderState());

  /// Connect to a room via P2P
  Future<void> connect({
    required String roomCode,
    String? roomName,
    bool isCreator = false,
  }) async {
    if (_manager != null) {
      await disconnect();
    }

    _helloNames.clear();
    _creatorPeerId = null;
    _connectedAsCreator = isCreator;
    _roomCode = roomCode;

    state = state.copyWith(state: P2PState.connecting);

    try {
      final peerId = _ref.read(currentPeerIdProvider);
      final displayName = _ref.read(currentDisplayNameProvider);

      _manager = _ref.read(p2pManagerFactoryProvider)();

      // Listen for P2P messages
      _messageSubscription = _manager!.messages.listen(_handleMessage);

      // Listen for connection events
      _connectionSubscription = _manager!.connectionEvents.listen(_handleConnectionEvent);

      await _manager!.joinRoom(
        roomCode: roomCode,
        peerId: peerId,
        displayName: displayName,
        roomName: roomName,
        isCreator: isCreator,
      );

      state = state.copyWith(state: P2PState.connected);
    } catch (error) {
      state = state.copyWith(
        state: P2PState.error,
        errorMessage: error.toString(),
      );
    }
  }

  /// Disconnect from P2P
  Future<void> disconnect() async {
    await _messageSubscription?.cancel();
    await _connectionSubscription?.cancel();
    await _manager?.leaveRoom();
    _manager?.dispose();
    _manager = null;

    if (!_isDisposed) state = const P2PProviderState();
  }

  /// Send a chat message via P2P
  void sendChatMessage({
    required String messageId,
    required String content,
  }) {
    _manager?.sendChatMessage(
      messageId: messageId,
      content: content,
    );
  }

  /// Send typing indicator via P2P
  void sendTypingIndicator(bool isTyping) {
    _manager?.sendTypingIndicator(isTyping);
  }

  /// Send a reaction to a message via P2P
  void sendReaction({
    required String messageId,
    required String emoji,
  }) {
    _manager?.sendReaction(messageId: messageId, emoji: emoji);
  }

  void _handleMessage(P2PMessage message) {
    // Guard against callbacks after disposal
    if (_isDisposed) return;

    try {
      switch (message.type) {
        case P2PMessageType.hello:
          // A peer said hello - they're connected
          _handleHello(message);
          break;

        case P2PMessageType.goodbye:
          // A peer is leaving
          _helloNames.remove(message.senderId);
          _ref.read(roomProvider.notifier).removeRemoteParticipant(message.senderId);
          break;

        case P2PMessageType.chatMessage:
          // Received a chat message
          final messageId = message.payload['messageId'] as String?;
          final content = message.payload['content'] as String?;
          final displayName = _helloNames[message.senderId];
          if (messageId != null && content != null && displayName != null) {
            _ref.read(messagesProvider.notifier).addMessage(
              messageId: messageId,
              senderPeerId: message.senderId,
              senderDisplayName: displayName,
              content: content,
            );
          }
          break;

        case P2PMessageType.typingStart:
          if (!_helloNames.containsKey(message.senderId)) break;
          _ref.read(roomProvider.notifier).setTyping(message.senderId, true);
          break;

        case P2PMessageType.typingStop:
          if (!_helloNames.containsKey(message.senderId)) break;
          _ref.read(roomProvider.notifier).setTyping(message.senderId, false);
          break;

        case P2PMessageType.messageReaction:
          if (!_helloNames.containsKey(message.senderId)) break;
          final messageId = message.payload['messageId'] as String?;
          final emoji = message.payload['emoji'] as String?;
          // Only emojis the picker offers are accepted from others
          if (messageId != null && AppConstants.reactionEmojis.contains(emoji)) {
            _ref.read(messagesProvider.notifier).addReaction(
              messageId,
              emoji!,
              message.senderId,
            );
          }
          break;

        default:
          // Handle other message types as needed
          break;
      }
    } catch (error) {
      // Provider might be disposed, ignore errors during cleanup
      print('Error handling P2P message: $error');
    }
  }

  void _handleHello(P2PMessage message) {
    final name = (message.payload['displayName'] as String).trim();
    if (name.isEmpty) return;

    // Cut by code points so that a surrogate pair is never split
    final displayName = String.fromCharCodes(name.runes.take(_maxDisplayNameLength));
    final peerId = message.senderId;
    _helloNames[peerId] = displayName;

    final room = _ref.read(roomProvider.notifier);
    // Add them as a participant if not already present
    room.addRemoteParticipant(peerId: peerId, displayName: displayName);
    room.updateDisplayName(peerId, displayName);

    // Only the first peer to claim to be the creator may name the room
    final isCreator = message.payload['isCreator'] as bool? ?? false;
    if (!isCreator || _isLocalUserCreator()) return;
    _creatorPeerId ??= peerId;

    final roomName = message.payload['roomName'] as String?;
    if (peerId == _creatorPeerId && roomName != null) {
      room.updateRoomName(roomName);
    }
  }

  bool _isLocalUserCreator() {
    if (_connectedAsCreator) return true;

    // A creator who left and rejoined connects with isCreator false
    final room = _ref.read(roomProvider);
    return room != null &&
        room.roomCode == _roomCode &&
        room.creatorPeerId == _ref.read(currentPeerIdProvider);
  }

  void _handleConnectionEvent(P2PConnectionEvent event) {
    // Guard against callbacks after disposal
    if (_isDisposed) return;

    try {
      switch (event.type) {
        case P2PConnectionEventType.connected:
          final peers = [...state.connectedPeers, event.peerId];
          state = state.copyWith(connectedPeers: peers);
          break;

        case P2PConnectionEventType.disconnected:
        case P2PConnectionEventType.failed:
          final peers = state.connectedPeers.where((p) => p != event.peerId).toList();
          state = state.copyWith(connectedPeers: peers);
          // Mark participant as disconnected
          _ref.read(roomProvider.notifier).markParticipantDisconnected(event.peerId);
          break;

        default:
          break;
      }
    } catch (error) {
      // Provider might be disposed, ignore errors during cleanup
      print('Error handling connection event: $error');
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    disconnect();
    super.dispose();
  }
}

/// P2P message types for ShadowWhisper.
///
/// These messages are sent directly between peers over WebRTC data channels.
library;

import 'dart:convert';

enum P2PMessageType {
  // Connection management
  hello,
  goodbye,
  heartbeat,

  // Room state
  roomState,
  participantJoin,
  participantLeave,
  participantKick,

  // Chat
  chatMessage,
  typingStart,
  typingStop,
  messageReaction,
  messageSeen,

  // Admin (approval mode)
  joinRequest,
  joinApprove,
  joinReject,
}

/// A message sent between peers.
class P2PMessage {
  final P2PMessageType type;
  final String senderId;
  final DateTime timestamp;
  final Map<String, dynamic> payload;

  P2PMessage({
    required this.type,
    required this.senderId,
    DateTime? timestamp,
    this.payload = const {},
  }) : timestamp = timestamp ?? DateTime.now();

  /// Parse a message received from a peer, or null if it is malformed or of an
  /// unknown type. Never throws.
  static P2PMessage? tryParse(String text) {
    try {
      final json = jsonDecode(text);
      if (json is! Map<String, dynamic>) return null;

      final typeName = json['type'];
      final senderId = json['senderId'];
      final timestampText = json['timestamp'];
      final payload = json['payload'] ?? <String, dynamic>{};
      if (typeName is! String ||
          senderId is! String ||
          senderId.isEmpty ||
          timestampText is! String ||
          payload is! Map<String, dynamic>) {
        return null;
      }

      final type = P2PMessageType.values.asNameMap()[typeName];
      final timestamp = DateTime.tryParse(timestampText);
      if (type == null || timestamp == null || !_isValidPayload(type, payload)) {
        return null;
      }

      return P2PMessage(
        type: type,
        senderId: senderId,
        timestamp: timestamp,
        payload: payload,
      );
    } catch (_) {
      return null;
    }
  }

  /// Whether the payload has the fields that are read for this type.
  static bool _isValidPayload(
    P2PMessageType type,
    Map<String, dynamic> payload,
  ) {
    switch (type) {
      case P2PMessageType.hello:
        return payload['displayName'] is String &&
            payload['roomName'] is String? &&
            payload['isCreator'] is bool?;
      case P2PMessageType.chatMessage:
        return payload['messageId'] is String && payload['content'] is String;
      case P2PMessageType.messageReaction:
        return payload['messageId'] is String && payload['emoji'] is String;
      default:
        return true;
    }
  }

  Map<String, dynamic> toJson() {
    return {
      'type': type.name,
      'senderId': senderId,
      'timestamp': timestamp.toIso8601String(),
      'payload': payload,
    };
  }

  /// Create a hello message for initial handshake.
  factory P2PMessage.hello({
    required String senderId,
    required String displayName,
    String? roomName,
    bool isCreator = false,
  }) {
    return P2PMessage(
      type: P2PMessageType.hello,
      senderId: senderId,
      payload: {
        'displayName': displayName,
        if (roomName != null) 'roomName': roomName,
        'isCreator': isCreator,
      },
    );
  }

  /// Create a chat message.
  factory P2PMessage.chat({
    required String senderId,
    required String messageId,
    required String content,
    required String displayName,
  }) {
    return P2PMessage(
      type: P2PMessageType.chatMessage,
      senderId: senderId,
      payload: {
        'messageId': messageId,
        'content': content,
        'displayName': displayName,
      },
    );
  }

  /// Create a typing indicator message.
  factory P2PMessage.typing({
    required String senderId,
    required bool isTyping,
  }) {
    return P2PMessage(
      type: isTyping ? P2PMessageType.typingStart : P2PMessageType.typingStop,
      senderId: senderId,
    );
  }

  /// Create a heartbeat message.
  factory P2PMessage.heartbeat({required String senderId}) {
    return P2PMessage(
      type: P2PMessageType.heartbeat,
      senderId: senderId,
    );
  }

  /// Create a goodbye message.
  factory P2PMessage.goodbye({required String senderId}) {
    return P2PMessage(
      type: P2PMessageType.goodbye,
      senderId: senderId,
    );
  }

  /// Create a message reaction.
  factory P2PMessage.reaction({
    required String senderId,
    required String messageId,
    required String emoji,
  }) {
    return P2PMessage(
      type: P2PMessageType.messageReaction,
      senderId: senderId,
      payload: {
        'messageId': messageId,
        'emoji': emoji,
      },
    );
  }
}

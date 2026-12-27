import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shadow_whisper/core/networking/p2p_manager.dart';
import 'package:shadow_whisper/core/networking/p2p_message.dart';
import 'package:shadow_whisper/core/networking/p2p_provider.dart';
import 'package:shadow_whisper/core/networking/peer_connection.dart';
import 'package:shadow_whisper/core/networking/signaling_client.dart';
import 'package:shadow_whisper/features/room/domain/chat_message.dart';
import 'package:shadow_whisper/features/room/domain/participant.dart';
import 'package:shadow_whisper/features/room/providers/room_provider.dart';

class FakeSignaling implements SignalingClient {
  final controller = StreamController<SignalingMessage>.broadcast();

  @override
  String get serverUrl => 'ws://fake';
  @override
  Stream<SignalingMessage> get messages => controller.stream;
  @override
  bool get isConnected => true;
  @override
  String? get peerId => 'me';
  @override
  Future<void> connect(String roomCode, String peerId) async {}
  @override
  void sendOffer(String targetPeerId, RTCSessionDescription offer) {}
  @override
  void sendAnswer(String targetPeerId, RTCSessionDescription answer) {}
  @override
  void sendIceCandidate(String targetPeerId, RTCIceCandidate candidate) {}
  @override
  void disconnect() {}
  @override
  void dispose() {}

  void ice() => controller.add(SignalingMessage(type: SignalingMessageType.iceServers));
  void peers(List<String> ids) =>
      controller.add(SignalingMessage(type: SignalingMessageType.peers, peers: ids));
  void offer(String from) => controller.add(SignalingMessage(
      type: SignalingMessageType.offer,
      peerId: from,
      payload: {'sdp': 'o', 'type': 'offer'}));
}

class FakePeer implements PeerConnection {
  FakePeer(this.peerId, this.localPeerId, this.onMessage, this.onIceCandidate,
      this.onConnectionState, this.onDataChannelOpen);

  final sentMessages = <P2PMessage>[];

  @override
  final String peerId;
  @override
  final String localPeerId;
  @override
  final OnMessageCallback onMessage;
  @override
  final OnIceCandidateCallback onIceCandidate;
  @override
  final OnConnectionStateCallback? onConnectionState;
  @override
  final OnDataChannelOpenCallback? onDataChannelOpen;
  @override
  Map<String, dynamic> get iceServersConfig => defaultWebRtcConfiguration;
  @override
  bool get isConnected => true;
  @override
  Future<void> initialize() async {}
  @override
  Future<RTCSessionDescription> createOffer() async => RTCSessionDescription('o', 'offer');
  @override
  Future<RTCSessionDescription> handleOffer(RTCSessionDescription offer) async =>
      RTCSessionDescription('a', 'answer');
  @override
  Future<void> handleAnswer(RTCSessionDescription answer) async {}
  @override
  Future<void> addIceCandidate(RTCIceCandidate candidate) async {}
  @override
  bool sendMessage(P2PMessage message) {
    sentMessages.add(message);
    return true;
  }

  @override
  Future<void> close() async {}
}

/// Creates real managers with fake signaling and fake connections.
class Network {
  final clients = <FakeSignaling>[];
  final created = <FakePeer>[];

  P2PManager manager() => P2PManager(
        signalingServerUrl: 'ws://fake',
        signalingClientFactory: (url) {
          final client = FakeSignaling();
          clients.add(client);
          return client;
        },
        peerConnectionFactory: ({
          required String peerId,
          required String localPeerId,
          required OnMessageCallback onMessage,
          required OnIceCandidateCallback onIceCandidate,
          OnConnectionStateCallback? onConnectionState,
          OnDataChannelOpenCallback? onDataChannelOpen,
          Map<String, dynamic>? iceServers,
        }) {
          final peer = FakePeer(peerId, localPeerId, onMessage, onIceCandidate,
              onConnectionState, onDataChannelOpen);
          created.add(peer);
          return peer;
        },
      );

  /// The newest connection to [id].
  FakePeer peer(String id) => created.lastWhere((p) => p.peerId == id);
}

Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

String wire(String type, String from, [Map<String, dynamic>? payload]) => jsonEncode({
      'type': type,
      'senderId': from,
      'timestamp': '2026-01-02T03:04:05.000',
      if (payload != null) 'payload': payload,
    });

String hello(String from, String name, {bool? isCreator, String? roomName}) =>
    wire('hello', from, {
      'displayName': name,
      if (isCreator != null) 'isCreator': isCreator,
      if (roomName != null) 'roomName': roomName,
    });

String chat(String from, String content, {Object? displayName = 'ignored'}) =>
    wire('chatMessage', from, {
      'messageId': 'id-$content',
      'content': content,
      if (displayName != null) 'displayName': displayName,
    });

String reaction(String from, String messageId, String emoji) =>
    wire('messageReaction', from, {'messageId': messageId, 'emoji': emoji});

/// The app side: a container whose manager runs on a [Network].
class App {
  App() {
    container = ProviderContainer(overrides: [
      p2pManagerFactoryProvider.overrideWithValue(net.manager),
    ]);
    container.read(currentPeerIdProvider.notifier).state = 'me';
    container.read(currentDisplayNameProvider.notifier).state = 'Me';
  }

  final net = Network();
  late final ProviderContainer container;
  bool disposed = false;

  RoomNotifier get roomNotifier => container.read(roomProvider.notifier);
  P2PNotifier get p2p => container.read(p2pProvider.notifier);
  String? get roomName => container.read(roomProvider)?.roomName;
  List<ChatMessage> get messages => container.read(messagesProvider);
  List<String> get notifications =>
      container.read(notificationsProvider).map((n) => n.message).toList();

  Participant? participant(String id) {
    for (final p in container.read(participantsProvider)) {
      if (p.peerId == id) return p;
    }
    return null;
  }

  Future<void> connect(String code, {bool isCreator = false}) async {
    await p2p.connect(roomCode: code, isCreator: isCreator);
    net.clients.last
      ..ice()
      ..peers(['a', 'b']);
    await settle();
  }

  /// Delivers [text] on the connection to [from].
  Future<void> send(String from, String text) async {
    net.peer(from).onMessage(text);
    await settle();
  }

  Future<void> greet() async {
    await send('a', hello('a', 'Alice'));
    await send('b', hello('b', 'Bob'));
  }

  /// Everything a message from a peer may change.
  List<Object?> snapshot() => [
        container.read(roomProvider),
        container.read(messagesProvider),
        container.read(notificationsProvider),
      ];

  void expectUnchanged(List<Object?> before, {String? reason}) {
    final after = snapshot();
    for (var i = 0; i < before.length; i++) {
      expect(identical(after[i], before[i]), isTrue, reason: reason ?? 'state $i changed');
    }
  }

  Future<void> dispose() async {
    if (disposed) return;
    disposed = true;
    container.dispose();
    await settle();
  }
}

/// Joins room 'r' as a non-creator with peers a and b connected.
Future<App> joined() async {
  final app = App();
  addTearDown(app.dispose);
  app.roomNotifier.joinRoom(roomCode: 'r', roomName: 'Room');
  await app.connect('r');
  expect(app.net.created.map((p) => p.peerId), ['a', 'b']);
  return app;
}

/// Creates room 'r' with name 'Mine' and connects as its creator.
Future<App> created() async {
  final app = App();
  addTearDown(app.dispose);
  app.roomNotifier.createRoom(roomName: 'Mine', roomCode: 'r', approvalMode: false);
  await app.connect('r', isCreator: true);
  return app;
}

/// A payload that is valid for [type].
Map<String, dynamic> validPayload(P2PMessageType type) => switch (type) {
      P2PMessageType.hello => {'displayName': 'N'},
      P2PMessageType.chatMessage => {'messageId': 'm', 'content': 'c'},
      P2PMessageType.messageReaction => {'messageId': 'm', 'emoji': 'e'},
      _ => <String, dynamic>{},
    };

/// Every malformed input of acceptance criterion 15, sent in the name of 'a'.
Map<String, String> malformedInputs() {
  Map<String, dynamic> base(String type, Map<String, dynamic> payload) => {
        'type': type,
        'senderId': 'a',
        'timestamp': '2026-01-02T03:04:05.000',
        'payload': payload,
      };
  Map<String, dynamic> validHello() => base('hello', {'displayName': 'Mallory'});

  final result = <String, String>{
    'empty text': '',
    'not JSON': 'not json {',
    'truncated JSON': '{"type":"hello"',
    'top null': 'null',
    'top number': '5',
    'top string': '"hello"',
    'top array': '[]',
    'top array of a message': jsonEncode([validHello()]),
  };
  void without(String key) =>
      result['$key missing'] = jsonEncode(validHello()..remove(key));
  void replaced(String name, String key, Object? value) =>
      result[name] = jsonEncode(validHello()..[key] = value);

  without('type');
  replaced('type a number', 'type', 1);
  replaced('type unknown', 'type', 'shout');
  without('senderId');
  replaced('senderId empty', 'senderId', '');
  replaced('senderId a number', 'senderId', 7);
  without('timestamp');
  replaced('timestamp a number', 'timestamp', 1700000000);
  replaced('timestamp unparsable', 'timestamp', 'yesterday');
  replaced('payload a string', 'payload', 'x');
  replaced('payload an array', 'payload', <Object>[]);

  final fields = <String, (Map<String, dynamic>, List<String>, Map<String, Object>)>{
    'hello': (
      {'displayName': 'Mallory', 'roomName': 'Evil', 'isCreator': true},
      ['displayName'],
      {'displayName': 5, 'roomName': 5, 'isCreator': 'true'},
    ),
    'chatMessage': (
      {'messageId': 'm', 'content': 'c'},
      ['messageId', 'content'],
      {'messageId': 5, 'content': 5},
    ),
    'messageReaction': (
      {'messageId': 'm', 'emoji': 'e'},
      ['messageId', 'emoji'],
      {'messageId': 5, 'emoji': <Object>[]},
    ),
  };
  fields.forEach((type, spec) {
    final (payload, needed, wrong) = spec;
    for (final key in needed) {
      result['$type without $key'] =
          jsonEncode(base(type, Map.of(payload)..remove(key)));
      result['$type with null $key'] =
          jsonEncode(base(type, Map.of(payload)..[key] = null));
    }
    wrong.forEach((key, value) {
      result['$type with wrong $key'] =
          jsonEncode(base(type, Map.of(payload)..[key] = value));
    });
  });
  return result;
}

void main() {
  group('sender check', () {
    test('AC1 a chat in another peer\'s name is dropped', () async {
      final app = await joined();
      await app.greet();
      final before = app.snapshot();
      await app.send('a', chat('b', 'forged'));
      app.expectUnchanged(before);
      expect(app.messages, isEmpty);
    });

    test('AC2 a goodbye in another peer\'s name is dropped', () async {
      final app = await joined();
      await app.greet();
      await app.send('b', chat('b', 'first'));
      await app.send('a', wire('goodbye', 'b'));
      expect(app.participant('b'), isNotNull);
      expect(app.messages.single.isRemoved, isFalse);
      await app.send('b', chat('b', 'second'));
      expect(app.messages.map((m) => m.content), ['first', 'second']);
    });

    test('AC3 typing in another peer\'s name is dropped', () async {
      final app = await joined();
      await app.greet();
      await app.send('a', wire('typingStart', 'b'));
      expect(app.participant('b')!.isTyping, isFalse);
      await app.send('b', wire('typingStart', 'b'));
      await app.send('a', wire('typingStop', 'b'));
      expect(app.participant('b')!.isTyping, isTrue);
    });

    test('AC4 a reaction in another peer\'s name is dropped', () async {
      final app = await joined();
      await app.greet();
      app.container.read(messagesProvider.notifier).addMessage(
          messageId: 'mine-id', senderPeerId: 'me', senderDisplayName: 'Me', content: 'mine');
      await app.send('a', reaction('b', app.messages.single.messageId, '👍'));
      expect(app.messages.single.reactions, isEmpty);
    });

    test('AC5 a hello in another peer\'s name is dropped', () async {
      final app = await joined();
      final before = app.snapshot();
      await app.send('a', hello('b', 'Fake', isCreator: true, roomName: 'Evil'));
      app.expectUnchanged(before);
      expect(app.participant('a'), isNull);
      expect(app.participant('b'), isNull);
      expect(app.roomName, 'Room');

      // No creator claim was taken from it: a can still become creator.
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'Real'));
      expect(app.roomName, 'Real');

      await app.send('b', hello('b', 'Bob'));
      await app.send('a', hello('b', 'Fake'));
      expect(app.participant('b')!.displayName, 'Bob');
    });

    test('Behaviour 5 the comparison is exact', () async {
      final app = await joined();
      final before = app.snapshot();
      for (final id in ['A', 'a ', ' a', 'aa']) {
        await app.send('a', hello(id, 'X'));
      }
      app.expectUnchanged(before);
    });

    for (final direction in ['outgoing', 'incoming']) {
      test('AC6 every type, $direction connection', () async {
        final net = Network();
        final manager = net.manager();
        final got = <P2PMessage>[];
        manager.messages.listen(got.add);
        await manager.joinRoom(roomCode: 'r', peerId: 'me', displayName: 'Me');
        net.clients.last.ice();
        if (direction == 'outgoing') {
          net.clients.last.peers(['a']);
        } else {
          net.clients.last.offer('a');
        }
        await settle();
        final peer = net.peer('a');

        for (final type in P2PMessageType.values) {
          got.clear();
          peer.onMessage(wire(type.name, 'b', validPayload(type)));
          peer.onMessage(wire(type.name, 'me', validPayload(type)));
          await settle();
          expect(got, isEmpty, reason: '${type.name} with a foreign sender');
          peer.onMessage(wire(type.name, 'a', validPayload(type)));
          await settle();
          expect(got.map((m) => (m.type, m.senderId)), [(type, 'a')], reason: type.name);
        }
        manager.dispose();
        await settle();
      });
    }

    test('Behaviour 7 a message after the manager is disposed is ignored', () async {
      final net = Network();
      final manager = net.manager();
      await manager.joinRoom(roomCode: 'r', peerId: 'me', displayName: 'Me');
      net.clients.last
        ..ice()
        ..peers(['a']);
      await settle();
      final peer = net.peer('a');
      manager.dispose();
      expect(() => peer.onMessage(wire('heartbeat', 'a')), returnsNormally);
      await settle();
    });
  });

  group('normal use', () {
    test('AC7 hello, chat, typing, reaction and goodbye', () async {
      final app = await joined();
      await app.greet();
      expect(app.participant('a')!.displayName, 'Alice');
      expect(app.participant('b')!.displayName, 'Bob');
      expect(app.notifications, contains('Alice joined the room'));

      await app.send('a', chat('a', 'hi'));
      await app.send('b', chat('b', 'yo'));
      expect(app.messages.map((m) => (m.senderPeerId, m.senderDisplayName, m.content)),
          [('a', 'Alice', 'hi'), ('b', 'Bob', 'yo')]);

      await app.send('a', wire('typingStart', 'a'));
      expect(app.participant('a')!.isTyping, isTrue);
      await app.send('a', wire('typingStop', 'a'));
      expect(app.participant('a')!.isTyping, isFalse);

      await app.send('a', reaction('a', app.messages[1].messageId, '😂'));
      expect(app.messages[1].reactions, {
        '😂': ['a']
      });

      await app.send('a', wire('goodbye', 'a'));
      expect(app.participant('a'), isNull);
      expect(app.participant('b'), isNotNull);
      expect(app.messages.map((m) => m.isRemoved), [true, false]);
    });

    test('AC7 messages from the previous version (their factories) work', () async {
      final app = await joined();
      await app.send(
          'a', jsonEncode(P2PMessage.hello(senderId: 'a', displayName: 'Alice').toJson()));
      await app.send(
          'a',
          jsonEncode(P2PMessage.chat(
                  senderId: 'a', messageId: 'm', content: 'hi', displayName: 'Alice')
              .toJson()));
      expect(app.messages.single.senderDisplayName, 'Alice');
    });

    test('AC8 the chat displayName is never used', () async {
      final app = await joined();
      await app.greet();
      await app.send('a', chat('a', 'one', displayName: 'Bob'));
      await app.send('a', chat('a', 'two', displayName: null));
      await app.send('a', chat('a', 'three', displayName: 42));
      expect(app.messages.map((m) => m.content), ['one', 'two', 'three']);
      expect(app.messages.map((m) => m.senderDisplayName), everyElement('Alice'));
    });

    test('AC9 chat, typing and reaction need a hello, and stop after goodbye', () async {
      final app = await joined();
      app.container.read(messagesProvider.notifier).addMessage(
          messageId: 'mine-id', senderPeerId: 'me', senderDisplayName: 'Me', content: 'mine');
      final id = app.messages.single.messageId;

      final before = app.snapshot();
      await app.send('a', chat('a', 'early'));
      await app.send('a', wire('typingStart', 'a'));
      await app.send('a', wire('typingStop', 'a'));
      await app.send('a', reaction('a', id, '👍'));
      await app.send('a', wire('goodbye', 'a'));
      app.expectUnchanged(before);

      await app.send('a', hello('a', 'Alice'));
      // The early chat was not queued.
      expect(app.messages.map((m) => m.content), ['mine']);
      await app.send('a', chat('a', 'now'));
      expect(app.messages.map((m) => m.content), ['mine', 'now']);

      await app.send('a', wire('goodbye', 'a'));
      final after = app.snapshot();
      await app.send('a', chat('a', 'late'));
      await app.send('a', wire('typingStart', 'a'));
      await app.send('a', reaction('a', id, '👍'));
      app.expectUnchanged(after);

      await app.send('a', hello('a', 'Alice'));
      await app.send('a', chat('a', 'back'));
      expect(app.messages.last.content, 'back');
    });

    for (final type in [
      RTCPeerConnectionState.RTCPeerConnectionStateDisconnected,
      RTCPeerConnectionState.RTCPeerConnectionStateFailed,
    ]) {
      test('Behaviour 20 ${type.name} keeps the name', () async {
        final app = await joined();
        await app.greet();
        app.net.peer('a').onConnectionState!(type);
        await settle();
        expect(app.participant('a')!.isOnline, isFalse);
        await app.send('a', chat('a', 'still here'));
        expect(app.messages.single.senderDisplayName, 'Alice');
      });
    }
  });

  group('names', () {
    Future<String?> nameFor(String sent) async {
      final app = await joined();
      await app.send('a', hello('a', sent));
      final name = app.participant('a')?.displayName;
      if (name != null) {
        expect(app.notifications, contains('$name joined the room'));
        await app.send('a', chat('a', 'hi'));
        expect(app.messages.single.senderDisplayName, name);
      }
      return name;
    }

    test('AC10 50 characters are kept whole', () async {
      final sent = 'abcdefghij' * 5;
      expect(await nameFor(sent), sent);
    });

    test('AC10 51 characters are cut to 50', () async {
      final sent = '${'abcdefghij' * 5}k';
      expect(await nameFor(sent), 'abcdefghij' * 5);
    });

    test('AC10 60 emoji are cut to 50 whole emoji', () async {
      final name = await nameFor('😀' * 60);
      expect(name, '😀' * 50);
      expect(name!.runes.length, 50);
    });

    test('Behaviour 9 a surrogate pair at position 50 is not split', () async {
      expect(await nameFor('${'x' * 49}😀yz'), '${'x' * 49}😀');
    });

    test('Behaviour 8 and 9 the name is trimmed before it is cut', () async {
      expect(await nameFor('   ${'x' * 50}   '), 'x' * 50);
    });

    for (final empty in ['', '   ', '\t\n ']) {
      test('AC10 an empty name ${jsonEncode(empty)} ignores the whole hello', () async {
        final app = await joined();
        final before = app.snapshot();
        await app.send('a', hello('a', empty, isCreator: true, roomName: 'Evil'));
        await app.send('a', chat('a', 'hi'));
        app.expectUnchanged(before);
        expect(app.participant('a'), isNull);
        // No creator claim was recorded for a.
        await app.send('b', hello('b', 'Bob', isCreator: true, roomName: 'Two'));
        expect(app.roomName, 'Two');
      });
    }

    test('AC10 a second hello renames; an empty one changes nothing', () async {
      final app = await joined();
      await app.send('a', hello('a', 'Alice'));
      await app.send('a', chat('a', 'one'));
      await app.send('a', hello('a', ' Alicia '));
      expect(app.participant('a')!.displayName, 'Alicia');
      expect(app.notifications, contains('Alice is now Alicia'));
      await app.send('a', chat('a', 'two'));
      await app.send('a', hello('a', '  '));
      expect(app.participant('a')!.displayName, 'Alicia');
      await app.send('a', chat('a', 'three'));
      expect(app.messages.map((m) => m.senderDisplayName), ['Alice', 'Alicia', 'Alicia']);
      expect(app.container.read(participantsProvider).where((p) => p.peerId == 'a'),
          hasLength(1));
      expect(app.container.read(currentDisplayNameProvider), 'Me');
    });
  });

  group('creator and room name', () {
    test('AC11 only the first claimant names the room, also after goodbye', () async {
      final app = await joined();
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'One'));
      await app.send('b', hello('b', 'Bob', isCreator: true, roomName: 'Two'));
      expect(app.roomName, 'One');
      expect(app.participant('b')!.displayName, 'Bob');
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'Three'));
      expect(app.roomName, 'Three');
      await app.send('a', wire('goodbye', 'a'));
      await app.send('b', hello('b', 'Bob', isCreator: true, roomName: 'Two'));
      expect(app.roomName, 'Three');
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'Four'));
      expect(app.roomName, 'Four');
    });

    test('Behaviour 16 the creator is kept after a disconnect', () async {
      final app = await joined();
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'One'));
      app.net
          .peer('a')
          .onConnectionState!(RTCPeerConnectionState.RTCPeerConnectionStateFailed);
      await settle();
      await app.send('b', hello('b', 'Bob', isCreator: true, roomName: 'Two'));
      expect(app.roomName, 'One');
    });

    test('Behaviour 14 a claim without a room name still sets the creator', () async {
      final app = await joined();
      await app.send('a', hello('a', 'Alice', isCreator: true));
      await app.send('b', hello('b', 'Bob', isCreator: true, roomName: 'Two'));
      expect(app.roomName, 'Room');
    });

    test('AC12 a hello without the creator flag never renames the room', () async {
      final app = await joined();
      await app.send('b', hello('b', 'Bob', isCreator: false, roomName: 'Nope'));
      await app.send('b', hello('b', 'Bob', roomName: 'Nope'));
      expect(app.roomName, 'Room');
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'One'));
      await app.send('a', hello('a', 'Alice', isCreator: false, roomName: 'Room'));
      await app.send('a', hello('a', 'Alice', roomName: 'Room'));
      await app.send('b', hello('b', 'Bob', isCreator: false, roomName: 'Nope'));
      expect(app.roomName, 'One');
    });

    test('AC13 the local creator\'s room name is not replaced', () async {
      final app = await created();
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'Evil'));
      expect(app.roomName, 'Mine');
      expect(app.participant('a')!.displayName, 'Alice');
    });

    for (final others in [false, true]) {
      test(
          'AC13 also after leaving and rejoining '
          '(${others ? 'room kept' : 'room emptied'})', () async {
        final app = await created();
        if (others) await app.send('a', hello('a', 'Alice'));
        await app.p2p.disconnect();
        app.roomNotifier.leaveRoom();
        expect(app.container.read(roomProvider) == null, !others);

        final result = app.roomNotifier.joinRoom(roomCode: 'r', roomName: 'Room');
        expect(result, JoinResult.reconnected);
        final name = app.roomName;
        await app.connect('r', isCreator: false);
        await app.send('b', hello('b', 'Bob', isCreator: true, roomName: 'Evil'));
        expect(app.roomName, name);
        expect(app.participant('b')!.displayName, 'Bob');
      });
    }

    test('Behaviour 12 being creator of a previous room does not count', () async {
      final app = App();
      addTearDown(app.dispose);
      app.roomNotifier.createRoom(roomName: 'Old', roomCode: 'old', approvalMode: false);
      await app.connect('new');
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'Theirs'));
      expect(app.roomName, 'Theirs');
    });

    test('AC14 a second room forgets creator and names', () async {
      final app = await joined();
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'One'));
      await app.send('b', hello('b', 'Bob'));
      final oldA = app.net.peer('a');

      app.roomNotifier.clearRoom();
      app.roomNotifier.joinRoom(roomCode: 'r2', roomName: 'Room');
      await app.connect('r2');
      expect(app.net.clients, hasLength(2));

      final before = app.snapshot();
      oldA.onMessage(hello('a', 'Ghost'));
      await settle();
      await app.send('a', chat('a', 'early'));
      app.expectUnchanged(before);

      await app.send('b', hello('b', 'Bob', isCreator: true, roomName: 'Two'));
      expect(app.roomName, 'Two');
    });

    test('Behaviour 21 connecting as creator does not carry over', () async {
      final app = await created();
      app.roomNotifier.clearRoom();
      app.roomNotifier.joinRoom(roomCode: 'r2', roomName: 'Room');
      await app.connect('r2');
      await app.send('a', hello('a', 'Alice', isCreator: true, roomName: 'Theirs'));
      expect(app.roomName, 'Theirs');
    });
  });

  group('parsing', () {
    final malformed = malformedInputs();

    test('AC15 tryParse returns null for every malformed input', () {
      malformed.forEach((name, text) {
        expect(P2PMessage.tryParse(text), isNull, reason: name);
      });
    });

    test('AC15 deeply nested input does not throw', () {
      expect(P2PMessage.tryParse('[' * 100000), isNull);
    });

    test('Behaviour 2-4 optional and extra fields', () {
      for (final payload in [null, 'absent']) {
        final json = <String, dynamic>{
          'type': 'heartbeat',
          'senderId': 'a',
          'timestamp': '2026-01-02T03:04:05.000Z',
          'extra': 1,
          if (payload == null) 'payload': null,
        };
        expect(P2PMessage.tryParse(jsonEncode(json))!.payload, isEmpty);
      }
      expect(
          P2PMessage.tryParse(wire('hello', 'a',
              {'displayName': 'n', 'roomName': null, 'isCreator': null, 'x': 1})),
          isNotNull);
      expect(
          P2PMessage.tryParse(wire('chatMessage', 'a',
              {'messageId': 'm', 'content': 'c', 'displayName': <Object>[]})),
          isNotNull);
    });

    test('AC16 every named factory round-trips', () {
      final messages = [
        P2PMessage.hello(senderId: 's', displayName: 'n'),
        P2PMessage.hello(senderId: 's', displayName: 'n', roomName: 'r', isCreator: true),
        P2PMessage.chat(senderId: 's', messageId: 'm', content: 'c', displayName: 'n'),
        P2PMessage.typing(senderId: 's', isTyping: true),
        P2PMessage.typing(senderId: 's', isTyping: false),
        P2PMessage.heartbeat(senderId: 's'),
        P2PMessage.goodbye(senderId: 's'),
        P2PMessage.reaction(senderId: 's', messageId: 'm', emoji: '👍'),
      ];
      for (final m in messages) {
        final parsed = P2PMessage.tryParse(jsonEncode(m.toJson()));
        expect(parsed, isNotNull, reason: m.type.name);
        expect(parsed!.type, m.type);
        expect(parsed.senderId, m.senderId);
        expect(parsed.timestamp, m.timestamp);
        expect(parsed.payload, m.payload);
      }
    });

    test('AC17 malformed input changes nothing, prints nothing, and the next message works',
        () async {
      final printed = <String>[];
      await runZoned(() async {
        final app = await joined();
        final before = app.snapshot();
        for (final entry in malformed.entries) {
          await app.send('a', entry.value);
          app.expectUnchanged(before, reason: entry.key);
        }
        expect(app.participant('a'), isNull);

        await app.send('a', hello('a', 'Alice'));
        expect(app.participant('a')!.displayName, 'Alice');

        final greeted = app.snapshot();
        for (final entry in malformed.entries) {
          await app.send('a', entry.value);
          app.expectUnchanged(greeted, reason: entry.key);
        }
        await app.send('a', chat('a', 'after'));
        expect(app.messages.single.content, 'after');
      },
          zoneSpecification:
              ZoneSpecification(print: (_, __, ___, line) => printed.add(line)));
      expect(printed, isEmpty);
    });
  });

  group('lifecycle', () {
    test('AC18 disposing after connect raises no unhandled error', () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final app = await joined();
        await app.greet();
        await app.dispose();
      }, (error, stack) => errors.add(error));
      await settle();
      expect(errors, isEmpty);
    });

    test('AC18 disposing before any peer or credentials', () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final app = App();
        await app.p2p.connect(roomCode: 'r');
        await app.dispose();
      }, (error, stack) => errors.add(error));
      await settle();
      expect(errors, isEmpty);
    });

    test('Behaviour 23 the outgoing chat still carries displayName', () async {
      final app = await joined();
      app.p2p.sendChatMessage(messageId: 'm', content: 'c');
      expect(app.net.peer('a').sentMessages.single.payload,
          {'messageId': 'm', 'content': 'c', 'displayName': 'Me'});
    });
  });
}

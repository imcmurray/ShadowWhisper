// Message IDs are the same on every side, so reactions reach the room.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shadow_whisper/core/constants/app_constants.dart';
import 'package:shadow_whisper/core/networking/p2p_manager.dart';
import 'package:shadow_whisper/core/networking/p2p_message.dart';
import 'package:shadow_whisper/core/networking/p2p_provider.dart';
import 'package:shadow_whisper/core/networking/peer_connection.dart';
import 'package:shadow_whisper/core/networking/signaling_client.dart';
import 'package:shadow_whisper/core/theme/app_theme.dart';
import 'package:shadow_whisper/features/chat/presentation/widgets/chat_input.dart';
import 'package:shadow_whisper/features/chat/presentation/widgets/message_list.dart';
import 'package:shadow_whisper/features/room/domain/chat_message.dart';
import 'package:shadow_whisper/features/room/providers/room_provider.dart';

import 'support/room_code_screens.dart'
    show desktop, phone, sizeName, viewport, loadFonts;

const offered = ['👍', '❤️', '😂', '😮', '😢', '👎'];

class FakeSignaling implements SignalingClient {
  final controller = StreamController<SignalingMessage>.broadcast();

  @override
  String get serverUrl => 'ws://fake';
  @override
  Stream<SignalingMessage> get messages => controller.stream;
  @override
  bool get isConnected => true;
  @override
  String? get peerId => null;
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
}

class FakePeer implements PeerConnection {
  FakePeer(this.peerId, this.localPeerId, this.onMessage, this.onIceCandidate,
      this.onConnectionState, this.onDataChannelOpen);

  final sent = <P2PMessage>[];
  void Function(String text)? deliver;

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
  Future<RTCSessionDescription> createOffer() async =>
      RTCSessionDescription('o', 'offer');
  @override
  Future<RTCSessionDescription> handleOffer(RTCSessionDescription offer) async =>
      RTCSessionDescription('a', 'answer');
  @override
  Future<void> handleAnswer(RTCSessionDescription answer) async {}
  @override
  Future<void> addIceCandidate(RTCIceCandidate candidate) async {}
  @override
  bool sendMessage(P2PMessage message) {
    sent.add(message);
    deliver?.call(jsonEncode(message.toJson()));
    return true;
  }

  @override
  Future<void> close() async {}
}

/// One participant: a container whose manager runs on fakes.
class Side {
  Side(this.id) {
    container = ProviderContainer(overrides: [
      p2pManagerFactoryProvider.overrideWithValue(() => P2PManager(
            signalingServerUrl: 'ws://fake',
            signalingClientFactory: (url) => signaling = FakeSignaling(),
            peerConnectionFactory: ({
              required String peerId,
              required String localPeerId,
              required OnMessageCallback onMessage,
              required OnIceCandidateCallback onIceCandidate,
              OnConnectionStateCallback? onConnectionState,
              OnDataChannelOpenCallback? onDataChannelOpen,
              Map<String, dynamic>? iceServers,
            }) =>
                peers[peerId] = FakePeer(peerId, localPeerId, onMessage,
                    onIceCandidate, onConnectionState, onDataChannelOpen),
          )),
    ]);
    container.read(currentPeerIdProvider.notifier).state = id;
    container.read(currentDisplayNameProvider.notifier).state = 'name-$id';
    container
        .read(roomProvider.notifier)
        .joinRoom(roomCode: 'r', roomName: 'Room');
  }

  final String id;
  late final ProviderContainer container;
  late FakeSignaling signaling;
  final peers = <String, FakePeer>{};

  List<ChatMessage> get messages => container.read(messagesProvider);
  MessagesNotifier get notifier => container.read(messagesProvider.notifier);
  P2PNotifier get p2p => container.read(p2pProvider.notifier);

  /// Messages of [type] this side put on the wire to [to].
  List<P2PMessage> sentTo(String to, P2PMessageType type) =>
      peers[to]!.sent.where((m) => m.type == type).toList();

  bool add(String messageId, {String from = 'x', String content = 'c'}) =>
      notifier.addMessage(
          messageId: messageId,
          senderPeerId: from,
          senderDisplayName: 'name-$from',
          content: content);

  Future<void> connect(List<String> others) async {
    await p2p.connect(roomCode: 'r');
    signaling.controller.add(
        SignalingMessage(type: SignalingMessageType.iceServers));
    signaling.controller.add(
        SignalingMessage(type: SignalingMessageType.peers, peers: others));
  }
}

Future<void> settle() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Connects [ids] to each other; every side has said hello to every other.
Future<List<Side>> mesh(List<String> ids) async {
  final sides = [for (final id in ids) Side(id)];
  for (final side in sides) {
    addTearDown(() async {
      side.container.dispose();
      await settle();
    });
    await side.connect([
      for (final o in ids)
        if (o != side.id) o
    ]);
  }
  await settle();
  for (final from in sides) {
    for (final to in sides) {
      if (from == to) continue;
      from.peers[to.id]!.deliver = (text) => to.peers[from.id]!.onMessage(text);
    }
  }
  for (final side in sides) {
    for (final peer in side.peers.values) {
      peer.onDataChannelOpen!();
    }
  }
  await settle();
  for (final side in sides) {
    expect(side.container.read(participantsProvider), hasLength(ids.length));
  }
  return sides;
}

String wire(String type, String from, Map<String, dynamic> payload) =>
    jsonEncode({
      'type': type,
      'senderId': from,
      'timestamp': '2026-01-02T03:04:05.000',
      'payload': payload,
    });

String chat(String from, Object? messageId, [String content = 'hi']) =>
    wire('chatMessage', from, {'messageId': messageId, 'content': content});

String reaction(String from, String messageId, String emoji) =>
    wire('messageReaction', from, {'messageId': messageId, 'emoji': emoji});

/// Side 'me', connected to 'a' and 'b', which have said hello.
Future<Side> receiver() async {
  final me = Side('me');
  addTearDown(() async {
    me.container.dispose();
    await settle();
  });
  await me.connect(['a', 'b']);
  await settle();
  for (final id in ['a', 'b']) {
    me.peers[id]!.onMessage(wire('hello', id, {'displayName': 'name-$id'}));
  }
  await settle();
  return me;
}

Future<void> deliver(Side side, String from, String text) async {
  side.peers[from]!.onMessage(text);
  await settle();
}

Widget ui(Side side) => UncontrolledProviderScope(
      container: side.container,
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        home: const Scaffold(
          body: Column(children: [Expanded(child: MessageList()), ChatInput()]),
        ),
      ),
    );

/// Lets streams and the 300 ms typing debounce run inside a widget test.
Future<void> flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
}

/// Like [mesh], but usable inside testWidgets.
Future<List<Side>> widgetMesh(WidgetTester tester, List<String> ids) async {
  final sides = [for (final id in ids) Side(id)];
  for (final side in sides) {
    unawaited(side.connect([
      for (final o in ids)
        if (o != side.id) o
    ]));
  }
  await flush(tester);
  for (final from in sides) {
    for (final to in sides) {
      if (from == to) continue;
      from.peers[to.id]!.deliver = (text) => to.peers[from.id]!.onMessage(text);
    }
  }
  for (final side in sides) {
    for (final peer in side.peers.values) {
      peer.onDataChannelOpen!();
    }
  }
  await flush(tester);
  return sides;
}

/// Unmounts and disposes so that no timer is left when the test ends.
Future<void> close(WidgetTester tester, List<Side> sides) async {
  await tester.pumpWidget(const SizedBox());
  for (final side in sides) {
    side.container.dispose();
  }
  await tester.pump(const Duration(seconds: 1));
}

Future<void> typeAndSend(WidgetTester tester, String text,
    {bool enter = false}) async {
  await tester.enterText(find.byType(TextField), text);
  await tester.pump();
  if (enter) {
    await tester.testTextInput.receiveAction(TextInputAction.send);
  } else {
    await tester.tap(find.byTooltip('Send'));
  }
  await flush(tester);
}

Finder inSheet(Finder f) =>
    find.descendant(of: find.byType(BottomSheet), matching: f);

/// [text] is painted in full: whole inside the screen and the list, one line.
void expectVisibleInFull(WidgetTester tester, Size size, String text) {
  final finder = find.text(text);
  expect(finder, findsOneWidget);
  final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: finder, matching: find.byType(RichText)));
  expect(paragraph.didExceedMaxLines, isFalse);
  expect(paragraph.getMaxIntrinsicWidth(double.infinity),
      lessThanOrEqualTo(paragraph.size.width + 0.5));
  final rect = tester.getRect(finder);
  final list = tester.getRect(find.byType(ListView));
  for (final outer in [Offset.zero & size, list]) {
    expect(rect.left, greaterThanOrEqualTo(outer.left), reason: '$rect $outer');
    expect(rect.right, lessThanOrEqualTo(outer.right), reason: '$rect $outer');
    expect(rect.top, greaterThanOrEqualTo(outer.top), reason: '$rect $outer');
    expect(rect.bottom, lessThanOrEqualTo(outer.bottom), reason: '$rect $outer');
  }
}

void main() {
  setUpAll(() => loadFonts(monospace: false));

  test('the reaction list is the six emojis, in order', () {
    expect(AppConstants.reactionEmojis, offered);
    expect(AppConstants.reactionEmojis[1].runes.toList(), [0x2764, 0xFE0F]);
  });

  group('two and three sides', () {
    testWidgets('AC1/AC2 one ID on both sides; reactions both ways',
        (tester) async {
      final sides = await widgetMesh(tester, ['a', 'b']);
      final [a, b] = sides;
      await tester.pumpWidget(ui(a));
      await typeAndSend(tester, 'hello');

      expect(a.messages, hasLength(1));
      expect(b.messages, hasLength(1));
      final wired = a.sentTo('b', P2PMessageType.chatMessage);
      expect(wired, hasLength(1));
      final id = a.messages.single.messageId;
      expect(id, isNotEmpty);
      expect(wired.single.payload['messageId'], id);
      expect(b.messages.single.messageId, id);
      expect(b.messages.single.content, 'hello');

      // B reacts, then A.
      b.notifier.addReaction(id, '👍', 'b');
      b.p2p.sendReaction(messageId: id, emoji: '👍');
      await flush(tester);
      for (final side in sides) {
        expect(side.messages.single.reactions, {
          '👍': ['b']
        }, reason: side.id);
      }
      a.notifier.addReaction(id, '❤️', 'a');
      a.p2p.sendReaction(messageId: id, emoji: '❤️');
      await flush(tester);
      for (final side in sides) {
        expect(side.messages.single.reactions, {
          '👍': ['b'],
          '❤️': ['a']
        }, reason: side.id);
      }
      await close(tester, sides);
    });

    testWidgets('AC2 the same for a message sent by B, through the picker',
        (tester) async {
      final sides = await widgetMesh(tester, ['a', 'b']);
      final [a, b] = sides;
      await tester.pumpWidget(ui(b));
      await typeAndSend(tester, 'from b', enter: true);
      expect(a.messages.single.messageId, b.messages.single.messageId);

      // A reacts to the received message with the picker.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(ui(a));
      await flush(tester);
      await tester.longPress(find.text('from b'));
      await tester.pumpAndSettle();
      await tester.tap(inSheet(find.text('👍')));
      await flush(tester);
      for (final side in sides) {
        expect(side.messages.single.reactions, {
          '👍': ['a']
        }, reason: side.id);
      }

      // B reacts to their own message with the picker.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(ui(b));
      await flush(tester);
      await tester.longPress(find.text('from b'));
      await tester.pumpAndSettle();
      await tester.tap(inSheet(find.text('❤️')));
      await flush(tester);
      for (final side in sides) {
        expect(side.messages.single.reactions, {
          '👍': ['a'],
          '❤️': ['b']
        }, reason: side.id);
      }
      await close(tester, sides);
    });

    test('AC3 three people share one ID and see a receiver\'s reaction',
        () async {
      final sides = await mesh(['a', 'b', 'c']);
      final [a, b, c] = sides;
      expect(a.add('shared-id', from: 'a'), isTrue);
      a.p2p.sendChatMessage(messageId: 'shared-id', content: 'c');
      await settle();
      for (final side in sides) {
        expect(side.messages.map((m) => m.messageId), ['shared-id'],
            reason: side.id);
      }
      c.notifier.addReaction('shared-id', '😂', 'c');
      c.p2p.sendReaction(messageId: 'shared-id', emoji: '😂');
      await settle();
      for (final side in sides) {
        expect(side.messages.single.reactions, {
          '😂': ['c']
        }, reason: side.id);
      }
      b.p2p.sendReaction(messageId: 'shared-id', emoji: '😂');
      await settle();
      expect(a.messages.single.reactions['😂'], ['c', 'b']);
      expect(c.messages.single.reactions['😂'], ['c', 'b']);
    });
  });

  group('addMessage', () {
    Side side() {
      final s = Side('me');
      addTearDown(s.container.dispose);
      return s;
    }

    test('AC4 stores the given ID and rejects unusable or known ones', () {
      final s = side();
      expect(s.add('  MiXed Id '), isTrue);
      expect(s.messages.single.messageId, '  MiXed Id ');
      expect(s.add('x' * 64), isTrue);
      expect(s.messages.last.messageId, 'x' * 64);
      final before = s.messages;
      for (final id in ['', 'y' * 65, 'x' * 64, '  MiXed Id ']) {
        expect(s.add(id, content: 'other'), isFalse, reason: id);
        expect(identical(s.messages, before), isTrue, reason: id);
      }
    });

    test('AC7 rejected IDs do not use up the rate limit', () {
      final s = side();
      expect(s.add('known', from: 'other'), isTrue);
      for (final id in ['', 'y' * 65, 'known', 'known', '']) {
        expect(s.add(id, from: 'p'), isFalse);
      }
      for (var i = 0; i < 5; i++) {
        expect(s.add('v$i', from: 'p'), isTrue, reason: 'valid $i');
      }
      expect(s.add('v5', from: 'p'), isFalse);
      expect(s.messages, hasLength(6));
    });

    test('AC8 content limits; a content rejection does not claim the ID', () {
      final s = side();
      expect(s.add('long', content: 'x' * 501), isFalse);
      expect(s.add('empty', content: ''), isFalse);
      expect(s.messages, isEmpty);
      expect(s.add('long', content: 'x' * 500), isTrue);
      expect(s.add('empty', content: 'now'), isTrue);
    });

    test('Behaviour 5 a rate-limited ID can be accepted later', () async {
      final s = side();
      for (var i = 0; i < 5; i++) {
        s.add('v$i');
      }
      expect(s.add('later'), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(s.add('later'), isTrue);
    });

    test('Behaviour 7 clearMessages forgets the IDs', () {
      final s = side();
      expect(s.add('id'), isTrue);
      s.notifier.clearMessages();
      expect(s.add('id'), isTrue);
    });
  });

  group('received', () {
    test('AC5 an unusable messageId changes and prints nothing', () async {
      final printed = <String>[];
      await runZoned(() async {
        final me = await receiver();
        final before = me.messages;
        final bad = <String>[
          wire('chatMessage', 'a', {'content': 'hi'}),
          chat('a', null),
          chat('a', 5),
          chat('a', ''),
          chat('a', 'y' * 65),
        ];
        for (final text in bad) {
          await deliver(me, 'a', text);
          expect(identical(me.messages, before), isTrue, reason: text);
        }
        await deliver(me, 'a', chat('a', 'y' * 64, 'next'));
        expect(me.messages.single.content, 'next');
        expect(me.messages.single.messageId, 'y' * 64);
      },
          zoneSpecification:
              ZoneSpecification(print: (_, __, ___, line) => printed.add(line)));
      expect(printed, isEmpty);
    });

    for (final removed in [false, true]) {
      test('AC6 a known ID changes nothing (removed: $removed)', () async {
        final me = await receiver();
        await deliver(me, 'a', chat('a', 'from-a', 'original'));
        expect(me.add('from-me', from: 'me', content: 'mine'), isTrue);
        me.notifier.addReaction('from-a', '👍', 'b');
        me.notifier.addReaction('from-me', '😢', 'b');
        if (removed) {
          me.notifier.markMessagesAsRemoved('a');
          me.notifier.markMessagesAsRemoved('me');
          expect(me.messages.map((m) => m.isRemoved), [true, true]);
        }
        final before = me.messages;
        for (final from in ['a', 'b']) {
          for (final id in ['from-a', 'from-me']) {
            await deliver(me, from, chat(from, id, 'replacement'));
            expect(identical(me.messages, before), isTrue,
                reason: '$from reuses $id');
          }
        }
        expect(me.messages.map((m) => m.content), ['original', 'mine']);
        expect(me.messages[0].reactions, {
          '👍': ['b']
        });
      });
    }

    test('AC9 only the offered emojis are accepted', () async {
      final me = await receiver();
      await deliver(me, 'a', chat('a', 'm'));
      final before = me.messages;
      for (final emoji in ['🔥', '', 'hello', '\u2764', '👍👍', '👍 ']) {
        await deliver(me, 'a', reaction('a', 'm', emoji));
        expect(identical(me.messages, before), isTrue,
            reason: jsonEncode(emoji));
      }
      for (final emoji in offered) {
        await deliver(me, 'a', reaction('a', 'm', emoji));
      }
      expect(me.messages.single.reactions,
          {for (final e in offered) e: ['a']});
    });

    test('Behaviour 9 tryParse still accepts any string emoji', () {
      expect(P2PMessage.tryParse(reaction('a', 'm', '🔥')), isNotNull);
    });

    test('AC10 repeats count once; unknown IDs are ignored', () async {
      final me = await receiver();
      await deliver(me, 'a', chat('a', 'm'));
      await deliver(me, 'a', reaction('a', 'm', '👍'));
      final before = me.messages;
      await deliver(me, 'a', reaction('a', 'm', '👍'));
      await deliver(me, 'a', reaction('a', 'nope', '👍'));
      expect(identical(me.messages, before), isTrue);
      await deliver(me, 'b', reaction('b', 'm', '👍'));
      await deliver(me, 'b', reaction('b', 'm', '😮'));
      expect(me.messages.single.reactions, {
        '👍': ['a', 'b'],
        '😮': ['b']
      });
    });
  });

  group('widgets', () {
    for (final size in [desktop, phone]) {
      final at = sizeName(size);

      testWidgets('AC11 the picker offers exactly the list at $at',
          (tester) async {
        viewport(tester, size);
        final sides = await widgetMesh(tester, ['a', 'b']);
        final a = sides.first;
        a.add('m', from: 'b', content: 'press me');
        await tester.pumpWidget(ui(a));
        await flush(tester);

        for (final emoji in offered) {
          await tester.longPress(find.text('press me'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final shown = tester
              .widgetList<Text>(inSheet(find.byType(Text)))
              .map((t) => t.data)
              .where((d) => d != 'Add Reaction');
          expect(shown, offered);
          for (final e in offered) {
            final rect = tester.getRect(inSheet(find.text(e)));
            expect(rect.left, greaterThanOrEqualTo(0), reason: e);
            expect(rect.right, lessThanOrEqualTo(size.width), reason: e);
            expect(rect.bottom, lessThanOrEqualTo(size.height), reason: e);
          }
          await tester.tap(inSheet(find.text(emoji)));
          await flush(tester);
          expect(find.byType(BottomSheet), findsNothing);
          expect(find.text('$emoji 1'), findsOneWidget);
        }
        expect(a.sentTo('b', P2PMessageType.messageReaction)
            .map((m) => m.payload['emoji']), offered);
        await close(tester, sides);
      });

      for (final own in [true, false]) {
        testWidgets(
            'AC12 a received reaction is visible on '
            '${own ? 'an own' : 'a received'} message at $at', (tester) async {
          viewport(tester, size);
          final sides = await widgetMesh(tester, ['a', 'b']);
          final [a, b] = sides;
          await tester.pumpWidget(ui(a));
          a.add('m', from: own ? 'a' : 'b', content: 'short message');
          await flush(tester);
          b.p2p.sendReaction(messageId: 'm', emoji: '👍');
          await flush(tester);
          expect(tester.takeException(), isNull);
          expectVisibleInFull(tester, size, '👍 1');
          expect(tester.getRect(find.text('👍 1')).top,
              greaterThan(tester.getRect(find.text('short message')).bottom));
          await close(tester, sides);
        });
      }

      testWidgets('AC12 all six reactions fit at $at', (tester) async {
        viewport(tester, size);
        final sides = await widgetMesh(tester, ['a', 'b']);
        final [a, b] = sides;
        a.add('m', from: 'a', content: 'ok');
        await tester.pumpWidget(ui(a));
        for (final emoji in offered) {
          b.p2p.sendReaction(messageId: 'm', emoji: emoji);
        }
        await flush(tester);
        expect(tester.takeException(), isNull);
        for (final emoji in offered) {
          expectVisibleInFull(tester, size, '$emoji 1');
        }
        await close(tester, sides);
      });
    }

    testWidgets('unmounting a field with text clears the typing status',
        (tester) async {
      final sides = await widgetMesh(tester, ['a', 'b']);
      final a = sides.first;
      bool typing() => a.container
          .read(participantsProvider)
          .singleWhere((p) => p.peerId == 'a')
          .isTyping;
      await tester.pumpWidget(ui(a));
      await tester.enterText(find.byType(TextField), 'unsent');
      await flush(tester);
      expect(typing(), isTrue);
      expect(a.sentTo('b', P2PMessageType.typingStop), isEmpty);

      await tester.pumpWidget(const SizedBox());
      await flush(tester);

      expect(tester.takeException(), isNull);
      expect(typing(), isFalse);
      expect(a.sentTo('b', P2PMessageType.typingStop), hasLength(1));
      await close(tester, sides);
    });

    for (final enter in [false, true]) {
      testWidgets(
          'AC13 a rate-limited send by ${enter ? 'Enter' : 'button'} '
          'adds and sends nothing and keeps the text', (tester) async {
        final sides = await widgetMesh(tester, ['a', 'b']);
        final [a, b] = sides;
        await tester.pumpWidget(ui(a));
        await flush(tester);
        await tester.enterText(find.byType(TextField), 'sixth');
        await flush(tester);

        // The limit uses the real clock; fill it right before sending.
        for (var i = 0; i < 5; i++) {
          expect(a.add('f$i', from: 'a'), isTrue);
        }
        if (enter) {
          await tester.testTextInput.receiveAction(TextInputAction.send);
        } else {
          await tester.tap(find.byTooltip('Send'));
        }
        await flush(tester);

        expect(a.messages, hasLength(5));
        expect(a.sentTo('b', P2PMessageType.chatMessage), isEmpty);
        expect(b.messages, isEmpty);
        final field = tester.widget<TextField>(find.byType(TextField));
        expect(field.controller!.text, 'sixth');
        expect(field.focusNode!.hasFocus, isTrue);
        final send = tester.widget<IconButton>(find.ancestor(
            of: find.byIcon(Icons.send), matching: find.byType(IconButton)));
        expect(send.onPressed, isNotNull);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await close(tester, sides);
      });
    }
  });

  test('AC14 the e2e reaction script claims nothing it does not check', () {
    final source = File('tests/e2e/dual-browser/specs/04-reactions.spec.js')
        .readAsStringSync();
    final texts = [
      source.substring(0, source.indexOf('*/')),
      ...source.split('\n').where((l) => l.contains('console.log')),
    ].join('\n').toLowerCase();
    // The statement that sync is tested elsewhere is the one allowed mention.
    final rest = texts.replaceAll(
        'reaction sync is tested in test/message_reactions_test.dart', '');
    for (final claim in [
      RegExp(r'sync'),
      RegExp(r'\bworks?\b'),
      RegExp(r'\breceived\b'),
      RegExp(r'\bopen(ed|s)?\b'),
      RegExp(r'\bpassed\b'),
      RegExp(r'[✓✅]'),
    ]) {
      expect(claim.hasMatch(rest), isFalse, reason: claim.pattern);
    }
    expect(texts, contains('nothing was checked automatically'));
    expect(texts, contains('screenshots need to be looked at'));
    expect(texts, contains('test/message_reactions_test.dart'));
    expect(source, contains("name: 'Message Reactions'"));
    expect(source, contains('timeout: 120000'));
  });
}

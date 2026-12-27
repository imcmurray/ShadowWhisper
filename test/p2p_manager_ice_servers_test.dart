import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shadow_whisper/core/networking/p2p_manager.dart';
import 'package:shadow_whisper/core/networking/p2p_message.dart';
import 'package:shadow_whisper/core/networking/peer_connection.dart';
import 'package:shadow_whisper/core/networking/signaling_client.dart';

const _turn = <String, dynamic>{
  'urls': ['turn:turn.example.test:3478', 'turns:turn.example.test:5349'],
  'username': 'SECRET-USER',
  'credential': 'SECRET-CRED',
};

const _fullConfig = {
  'iceServers': [
    {'urls': 'stun:stun.l.google.com:19302'},
    {'urls': 'stun:stun1.l.google.com:19302'},
    _turn,
  ],
};

class FakeSignaling implements SignalingClient {
  final controller = StreamController<SignalingMessage>.broadcast();
  final sent = <String>[];
  Completer<void>? connectGate;

  @override
  String get serverUrl => 'ws://fake';
  @override
  Stream<SignalingMessage> get messages => controller.stream;
  @override
  bool get isConnected => true;
  @override
  String? get peerId => 'me';
  @override
  Future<void> connect(String roomCode, String peerId) async {
    if (connectGate != null) await connectGate!.future;
  }

  @override
  void sendOffer(String targetPeerId, RTCSessionDescription offer) =>
      sent.add('offer:$targetPeerId');
  @override
  void sendAnswer(String targetPeerId, RTCSessionDescription answer) =>
      sent.add('answer:$targetPeerId');
  @override
  void sendIceCandidate(String targetPeerId, RTCIceCandidate candidate) =>
      sent.add('candidate:$targetPeerId');
  @override
  void disconnect() {}
  @override
  void dispose() {}

  void emit(SignalingMessageType type,
      {String? from, List<String>? peers, Map<String, dynamic>? payload, Map<String, dynamic>? iceServers}) {
    controller.add(SignalingMessage(
        type: type, peerId: from, peers: peers, payload: payload, iceServers: iceServers));
  }

  void peers(List<String> ids) => emit(SignalingMessageType.peers, peers: ids);
  void ice(Map<String, dynamic>? servers) =>
      emit(SignalingMessageType.iceServers, iceServers: servers);
  void offer(String from) => emit(SignalingMessageType.offer,
      from: from, payload: {'sdp': 'o', 'type': 'offer'});
  void candidate(String from, String c) => emit(SignalingMessageType.iceCandidate,
      from: from, payload: {'candidate': c, 'sdpMid': '0', 'sdpMLineIndex': 0});
}

/// Gates and failures shared by all fake connections of one test.
class Script {
  final log = <String>[];
  Completer<void>? initializeGate;
  Completer<void>? createOfferGate;
  Completer<void>? handleOfferGate;
  final failOfferFrom = <String>{};
}

class FakePeer implements PeerConnection {
  FakePeer(this.script, this.peerId, this.localPeerId, this.onMessage, this.onIceCandidate,
      this.onConnectionState, this.onDataChannelOpen, this.givenIceServers);

  final Script script;
  final Map<String, dynamic>? givenIceServers;
  bool closed = false;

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
  Map<String, dynamic> get iceServersConfig => givenIceServers ?? defaultWebRtcConfiguration;
  @override
  bool get isConnected => false;

  @override
  Future<void> initialize() async {
    await script.initializeGate?.future;
  }

  @override
  Future<RTCSessionDescription> createOffer() async {
    await script.createOfferGate?.future;
    return RTCSessionDescription('o', 'offer');
  }

  @override
  Future<RTCSessionDescription> handleOffer(RTCSessionDescription offer) async {
    script.log.add('offer-start:$peerId');
    await script.handleOfferGate?.future;
    if (script.failOfferFrom.contains(peerId)) throw StateError('bad offer');
    script.log.add('offer-end:$peerId');
    return RTCSessionDescription('a', 'answer');
  }

  @override
  Future<void> handleAnswer(RTCSessionDescription answer) async {
    script.log.add('answer:$peerId');
  }

  @override
  Future<void> addIceCandidate(RTCIceCandidate candidate) async {
    script.log.add('candidate:${candidate.candidate}');
  }

  @override
  bool sendMessage(P2PMessage message) => false;

  @override
  Future<void> close() async {
    closed = true;
  }
}

class Harness {
  final script = Script();
  final created = <FakePeer>[];
  final clients = <FakeSignaling>[];
  Completer<void>? connectGate;
  late final P2PManager manager = P2PManager(
    signalingServerUrl: 'ws://fake',
    signalingClientFactory: (url) {
      final client = FakeSignaling()..connectGate = connectGate;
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
      final peer = FakePeer(script, peerId, localPeerId, onMessage, onIceCandidate,
          onConnectionState, onDataChannelOpen, iceServers);
      created.add(peer);
      return peer;
    },
  );

  FakeSignaling get signaling => clients.last;

  Future<void> join() => manager.joinRoom(roomCode: 'r', peerId: 'me', displayName: 'Me');
}

/// Joins under fake time and checks that joinRoom completed.
Future<Harness> _joined(WidgetTester tester) async {
  final h = Harness();
  var done = false;
  unawaited(h.join().then((_) => done = true));
  await tester.pump();
  expect(done, isTrue, reason: 'joinRoom must not wait for ice-servers');
  return h;
}

/// Lets pending work run in a plain (real async) test.
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('the wait for credentials', () {
    testWidgets('AC17 joinRoom completes without ice-servers', (tester) async {
      final h = await _joined(tester);
      expect(h.created, isEmpty);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('AC18 offers go out only after 3 seconds, with STUN only', (tester) async {
      expect(P2PManager.iceServersTimeout, const Duration(seconds: 3));
      final h = await _joined(tester);
      h.signaling.peers(['a', 'b']);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2999));
      expect(h.created, isEmpty);
      expect(h.signaling.sent, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(h.signaling.sent, ['offer:a', 'offer:b']);
      expect(h.created.map((p) => p.givenIceServers), [null, null]);
    });

    testWidgets('AC19 ice-servers before peers', (tester) async {
      final h = await _joined(tester);
      h.signaling.ice(_turn);
      h.signaling.peers(['a', 'b']);
      await tester.pump();
      expect(h.signaling.sent, ['offer:a', 'offer:b']);
      for (final p in h.created) {
        expect(p.givenIceServers, _fullConfig);
      }
    });

    testWidgets('AC19 ice-servers after peers', (tester) async {
      final h = await _joined(tester);
      h.signaling.peers(['a']);
      await tester.pump(const Duration(seconds: 2));
      expect(h.created, isEmpty);
      h.signaling.ice(_turn);
      await tester.pump();
      expect(h.signaling.sent, ['offer:a']);
      expect(h.created.single.givenIceServers, _fullConfig);
    });

    testWidgets('AC19 ice-servers while connect is still running starts no timer', (tester) async {
      final h = Harness()..connectGate = Completer<void>();
      unawaited(h.join());
      await tester.pump();
      h.signaling.ice(_turn);
      h.signaling.peers(['a']);
      await tester.pump();
      h.connectGate!.complete();
      await tester.pump();
      expect(h.created.single.givenIceServers, _fullConfig);
      // testWidgets fails the test if a timer is left pending.
    });

    testWidgets('Behaviour 16 the timer starts when connect completes', (tester) async {
      final h = Harness()..connectGate = Completer<void>();
      unawaited(h.join());
      await tester.pump();
      h.signaling.peers(['a']);
      await tester.pump(const Duration(seconds: 10));
      expect(h.created, isEmpty);
      h.connectGate!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2999));
      expect(h.created, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(h.signaling.sent, ['offer:a']);
    });

    final malformed = <String, Map<String, dynamic>?>{
      'null': null,
      'empty map': {},
      'urls a string': {'urls': 'turn:x', 'username': 'u', 'credential': 'c'},
      'urls empty': {'urls': <String>[], 'username': 'u', 'credential': 'c'},
      'urls not strings': {'urls': [1], 'username': 'u', 'credential': 'c'},
      'urls mixed': {'urls': ['turn:x', null], 'username': 'u', 'credential': 'c'},
      'username missing': {'urls': ['turn:x'], 'credential': 'c'},
      'username a number': {'urls': ['turn:x'], 'username': 1, 'credential': 'c'},
      'credential missing': {'urls': ['turn:x'], 'username': 'u'},
      'credential a list': {'urls': ['turn:x'], 'username': 'u', 'credential': []},
    };
    malformed.forEach((name, value) {
      testWidgets('AC20 $name ends the wait at once with null', (tester) async {
        final h = await _joined(tester);
        h.signaling.peers(['a']);
        h.signaling.ice(value);
        await tester.pump();
        expect(h.signaling.sent, ['offer:a']);
        expect(h.created.single.givenIceServers, isNull);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('urls decoded as List<dynamic> are accepted', (tester) async {
      final h = await _joined(tester);
      h.signaling.ice(jsonDecode(jsonEncode(_turn)) as Map<String, dynamic>);
      h.signaling.peers(['a']);
      await tester.pump();
      expect(h.created.single.givenIceServers, _fullConfig);
    });

    testWidgets('AC25 late ice-servers does not change the configuration', (tester) async {
      final h = await _joined(tester);
      h.signaling.peers(['a']);
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      h.signaling.ice(_turn);
      h.signaling.offer('b');
      await tester.pump();
      expect(h.created.map((p) => p.peerId), ['a', 'b']);
      expect(h.created.map((p) => p.givenIceServers), [null, null]);
    });

    testWidgets('a second ice-servers message is ignored', (tester) async {
      final h = await _joined(tester);
      h.signaling.ice(_turn);
      h.signaling.ice(null);
      h.signaling.peers(['a']);
      await tester.pump();
      expect(h.created.single.givenIceServers, _fullConfig);
    });
  });

  group('the queue', () {
    testWidgets('AC21 candidates wait for a slow offer and keep their order', (tester) async {
      final h = await _joined(tester);
      h.script.handleOfferGate = Completer<void>();
      h.signaling.offer('a');
      h.signaling.candidate('a', 'c1');
      h.signaling.candidate('a', 'c2');
      await tester.pump(const Duration(milliseconds: 100));
      expect(h.created, isEmpty);
      await tester.pump(const Duration(seconds: 3));
      expect(h.script.log, ['offer-start:a']);
      expect(h.signaling.sent, isEmpty);
      h.script.handleOfferGate!.complete();
      await tester.pump();
      expect(h.script.log, ['offer-start:a', 'offer-end:a', 'candidate:c1', 'candidate:c2']);
      expect(h.signaling.sent, ['answer:a']);
    });

    testWidgets('AC22 a message arriving during handling is handled after the kept ones',
        (tester) async {
      final h = await _joined(tester);
      h.script.handleOfferGate = Completer<void>();
      h.signaling.offer('a');
      h.signaling.candidate('a', 'c1');
      h.signaling.ice(_turn);
      await tester.pump();
      h.signaling.candidate('a', 'c2');
      await tester.pump();
      expect(h.script.log, ['offer-start:a']);
      h.script.handleOfferGate!.complete();
      await tester.pump();
      h.signaling.candidate('a', 'c3');
      await tester.pump();
      expect(h.script.log,
          ['offer-start:a', 'offer-end:a', 'candidate:c1', 'candidate:c2', 'candidate:c3']);
    });

    testWidgets('AC23 a message that throws does not stop the following ones', (tester) async {
      final h = await _joined(tester);
      h.script.failOfferFrom.add('bad');
      h.signaling.offer('bad');
      // A candidate with a wrongly typed field also throws while handled.
      h.signaling.emit(SignalingMessageType.iceCandidate, from: 'bad', payload: {'candidate': 5});
      h.signaling.offer('good');
      h.signaling.candidate('good', 'c1');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(h.signaling.sent, ['answer:good']);
      expect(h.script.log, contains('candidate:c1'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Behaviour 18 kept peer events are delivered after the wait', (tester) async {
      final h = await _joined(tester);
      final events = <String>[];
      h.manager.connectionEvents.listen((e) => events.add('${e.type.name}:${e.peerId}'));
      h.signaling.emit(SignalingMessageType.peerJoined, from: 'x');
      h.signaling.emit(SignalingMessageType.peerLeft, from: 'x');
      h.signaling.emit(SignalingMessageType.error);
      await tester.pump();
      expect(events, isEmpty);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(events, ['peerDiscovered:x', 'disconnected:x']);
    });
  });

  group('leaving', () {
    // leaveRoom is not awaited under fake time: cancelling a stream
    // subscription completes outside the fake zone.
    testWidgets('AC24 leaveRoom during the wait', (tester) async {
      final h = await _joined(tester);
      h.signaling.peers(['a']);
      h.signaling.offer('b');
      await tester.pump();
      unawaited(h.manager.leaveRoom());
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(h.created, isEmpty);
      expect(h.clients.single.sent, isEmpty);
    });

    testWidgets('AC24 leaveRoom while connect is still running', (tester) async {
      final h = Harness()..connectGate = Completer<void>();
      unawaited(h.join());
      await tester.pump();
      h.signaling.peers(['a']);
      await tester.pump();
      unawaited(h.manager.leaveRoom());
      h.connectGate!.complete();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      expect(h.created, isEmpty);
      expect(h.clients.single.sent, isEmpty);
    });

    test('Behaviour 23 a reused manager starts a new wait without old state', () async {
      final h = Harness();
      await h.join();
      h.signaling.ice(_turn);
      await _settle();
      await h.manager.leaveRoom();

      await h.join();
      h.signaling.peers(['old']);
      await _settle();
      expect(h.created, isEmpty, reason: 'old credentials must not end the new wait');
      await h.manager.leaveRoom();

      await h.join();
      h.signaling.peers(['new']);
      h.signaling.ice(null);
      await _settle();
      expect(h.created.map((p) => p.peerId), ['new']);
      expect(h.created.single.givenIceServers, isNull);
      await h.manager.leaveRoom();
    });

    for (final stage in ['initialize', 'createOffer', 'handleOffer']) {
      test('Behaviour 23 leaveRoom while $stage is pending: nothing more is sent or created',
          () async {
        final h = Harness();
        final gate = Completer<void>();
        if (stage == 'initialize') h.script.initializeGate = gate;
        if (stage == 'createOffer') h.script.createOfferGate = gate;
        if (stage == 'handleOffer') h.script.handleOfferGate = gate;
        await h.join();
        h.signaling.ice(null);
        if (stage == 'handleOffer') {
          h.signaling.offer('a');
          h.signaling.offer('b');
        } else {
          h.signaling.peers(['a', 'b']);
        }
        await _settle();
        expect(h.created.length, 1);
        await h.manager.leaveRoom();
        gate.complete();
        await _settle();
        expect(h.created.length, 1);
        expect(h.created.single.closed, isTrue);
        expect(h.clients.single.sent, isEmpty);
        expect(h.manager.connectedPeers, isEmpty);
      });
    }
  });

  group('AC26 SignalingMessage.fromJson', () {
    SignalingMessage parse(String s) =>
        SignalingMessage.fromJson(jsonDecode(s) as Map<String, dynamic>);

    test('valid message carries the map', () {
      final m = parse(jsonEncode({'type': 'ice-servers', 'iceServers': _turn}));
      expect(m.type, SignalingMessageType.iceServers);
      expect(m.iceServers, _turn);
    });

    for (final body in [
      '{"type":"ice-servers","iceServers":null}',
      '{"type":"ice-servers","iceServers":[{"urls":["turn:x"]}]}',
      '{"type":"ice-servers"}',
      '{"type":"ice-servers","iceServers":"x"}',
      '{"type":"ice-servers","iceServers":5}',
    ]) {
      test('null for $body', () {
        final m = parse(body);
        expect(m.type, SignalingMessageType.iceServers);
        expect(m.iceServers, isNull);
      });
    }
  });

  test('real SignalingClient delivers ice-servers and prints nothing from bad input', () async {
    // The widget test binding stubs HttpClient, which the WebSocket needs.
    HttpOverrides.global = null;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        if ((jsonDecode(data as String) as Map)['type'] != 'join') return;
        socket.add('SECRET-CRED {not json');
        socket.add(jsonEncode({'type': 'ice-servers', 'iceServers': _turn}));
      });
    });

    final printed = <String>[];
    final got = Completer<SignalingMessage>();
    late SignalingClient client;
    await runZoned(
      () async {
        client = SignalingClient(serverUrl: 'ws://127.0.0.1:${server.port}');
        client.messages.listen((m) {
          if (!got.isCompleted) got.complete(m);
        });
        await client.connect('room', 'me');
        await got.future.timeout(const Duration(seconds: 30));
      },
      zoneSpecification: ZoneSpecification(print: (_, __, ___, line) => printed.add(line)),
    );

    final message = await got.future;
    expect(message.type, SignalingMessageType.iceServers);
    expect(message.iceServers, _turn);
    expect(printed, contains('Error parsing signaling message'));
    expect(printed.join('\n'), isNot(contains('SECRET')));

    client.dispose();
    await server.close(force: true);
  });

  group('source and documentation', () {
    String read(String path) => File(path).readAsStringSync();
    String flat(String path) => read(path).replaceAll(RegExp(r'\s+'), ' ');

    test('AC27 the manager makes no HTTP request and parse errors are not printed', () {
      final manager = read('lib/core/networking/p2p_manager.dart');
      expect(manager, isNot(contains('turn-credentials')));
      expect(manager, isNot(contains('package:http')));
      expect(manager, isNot(contains('print(')));
      final client = read('lib/core/networking/signaling_client.dart');
      expect(client, contains("print('Error parsing signaling message')"));
    });

    test('AC28 signaling/README.md', () {
      final doc = flat('signaling/README.md');
      for (final text in [
        'wrangler deploy',
        'main',
        'ice-servers',
        'TURN_KEY_ID',
        'TURN_KEY_API_TOKEN',
        '410',
        '40',
        'node --test',
      ]) {
        expect(doc, contains(text));
      }
      expect(doc.toLowerCase(), contains('worker first'));
      expect(doc, contains('null'));
      expect(doc, matches(RegExp(r'(2|two)[ -]hours?|7200', caseSensitive: false)));
      expect(doc, matches(RegExp(r'(5|five)[ -]s(ec|\b)', caseSensitive: false)));
    });

    test('AC28 README.md', () {
      final doc = flat('README.md');
      expect(doc, isNot(contains('has no rate limiting')));
      expect(doc, contains('40'));
      expect(doc, contains('p2p_manager_ice_servers_test.dart'));
      expect(doc, contains('worker.test.js'));
    });
  });
}

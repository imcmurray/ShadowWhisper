import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadow_whisper/core/routing/app_router.dart';
import 'package:shadow_whisper/core/theme/app_theme.dart';
import 'package:shadow_whisper/features/chat/presentation/widgets/blur_overlay.dart';
import 'package:shadow_whisper/features/chat/presentation/widgets/shadow_mode_indicator.dart';
import 'package:shadow_whisper/features/chat/providers/security_provider.dart';
import 'package:shadow_whisper/features/landing/presentation/landing_screen.dart';
import 'package:shadow_whisper/features/room/presentation/create_room_screen.dart';
import 'package:shadow_whisper/features/room/presentation/join_room_screen.dart';
import 'package:shadow_whisper/features/room/providers/room_provider.dart';
import 'package:shadow_whisper/features/settings/presentation/settings_screen.dart';

// ---------------------------------------------------------------- source scan

final Map<String, RegExp> _banned = {
  for (final e in <String, String>{
    'kyber': r'kyber',
    'post-quantum': r'post[\s\-_]*quantum',
    'zero-knowledge': r'zero[\s\-_]*knowledge',
    'zk proof': r'zk[\s\-_]*proof',
    'zk-snark': r'zk[\s\-_]*snark',
    'onion': r'onion',
    'tor': r'\btor\b',
    'never transmitted': r'never[\s\-_]+transmitted',
    'no servers': r'\bno[\s\-_]+servers',
    'anonymous relays': r'anonymous[\s\-_]+relays',
    'proof-of-work': r'proof[\s\-_]*of[\s\-_]*work',
  }.entries)
    e.key: RegExp(e.value, caseSensitive: false),
};

List<String> _matches(String text) =>
    [for (final e in _banned.entries) if (e.value.hasMatch(text)) e.key];

const _metadataFiles = [
  'web/index.html',
  'web/manifest.json',
  'pubspec.yaml',
  'package.json',
];

List<File> _dartFiles() => Directory('lib')
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.dart'))
    .toList();

String _read(String path) => File(path).readAsStringSync();

/// Source with adjacent string literals joined and escaped quotes unescaped.
String _joined(String path) => _read(path)
    .replaceAll(RegExp('[\'"][ \\t]*\\r?\\n\\s*[\'"]'), '')
    .replaceAll(r"\'", "'");

const _description =
    'Ephemeral peer-to-peer group chat in the browser, built with Flutter and '
    'WebRTC. Uses a signaling server to connect participants.';

// ---------------------------------------------------------------- widgets

const _desktop = Size(1280, 720);
const _phone = Size(375, 640);

void _viewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// Loads the real Roboto and icon fonts shipped with the Flutter SDK, so that
/// layout checks are not distorted by the wide test font.
Future<void> _loadFonts() async {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null) throw StateError('FLUTTER_ROOT is not set');
  final dir = '$root/bin/cache/artifacts/material_fonts';
  Future<ByteData> bytes(String name) async =>
      ByteData.sublistView(await File('$dir/$name').readAsBytes());
  final roboto = FontLoader('Roboto');
  for (final name in [
    'Roboto-Regular.ttf',
    'Roboto-Medium.ttf',
    'Roboto-Bold.ttf',
    'Roboto-Light.ttf',
  ]) {
    roboto.addFont(bytes(name));
  }
  await roboto.load();
  final icons = FontLoader('MaterialIcons')
    ..addFont(bytes('MaterialIcons-Regular.otf'));
  await icons.load();
}

Widget _app(Widget home, {ProviderContainer? container, List<RouteSettings>? routes}) {
  final app = MaterialApp(
    theme: AppTheme.darkTheme,
    home: home,
    onGenerateRoute: (settings) {
      routes?.add(settings);
      return MaterialPageRoute<void>(
        settings: settings,
        builder: (_) => Scaffold(body: Text('stub ${settings.name}')),
      );
    },
  );
  return container == null
      ? ProviderScope(child: app)
      : UncontrolledProviderScope(container: container, child: app);
}

/// Every Text is shown in full, inside the screen horizontally, reachable by
/// scrolling vertically, and does not overlap another Text.
Future<void> _expectReadable(WidgetTester tester, Size size) async {
  expect(tester.takeException(), isNull);
  final texts = find.byType(Text).evaluate().toList();
  expect(texts, isNotEmpty);
  final rects = <String, Rect>{};
  var i = 0;
  for (final element in texts) {
    final label = (element.widget as Text).data ?? 'rich ${i}';
    final finder = find.byElementPredicate((e) => e == element);
    final rich = find.descendant(of: finder, matching: find.byType(RichText));
    final paragraph = tester.renderObject<RenderParagraph>(rich.first);
    expect(paragraph.didExceedMaxLines, isFalse, reason: '"$label" truncated');
    expect(
      paragraph.getMaxIntrinsicHeight(paragraph.size.width),
      lessThanOrEqualTo(paragraph.size.height + 0.5),
      reason: '"$label" clipped vertically',
    );
    final rect = tester.getRect(rich.first);
    expect(rect.left, greaterThanOrEqualTo(-0.5), reason: '"$label" off left');
    expect(rect.right, lessThanOrEqualTo(size.width + 0.5),
        reason: '"$label" off right');
    // A text field's label and (invisible) hint share a spot by design.
    final inField = find
        .ancestor(of: finder, matching: find.byType(InputDecorator))
        .evaluate()
        .isNotEmpty;
    if (!inField) rects['$label #${i++}'] = rect;
  }
  final entries = rects.entries.toList();
  for (var a = 0; a < entries.length; a++) {
    for (var b = a + 1; b < entries.length; b++) {
      final overlap = entries[a].value.deflate(0.5).overlaps(entries[b].value);
      expect(overlap, isFalse,
          reason: '"${entries[a].key}" overlaps "${entries[b].key}"');
    }
  }
  // Vertical reachability: each text can be brought fully on screen.
  for (final element in texts) {
    await Scrollable.ensureVisible(element, alignment: 0.5);
    await tester.pump();
    final box = element.renderObject! as RenderBox;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    expect(rect.top, greaterThanOrEqualTo(-0.5),
        reason: '"${(element.widget as Text).data}" unreachable (above)');
    expect(rect.bottom, lessThanOrEqualTo(size.height + 0.5),
        reason: '"${(element.widget as Text).data}" unreachable (below)');
  }
}

Future<void> _submit(WidgetTester tester, String code) async {
  await tester.enterText(find.byType(TextFormField), code);
  await tester.tap(find.widgetWithText(ElevatedButton, 'Join Room'));
}

Offset _coordinate(String name) {
  final js = _read('tests/e2e/dual-browser/config/coordinates.js');
  final m = RegExp('$name:\\s*\\{\\s*x:\\s*(\\d+),\\s*y:\\s*(\\d+)')
      .firstMatch(js)!;
  return Offset(double.parse(m[1]!), double.parse(m[2]!));
}

const _landingStrings = [
  'Ephemeral Peer-to-Peer Chat',
  'Browser-to-browser group chat. Messages are kept in memory only.',
  'Room Codes',
  'Anyone with the code can join',
  'Ephemeral by Design',
  'Your messages are hidden for others when you leave',
  'Peer-to-Peer',
  'Messages do not pass through the signaling server',
  'Encrypted in Transit',
  'WebRTC encrypts traffic between browsers (DTLS)',
  'Not anonymous: a server sees your room code, and participants can see your IP address.',
];

const _settingsEntries = {
  'Room Codes':
      'Your room code is sent to the signaling server so browsers can find each other. Anyone with the code can join.',
  'Ephemeral by Design':
      "Messages are kept in memory, not saved to disk. When you leave, your messages are hidden on other participants' screens.",
  'Peer-to-Peer':
      'A signaling server sets up connections. Chat messages then travel between browsers over WebRTC and do not pass through that server.',
  'Encrypted in Transit':
      'WebRTC encrypts traffic between browsers with DTLS. If a relay is needed, the encrypted traffic passes through it.',
  'Screen Blur':
      'The chat is blurred when the window loses focus. This does not stop screenshots or screen recording.',
  'Your IP Address Is Visible':
      'Other participants and the servers used to connect you can see your IP address. This app does not make you anonymous.',
};

const _joinNote =
    'Your room code is sent to the signaling server. Others in the room can see your IP address.';

void main() {
  setUpAll(_loadFonts);

  group('source scan (criteria 1, 2)', () {
    test('AC1 no lib or metadata file makes a banned claim', () {
      final dart = _dartFiles();
      expect(dart, isNotEmpty, reason: 'no Dart files found');
      for (final path in _metadataFiles) {
        expect(File(path).existsSync(), isTrue, reason: '$path is missing');
      }
      final failures = <String>[];
      for (final path in [...dart.map((f) => f.path), ..._metadataFiles]) {
        final lines = File(path).readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          for (final phrase in _matches(lines[i])) {
            failures.add('$path:${i + 1}: $phrase');
          }
        }
      }
      expect(failures, isEmpty, reason: failures.join('\n'));
    });

    test('AC2 matcher flags each phrase and its variants', () {
      const samples = {
        'kyber': 'CRYSTALS-Kyber',
        'post-quantum': 'Post Quantum ready',
        'zero-knowledge': 'ZERO KNOWLEDGE',
        'zk proof': 'Generating ZK proof',
        'zk-snark': 'a zk snark',
        'onion': 'Onion routing',
        'tor': 'over Tor.',
        'never transmitted': 'keys are Never Transmitted',
        'no servers': 'No servers. No logs.',
        'anonymous relays': 'via anonymous-relays',
        'proof-of-work': 'proof of work',
      };
      expect(samples.keys.toSet(), _banned.keys.toSet());
      samples.forEach((phrase, sample) {
        expect(_matches(sample), contains(phrase), reason: sample);
      });
      expect(_matches('creator joined'), isEmpty);
    });
  });

  group('landing and settings (criteria 3, 4, 11, 12)', () {
    for (final size in [_desktop, _phone]) {
      final at = '${size.width.toInt()}x${size.height.toInt()}';

      testWidgets('AC3/AC11 landing at $at', (tester) async {
        _viewport(tester, size);
        await tester.pumpWidget(_app(const LandingScreen()));
        await tester.pump(const Duration(seconds: 1));
        for (final s in _landingStrings) {
          expect(find.text(s), findsOneWidget, reason: s);
        }
        await _expectReadable(tester, size);
      });

      testWidgets('AC4/AC11 settings at $at', (tester) async {
        _viewport(tester, size);
        await tester.pumpWidget(_app(const SettingsScreen()));
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('Security Notes'), findsOneWidget);
        expect(find.text('Security Features'), findsNothing);
        _settingsEntries.forEach((title, description) {
          expect(find.text(title, skipOffstage: false), findsOneWidget,
              reason: title);
          expect(find.text(description, skipOffstage: false), findsOneWidget,
              reason: description);
        });
        await _expectReadable(tester, size);
      });

      testWidgets('AC9/AC11 join form at $at', (tester) async {
        _viewport(tester, size);
        await tester.pumpWidget(_app(const JoinRoomScreen()));
        await tester.pump();
        expect(find.text(_joinNote), findsOneWidget);
        await _expectReadable(tester, size);
      });

      testWidgets('AC11 join form with error at $at', (tester) async {
        _viewport(tester, size);
        await tester.pumpWidget(_app(const JoinRoomScreen()));
        await _submit(tester, 'badcode');
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('Room not found'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('AC12 landing buttons are under the e2e coordinates',
        (tester) async {
      _viewport(tester, _desktop);
      await tester.pumpWidget(_app(const LandingScreen()));
      await tester.pump(const Duration(seconds: 1));
      for (final entry in {
        'createRoomButton': 'Create Room',
        'joinRoomButton': 'Join Room',
      }.entries) {
        final button = find.ancestor(
          of: find.text(entry.value),
          matching: find.bySubtype<ButtonStyleButton>(),
        );
        final rect = tester.getRect(button);
        expect(rect.contains(_coordinate(entry.key)), isTrue,
            reason: '${entry.key} ${_coordinate(entry.key)} not in $rect');
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('AC12 join field and button are under the e2e coordinates',
        (tester) async {
      _viewport(tester, _desktop);
      final routes = <RouteSettings>[];
      // Pushed as a route, as in the app.
      await tester.pumpWidget(_app(const JoinRoomScreen(), routes: routes));
      await tester.pump();
      final field = tester.getRect(find.byType(TextFormField));
      final button =
          tester.getRect(find.widgetWithText(ElevatedButton, 'Join Room'));
      expect(field.contains(_coordinate('roomCodeInput')), isTrue,
          reason: '${_coordinate('roomCodeInput')} not in $field');
      expect(button.contains(_coordinate('joinButton')), isTrue,
          reason: '${_coordinate('joinButton')} not in $button');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  group('join flow (criteria 5-8, edge cases)', () {
    late ProviderContainer container;
    late List<RouteSettings> routes;

    setUp(() {
      container = ProviderContainer();
      routes = [];
    });
    tearDown(() => container.dispose());

    Future<void> open(WidgetTester tester) async {
      _viewport(tester, _desktop);
      await tester.pumpWidget(_app(const JoinRoomScreen(),
          container: container, routes: routes));
    }

    Future<void> expectRejected(
        WidgetTester tester, String code, String message) async {
      await open(tester);
      await _submit(tester, code);
      await tester.pump();
      expect(find.text(message), findsOneWidget);
      expect(find.text('Connecting...'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.pump();
      expect(find.text('Connecting...'), findsNothing);
      expect(routes, isEmpty);
      expect(find.text(code), code.isEmpty ? findsWidgets : findsOneWidget,
          reason: 'entered text is kept');
      expect(container.read(roomProvider), isNull);
    }

    testWidgets('AC5 badcode is rejected at once', (tester) async {
      await expectRejected(tester, 'badcode', 'Room not found');
    });

    testWidgets('AC6 shadow-1 is rejected', (tester) async {
      await expectRejected(tester, 'shadow-1', 'Room not found');
    });

    testWidgets('boundary: 9 characters is rejected', (tester) async {
      await expectRejected(tester, 'shadow-ab', 'Room not found');
    });

    testWidgets('long code without prefix is rejected', (tester) async {
      await expectRejected(tester, 'shade-abcdefgh', 'Room not found');
    });

    testWidgets('AC6 empty code asks for a room code', (tester) async {
      await expectRejected(tester, '', 'Please enter a room code');
    });

    testWidgets('AC7 valid code shows Connecting... then the chat route',
        (tester) async {
      await open(tester);
      await _submit(tester, 'shadow-abc123');
      await tester.pump();
      expect(find.text('Connecting...'), findsOneWidget);
      final spinner = tester.widget<CircularProgressIndicator>(
          find.byType(CircularProgressIndicator));
      expect(spinner.value, isNull);
      expect(find.textContaining('%'), findsNothing);
      expect(find.byIcon(Icons.lock_outline), findsNothing);
      await tester.pump();
      expect(routes.map((r) => r.name), [AppRouter.chat]);
      final args = routes.single.arguments! as ChatScreenArgs;
      expect(args.roomCode, 'shadow-abc123');
      expect(args.roomName, 'Room');
      expect(args.isCreator, isFalse);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('stub ${AppRouter.chat}'), findsOneWidget);
    });

    testWidgets('boundary: shadow-abc passes; case and spaces accepted',
        (tester) async {
      await open(tester);
      await _submit(tester, '  SHADOW-ABC  ');
      await tester.pump();
      expect(find.text('Connecting...'), findsOneWidget);
      await tester.pump();
      expect(routes.map((r) => r.name), [AppRouter.chat]);
      expect((routes.single.arguments! as ChatScreenArgs).roomCode,
          'shadow-abc');
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('double submit joins only once', (tester) async {
      await open(tester);
      await tester.enterText(find.byType(TextFormField), 'shadow-abc123');
      final onPressed = tester
          .widget<ElevatedButton>(find.byType(ElevatedButton))
          .onPressed!;
      onPressed();
      onPressed();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(routes.map((r) => r.name), [AppRouter.chat]);
      expect(container.read(notificationsProvider), hasLength(1));
    });

    testWidgets('retry after an error clears it', (tester) async {
      await open(tester);
      await _submit(tester, 'badcode');
      await tester.pump();
      expect(find.text('Room not found'), findsOneWidget);
      await _submit(tester, 'shadow-abc123');
      await tester.pump();
      expect(find.text('Connecting...'), findsOneWidget);
      expect(find.text('Room not found'), findsNothing);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(routes.map((r) => r.name), [AppRouter.chat]);
    });

    testWidgets('AC8 removing the screen while connecting is safe',
        (tester) async {
      await open(tester);
      await _submit(tester, 'shadow-abc123');
      // The tap has set the connecting state; replace the tree in that frame.
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const SizedBox(),
      ));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(tester.takeException(), isNull);
      expect(routes, isEmpty);
      expect(container.read(roomProvider), isNull);
    });

    void createRoom({bool approvalMode = false}) {
      container.read(roomProvider.notifier).createRoom(
            roomName: 'r',
            roomCode: 'shadow-abc123',
            approvalMode: approvalMode,
          );
    }

    Future<void> joinExisting(WidgetTester tester) async {
      await open(tester);
      await _submit(tester, 'shadow-abc123');
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets('kicked: form returns with the message', (tester) async {
      createRoom();
      final notifier = container.read(roomProvider.notifier);
      notifier.addRemoteParticipant(peerId: 'other', displayName: 'Other');
      notifier.kickParticipant('other');
      container.read(currentPeerIdProvider.notifier).state = 'other';
      await joinExisting(tester);
      expect(
          find.text('You have been removed from this room and cannot rejoin'),
          findsOneWidget);
      expect(find.byType(TextFormField), findsOneWidget);
      expect(routes, isEmpty);
    });

    testWidgets('room full: form returns with the message', (tester) async {
      createRoom();
      final notifier = container.read(roomProvider.notifier);
      for (var i = 0; i < 19; i++) {
        notifier.addSimulatedParticipant('p$i');
      }
      await joinExisting(tester);
      expect(find.text('Room is full (maximum 20 participants)'),
          findsOneWidget);
      expect(routes, isEmpty);
    });

    testWidgets('pending: goes to the waiting room', (tester) async {
      createRoom(approvalMode: true);
      container.read(currentPeerIdProvider.notifier).state = 'joiner';
      await joinExisting(tester);
      expect(routes.map((r) => r.name), [AppRouter.waitingRoom]);
      final args = routes.single.arguments! as WaitingRoomArgs;
      expect(args.roomCode, 'shadow-abc123');
      expect(args.displayName, container.read(currentDisplayNameProvider));
    });

    testWidgets('reconnected: snackbar and chat route', (tester) async {
      container.read(disconnectedSessionsProvider.notifier).addSession(
            peerId: 'old',
            displayName: 'Old Name',
            roomCode: 'shadow-abc123',
          );
      await joinExisting(tester);
      expect(routes.map((r) => r.name), [AppRouter.chat]);
      expect(find.text('Reconnected successfully!'), findsOneWidget);
    });
  });

  group('wording and state (criterion 10, edge 10, string table)', () {
    test('AC10 status and shadow reason', () {
      expect(const ConnectionStatus().friendlyMessage,
          'No connection problems reported');
      expect(const ConnectionStatus().message,
          'No connection problems reported');
      final notifier = SecurityNotifier();
      addTearDown(notifier.dispose);
      notifier.toggleShadowMode();
      final state = notifier.debugState;
      expect(state.shadowModeActive, isTrue);
      expect(state.reason, 'Display badge only. It adds no protection.');
    });

    testWidgets('shadow toggle shows and hides the badge with honest text',
        (tester) async {
      await tester.pumpWidget(_app(const Scaffold(
        body: Row(children: [ShadowModeToggle(), ShadowModeIndicator()]),
      )));
      expect(find.byTooltip('Show shadow badge (adds no protection)'),
          findsOneWidget);
      expect(find.text('Shadow'), findsNothing);
      await tester.tap(find.byType(IconButton));
      await tester.pumpAndSettle();
      expect(find.text('Shadow'), findsOneWidget);
      expect(find.text('Shadow badge shown. It adds no protection.'),
          findsOneWidget);
      expect(find.byTooltip('Display badge only. It adds no protection.'),
          findsOneWidget);
      expect(find.byTooltip('Hide shadow badge'), findsOneWidget);
      ScaffoldMessenger.of(tester.element(find.byType(IconButton)))
          .removeCurrentSnackBar();
      await tester.pump();
      await tester.tap(find.byType(IconButton));
      await tester.pumpAndSettle();
      expect(find.text('Shadow'), findsNothing);
      expect(find.text('Shadow badge hidden'), findsOneWidget);
    });

    testWidgets('blur overlay title', (tester) async {
      await tester.pumpWidget(
          _app(const Scaffold(body: Stack(children: [BlurOverlay()]))));
      expect(find.text('Chat Hidden'), findsOneWidget);
    });

    testWidgets('create room approval toggle wording', (tester) async {
      _viewport(tester, _desktop);
      await tester.pumpWidget(_app(const CreateRoomScreen()));
      expect(find.text('Approval Mode'), findsOneWidget);
      expect(find.text('Not enforced: anyone with the code can join'),
          findsNothing);
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      expect(find.text('Not enforced: anyone with the code can join'),
          findsOneWidget);
    });

    test('dialog and status strings are as specified', () {
      const chat = 'lib/features/chat/presentation/chat_screen.dart';
      expect(
          _joined(chat),
          contains(
              'You can leave the room or end it. Either way your messages are hidden for the others, who can stay connected to each other.'));
      expect(
          _joined(chat),
          contains(
              "Are you sure you want to leave? Your messages will be hidden on other participants' screens."));
      expect(
          _joined(
              'lib/features/chat/presentation/widgets/participant_drawer.dart'),
          contains(
              r'Remove ${participant.displayName} from your list and hide their earlier messages? They stay connected and can still read and send messages.'));
      final security =
          _joined('lib/features/chat/providers/security_provider.dart');
      expect(security, contains("'Connecting...'"));
      expect(security, contains("'Reconnecting...'"));
      expect(_read('web/index.html'), contains('Loading...'));
    });

    test('AC13 no user-visible claim of privacy or security', () {
      final claim = RegExp(
          r'zero[\s-]*trust|end[\s-]*to[\s-]*end|\bsecure(ly)?\b|\bprivate\b|\bprivacy\b|\banonymous\b',
          caseSensitive: false);
      final literal = RegExp(r'''(['"])((?:\\.|(?!\1)[^\\\n])*)\1''');
      final found = <String>[];
      for (final file in _dartFiles()) {
        for (final line in _joined(file.path).split('\n')) {
          final code = line.trimLeft();
          if (code.startsWith('//') || code.startsWith('import ')) continue;
          for (final m in literal.allMatches(line)) {
            final text = m[2]!;
            // 'Anonymous' alone is a random nickname adjective, not a claim.
            if (text == 'Anonymous') continue;
            if (claim.hasMatch(text) &&
                !RegExp('not (make you )?anonymous', caseSensitive: false)
                    .hasMatch(text)) {
              found.add('${file.path}: $text');
            }
          }
        }
      }
      final web = [_read('web/index.html'), _read('web/manifest.json')];
      for (final text in web) {
        for (final m in claim.allMatches(text)) {
          found.add('web: ${m[0]}');
        }
      }
      expect(found, isEmpty, reason: found.join('\n'));
    });
  });

  group('files (criteria 14-21)', () {
    test('AC14 join screen has no fake delay', () {
      final source =
          _read('lib/features/room/presentation/join_room_screen.dart');
      for (final s in ['Future.delayed', '_proofProgress', '_statusMessage']) {
        expect(source, isNot(contains(s)));
      }
    });

    test('AC15 README states the limits', () {
      final readme = _read('README.md');
      expect(
          readme, matches(RegExp(r'signaling server sees your room code')));
      expect(readme,
          matches(RegExp(r"participants can see each other's IP address", caseSensitive: false)));
      expect(readme, matches(RegExp(r'need anonymity')));
    });

    test('AC16 README banned and planned technologies', () {
      final readme = _read('README.md');
      final start = readme.indexOf('Planned, not built');
      expect(start, isNonNegative);
      final end = readme.indexOf('\n## ', start);
      final planned = readme.substring(start, end);
      final rest = readme.substring(0, start) + readme.substring(end);
      final items = planned
          .split('\n')
          .where((l) => l.startsWith('- '))
          .toList();
      expect(items, hasLength(4));
      for (final p in [
        'kyber',
        'onion',
        'zero[- ]knowledge',
        'proof[- ]of[- ]work'
      ]) {
        final re = RegExp(p, caseSensitive: false);
        expect(planned, matches(re));
        expect(rest, isNot(matches(re)), reason: p);
      }
      for (final p in [
        'argon2',
        r'\bAES\b',
        'libp2p',
        'gossipsub',
        r'\btor\b',
        r'peer[- ]scoring',
        '90 comprehensive'
      ]) {
        expect(readme, isNot(matches(RegExp(p, caseSensitive: false))),
            reason: p);
      }
    });

    test('AC17 pubspec has no cryptography dependency', () {
      expect(_read('pubspec.yaml'),
          isNot(matches(RegExp(r'cryptography', caseSensitive: false))));
    });

    test('AC18 app_spec.txt has the note as its first line', () {
      expect(
          File('app_spec.txt').readAsLinesSync().first,
          '<!-- This is the original design, not a description of what is built. See README.md for what exists. -->');
    });

    test('AC19 e2e helpers no longer mention the proof', () {
      final files = Directory('tests')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) =>
              !f.path.contains('/output/') &&
              !f.path.contains('node_modules') &&
              RegExp(r'\.(js|json|sh|md)$').hasMatch(f.path));
      for (final f in files) {
        expect(f.readAsStringSync(),
            isNot(matches(RegExp('zkProof|ZK proof', caseSensitive: false))),
            reason: f.path);
      }
      final room = _read('tests/e2e/dual-browser/helpers/room.js');
      expect(room, contains('Waiting for the room to open...'));
      expect(room, contains('TIMEOUTS.longWait'));
    });

    test('AC20 init.sh makes none of the claims', () {
      final lines = File('init.sh').readAsLinesSync();
      final found = [
        for (var i = 0; i < lines.length; i++)
          for (final p in _matches(lines[i])) 'init.sh:${i + 1}: $p',
      ];
      expect(found, isEmpty, reason: found.join('\n'));
      final text = lines.join('\n');
      expect(text, contains('Ephemeral Peer-to-Peer Group Chat'));
      expect(text, contains(_description));
      expect(text,
          isNot(matches(RegExp('cryptography|libp2p', caseSensitive: false))));
    });

    test('AC21 metadata is valid JSON with the description', () {
      for (final path in ['package.json', 'web/manifest.json']) {
        final json = jsonDecode(_read(path)) as Map<String, dynamic>;
        expect(json['description'], _description, reason: path);
      }
      expect(_read('pubspec.yaml'), contains(_description));
      expect(_read('web/index.html'), contains(_description));
    });
  });
}

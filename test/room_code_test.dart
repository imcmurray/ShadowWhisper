import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadow_whisper/core/routing/app_router.dart';
import 'package:shadow_whisper/features/room/domain/room_code.dart';
import 'package:shadow_whisper/features/room/presentation/join_room_screen.dart';

import 'support/room_code_screens.dart';

class _RecordingRandom implements Random {
  _RecordingRandom(this.values);

  final List<int> values;
  final List<int> maxes = [];

  @override
  int nextInt(int max) {
    maxes.add(max);
    return values[maxes.length - 1];
  }

  @override
  bool nextBool() => throw StateError('nextBool called');

  @override
  double nextDouble() => throw StateError('nextDouble called');
}

Offset _coordinate(String name) {
  final js = File('tests/e2e/dual-browser/config/coordinates.js')
      .readAsStringSync();
  final createRoomBlock =
      RegExp(r'createRoom:\s*\{(.*?)\n  \},', dotAll: true).firstMatch(js)![1]!;
  final m = RegExp('$name:\\s*\\{\\s*x:\\s*(\\d+),\\s*y:\\s*(\\d+)')
      .firstMatch(createRoomBlock)!;
  return Offset(double.parse(m[1]!), double.parse(m[2]!));
}

void main() {
  setUpAll(() => loadFonts(monospace: true));

  group('generateRoomCode', () {
    test('AC1 a code is the prefix and 12 characters from a-z0-9', () {
      expect(roomCodePrefix, 'shadow-');
      expect(roomCodeAlphabet, 'abcdefghijklmnopqrstuvwxyz0123456789');
      expect(roomCodeRandomLength, 12);
      for (var i = 0; i < 1000; i++) {
        final code = generateRoomCode();
        expect(code, matches(codeFormat));
        expect(code.length, 19);
      }
    });

    test('AC2 10000 codes are all different', () {
      final codes = {for (var i = 0; i < 10000; i++) generateRoomCode()};
      expect(codes, hasLength(10000));
    });

    test('AC3 each character is one nextInt(36) draw, in order', () {
      const values = [0, 35, 1, 34, 25, 26, 7, 7, 13, 30, 35, 0];
      final random = _RecordingRandom(values);
      final code = generateRoomCode(random: random);
      expect(random.maxes, List.filled(12, 36));
      expect(code,
          'shadow-${values.map((v) => roomCodeAlphabet[v]).join()}');
      expect(code[7], 'a');
      expect(code[8], '9');
    });

    test('AC4 a code is determined only by its random source', () async {
      final first = generateRoomCode(random: Random(1));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(generateRoomCode(random: Random(1)), first);
      expect(generateRoomCode(random: Random(2)), isNot(first));
    });

    test('AC5 every character appears at every position', () {
      final seen = List.generate(12, (_) => <String>{});
      for (var i = 0; i < 10000; i++) {
        final code = generateRoomCode();
        for (var p = 0; p < 12; p++) {
          seen[p].add(code[7 + p]);
        }
      }
      for (var p = 0; p < 12; p++) {
        expect(seen[p], roomCodeAlphabet.split('').toSet(),
            reason: 'position $p');
      }
    });

    test('an error from the random source reaches the caller', () {
      expect(() => generateRoomCode(random: _ThrowingRandom()),
          throwsUnsupportedError);
    });
  });

  group('isJoinableRoomCode', () {
    test('AC6 accepts codes with the prefix and at least 10 characters', () {
      expect(minJoinableRoomCodeLength, 10);
      for (final code in [
        generateRoomCode(),
        'shadow-abc123',
        'shadow-abc',
        'shadow-abcdefghijklmnopqrstuvwxyz',
        'shadow-a_b!c',
      ]) {
        expect(isJoinableRoomCode(code), isTrue, reason: code);
      }
    });

    test('AC6 rejects other forms', () {
      for (final code in [
        '',
        'badcode',
        'shadow-',
        'shadow-ab',
        'shade-abcdefgh',
      ]) {
        expect(isJoinableRoomCode(code), isFalse, reason: '"$code"');
      }
    });
  });

  group('screens', () {
    for (final size in [desktop, phone]) {
      final at = sizeName(size);

      testWidgets('AC7 the empty focused join field shows the hint at $at',
          (tester) async {
        expect(roomCodeHint, 'shadow-xxxxxxxxxxxx');
        expect(roomCodeHint.length, generateRoomCode().length);
        expect(roomCodeHint, startsWith(roomCodePrefix));
        viewport(tester, size);
        await tester.pumpWidget(app(const JoinRoomScreen()));
        await tester.tap(find.byType(TextFormField));
        await tester.pumpAndSettle();
        final hint = find.text(roomCodeHint);
        expect(hint, findsOneWidget);
        expectOneWholeLine(tester, hint, roomCodeHint);
        expectInside(tester.getRect(hint),
            tester.getRect(find.byType(TextFormField)), 'hint outside field');
        expect(tester.takeException(), isNull);
      });

      testWidgets('AC8 the created code is whole on one line at $at',
          (tester) async {
        viewport(tester, size);
        final code = await createRoom(tester);
        expect(code, matches(codeFormat));
        await expectCodeLayout(tester, size, code);
      });

      testWidgets('AC9 both buttons are reachable with one-line labels at $at',
          (tester) async {
        viewport(tester, size);
        mockClipboard(tester);
        await createRoom(tester);
        await expectButtonLayout(tester, size, 'Copy Code');
        await expectButtonLayout(tester, size, 'Enter Room');
        await tester.ensureVisible(button('Copy Code'));
        await tester.tap(button('Copy Code'));
        await tester.pump();
        await expectButtonLayout(tester, size, 'Copied!');
        await tester.pump(const Duration(seconds: 3));
      });

      testWidgets('AC10 copy and enter use the displayed code at $at',
          (tester) async {
        viewport(tester, size);
        final clipboard = mockClipboard(tester);
        final routes = <RouteSettings>[];
        final code = await createRoom(tester, routes: routes);

        await tester.ensureVisible(button('Copy Code'));
        await tester.tap(button('Copy Code'));
        await tester.pump();
        expect(clipboard, [code]);
        expect(find.text('Copied!'), findsOneWidget);
        expect(find.text(code), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        expect(find.text('Copy Code'), findsOneWidget);
        expect(find.text(code), findsOneWidget);

        await tester.ensureVisible(button('Enter Room'));
        await tester.tap(button('Enter Room'));
        await tester.pumpAndSettle();
        expect(routes.map((r) => r.name), [AppRouter.chat]);
        final args = routes.single.arguments! as ChatScreenArgs;
        expect(args.roomCode, code);
        expect(args.roomName, 'My room');
        expect(args.isCreator, isTrue);
      });
    }

    testWidgets('AC10 two rooms get two different codes', (tester) async {
      viewport(tester, desktop);
      final first = await createRoom(tester, key: const ValueKey(1));
      final second = await createRoom(tester, key: const ValueKey(2));
      expect(second, matches(codeFormat));
      expect(second, isNot(first));
    });

    testWidgets('AC11 create screen buttons are under the e2e coordinates',
        (tester) async {
      viewport(tester, desktop);
      await createRoom(tester);
      for (final entry in {
        'copyCodeButton': 'Copy Code',
        'enterRoomButton': 'Enter Room',
      }.entries) {
        final rect = tester.getRect(button(entry.value));
        final point = _coordinate(entry.key);
        expect(rect.contains(point), isTrue,
            reason: '${entry.key} $point not in $rect');
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    for (final code in [
      'shadow-7x9k2mq4w8zt',
      'shadow-abc123',
    ]) {
      testWidgets('AC12 joining $code opens the chat route', (tester) async {
        viewport(tester, desktop);
        final routes = <RouteSettings>[];
        await tester.pumpWidget(app(const JoinRoomScreen(), routes: routes));
        await tester.enterText(find.byType(TextFormField), code);
        await tester.tap(button('Join Room'));
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(routes.map((r) => r.name), [AppRouter.chat]);
        expect((routes.single.arguments! as ChatScreenArgs).roomCode, code);
      });
    }
  });

  group('files', () {
    test('AC13 README limits has one bullet on how room codes are made', () {
      final readme = File('README.md').readAsStringSync();
      final start = readme.indexOf('### Limits');
      expect(start, isNonNegative);
      final end = readme.indexOf(RegExp(r'\n##'), start + 1);
      final limits =
          readme.substring(start, end < 0 ? readme.length : end);
      final bullets =
          limits.split('\n').where((l) => l.startsWith('- ')).toList();
      const sentence =
          'Room codes are generated at random, and anyone who has one can join.';
      expect(bullets, contains('- $sentence'));
      final others = bullets.where((b) => b != '- $sentence').where((b) =>
          RegExp(r'room codes? (are|is)\b|random|generat|anyone with the code',
                  caseSensitive: false)
              .hasMatch(b));
      expect(others, isEmpty);
    });

    test('README lists the room code test and examples use 12 characters', () {
      expect(File('README.md').readAsStringSync(),
          contains('`test/room_code_test.dart`'));
      expect(File('signaling/README.md').readAsStringSync(),
          contains('"roomCode": "shadow-7x9k2mq4w8zt"'));
    });

    test('AC14 the code format is spelled out only in room_code.dart', () {
      const home = 'lib/features/room/domain/room_code.dart';
      final literal = RegExp('[\'"]shadow-([\'"x\$])');
      final dart = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      final withPrefix = <String>[];
      final withAlphabet = <String>[];
      for (final file in dart) {
        final source = file.readAsStringSync();
        if (literal.hasMatch(source)) withPrefix.add(file.path);
        if (source.contains('abcdefghijklmnopqrstuvwxyz')) {
          withAlphabet.add(file.path);
        }
      }
      expect(withPrefix, [home]);
      expect(withAlphabet, [home]);
      for (final screen in ['create_room_screen', 'join_room_screen']) {
        expect(
            File('lib/features/room/presentation/$screen.dart')
                .readAsStringSync(),
            contains("import '../domain/room_code.dart';"));
      }
      final imports = File(home)
          .readAsLinesSync()
          .where((l) => l.startsWith('import '));
      expect(imports, ["import 'dart:math';"]);
    });
  });
}

class _ThrowingRandom implements Random {
  @override
  int nextInt(int max) => throw UnsupportedError('no source');

  @override
  bool nextBool() => throw UnsupportedError('no source');

  @override
  double nextDouble() => throw UnsupportedError('no source');
}

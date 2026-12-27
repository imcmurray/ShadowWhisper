// Shared helpers for the room code screen tests.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadow_whisper/core/theme/app_theme.dart';
import 'package:shadow_whisper/features/room/presentation/create_room_screen.dart';

const desktop = Size(1280, 720);
const phone = Size(375, 640);

final codeFormat = RegExp(r'^shadow-[a-z0-9]{12}$');

String sizeName(Size size) => '${size.width.toInt()}x${size.height.toInt()}';

void viewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// Loads the SDK's Roboto and icon fonts. With [monospace], Roboto is also
/// registered under the family name `monospace`; without it, that family
/// falls back to the wide test font.
Future<void> loadFonts({required bool monospace}) async {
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
  if (monospace) {
    final mono = FontLoader('monospace')
      ..addFont(bytes('Roboto-Regular.ttf'));
    await mono.load();
  }
}

Widget app(Widget home, {List<RouteSettings>? routes}) => ProviderScope(
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        home: home,
        onGenerateRoute: (settings) {
          routes?.add(settings);
          return MaterialPageRoute<void>(
            settings: settings,
            builder: (_) => Scaffold(body: Text('stub ${settings.name}')),
          );
        },
      ),
    );

/// Records every text written to the clipboard.
List<String> mockClipboard(WidgetTester tester) {
  final written = <String>[];
  tester.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      written.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, null));
  return written;
}

/// Submits the create form and returns the code text shown.
Future<String> createRoom(
  WidgetTester tester, {
  List<RouteSettings>? routes,
  Key? key,
}) async {
  await tester.pumpWidget(KeyedSubtree(
    key: key,
    child: app(const CreateRoomScreen(), routes: routes),
  ));
  await tester.enterText(find.byType(TextFormField), 'My room');
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pumpAndSettle();
  final code = find.textContaining(RegExp('^shadow-'));
  expect(code, findsOneWidget);
  return tester.widget<Text>(code).data!;
}

RenderParagraph paragraphOf(WidgetTester tester, Finder text) =>
    tester.renderObject<RenderParagraph>(
        find.descendant(of: text, matching: find.byType(RichText)).first);

void expectOneWholeLine(WidgetTester tester, Finder text, String value) {
  final paragraph = paragraphOf(tester, text);
  expect(paragraph.didExceedMaxLines, isFalse, reason: '"$value" truncated');
  final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: value.length));
  expect(boxes, isNotEmpty);
  expect(boxes.map((b) => b.top.round()).toSet(), hasLength(1),
      reason: '"$value" is on more than one line');
  expect(
      paragraph.getMaxIntrinsicWidth(double.infinity),
      lessThanOrEqualTo(paragraph.size.width + 0.5),
      reason: '"$value" is wider than its paragraph');
}

void expectInside(Rect inner, Rect outer, String what) {
  expect(inner.left, greaterThanOrEqualTo(outer.left - 0.5), reason: what);
  expect(inner.right, lessThanOrEqualTo(outer.right + 0.5), reason: what);
  expect(inner.top, greaterThanOrEqualTo(outer.top - 0.5), reason: what);
  expect(inner.bottom, lessThanOrEqualTo(outer.bottom + 0.5), reason: what);
}

/// The code is whole, on one line, inside its box and inside the screen.
Future<void> expectCodeLayout(
    WidgetTester tester, Size size, String code) async {
  expect(tester.takeException(), isNull);
  final text = find.text(code);
  await tester.ensureVisible(text);
  await tester.pumpAndSettle();
  expectOneWholeLine(tester, text, code);
  final rect = tester.getRect(
      find.descendant(of: text, matching: find.byType(RichText)).first);
  final box = tester.getRect(
      find.ancestor(of: text, matching: find.byType(Container)).first);
  // The box has a 2 px border.
  expectInside(rect, box.deflate(2), 'code $rect outside its box $box');
  expectInside(rect, Offset.zero & size, 'code $rect off screen');
}

Finder button(String label) => find.ancestor(
      of: find.text(label),
      matching: find.bySubtype<ButtonStyleButton>(),
    );

/// The button can be scrolled fully on screen and its label is on one line.
Future<void> expectButtonLayout(
    WidgetTester tester, Size size, String label) async {
  expect(button(label), findsOneWidget);
  await tester.ensureVisible(button(label));
  await tester.pumpAndSettle();
  expectInside(tester.getRect(button(label)), Offset.zero & size,
      '"$label" button off screen');
  expectOneWholeLine(tester, find.text(label), label);
  expect(tester.takeException(), isNull);
}

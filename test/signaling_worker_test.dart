import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // Runs the Node tests of the signaling worker as part of `flutter test`.
  // Fails, rather than skips, if `node` is not installed.
  test('signaling worker tests pass', () async {
    final result =
        await Process.run('node', ['--test', 'signaling/worker.test.js']);

    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  }, timeout: const Timeout(Duration(minutes: 2)));
}

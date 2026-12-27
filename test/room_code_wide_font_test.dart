// Layout of the create screen when `monospace` falls back to the wide test
// font. This is a separate file because loaded fonts apply to a whole file.
import 'package:flutter_test/flutter_test.dart';

import 'support/room_code_screens.dart';

void main() {
  setUpAll(() => loadFonts(monospace: false));

  for (final size in [desktop, phone]) {
    final at = sizeName(size);

    testWidgets('AC8/AC9 code and buttons fit with a wide font at $at',
        (tester) async {
      viewport(tester, size);
      final code = await createRoom(tester);
      await expectCodeLayout(tester, size, code);
      await expectButtonLayout(tester, size, 'Copy Code');
      await expectButtonLayout(tester, size, 'Enter Room');
    });
  }
}

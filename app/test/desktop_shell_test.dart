import 'package:clip_sync/desktop_shell_io.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('shouldHideOnBlur', () {
    final shown = DateTime(2026, 12, 7, 19, 50);

    test('hides on blur well after showing', () {
      expect(
        shouldHideOnBlur(
          now: shown.add(const Duration(seconds: 5)),
          shownAt: shown,
          suspended: false,
        ),
        isTrue,
      );
    });

    test('grace period: blur right after showing does not hide', () {
      expect(
        shouldHideOnBlur(
          now: shown.add(const Duration(milliseconds: 100)),
          shownAt: shown,
          suspended: false,
        ),
        isFalse,
      );
    });

    test('suspended (QR pairing page) never hides', () {
      expect(
        shouldHideOnBlur(
          now: shown.add(const Duration(minutes: 1)),
          shownAt: shown,
          suspended: true,
        ),
        isFalse,
      );
    });

    test('never shown yet still hides on blur', () {
      expect(
        shouldHideOnBlur(now: shown, shownAt: null, suspended: false),
        isTrue,
      );
    });
  });
}

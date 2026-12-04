import 'package:clip_sync/puppy_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('formatClipTs', () {
    test('today shows 今天 HH:mm', () {
      final now = DateTime.now();
      final ts = DateTime(now.year, now.month, now.day, 20, 1)
          .toIso8601String();
      expect(formatClipTs(ts), '今天 20:01');
    });

    test('yesterday shows 昨天 HH:mm', () {
      final y = DateTime.now().subtract(const Duration(days: 1));
      final ts = DateTime(y.year, y.month, y.day, 9, 5).toIso8601String();
      expect(formatClipTs(ts), '昨天 09:05');
    });

    test('older dates show MM-dd HH:mm', () {
      expect(formatClipTs('2026-11-02T08:30:00'), '11-02 08:30');
    });

    test('unparseable input passes through, empty stays empty', () {
      expect(formatClipTs('not-a-date'), 'not-a-date');
      expect(formatClipTs(''), '');
    });
  });

  group('formatLastSync', () {
    test('null is empty, just now is 刚才同步', () {
      expect(formatLastSync(null), '');
      expect(formatLastSync(DateTime.now()), '刚才同步');
    });

    test('minutes ago', () {
      final at = DateTime.now().subtract(const Duration(minutes: 5));
      expect(formatLastSync(at), '5 分钟前同步');
    });
  });

  group('dayGroupTitle', () {
    test('today / yesterday / month-day', () {
      final now = DateTime.now();
      expect(dayGroupTitle(now), '今天');
      expect(
        dayGroupTitle(now.subtract(const Duration(days: 1))),
        '昨天',
      );
      expect(dayGroupTitle(DateTime(2026, 12, 2)), '12月2日');
    });
  });

  group('friendlyDeviceName', () {
    test('platform codes map to friendly names', () {
      expect(friendlyDeviceName('mac'), 'Mac');
      expect(friendlyDeviceName('windows'), 'Windows 电脑');
      expect(friendlyDeviceName('android'), '安卓手机');
      expect(friendlyDeviceName('iphone'), 'iPhone');
      expect(friendlyDeviceName(''), '这台设备');
    });

    test('user-chosen names pass through untouched', () {
      expect(friendlyDeviceName('家里的 Mac'), '家里的 Mac');
      expect(friendlyDeviceName('Jackson 的手机'), 'Jackson 的手机');
    });

    test('displayDeviceName says 本机 for the local device', () {
      expect(displayDeviceName('安卓手机', '安卓手机'), '本机');
      expect(displayDeviceName('Mac', '安卓手机'), 'Mac');
      expect(displayDeviceName('android', '安卓手机'), '安卓手机');
    });
  });

  group('pawPrintsForKid', () {
    test('deterministic and in range', () {
      const kid = '630dcd2966c43366';
      final first = pawPrintsForKid(kid);
      final second = pawPrintsForKid(kid);
      expect(first, second);
      expect(first.length, 4);
      expect(first.every((p) => p >= 0 && p < 4), isTrue);
    });

    test('empty kid gives the default pattern', () {
      expect(pawPrintsForKid(''), [0, 1, 2, 3]);
    });
  });

  test('puppyTheme uses the brand colors', () {
    final theme = puppyTheme();
    expect(theme.scaffoldBackgroundColor, PuppyColors.cream);
    // The primary button is the brand teal (fromSeed tones the
    // colorScheme primary, so assert the button style, not the seed).
    final bg = theme.filledButtonTheme.style?.backgroundColor
        ?.resolve(<WidgetState>{});
    expect(bg, PuppyColors.teal);
  });
}

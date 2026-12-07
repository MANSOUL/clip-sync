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

  group('AnimatedPuppy', () {
    for (final mood in PuppyMood.values) {
      testWidgets('$mood pumps and animates without exceptions',
          (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: AnimatedPuppy(mood: mood, height: 120)),
          ),
        );
        // Advance through a full ambient cycle in steps; infinite
        // animation means pumpAndSettle would hang, so pump manually.
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(tester.takeException(), isNull);
        expect(find.byType(Image), findsOneWidget);
      });
    }

    testWidgets('dozing shows floating zzz', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AnimatedPuppy(mood: PuppyMood.dozing, height: 120),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.text('z'), findsWidgets);
    });

    testWidgets('celebrate increment plays a hop', (tester) async {
      Widget app(int celebrate) => MaterialApp(
            home: Scaffold(
              body: AnimatedPuppy(
                mood: PuppyMood.happy,
                height: 120,
                celebrate: celebrate,
              ),
            ),
          );
      await tester.pumpWidget(app(0));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(app(1));
      await tester.pump(const Duration(milliseconds: 360));
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });

    testWidgets('ground shadow shrinks and fades as lift grows',
        (tester) async {
      Future<Size> shadowSize(double lift) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: PuppyGroundShadow(
                  stageWidth: 200,
                  height: 140,
                  lift: lift,
                ),
              ),
            ),
          ),
        );
        return tester.getSize(
          find.byKey(const ValueKey('puppy-ground-shadow')),
        );
      }

      final grounded = await shadowSize(0);
      final airborne = await shadowSize(140 * 0.16);
      // Default sitting shadow spans 52% of the stage and 12.5% of
      // puppy height; it must read as a ground shadow, not a speck.
      expect(grounded.width, closeTo(104, 0.01));
      expect(grounded.height, closeTo(17.5, 0.01));
      expect(airborne.width, closeTo(grounded.width * 0.62, 0.01));
      expect(airborne.height, lessThan(grounded.height));
    });

    testWidgets('shadow stays grounded while the puppy hops',
        (tester) async {
      Widget app(int celebrate) => MaterialApp(
            home: Scaffold(
              body: Center(
                child: AnimatedPuppy(
                  mood: PuppyMood.happy,
                  height: 140,
                  celebrate: celebrate,
                ),
              ),
            ),
          );
      await tester.pumpWidget(app(0));
      await tester.pump(const Duration(milliseconds: 100));
      final grounded = tester.getSize(
        find.byKey(const ValueKey('puppy-ground-shadow')),
      );
      final groundedY = tester
          .getTopLeft(find.byKey(const ValueKey('puppy-ground-shadow')))
          .dy;
      // Trigger the celebrate hop and sample mid-air (~half of 720ms).
      await tester.pumpWidget(app(1));
      await tester.pump(const Duration(milliseconds: 360));
      final airborne = tester.getSize(
        find.byKey(const ValueKey('puppy-ground-shadow')),
      );
      final airborneY = tester
          .getTopLeft(find.byKey(const ValueKey('puppy-ground-shadow')))
          .dy;
      expect(airborne.width, lessThan(grounded.width));
      // Shadow is anchored to the ground line: it must not jump up
      // with the puppy (only its size changes, so top moves down).
      expect(airborneY, greaterThanOrEqualTo(groundedY));
    });

    testWidgets('wax seal badge is a paw motif, not a puppy',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: WaxSealBadge())),
      );
      expect(find.byIcon(Icons.pets), findsOneWidget);
      expect(find.byType(Image), findsNothing);
    });

    testWidgets('mood switch crossfades to the new pose', (tester) async {
      Widget app(PuppyMood mood) => MaterialApp(
            home: Scaffold(body: AnimatedPuppy(mood: mood, height: 120)),
          );
      await tester.pumpWidget(app(PuppyMood.dozing));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(app(PuppyMood.running));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    });
  });

  group('letter components', () {
    testWidgets('LetterCard shows stamp and content', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LetterCard(
              stamp: StampBadge(isImage: false),
              child: Text('一封信'),
            ),
          ),
        ),
      );
      expect(find.text('一封信'), findsOneWidget);
      expect(find.text('文字'), findsOneWidget);
      expect(find.byType(AirmailStripe), findsOneWidget);
    });

    testWidgets('image stamp says 图片', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: StampBadge(isImage: true)),
        ),
      );
      expect(find.text('图片'), findsOneWidget);
    });

    testWidgets('LetterDropIn settles to full opacity', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LetterDropIn(child: Text('新信'))),
        ),
      );
      await tester.pump(const Duration(milliseconds: 700));
      final opacity = tester.widget<Opacity>(find.byType(Opacity).first);
      expect(opacity.opacity, 1);
    });
  });

  group('narrow width layout', () {
    testWidgets('animated puppy fits a 320px stage in every mood',
        (tester) async {
      for (final mood in PuppyMood.values) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 320,
                  child: AnimatedPuppy(mood: mood, height: 140),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 700));
        expect(tester.takeException(), isNull, reason: '$mood overflowed');
      }
    });

    testWidgets('letter card with stamp fits 320px', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 320,
                child: LetterCard(
                  stamp: StampBadge(isImage: true, size: 38),
                  child: Text('一封从安卓手机寄来的信，内容有点长需要换行显示看看'),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
    });
  });
}

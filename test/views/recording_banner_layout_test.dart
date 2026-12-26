import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_notes/views/screens/note_editor_screen.dart';

void main() {
  Future<void> pumpBannerAtSize(
    WidgetTester tester, {
    required Size size,
    required String statusText,
    required VoidCallback onStop,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    // Deliberately render outside a Scaffold/Material to mirror the real
    // Stack overlay context in NoteEditorScreen.build().
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Theme(
          data: ThemeData.light(useMaterial3: true),
          child: Stack(
            children: [
              const SizedBox.expand(),
              Positioned(
                left: 16,
                right: 16,
                bottom: 140,
                child: SafeArea(
                  top: false,
                  child: RecordingStatusBanner(
                    statusText: statusText,
                    onStop: onStop,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  group('RecordingStatusBanner responsive layout (Phase 2C.3D)', () {
    testWidgets('narrow screen (320x640) fits without overflow and STOP is tappable',
        (tester) async {
      var stopped = false;
      await pumpBannerAtSize(
        tester,
        size: const Size(320, 640),
        statusText: 'Recording: 0:07',
        onStop: () => stopped = true,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('Recording: 0:07'), findsOneWidget);
      final stopBtn = find.text('STOP');
      expect(stopBtn, findsOneWidget);
      await tester.tap(stopBtn);
      expect(stopped, isTrue);
    });

    testWidgets('Pixel 10 logical width (412x924) and physical aspect fit cleanly',
        (tester) async {
      await pumpBannerAtSize(
        tester,
        size: const Size(412, 924),
        statusText: 'Recording: 12:34',
        onStop: () {},
      );

      expect(tester.takeException(), isNull);
      final bannerBox =
          tester.renderObject<RenderBox>(find.byType(RecordingStatusBanner));
      final stopBox = tester.renderObject<RenderBox>(find.text('STOP'));
      expect(bannerBox.size.width, lessThanOrEqualTo(412 - 32));
      final stopTopRight = stopBox.localToGlobal(stopBox.size.topRight(Offset.zero));
      expect(stopTopRight.dx, lessThanOrEqualTo(412));
    });

    testWidgets('wide screen (1080x2424) fits without overflow', (tester) async {
      await pumpBannerAtSize(
        tester,
        size: const Size(1080, 2424),
        statusText: 'Recording: 0:03',
        onStop: () {},
      );

      expect(tester.takeException(), isNull);
      expect(find.text('STOP'), findsOneWidget);
    });

    testWidgets('long status text truncates gracefully without overflow',
        (tester) async {
      var stopped = false;
      await pumpBannerAtSize(
        tester,
        size: const Size(320, 640),
        statusText: 'Recording voice memo with a very long status label: 99:59:59',
        onStop: () => stopped = true,
      );

      expect(tester.takeException(), isNull);
      final stopBtn = find.text('STOP');
      expect(stopBtn, findsOneWidget);
      await tester.tap(stopBtn);
      expect(stopped, isTrue);
    });
  });
}

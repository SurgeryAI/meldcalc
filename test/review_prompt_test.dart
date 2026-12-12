import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meldcalc/services/review_prompt_service.dart';
import 'package:meldcalc/widgets/review_prompt_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('ReviewPromptService', () {
    test('prompts on the 5th use and not before', () async {
      final service = ReviewPromptService();

      for (var i = 1; i <= 4; i++) {
        expect(await service.recordUse(), isFalse,
            reason: 'Should not prompt on use #$i');
      }

      expect(await service.recordUse(), isTrue,
          reason: 'Should prompt on the 5th use');
    });

    test('markCompleted prevents future prompts permanently', () async {
      final service = ReviewPromptService();

      for (var i = 0; i < 5; i++) {
        await service.recordUse();
      }
      await service.markCompleted();

      for (var i = 0; i < 10; i++) {
        expect(await service.recordUse(), isFalse);
      }
    });

    test('snooze defers prompt by 5 additional uses', () async {
      final service = ReviewPromptService();

      for (var i = 0; i < 5; i++) {
        await service.recordUse();
      }
      await service.snooze();

      // Uses 6..9 should not trigger
      for (var i = 6; i <= 9; i++) {
        expect(await service.recordUse(), isFalse,
            reason: 'Should stay snoozed on use #$i');
      }

      // Use 10 should trigger again
      expect(await service.recordUse(), isTrue,
          reason: 'Should prompt again on use #10');
    });

    test('background resume only counts after cooldown elapses', () async {
      var now = DateTime(2026, 12, 12, 10, 0);
      final service = ReviewPromptService(clock: () => now);

      // Initial launch = use 1
      expect(await service.recordUse(), isFalse);

      // Resume without prior pause does nothing
      expect(await service.recordResumedIfElapsed(), isFalse);

      // Short background (< 5 min) should not increment count
      service.recordPaused();
      now = now.add(const Duration(minutes: 4, seconds: 59));
      expect(await service.recordResumedIfElapsed(), isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt(ReviewPromptService.useCountKey), 1);

      // 4 resumes of >= 5 min bring count to 2, 3, 4, 5
      for (var expectedCount = 2; expectedCount <= 5; expectedCount++) {
        service.recordPaused();
        now = now.add(const Duration(minutes: 5));
        final shouldPrompt = await service.recordResumedIfElapsed();
        expect(shouldPrompt, expectedCount == 5);
        expect(prefs.getInt(ReviewPromptService.useCountKey), expectedCount);
      }
    });

    test('resolves iOS App Store write-review URL', () async {
      final launchedUris = <Uri>[];
      final service = ReviewPromptService(
        platformProvider: () => TargetPlatform.iOS,
        isWebProvider: () => false,
        urlLauncher: (uri) async {
          launchedUris.add(uri);
          return true;
        },
      );

      expect(service.storeDisplayName, 'the App Store');
      expect(await service.openStoreReview(), isTrue);
      expect(
        launchedUris,
        [
          Uri.parse(
            'https://apps.apple.com/app/id${ReviewPromptService.iosAppStoreId}?action=write-review',
          ),
        ],
      );
    });

    test('falls back from market:// to HTTPS Play Store URL on Android',
        () async {
      final attemptedUris = <Uri>[];
      final service = ReviewPromptService(
        platformProvider: () => TargetPlatform.android,
        isWebProvider: () => false,
        urlLauncher: (uri) async {
          attemptedUris.add(uri);
          return uri.scheme == 'https';
        },
      );

      expect(service.storeDisplayName, 'Google Play');
      expect(await service.openStoreReview(), isTrue);
      expect(attemptedUris, [
        Uri.parse('market://details?id=${ReviewPromptService.androidPackageId}'),
        Uri.parse(
            'https://play.google.com/store/apps/details?id=${ReviewPromptService.androidPackageId}'),
      ]);
    });

    test('openStoreReview returns false cleanly when launcher throws', () async {
      final service = ReviewPromptService(
        platformProvider: () => TargetPlatform.iOS,
        isWebProvider: () => false,
        urlLauncher: (_) async => throw Exception('Platform error'),
      );

      expect(await service.openStoreReview(), isFalse);
    });
  });

  group('showReviewPromptFlow widget tests', () {
    Widget buildHarness(ReviewPromptService service) {
      return MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () =>
                    showReviewPromptFlow(context, service: service),
                child: const Text('Trigger Prompt'),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('Yes -> Leave a Review opens App Store and marks completed',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(
          {ReviewPromptService.useCountKey: 5});

      final launched = <Uri>[];
      final service = ReviewPromptService(
        platformProvider: () => TargetPlatform.iOS,
        isWebProvider: () => false,
        urlLauncher: (uri) async {
          launched.add(uri);
          return true;
        },
      );

      await tester.pumpWidget(buildHarness(service));
      await tester.tap(find.text('Trigger Prompt'));
      await tester.pumpAndSettle();

      // Step 1: Satisfaction question
      expect(find.text('Enjoying MELD 3.0 Calculator?'), findsOneWidget);
      await tester.tap(find.text('Yes, I Like It!'));
      await tester.pumpAndSettle();

      // Step 2: Store review facilitation
      expect(find.text('Leave a Review?'), findsOneWidget);
      expect(find.textContaining('the App Store'), findsOneWidget);
      await tester.tap(find.text('Leave a Review'));
      await tester.pumpAndSettle();

      expect(launched.length, 1);
      expect(launched.single.toString(), contains('action=write-review'));
      expect(await service.recordUse(), isFalse);
    });

    testWidgets('Yes -> Leave a Review shows Google Play on Android',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(
          {ReviewPromptService.useCountKey: 5});

      final launched = <Uri>[];
      final service = ReviewPromptService(
        platformProvider: () => TargetPlatform.android,
        isWebProvider: () => false,
        urlLauncher: (uri) async {
          launched.add(uri);
          return true;
        },
      );

      await tester.pumpWidget(buildHarness(service));
      await tester.tap(find.text('Trigger Prompt'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Yes, I Like It!'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Google Play'), findsOneWidget);
      await tester.tap(find.text('Leave a Review'));
      await tester.pumpAndSettle();

      expect(
        launched,
        [
          Uri.parse(
              'market://details?id=${ReviewPromptService.androidPackageId}')
        ],
      );
    });

    testWidgets('Yes -> No Thanks marks completed without opening store',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(
          {ReviewPromptService.useCountKey: 5});

      var launchCount = 0;
      final service = ReviewPromptService(
        platformProvider: () => TargetPlatform.iOS,
        isWebProvider: () => false,
        urlLauncher: (_) async {
          launchCount++;
          return true;
        },
      );

      await tester.pumpWidget(buildHarness(service));
      await tester.tap(find.text('Trigger Prompt'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Yes, I Like It!'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('No Thanks'));
      await tester.pumpAndSettle();

      expect(launchCount, 0);
      expect(await service.recordUse(), isFalse);
    });

    testWidgets('Not Really marks completed and shows thank-you feedback',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(
          {ReviewPromptService.useCountKey: 5});

      var launchCount = 0;
      final service = ReviewPromptService(
        urlLauncher: (_) async {
          launchCount++;
          return true;
        },
      );

      await tester.pumpWidget(buildHarness(service));
      await tester.tap(find.text('Trigger Prompt'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Not Really'));
      await tester.pumpAndSettle();

      expect(find.text('Leave a Review?'), findsNothing);
      expect(find.text('Thanks for your feedback!'), findsOneWidget);
      expect(launchCount, 0);
      expect(await service.recordUse(), isFalse);
    });

    testWidgets('Later snoozes prompt until 5 more uses',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(
          {ReviewPromptService.useCountKey: 5});

      final service = ReviewPromptService();

      await tester.pumpWidget(buildHarness(service));
      await tester.tap(find.text('Trigger Prompt'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();

      expect(find.text('Leave a Review?'), findsNothing);

      // Uses 6..9 stay snoozed; use 10 re-triggers
      for (var i = 6; i <= 9; i++) {
        expect(await service.recordUse(), isFalse);
      }
      expect(await service.recordUse(), isTrue);
    });

    testWidgets('Shows graceful message when store fails to open',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(
          {ReviewPromptService.useCountKey: 5});

      final service = ReviewPromptService(
        platformProvider: () => TargetPlatform.iOS,
        isWebProvider: () => false,
        urlLauncher: (_) async => false,
      );

      await tester.pumpWidget(buildHarness(service));
      await tester.tap(find.text('Trigger Prompt'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Yes, I Like It!'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Leave a Review'));
      await tester.pumpAndSettle();

      expect(find.text('Unable to open the App Store right now.'),
          findsOneWidget);
    });
  });
}

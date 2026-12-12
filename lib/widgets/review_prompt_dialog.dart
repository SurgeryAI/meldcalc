import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:meldcalc/services/review_prompt_service.dart';

enum _SatisfactionChoice { like, dislike, later }

/// Runs the two-step satisfaction and App Store review prompt flow:
/// 1. Asks whether the user is enjoying the app.
/// 2. If they are, facilitates leaving a review on the App Store / Google Play.
Future<void> showReviewPromptFlow(
  BuildContext context, {
  required ReviewPromptService service,
}) async {
  if (!context.mounted) return;

  final choice = await showDialog<_SatisfactionChoice>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(CupertinoIcons.heart_fill,
                color: Color(0xFF007AFF), size: 22),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Enjoying MELD 3.0 Calculator?',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: Text(
          'You\'ve used MELD 3.0 Calculator a few times now. Are you finding it helpful?',
          style: TextStyle(fontSize: 14, color: cs.onSurface, height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.of(ctx).pop(_SatisfactionChoice.dislike),
            child: const Text('Not Really'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(_SatisfactionChoice.later),
            child: const Text('Later'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(_SatisfactionChoice.like),
            child: const Text('Yes, I Like It!'),
          ),
        ],
      );
    },
  );

  if (choice == null || choice == _SatisfactionChoice.later) {
    await service.snooze();
    return;
  }

  if (choice == _SatisfactionChoice.dislike) {
    await service.markCompleted();
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: const Text('Thanks for your feedback!'),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
    return;
  }

  // User likes the app — offer to leave a review on the store.
  if (!context.mounted) return;
  final storeName = service.storeDisplayName;
  final wantsToReview = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Icon(CupertinoIcons.star_fill,
                color: Colors.amber.shade600, size: 24),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'Leave a Review?',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: Text(
          'We\'re glad you find it helpful! Would you mind taking a moment to '
          'leave a review on $storeName? It helps others discover the app.',
          style: TextStyle(fontSize: 14, color: cs.onSurface, height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('No Thanks'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(CupertinoIcons.star_fill, size: 15),
            label: const Text('Leave a Review'),
          ),
        ],
      );
    },
  );

  await service.markCompleted();

  if (wantsToReview == true) {
    final launched = await service.openStoreReview();
    if (!launched && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('Unable to open $storeName right now.'),
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      );
    }
  }
}

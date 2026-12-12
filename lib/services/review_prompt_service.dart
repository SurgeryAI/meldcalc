import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Launches an external store URL and returns whether the launch succeeded.
typedef StoreUrlLauncher = Future<bool> Function(Uri uri);

/// Tracks app usage sessions and coordinates the "Do you like this app?"
/// review prompt flow after [promptThreshold] uses.
class ReviewPromptService {
  static const String useCountKey = 'app_use_count';
  static const String completedKey = 'review_prompt_completed';
  static const String nextPromptAtKey = 'review_prompt_next_at';

  /// Default number of uses before asking whether the user likes the app.
  static const int defaultPromptThreshold = 5;

  /// Number of additional uses to wait when the user taps "Later".
  static const int defaultSnoozeUses = 5;

  /// Minimum time spent in background before a resume counts as a new use.
  static const Duration defaultResumeCooldown = Duration(minutes: 5);

  /// Apple App Store ID for MELD Calculator (`com.bookmarc.meldcalculator`).
  static const String iosAppStoreId = '445754652';

  /// Google Play application ID (`com.transplanttools.meldcalc`).
  static const String androidPackageId = 'com.transplanttools.meldcalc';

  final int promptThreshold;
  final int snoozeUses;
  final Duration resumeCooldown;
  final DateTime Function() _clock;
  final TargetPlatform Function() _platformProvider;
  final bool Function() _isWebProvider;
  final StoreUrlLauncher? _urlLauncher;

  DateTime? _pausedAt;

  ReviewPromptService({
    this.promptThreshold = defaultPromptThreshold,
    this.snoozeUses = defaultSnoozeUses,
    this.resumeCooldown = defaultResumeCooldown,
    DateTime Function()? clock,
    TargetPlatform Function()? platformProvider,
    bool Function()? isWebProvider,
    StoreUrlLauncher? urlLauncher,
  })  : _clock = clock ?? DateTime.now,
        _platformProvider = platformProvider ?? (() => defaultTargetPlatform),
        _isWebProvider = isWebProvider ?? (() => kIsWeb),
        _urlLauncher = urlLauncher;

  /// Human-readable store name for the current platform.
  String get storeDisplayName {
    if (!_isWebProvider() && _platformProvider() == TargetPlatform.android) {
      return 'Google Play';
    }
    return 'the App Store';
  }

  /// Primary and fallback URIs for leaving a review on the current platform's store.
  List<Uri> get reviewStoreUris {
    if (!_isWebProvider() && _platformProvider() == TargetPlatform.android) {
      return [
        Uri.parse('market://details?id=$androidPackageId'),
        Uri.parse(
            'https://play.google.com/store/apps/details?id=$androidPackageId'),
      ];
    }
    return [
      Uri.parse(
          'https://apps.apple.com/app/id$iosAppStoreId?action=write-review'),
    ];
  }

  /// Records a single app use and returns `true` if the review prompt should
  /// now be presented.
  Future<bool> recordUse() async {
    final prefs = await SharedPreferences.getInstance();
    final newCount = (prefs.getInt(useCountKey) ?? 0) + 1;
    await prefs.setInt(useCountKey, newCount);

    final completed = prefs.getBool(completedKey) ?? false;
    if (completed) return false;

    final nextPromptAt = prefs.getInt(nextPromptAtKey) ?? promptThreshold;
    return newCount >= nextPromptAt;
  }

  /// Call when the app enters the background (`AppLifecycleState.paused`).
  void recordPaused() {
    _pausedAt = _clock();
  }

  /// Call when the app returns to the foreground (`AppLifecycleState.resumed`).
  ///
  /// Counts as a new app use only if the app was backgrounded for at least
  /// [resumeCooldown]. Returns `true` if the review prompt should now be shown.
  Future<bool> recordResumedIfElapsed() async {
    final pausedAt = _pausedAt;
    _pausedAt = null;
    if (pausedAt == null) return false;

    final elapsed = _clock().difference(pausedAt);
    if (elapsed < resumeCooldown) return false;

    return recordUse();
  }

  /// Permanently marks the review prompt flow as finished so the user is not
  /// prompted again (used for "Not Really", "No Thanks", and "Leave a Review").
  Future<void> markCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(completedKey, true);
  }

  /// Snoozes the prompt so it will appear again after [snoozeUses] more uses.
  Future<void> snooze() async {
    final prefs = await SharedPreferences.getInstance();
    final currentCount = prefs.getInt(useCountKey) ?? 0;
    await prefs.setInt(nextPromptAtKey, currentCount + snoozeUses);
  }

  /// Opens the platform's App Store / Google Play review page, trying any
  /// fallback URI if the primary URI fails. Returns `true` if a store URL was
  /// successfully launched.
  Future<bool> openStoreReview() async {
    final launcher = _urlLauncher;
    if (launcher == null) return false;

    for (final uri in reviewStoreUris) {
      try {
        final launched = await launcher(uri);
        if (launched) return true;
      } catch (_) {
        // Try next fallback URI if available.
      }
    }
    return false;
  }
}

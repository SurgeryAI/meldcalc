import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:upgrader/upgrader.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:http/http.dart' as http;
import 'package:meldcalc/models/meld_calculator.dart';
import 'package:meldcalc/services/mmat_data_service.dart';
import 'package:meldcalc/services/review_prompt_service.dart';
import 'package:meldcalc/views/mmat_heatmap_view.dart';
import 'package:meldcalc/widgets/review_prompt_dialog.dart';
import 'dart:async';
import 'dart:convert';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
  ]);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarBrightness: Brightness.light,
  ));
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  final Upgrader? upgrader;
  final ReviewPromptService? reviewPromptService;
  const MyApp({super.key, this.upgrader, this.reviewPromptService});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  late final Upgrader _upgrader;

  @override
  void initState() {
    super.initState();
    _upgrader = widget.upgrader ??
        Upgrader(
          durationUntilAlertAgain: const Duration(days: 1),
          countryCode: 'US',
          debugLogging: kDebugMode,
        );
  }

  static const _seedColor = Color(0xFF007AFF);

  ThemeData _buildTheme(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    return ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: _seedColor,
        brightness: brightness,
        surface: isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        color: isDark ? const Color(0xFF2C2C2E) : Colors.white,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? const Color(0xFF3A3A3C) : const Color(0xFFF2F2F7),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        labelStyle: const TextStyle(fontSize: 14),
        hintStyle: const TextStyle(fontSize: 14),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'MELD Calc',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: _buildTheme(Brightness.light),
      darkTheme: _buildTheme(Brightness.dark),
      home: UpgradeAlert(
        dialogStyle: UpgradeDialogStyle.cupertino,
        upgrader: _upgrader,
        barrierDismissible: true,
        showLater: true,
        showIgnore: true,
        child: MyHomePage(
          title: 'MELD 3.0 Calculator',
          reviewPromptService: widget.reviewPromptService,
        ),
      ),
    );
  }
}

class MyHomePage extends StatefulWidget {
  const MyHomePage({
    super.key,
    required this.title,
    this.reviewPromptService,
  });
  final String title;
  final ReviewPromptService? reviewPromptService;

  @override
  _MyHomePageState createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> with WidgetsBindingObserver {
  Timer? inactivityTimer;
  late final ReviewPromptService _reviewPromptService;
  bool _reviewPromptVisible = false;

  /// Installed app version (CFBundleShortVersionString / versionName), read at
  /// runtime so the UI never drifts from pubspec.yaml. Empty until loaded.
  String _appVersion = '';

  // Results calculated via MeldCalculator model
  MeldResult _result = const MeldResult(
    meld: 0,
    nameld: 0,
    meld3: 0,
    meldDouble: 0,
    meld3Double: 0,
    survival30: 0,
    survival60: 0,
    survival90: 0,
  );

  int get meld => _result.meld;
  int get nameld => _result.nameld;
  int get meld3 => _result.meld3;
  double get meldDouble => _result.meldDouble;
  double get meld3Double => _result.meld3Double;
  double get survival30 => _result.survival30;
  double get survival60 => _result.survival60;
  double get survival90 => _result.survival90;

  // State
  bool dialysis = false;
  bool female = false;

  // Controllers
  final myControllerNa = TextEditingController(text: '140');
  final myControllerINR = TextEditingController(text: '1.0');
  final myControllerTB = TextEditingController(text: '1.0');
  final myControllerCr = TextEditingController(text: '1.0');
  final myControllerAlb = TextEditingController(text: '3.5');

  // Focus Nodes
  final focusNodeNa = FocusNode();
  final focusNodeINR = FocusNode();
  final focusNodeTB = FocusNode();
  final focusNodeCr = FocusNode();
  final focusNodeAlb = FocusNode();

  // Temp values to restore if empty
  String naTemp = '140';
  String inrTemp = '1.0';
  String tbTemp = '1.0';
  String crTemp = '1.0';
  String albTemp = '3.5';

  // Default values for reset
  static const _defaults = {
    'na': '140',
    'inr': '1.0',
    'tb': '1.0',
    'cr': '1.0',
    'alb': '3.5',
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _reviewPromptService = widget.reviewPromptService ??
        ReviewPromptService(
          urlLauncher: (uri) =>
              launchUrl(uri, mode: LaunchMode.externalApplication),
        );
    _setupListeners();
    _calculateMELD();
    _loadAppVersion();
    WidgetsBinding.instance.addPostFrameCallback((_) => _runStartupPrompts());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _reviewPromptService.recordPaused();
    } else if (state == AppLifecycleState.resumed) {
      _handleAppResumed();
    }
  }

  Future<void> _handleAppResumed() async {
    final shouldPrompt = await _reviewPromptService.recordResumedIfElapsed();
    if (shouldPrompt && mounted) {
      await _presentReviewPrompt();
    }
  }

  Future<void> _runStartupPrompts() async {
    final disclaimerShownNow = await _showDisclaimerIfNeeded();
    final shouldPromptReview = await _reviewPromptService.recordUse();
    if (!disclaimerShownNow && shouldPromptReview && mounted) {
      await _presentReviewPrompt();
    }
  }

  Future<void> _presentReviewPrompt() async {
    if (_reviewPromptVisible || !mounted) return;
    _reviewPromptVisible = true;
    try {
      await showReviewPromptFlow(context, service: _reviewPromptService);
    } finally {
      _reviewPromptVisible = false;
    }
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted && info.version.isNotEmpty) {
        setState(() => _appVersion = info.version);
      }
    } catch (_) {
      // Platform info unavailable (e.g. tests): version label is omitted.
    }
  }

  void _openMmatMap() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const MmatHeatmapView(),
      ),
    );
  }

  Future<bool> _showDisclaimerIfNeeded() async {
    final prefs = await SharedPreferences.getInstance();
    final shown = prefs.getBool('disclaimer_shown') ?? false;
    if (!shown && mounted) {
      await prefs.setBool('disclaimer_shown', true);
      if (!mounted) return false;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          final cs = Theme.of(ctx).colorScheme;
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Row(
              children: [
                Icon(CupertinoIcons.exclamationmark_triangle_fill,
                    color: Colors.orange, size: 24),
                const SizedBox(width: 10),
                const Text('Important Disclaimer'),
              ],
            ),
            content: Text(
              'This app is intended for educational and reference purposes only.\n\n'
              'It is NOT a clinical tool and must NOT be used to make decisions '
              'about patient care, diagnosis, or treatment.\n\n'
              'Always consult current institutional protocols and qualified '
              'healthcare professionals for patient management.',
              style: TextStyle(fontSize: 14, color: cs.onSurface, height: 1.5),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('I Understand'),
              ),
            ],
          );
        },
      );
      return true;
    }
    return false;
  }

  void _setupListeners() {
    void onValueChange() {
      setState(() {
        _calculateMELD();
      });
      _resetInactivityTimer();
    }

    myControllerCr.addListener(onValueChange);
    myControllerNa.addListener(onValueChange);
    myControllerINR.addListener(onValueChange);
    myControllerTB.addListener(onValueChange);
    myControllerAlb.addListener(onValueChange);

    _addFocusBehavior(focusNodeCr, myControllerCr, (val) => crTemp = val, () => crTemp);
    _addFocusBehavior(focusNodeTB, myControllerTB, (val) => tbTemp = val, () => tbTemp);
    _addFocusBehavior(focusNodeINR, myControllerINR, (val) => inrTemp = val, () => inrTemp);
    _addFocusBehavior(focusNodeNa, myControllerNa, (val) => naTemp = val, () => naTemp);
    _addFocusBehavior(focusNodeAlb, myControllerAlb, (val) => albTemp = val, () => albTemp);
  }

  void _addFocusBehavior(FocusNode node, TextEditingController controller,
      Function(String) setTemp, String Function() getTemp) {
    node.addListener(() {
      if (node.hasFocus) {
        setTemp(controller.text);
        controller.text = '';
        inactivityTimer?.cancel();
      } else {
        final parsed = double.tryParse(controller.text);
        if (controller.text.isEmpty || parsed == null || !parsed.isFinite) {
          controller.text = getTemp();
        } else {
          setTemp(controller.text);
        }
        _startInactivityTimer();
      }
    });
  }

  void _resetInactivityTimer() {
    inactivityTimer?.cancel();
    _startInactivityTimer();
  }

  void _startInactivityTimer() {
    inactivityTimer?.cancel();
    inactivityTimer = Timer(const Duration(milliseconds: 3000), () {
      if (_isCurrentValueInRange()) {
        FocusManager.instance.primaryFocus?.unfocus();
      }
    });
  }

  bool _isCurrentValueInRange() {
    final fields = [
      (node: focusNodeNa, controller: myControllerNa, min: 120.0, max: 160.0),
      (node: focusNodeCr, controller: myControllerCr, min: 0.5, max: 20.0),
      (node: focusNodeTB, controller: myControllerTB, min: 0.1, max: 80.0),
      (node: focusNodeINR, controller: myControllerINR, min: 0.5, max: 20.0),
      (node: focusNodeAlb, controller: myControllerAlb, min: 1.5, max: 6.0),
    ];
    for (final field in fields) {
      if (field.node.hasFocus) {
        final value = double.tryParse(field.controller.text);
        if (value == null) return false;
        return value >= field.min && value <= field.max;
      }
    }
    // No field is focused: keyboard is already dismissed, nothing to do.
    return false;
  }

  // Feature: reset all fields to defaults
  void _resetValues() {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      dialysis = false;
      female = false;
      myControllerCr.text = _defaults['cr']!;
      myControllerTB.text = _defaults['tb']!;
      myControllerINR.text = _defaults['inr']!;
      myControllerNa.text = _defaults['na']!;
      myControllerAlb.text = _defaults['alb']!;
      crTemp = _defaults['cr']!;
      tbTemp = _defaults['tb']!;
      inrTemp = _defaults['inr']!;
      naTemp = _defaults['na']!;
      albTemp = _defaults['alb']!;
      _calculateMELD();
    });
  }

  // Feature: copy score to clipboard with SnackBar feedback
  void _copyToClipboard(BuildContext context, String label, int value) {
    final text = '$label: $value';
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('$text copied'),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  // Feature: UNOS-based MELD interpretation badge
  ({String label, Color color}) _getMeldInterpretation(int score) {
    if (score < 10) return (label: 'Low', color: const Color(0xFF34C759));
    if (score < 20) return (label: 'Moderate', color: Colors.orange);
    if (score < 30) return (label: 'High', color: Colors.deepOrange);
    return (label: 'Critical', color: Colors.red);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    inactivityTimer?.cancel();
    myControllerNa.dispose();
    myControllerINR.dispose();
    myControllerTB.dispose();
    myControllerCr.dispose();
    myControllerAlb.dispose();
    focusNodeCr.dispose();
    focusNodeNa.dispose();
    focusNodeTB.dispose();
    focusNodeINR.dispose();
    focusNodeAlb.dispose();
    super.dispose();
  }

  void _calculateMELD() {
    double tryParse(String text, String fallback) {
      if (text.isEmpty) return double.tryParse(fallback) ?? 1.0;
      final val = double.tryParse(text);
      if (val == null || !val.isFinite) {
        return double.tryParse(fallback) ?? 1.0;
      }
      return val;
    }

    _result = MeldCalculator.calculate(
      cr: tryParse(myControllerCr.text, crTemp),
      inr: tryParse(myControllerINR.text, inrTemp),
      tb: tryParse(myControllerTB.text, tbTemp),
      na: tryParse(myControllerNa.text, naTemp),
      alb: tryParse(myControllerAlb.text, albTemp),
      dialysis: dialysis,
      female: female,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        titleSpacing: 16,
        title: Text(
          widget.title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.transparent,
        elevation: 0,
        centerTitle: false,
        actions: [
          // Regional MMaT Heatmap button
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: _openMmatMap,
            icon: const Icon(CupertinoIcons.map,
                color: Color(0xFF007AFF), size: 22.0),
            tooltip: 'Regional MMaT Heatmap',
          ),
          // Feature: reset button
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: _resetValues,
            icon: Icon(CupertinoIcons.arrow_counterclockwise,
                color: cs.onSurfaceVariant, size: 20.0),
            tooltip: 'Reset',
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: _showInfoDialog,
            icon: const Icon(CupertinoIcons.info_circle_fill,
                color: Color(0xFF007AFF), size: 24.0),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: SafeArea(
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () => FocusScope.of(context).unfocus(),
          child: SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 2),
                _buildResultsSection(context),
                const SizedBox(height: 6),
                _buildSurvivalSection(context),
                const SizedBox(height: 6),
                _buildInputSection(context),
                const SizedBox(height: 8),
                _buildMmatSection(context),
                const SizedBox(height: 6),
                Center(
                  child: Text(
                    'Calculations adjust based on current clinical standards.',
                    style: TextStyle(fontSize: 9, color: cs.onSurfaceVariant.withAlpha(120)),
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMmatSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF2C2C2E) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: cs.outlineVariant.withAlpha(80),
          width: 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withAlpha(isDark ? 30 : 10),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: _openMmatMap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: const Color(0xFF007AFF).withAlpha(20),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Center(
                    child: Icon(
                      CupertinoIcons.map_fill,
                      color: Color(0xFF007AFF),
                      size: 22,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'MMaT Allocation Heatmap',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: const Color(0xFF007AFF).withAlpha(16),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Text(
                              'Interactive',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF007AFF),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        'Explore regional Median MELD at Transplant scores & 150 NM allocation cohorts.',
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                          height: 1.25,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  CupertinoIcons.chevron_right,
                  size: 16,
                  color: cs.onSurfaceVariant.withAlpha(150),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildResultsSection(BuildContext context) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
              child: _buildResultCard(context, 'Orig MELD', meld, Colors.blueGrey)),
          const SizedBox(width: 8),
          Expanded(
              child: _buildResultCard(context, 'Na-MELD', nameld, Colors.indigo)),
          const SizedBox(width: 8),
          Expanded(
              child: _buildResultCard(
                  context, 'MELD 3.0', meld3, const Color(0xFF007AFF),
                  showInterpretation: true)),
        ],
      ),
    );
  }

  Widget _buildResultCard(
      BuildContext context, String label, int value, Color color,
      {bool showInterpretation = false}) {
    final interpretation =
        showInterpretation ? _getMeldInterpretation(value) : null;
    return GestureDetector(
      // Feature: long-press copies score to clipboard
      onLongPress: () => _copyToClipboard(context, label, value),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(10),
          boxShadow: [
            BoxShadow(
              // Bug fix: withOpacity() is deprecated; use withAlpha()
              color: color.withAlpha(38),
              blurRadius: 4,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Column(
          children: [
            Text(
              label,
              style: const TextStyle(
                  color: Colors.white, fontSize: 9, fontWeight: FontWeight.w500),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 1),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value.toString(),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                  letterSpacing: -0.5,
                ),
              ),
            ),
            // Feature: UNOS interpretation badge on MELD 3.0 card
            if (interpretation != null) ...[
              const SizedBox(height: 3),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.white.withAlpha(51),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  interpretation.label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 8,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSurvivalSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final cardColor =
        Theme.of(context).cardTheme.color ?? cs.surfaceContainerLow;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant.withAlpha(60)),
      ),
      child: Column(
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              'PREDICTED SURVIVAL & MORTALITY (MELD 3.0)',
              style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: cs.onSurfaceVariant),
            ),
          ),
          const SizedBox(height: 10),
          // Feature: each column shows survival + mortality together
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _buildSurvivalColumn(context, '30-Day', survival30),
              _buildSurvivalColumn(context, '60-Day', survival60),
              _buildSurvivalColumn(context, '90-Day', survival90),
            ],
          ),
        ],
      ),
    );
  }

  // Feature: combined survival + mortality column
  Widget _buildSurvivalColumn(
      BuildContext context, String label, double survival) {
    final cs = Theme.of(context).colorScheme;
    final mortality = 100 - survival;
    return Column(
      children: [
        Text(label,
            style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant)),
        const SizedBox(height: 2),
        Text(
          '${survival.toStringAsFixed(1)}%',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.bold,
            color: survival < 50
                ? Colors.redAccent
                : survival < 80
                    ? Colors.orange
                    : Colors.green.shade600,
          ),
        ),
        const SizedBox(height: 1),
        Text(
          '${mortality.toStringAsFixed(1)}% mort',
          style: TextStyle(
            fontSize: 9,
            color: mortality > 50
                ? Colors.redAccent
                : mortality > 20
                    ? Colors.orange
                    : cs.onSurfaceVariant.withAlpha(160),
          ),
        ),
      ],
    );
  }

  Widget _buildInputSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final inputBg =
        isDark ? const Color(0xFF3A3A3C) : const Color(0xFFF2F2F7);
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: _buildToggleItem(
                    context,
                    'Dialysis',
                    '2x/wk or CRRT',
                    dialysis,
                    (val) => setState(() {
                      dialysis = val;
                      _calculateMELD();
                    }),
                    Colors.orange,
                    inputBg,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildToggleItem(
                    context,
                    'Female',
                    'Biological',
                    female,
                    (val) => setState(() {
                      female = val;
                      _calculateMELD();
                    }),
                    const Color(0xFF34C759),
                    inputBg,
                  ),
                ),
              ],
            ),
            Divider(
                height: 16,
                thickness: 1,
                color: cs.outlineVariant.withAlpha(60)),
            GridView.count(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              crossAxisCount: 2,
              mainAxisSpacing: 6,
              crossAxisSpacing: 10,
              // Taller than default to accommodate field label + range hint text
              childAspectRatio: 2.2,
              children: [
                _buildInputField(context, 'Creatinine', 'Cr mg/dL',
                    myControllerCr, focusNodeCr, '0.5 – 20'),
                _buildInputField(context, 'Bilirubin', 'TB mg/dL',
                    myControllerTB, focusNodeTB, '0.1 – 80'),
                _buildInputField(context, 'INR', 'INR', myControllerINR,
                    focusNodeINR, '0.5 – 20'),
                _buildInputField(context, 'Sodium', 'Na mEq/L',
                    myControllerNa, focusNodeNa, '120 – 160'),
                _buildInputField(context, 'Albumin', 'Alb g/dL',
                    myControllerAlb, focusNodeAlb, '1.5 – 6.0'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildToggleItem(
      BuildContext context,
      String title,
      String subtitle,
      bool value,
      Function(bool) onChanged,
      Color activeColor,
      Color bgColor) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: () => onChanged(!value),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            // Bug fix: withOpacity() deprecated; use withAlpha()
            color: value ? activeColor.withAlpha(77) : Colors.transparent,
            width: 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                        color: cs.onSurface),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                SizedBox(
                  height: 20,
                  width: 34,
                  child: Transform.scale(
                    scale: 0.7,
                    child: Switch(
                      value: value,
                      onChanged: onChanged,
                      activeThumbColor: activeColor,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              subtitle,
              style: TextStyle(
                  fontSize: 9, color: cs.onSurfaceVariant.withAlpha(150)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInputField(
      BuildContext context,
      String label,
      String hint,
      TextEditingController controller,
      FocusNode node,
      // Feature: clinical range displayed under the field label
      String range) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(hint,
                style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurfaceVariant)),
            const Spacer(),
            // Feature: show valid clinical range as faint hint
            Text(range,
                style: TextStyle(
                    fontSize: 8,
                    color: cs.onSurfaceVariant.withAlpha(120))),
          ],
        ),
        const SizedBox(height: 2),
        Expanded(
          child: TextFormField(
            controller: controller,
            focusNode: node,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: cs.onSurface),
            decoration: InputDecoration(
              hintText: label,
              contentPadding: const EdgeInsets.symmetric(vertical: 4),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildReference(ColorScheme cs,
      {required String label, required String citation}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: cs.onSurface),
        ),
        const SizedBox(height: 4),
        Text(
          citation,
          style: TextStyle(
              fontSize: 13,
              color: cs.onSurfaceVariant,
              fontStyle: FontStyle.italic),
        ),
      ],
    );
  }

  void _showInfoDialog() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        final cs = Theme.of(context).colorScheme;
        final cardColor =
            Theme.of(context).cardTheme.color ?? cs.surfaceContainerLow;
        return DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.4,
          maxChildSize: 0.92,
          expand: false,
          builder: (_, scrollController) => Container(
            decoration: BoxDecoration(
              color: cardColor,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(30)),
            ),
            padding: const EdgeInsets.fromLTRB(32, 16, 32, 32),
            child: SingleChildScrollView(
              controller: scrollController,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: cs.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Row(
                    children: [
                      const _LiverLogo(size: 28),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'MELD 3.0 Calculator',
                          style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              color: cs.onSurface),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF007AFF).withAlpha(12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFF007AFF).withAlpha(35)),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _appVersion.isEmpty
                                    ? 'MMaT Cohort'
                                    : 'Version $_appVersion  •  MMaT Cohort',
                                style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                    color: cs.onSurface),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${MmatDataService.instance.cohortYearRange} (${MmatDataService.instance.donorHospitalCount} donor hospitals)',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          onPressed: () {
                            Navigator.of(context).pop();
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) _checkForUpdatesDialog();
                            });
                          },
                          icon: const Icon(CupertinoIcons.arrow_clockwise, size: 13),
                          label: const Text('Check Updates',
                              style: TextStyle(
                                  fontSize: 11, fontWeight: FontWeight.w600)),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'References',
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: cs.onSurface),
                  ),
                  const SizedBox(height: 12),
                  _buildReference(
                    cs,
                    label: 'Original MELD',
                    citation:
                        'Kamath PS, Wiesner RH, Malinchoc M, et al. '
                        'A model to predict survival in patients with end-stage liver disease. '
                        'Hepatology. 2001;33(2):464-470. '
                        'doi: 10.1053/jhep.2001.22172. PMID: 11172350.',
                  ),
                  const SizedBox(height: 10),
                  _buildReference(
                    cs,
                    label: 'MELD-Na (Na-MELD)',
                    citation:
                        'Kim WR, Biggins SW, Kremers WK, et al. '
                        'Hyponatremia and Mortality among Patients on the Liver-Transplant Waiting List. '
                        'N Engl J Med. 2008;359(10):1018-1026. '
                        'doi: 10.1056/NEJMoa0801209. PMID: 18768945.',
                  ),
                  const SizedBox(height: 10),
                  _buildReference(
                    cs,
                    label: 'MELD 3.0',
                    citation:
                        'Kim WR, Mannalithara A, Heimbach JK, Kamath PS, Asrani SK, '
                        'Biggins SW, Wood NL, Gentry SE, Kwong AJ. '
                        'MELD 3.0: The Model for End-stage Liver Disease Updated for the Modern Era. '
                        'Gastroenterology. 2021 Sep 2:S0016-5085(21)03469-7. '
                        'doi: 10.1053/j.gastro.2021.08.050. PMID: 34481845.',
                  ),
                  const SizedBox(height: 10),
                  _buildReference(
                    cs,
                    label: 'Regional MMaT (OPTN Policy)',
                    citation:
                        'Organ Procurement and Transplantation Network (OPTN). '
                        'Median MELD at Transplant (MMaT) by Donor Hospital Cohort (150 Nautical Miles). '
                        'Updated semi-annually per OPTN liver allocation policy.',
                  ),
                  const SizedBox(height: 24),
                  Divider(color: cs.outlineVariant),
                  const SizedBox(height: 16),
                  Text(
                    'App built by Marc Melcher, MD, PhD.',
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: cs.onSurface),
                  ),
                  const SizedBox(height: 40),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _checkForUpdatesDialog() async {
    if (!mounted) return;
    final cs = Theme.of(context).colorScheme;

    BuildContext? loadingDialogContext;
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogCtx) {
        loadingDialogContext = dialogCtx;
        return const Center(
          child: Card(
            elevation: 8,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(16)),
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 24, vertical: 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 16),
                  Text('Checking for updates...',
                      style: TextStyle(fontWeight: FontWeight.w500)),
                ],
              ),
            ),
          ),
        );
      },
    );

    MmatSyncResult mmatResult = MmatSyncResult(
      success: true,
      updated: false,
      message:
          'MMaT dataset is active (${MmatDataService.instance.cohortYearRange}).',
      activeCohortVersion: MmatDataService.instance.activeCohortVersion,
    );
    String? appStoreVersion;
    String? trackViewUrl;
    String? releaseNotes;
    String installedVersion = _appVersion;

    try {
      // 1. Check OPTN MMaT GitHub Sync with timeout (force: false)
      try {
        mmatResult = await MmatDataService.instance
            .checkForUpdates(force: false)
            .timeout(const Duration(seconds: 5));
      } catch (e) {
        mmatResult = MmatSyncResult(
          success: false,
          updated: false,
          message: 'Unable to reach MMaT server (offline or timed out).',
          activeCohortVersion: MmatDataService.instance.activeCohortVersion,
        );
      }

      // 2. Check App Store version
      try {
        final info = await PackageInfo.fromPlatform()
            .timeout(const Duration(seconds: 3));
        if (info.version.isNotEmpty) installedVersion = info.version;
      } catch (_) {}

      try {
        final bundleId = 'com.bookmarc.meldcalculator';
        final response = await http
            .get(Uri.parse(
                'https://itunes.apple.com/lookup?bundleId=$bundleId&country=US'))
            .timeout(const Duration(seconds: 4));
        if (response.statusCode == 200) {
          final data = jsonDecode(response.body);
          if (data is Map &&
              data['resultCount'] != null &&
              (data['resultCount'] as int) > 0) {
            final results = data['results'] as List?;
            if (results != null && results.isNotEmpty) {
              appStoreVersion = results[0]['version'] as String?;
              trackViewUrl = results[0]['trackViewUrl'] as String?;
              releaseNotes = results[0]['releaseNotes'] as String?;
            }
          }
        }
      } catch (_) {}
    } finally {
      // Safely dismiss the loading dialog regardless of errors or timeouts
      if (loadingDialogContext != null && loadingDialogContext!.mounted) {
        Navigator.of(loadingDialogContext!).pop();
      }
    }

    if (!mounted) return;

    // Without a known installed version, don't claim an update is available.
    final isNewerApp = appStoreVersion != null &&
        installedVersion.isNotEmpty &&
        MmatDataService.isVersionNewer(appStoreVersion, installedVersion);

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(CupertinoIcons.arrow_clockwise_circle_fill,
                color: Color(0xFF007AFF), size: 24),
            SizedBox(width: 8),
            Text('Updates Status'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'OPTN MMaT Dataset:',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                  color: cs.onSurface),
            ),
            const SizedBox(height: 2),
            Text(
              mmatResult.message,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            Text(
              'App Version:',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                  color: cs.onSurface),
            ),
            const SizedBox(height: 2),
            Text(
              isNewerApp
                  ? 'New version available: v$appStoreVersion (Installed: v$installedVersion)'
                  : 'Installed: v$installedVersion (Up to date)',
              style: TextStyle(
                  fontSize: 12,
                  fontWeight:
                      isNewerApp ? FontWeight.bold : FontWeight.normal,
                  color: isNewerApp
                      ? const Color(0xFF007AFF)
                      : cs.onSurfaceVariant),
            ),
            if (isNewerApp &&
                releaseNotes != null &&
                releaseNotes.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withAlpha(100),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  releaseNotes,
                  style: TextStyle(
                      fontSize: 11, color: cs.onSurfaceVariant),
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ],
        ),
        actions: [
          if (isNewerApp && trackViewUrl != null)
            FilledButton(
              onPressed: () async {
                final uri = Uri.parse(trackViewUrl!);
                if (await canLaunchUrl(uri)) {
                  await launchUrl(uri,
                      mode: LaunchMode.externalApplication);
                }
              },
              child: const Text('Update on App Store'),
            ),
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
            },
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}

class _LiverLogo extends StatelessWidget {
  final double size;
  const _LiverLogo({this.size = 32});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: const Color(0x1A007AFF),
        borderRadius: BorderRadius.circular(size * 0.3),
      ),
      child: CustomPaint(
        painter: _LiverPainter(color: const Color(0xFF007AFF)),
      ),
    );
  }
}

class _LiverPainter extends CustomPainter {
  final Color color;
  _LiverPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    final path = Path();
    // Modern abstract liver shape
    path.moveTo(size.width * 0.2, size.height * 0.4);
    path.quadraticBezierTo(
        size.width * 0.1, size.height * 0.2, size.width * 0.5, size.height * 0.2);
    path.quadraticBezierTo(
        size.width * 0.9, size.height * 0.2, size.width * 0.8, size.height * 0.5);
    path.quadraticBezierTo(
        size.width * 0.9, size.height * 0.8, size.width * 0.5, size.height * 0.8);
    path.quadraticBezierTo(
        size.width * 0.2, size.height * 0.8, size.width * 0.1, size.height * 0.5);
    path.close();

    final detailPaint = Paint()
      ..color = Colors.white
      ..strokeWidth = size.width * 0.1
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    canvas.drawPath(path, paint);
    canvas.drawLine(
      Offset(size.width * 0.4, size.height * 0.5),
      Offset(size.width * 0.6, size.height * 0.5),
      detailPaint,
    );
    canvas.drawLine(
      Offset(size.width * 0.5, size.height * 0.4),
      Offset(size.width * 0.5, size.height * 0.6),
      detailPaint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}



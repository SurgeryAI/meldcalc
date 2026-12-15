import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FontFeature, ImageFilter;
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import '../config/map_tiles_config.dart';
import '../services/mmat_data_service.dart';
import 'mmat_nearest_location_layer.dart';

/// How the MMaT heat layer is drawn (see the Map layers sheet).
enum _HeatStyle {
  /// One translucent 150 NM circle per donor-hospital location.
  circles('Circles'),

  /// Each area takes the band of the closest donor hospital within 150 NM
  /// (see [MmatNearestLocationLayer]).
  nearest('Nearest'),

  /// No shading; hospital pins carry the color.
  off('Off');

  const _HeatStyle(this.label);
  final String label;

  String get description => switch (this) {
        _HeatStyle.circles =>
          'One 150 NM circle around each donor hospital. Where circles overlap, the higher band is on top.',
        _HeatStyle.nearest =>
          'Each area takes the band of the closest donor hospital within 150 NM.',
        _HeatStyle.off =>
          'No shading. Hospital pins show each donor hospital\'s band.',
      };
}

/// Interactive geographic heatmap & radius overlay view of the USA
/// displaying Median MELD at Transplant (MMaT) scores based on the
/// OPTN 150-nautical-mile donor hospital calculation radius.
class MmatHeatmapView extends StatefulWidget {
  const MmatHeatmapView({super.key, this.meldScore});

  /// MELD 3.0 last calculated on the home screen. When set, the user's
  /// location dot takes its band color from [getScoreColor], so it can be
  /// read against the surrounding hospitals' MMaT.
  final int? meldScore;

  /// Temperature color scale: hotter colors represent higher MMaT scores.
  ///
  /// The bands are fixed and identical for every cohort, so cohorts stay
  /// visually comparable in the time machine. They are not tied to any
  /// cohort's median (which ranges 29–31 across the bundled history).
  /// Index of [score]'s color band, lowest first (0 = < 30 … 4 = ≥ 34).
  ///
  /// Circles and pins are drawn in ascending band order, so where 150 NM
  /// circles overlap the higher band is painted on top. The order is fixed,
  /// so the national view is comparable from cohort to cohort (it used to
  /// follow the order colors first appeared in the data).
  static int scoreBand(int score) {
    if (score >= 34) return 4;
    if (score >= 32) return 3;
    if (score == 31) return 2;
    if (score == 30) return 1;
    return 0;
  }

  static Color getScoreColor(int score) {
    if (score >= 34) {
      return const Color(0xFFC62828); // Crimson Red (34+)
    } else if (score >= 32) {
      return const Color(0xFFFF7043); // Coral / Orange (32-33)
    } else if (score == 31) {
      return const Color(0xFFFBC02D); // Gold / Yellow (31)
    } else if (score == 30) {
      return const Color(0xFF00897B); // Medical Teal (30)
    } else {
      return const Color(0xFF1976D2); // Cool Blue (<= 29)
    }
  }

  @override
  State<MmatHeatmapView> createState() => _MmatHeatmapViewState();
}

class _MmatHeatmapViewState extends State<MmatHeatmapView> {
  final MapController _mapController = MapController();
  final MmatDataService _service = MmatDataService.instance;

  // Basemap style (CARTO / OpenStreetMap). See lib/config/map_tiles_config.dart.
  BasemapStyle _basemapStyle = BasemapStyle.auto;

  List<MmatHospital> _allHospitals = [];
  List<MmatLocationGroup> _allGroups = [];
  bool _isLoading = true;
  String? _errorMessage;

  // View options, remembered locally (see [_loadViewPrefs]).
  // Defaults: no shading, pins on (with no shading the pins are the map).
  _HeatStyle _heatStyle = _HeatStyle.off;
  bool _showMarkers = true;
  static const String _prefHeatStyle = 'heatmap_heat_style';
  static const String _prefShowPins = 'heatmap_show_pins';
  /// Time machine card folded to its title row. Remembered locally.
  bool _timeMachineCollapsed = false;
  static const String _prefTimeMachineCollapsed =
      'heatmap_time_machine_collapsed';
  // Earlier builds stored only a nearest-location on/off flag.
  static const String _prefLegacyNearestLocation = 'heatmap_nearest_location';
  int _scoreFilterMin = 0; // 0 = all
  // Null until the user toggles the legend; until then it starts collapsed
  // on short screens (see [_legendExpanded]).
  bool? _legendExpandedOverride;

  // Selected item for bottom sheet / detail card
  MmatLocationGroup? _selectedGroup;

  // Search controller
  final TextEditingController _searchCtrl = TextEditingController();

  static const LatLng _usaCenter = LatLng(39.8283, -98.5795);
  static const double _initialZoom = 4.9; // ~1200-mile span across typical mobile viewport
  static const double _usaOverviewZoom = 4.2;

  /// Below this logical height (e.g. iPhone SE) the legend starts collapsed
  /// so the map keeps some room above the time-machine panel.
  static const double _compactHeight = 700;

  /// Median donor-hospital MMaT of the active dataset ([_allHospitals]),
  /// used before the cohort history has loaded.
  int _allMedian = 0;

  // Last device position, kept only in local preferences so the map can open
  // on the user's region immediately. It is never sent anywhere.
  static const String _prefLastLat = 'last_device_lat';
  static const String _prefLastLng = 'last_device_lng';
  static const String _prefLocationPrompted = 'location_permission_prompted';
  // Keys used by earlier builds for an IP-derived position.
  static const List<String> _legacyLocationKeys = [
    'cached_user_lat',
    'cached_user_lng',
  ];

  LatLng _currentLocation = _usaCenter;
  bool _hasLocation = false;
  bool _mapReady = false;
  bool _userMovedMap = false;
  bool _locating = false;

  // ── Time machine ───────────────────────────────────────────────────────────
  /// Every published cohort, oldest first. Null until loaded, or when fewer
  /// than two cohorts exist (nothing to travel through).
  MmatTimeline? _timeline;

  /// Index into [_timeline] of the cohort on screen. Changing it rebuilds
  /// only the heatmap overlay, the hospital pins and the time-machine panel;
  /// the base map and its tiles are never rebuilt or reloaded.
  final ValueNotifier<int> _cohortIndex = ValueNotifier<int>(0);
  final ValueNotifier<bool> _isPlaying = ValueNotifier<bool>(false);

  /// Hospital-pin size from 0 (zoomed out) to 1 (zoomed in), in steps of
  /// 1/16 so the pin layer rebuilds a few times per zoom level, not per frame.
  final ValueNotifier<double> _pinScale = ValueNotifier<double>(0);
  late final Listenable _pinInputs = Listenable.merge([_cohortIndex, _pinScale]);

  /// Pins shrink between these zooms (whole US ≈ 4.2, a region ≈ 4.9).
  static const double _pinMinZoom = 3.5;
  static const double _pinMaxZoom = 7.5;

  /// Fraction of the pin-zoom range ([_pinMinZoom]–[_pinMaxZoom]) at which
  /// the white ring starts to appear: 0.25 = zoom 4.5.
  static const double _pinRingStart = 0.25;

  static double _pinScaleFor(double zoom) {
    final t = ((zoom - _pinMinZoom) / (_pinMaxZoom - _pinMinZoom)).clamp(0.0, 1.0);
    return (t * 16).round() / 16;
  }

  /// The camera can change while the map is laying out (e.g. on first size),
  /// when rebuilding the pin layer is not allowed; defer that case a frame.
  void _updatePinScale() {
    if (!_mapReady) return;
    if (WidgetsBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _updatePinScale();
      });
      return;
    }
    _pinScale.value = _pinScaleFor(_mapController.camera.zoom);
  }
  Timer? _playTimer;
  static const Duration _playStep = Duration(milliseconds: 1600);

  /// `Cohort_Date` of the dataset the app actually uses as "in effect"
  /// ([MmatDataService.activeCohortDate]); null until the timeline loads.
  String? _activeDate;

  /// True while the user is dragging the cohort scrubber; the radius layer
  /// then uses a short cross-fade so scrubbing stays responsive.
  bool _isScrubbing = false;

  @override
  void initState() {
    super.initState();
    _loadData();
    _initLocation();
    _loadViewPrefs();
  }

  Future<void> _loadViewPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(_prefHeatStyle);
      final style = _HeatStyle.values.firstWhere(
        (s) => s.name == stored,
        orElse: () => (prefs.getBool(_prefLegacyNearestLocation) ?? false)
            ? _HeatStyle.nearest
            : _heatStyle,
      );
      final pins = prefs.getBool(_prefShowPins) ?? _showMarkers;
      final tmCollapsed =
          prefs.getBool(_prefTimeMachineCollapsed) ?? _timeMachineCollapsed;
      if (mounted &&
          (style != _heatStyle ||
              pins != _showMarkers ||
              tmCollapsed != _timeMachineCollapsed)) {
        setState(() {
          _heatStyle = style;
          _showMarkers = pins;
          _timeMachineCollapsed = tmCollapsed;
        });
      }
    } catch (_) {
      // Preferences are a convenience; the defaults are fine.
    }
  }

  void _setHeatStyle(_HeatStyle style) {
    // With no shading the pins are the only thing on the map, so show them.
    final showPins = style == _HeatStyle.off ? true : _showMarkers;
    setState(() {
      _heatStyle = style;
      _showMarkers = showPins;
    });
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString(_prefHeatStyle, style.name);
      prefs.setBool(_prefShowPins, showPins);
    }).catchError((_) {});
  }

  void _toggleTimeMachine() {
    final collapsed = !_timeMachineCollapsed;
    setState(() => _timeMachineCollapsed = collapsed);
    SharedPreferences.getInstance()
        .then((prefs) => prefs.setBool(_prefTimeMachineCollapsed, collapsed))
        .catchError((_) => false);
  }

  void _setShowPins(bool value) {
    setState(() => _showMarkers = value);
    SharedPreferences.getInstance()
        .then((prefs) => prefs.setBool(_prefShowPins, value))
        .catchError((_) => false);
  }

  /// Map layers sheet: heat style, hospital pins, and base map in one place.
  void _showLayersSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final cs = Theme.of(ctx).colorScheme;
          final sectionStyle = TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: cs.onSurface.withAlpha(170),
          );
          void update(VoidCallback change) {
            change();
            setSheet(() {});
          }

          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Map layers',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 16),
                  Text('Color the map by', style: sectionStyle),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: CupertinoSlidingSegmentedControl<_HeatStyle>(
                      groupValue: _heatStyle,
                      onValueChanged: (v) {
                        if (v != null) update(() => _setHeatStyle(v));
                      },
                      children: {
                        for (final style in _HeatStyle.values)
                          style: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Text(style.label,
                                style: const TextStyle(fontSize: 13)),
                          ),
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _heatStyle.description,
                    style: TextStyle(
                        fontSize: 12, color: cs.onSurface.withAlpha(170)),
                  ),
                  const SizedBox(height: 12),
                  const Divider(height: 1),
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Hospital pins'),
                    subtitle: const Text(
                      'Colored by MMaT band. Tap a pin for details.',
                      style: TextStyle(fontSize: 12),
                    ),
                    value: _showMarkers,
                    onChanged: (v) => update(() => _setShowPins(v)),
                  ),
                  const Divider(height: 1),
                  const SizedBox(height: 16),
                  Text('Base map', style: sectionStyle),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final style in BasemapStyle.values)
                        ChoiceChip(
                          avatar: Icon(style.icon, size: 16),
                          label: Text(style.label),
                          selected: _basemapStyle == style,
                          showCheckmark: false,
                          onSelected: (_) => update(
                              () => setState(() => _basemapStyle = style)),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  void dispose() {
    _playTimer?.cancel();
    _cohortIndex.dispose();
    _isPlaying.dispose();
    _pinScale.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  // ── Device location ────────────────────────────────────────────────────────

  Future<void> _initLocation() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in _legacyLocationKeys) {
        await prefs.remove(key);
      }

      // Fast path: if permission is already granted, open on the last known
      // position while a fresh fix is obtained.
      final permission = await Geolocator.checkPermission();
      final lat = prefs.getDouble(_prefLastLat);
      final lng = prefs.getDouble(_prefLastLng);
      if (_isGranted(permission) && lat != null && lng != null && mounted) {
        setState(() {
          _currentLocation = LatLng(lat, lng);
          _hasLocation = true;
        });
        _recenter();
      }
    } catch (_) {
      // Preferences or the location plugin unavailable: keep the US overview.
    }
    await _updateDeviceLocation(userInitiated: false);
  }

  static bool _isGranted(LocationPermission p) =>
      p == LocationPermission.whileInUse || p == LocationPermission.always;

  /// Gets the device position through the platform location service.
  ///
  /// When [userInitiated] is false (map opening) the system permission prompt
  /// is shown at most once; after that, declining is respected silently and
  /// the map stays on the national overview. When the user taps the
  /// location button, they are prompted again where the OS allows it, or
  /// offered a shortcut to Settings.
  Future<void> _updateDeviceLocation({required bool userInitiated}) async {
    if (_locating) return;
    _locating = true;
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        if (userInitiated) {
          _showLocationMessage(
            'Location Services are turned off. Turn them on in Settings to center the map on your area.',
            offerSettings: true,
          );
        }
        _fallBackToOverview();
        return;
      }

      final prefs = await SharedPreferences.getInstance();
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied &&
          (userInitiated || !(prefs.getBool(_prefLocationPrompted) ?? false))) {
        await prefs.setBool(_prefLocationPrompted, true);
        permission = await Geolocator.requestPermission();
      }

      if (!_isGranted(permission)) {
        await prefs.remove(_prefLastLat);
        await prefs.remove(_prefLastLng);
        if (mounted && _hasLocation) setState(() => _hasLocation = false);
        if (userInitiated) {
          _showLocationMessage(
            'Location access is off for this app. You can allow it in Settings.',
            offerSettings: permission == LocationPermission.deniedForever,
          );
        }
        _fallBackToOverview();
        return;
      }

      Position? position;
      try {
        // City-level accuracy is plenty for a 1,200-mile regional view and
        // resolves quickly.
        position = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.low,
            timeLimit: Duration(seconds: 10),
          ),
        );
      } catch (_) {
        position = await Geolocator.getLastKnownPosition();
      }

      if (position == null) {
        if (userInitiated) {
          _showLocationMessage('Your location could not be determined right now.');
        }
        _fallBackToOverview();
        return;
      }

      final here = LatLng(position.latitude, position.longitude);
      await prefs.setDouble(_prefLastLat, here.latitude);
      await prefs.setDouble(_prefLastLng, here.longitude);
      if (!mounted) return;
      setState(() {
        _currentLocation = here;
        _hasLocation = true;
      });
      // Don't yank the map away from a region the user has panned to.
      if (userInitiated || !_userMovedMap) _recenter();
    } catch (_) {
      if (userInitiated) {
        _showLocationMessage('Your location could not be determined right now.');
      }
      _fallBackToOverview();
    } finally {
      _locating = false;
    }
  }

  Future<void> _onMyLocationPressed() async {
    _userMovedMap = false;
    if (_hasLocation) _recenter();
    await _updateDeviceLocation(userInitiated: true);
  }

  void _fallBackToOverview() {
    if (!_hasLocation && !_userMovedMap) _recenter();
  }

  void _showLocationMessage(String message, {bool offerSettings = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 5),
        action: offerSettings
            ? SnackBarAction(
                label: 'Settings',
                onPressed: () => Geolocator.openAppSettings(),
              )
            : null,
      ),
    );
  }

  // ── Camera ─────────────────────────────────────────────────────────────────

  /// Centers on the user's region if known, otherwise the national overview.
  /// No-op until the map has been laid out; `onMapReady` calls it again.
  void _recenter() {
    if (!_mapReady || !mounted) return;
    if (_hasLocation) {
      _centerOn1200Miles(_currentLocation);
    } else {
      _mapController.move(_usaCenter, _usaOverviewZoom);
    }
  }

  void _centerOn1200Miles(LatLng center) {
    if (!_mapReady) return;
    // 1200 miles span = 600 miles radius from center
    // 1 deg latitude ≈ 69.0 miles
    final dLat = 600.0 / 69.0;
    final cosLat = math.cos(center.latitude * math.pi / 180.0).abs();
    final dLng = 600.0 / (69.0 * (cosLat > 0.1 ? cosLat : 1.0));
    final bounds = LatLngBounds(
      LatLng(center.latitude - dLat, center.longitude - dLng),
      LatLng(center.latitude + dLat, center.longitude + dLng),
    );
    try {
      _mapController.fitCamera(CameraFit.bounds(
        bounds: bounds,
        padding: const EdgeInsets.all(16),
      ));
    } catch (_) {
      _mapController.move(center, _initialZoom);
    }
  }

  Future<void> _loadData() async {
    try {
      final hospitals = await _service.loadHospitals();
      final groups = await _service.loadLocationGroups();

      if (mounted) {
        final scores = [for (final h in hospitals) h.medianMeld]..sort();
        setState(() {
          _allHospitals = hospitals;
          _allGroups = groups;
          // Same (upper) median definition as MmatCohort.medianScore.
          _allMedian = scores.isEmpty ? 0 : scores[scores.length ~/ 2];
          _isLoading = false;
        });
        _loadTimeline();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = 'Failed to load MMaT dataset: $e';
          _isLoading = false;
        });
      }
    }
  }

  /// Loads the cohort history in the background. The map is already usable
  /// with the active cohort; the time-machine panel appears once this lands.
  Future<void> _loadTimeline() async {
    try {
      final timeline = await _service.loadTimeline();
      if (!mounted) return;
      _stopPlayback();
      if (timeline.length < 2) {
        setState(() {
          _timeline = null;
          _activeDate = null;
        });
        return;
      }
      // The cohort the app uses as "in effect" is the active dataset (cached
      // OTA CSV or bundled mmat_data.csv), which loadTimeline merges into
      // the history. It is normally, but not necessarily, the newest one.
      final dates = timeline.cohortDates;
      final activeDate = _service.activeCohortDate;
      final active = activeDate == null ? -1 : dates.indexOf(activeDate);
      // Stay on the cohort being viewed if it still exists (e.g. after an
      // update); otherwise open on the scores currently in effect.
      final viewing = _activeCohort?.cohortDate;
      final keep = viewing == null ? -1 : dates.indexOf(viewing);
      setState(() {
        _timeline = timeline;
        _activeDate = active >= 0 ? activeDate : null;
      });
      _cohortIndex.value =
          keep >= 0 ? keep : (active >= 0 ? active : timeline.length - 1);
    } catch (e) {
      // Without history the heatmap still works on the active cohort.
      debugPrint('[MmatHeatmapView] Time machine unavailable: $e');
    }
  }

  /// Cohort on screen, or null before the history has loaded.
  MmatCohort? get _activeCohort {
    final t = _timeline;
    if (t == null || t.isEmpty) return null;
    return t.cohorts[_cohortIndex.value.clamp(0, t.length - 1)];
  }

  List<MmatLocationGroup> get _activeGroups =>
      _activeCohort?.groups ?? _allGroups;

  List<MmatHospital> get _activeHospitals =>
      _activeCohort?.hospitals ?? _allHospitals;

  /// Median donor-hospital MMaT of the cohort on screen: the unweighted
  /// median of its donor hospitals' MMaT, not an OPTN-published figure.
  int get _activeCohortMedian => _activeCohort?.medianScore ?? _allMedian;

  /// `Cohort_Date` treated as in effect (falls back to the newest cohort).
  String get _inEffectDate =>
      _activeDate ?? _timeline?.latest.cohortDate ?? '';

  _CohortStatus _statusOf(MmatCohort? cohort) => cohort == null
      ? _CohortStatus.inEffect
      : _cohortStatus(cohort.cohortDate, _inEffectDate);

  /// "March 2023 – September 2023": from the month [cohort] took effect to
  /// the month the next cohort replaced it.
  String _effectivePeriodOf(MmatCohort cohort) {
    final t = _timeline;
    final i = t == null ? -1 : t.cohorts.indexOf(cohort);
    if (t == null || i < 0 || i >= t.length - 1) return '${cohort.longLabel} onward';
    return '${cohort.longLabel} – ${t.cohorts[i + 1].longLabel}';
  }

  bool _legendExpanded(BuildContext context) =>
      _legendExpandedOverride ??
      MediaQuery.sizeOf(context).height >= _compactHeight;

  void _onScrubStart() {
    _stopPlayback();
    _isScrubbing = true;
  }

  void _onScrubEnd() {
    _isScrubbing = false;
  }

  void _selectCohort(int index, {bool fromUser = true}) {
    final t = _timeline;
    if (t == null) return;
    if (fromUser) _stopPlayback();
    final i = index.clamp(0, t.length - 1);
    if (i == _cohortIndex.value) return;
    if (fromUser) HapticFeedback.selectionClick();
    _cohortIndex.value = i;
  }

  /// Steps through every cohort, oldest to newest, as a time-lapse.
  void _togglePlayback() {
    if (_isPlaying.value) {
      _stopPlayback();
      return;
    }
    final t = _timeline;
    if (t == null) return;
    HapticFeedback.lightImpact();
    if (_cohortIndex.value >= t.length - 1) _cohortIndex.value = 0;
    _isPlaying.value = true;
    _playTimer = Timer.periodic(_playStep, (_) {
      final t = _timeline;
      if (!mounted || t == null || _cohortIndex.value >= t.length - 1) {
        _stopPlayback();
        return;
      }
      _selectCohort(_cohortIndex.value + 1, fromUser: false);
    });
  }

  void _stopPlayback() {
    _playTimer?.cancel();
    _playTimer = null;
    if (_isPlaying.value) _isPlaying.value = false;
  }

  Color _getDisplayColor(int mmatScore) {
    return MmatHeatmapView.getScoreColor(mmatScore);
  }

  List<MmatLocationGroup> get _filteredGroups {
    final groups = _activeGroups;
    if (_scoreFilterMin <= 0) return groups;
    return groups
        .where((g) => g.representativeScore >= _scoreFilterMin)
        .toList();
  }

  /// [groups] in drawing order: ascending score, so higher bands paint over
  /// lower ones (see [MmatHeatmapView.scoreBand]).
  static List<MmatLocationGroup> _ascending(List<MmatLocationGroup> groups) =>
      [...groups]..sort(
          (a, b) => a.representativeScore.compareTo(b.representativeScore));

  void _onGroupTapped(MmatLocationGroup group) {
    _stopPlayback();
    setState(() => _selectedGroup = group);
    _showHospitalDetailsSheet(group);
  }

  void _flyTo(double lat, double lng, [double zoom = 9.0]) {
    _mapController.move(LatLng(lat, lng), zoom);
  }

  void _showHospitalDetailsSheet(MmatLocationGroup group) {
    final cs = Theme.of(context).colorScheme;
    final color = MmatHeatmapView.getScoreColor(group.representativeScore);
    final cohort = _activeCohort;
    final isHistorical = _statusOf(cohort) == _CohortStatus.historical;
    // Cohort-relative comparison. This is the unweighted median of donor-
    // hospital MMaTs in the cohort on screen, not an OPTN national figure.
    final median = _activeCohortMedian;
    final diff = group.representativeScore - median;
    const medianName = "this cohort's median donor-hospital MMaT";
    final diffStr = diff > 0
        ? '+$diff above $medianName ($median)'
        : diff < 0
            ? '${-diff} below $medianName ($median)'
            : 'Equal to $medianName ($median)';
    final exceptionScore = group.representativeScore - 3;
    final exceptionTitle = isHistorical
        ? 'Standard Exception (historical): $exceptionScore'
        : 'Standard Exception: $exceptionScore';
    final exceptionText = isHistorical && cohort != null
        ? 'While these scores were in effect (${_effectivePeriodOf(cohort)}), '
            'candidates with a standard exception in this donor cohort received '
            'MMaT − 3 ($exceptionScore). This is not the current exception score.'
        : 'Candidates with standard exception in this donor cohort receive MMaT − 3 ($exceptionScore).';
    final history = _timeline?.historyAt(group.key);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: cs.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.45,
          minChildSize: 0.3,
          maxChildSize: 0.85,
          builder: (_, scrollController) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
              child: ListView(
                controller: scrollController,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 16),
                      decoration: BoxDecoration(
                        color: cs.onSurface.withAlpha(50),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  if (isHistorical && cohort != null) ...[
                    _HistoricalBanner(
                      text: 'Historical — scores effective ${cohort.longLabel}, '
                          'not currently in effect.',
                    ),
                    const SizedBox(height: 14),
                  ],
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 10),
                        decoration: BoxDecoration(
                          color: color.withAlpha(35),
                          border: Border.all(color: color, width: 1.5),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          children: [
                            const Text(
                              'MMaT',
                              style: TextStyle(
                                  fontSize: 11, fontWeight: FontWeight.bold),
                            ),
                            Text(
                              '${group.representativeScore}',
                              style: TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.bold,
                                color: color,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${group.city}, ${group.state}',
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              diffStr,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: color,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '150 NM Calculation Radius • ${group.hospitals.length} Donor Hospital(s)',
                              style: TextStyle(
                                fontSize: 11,
                                color: cs.onSurface.withAlpha(160),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  const Divider(),
                  const SizedBox(height: 8),
                  if (history != null) ...[
                    _TrendStrip(
                      history: history,
                      viewingDate: cohort?.cohortDate,
                      viewingLabel: cohort?.longLabel ?? '',
                    ),
                    const SizedBox(height: 14),
                  ],
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF8E44AD).withAlpha(16),
                      border: Border.all(
                        color: const Color(0xFF8E44AD).withAlpha(60),
                      ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.star_rounded,
                          size: 20,
                          color: Color(0xFF8E44AD),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                exceptionTitle,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  color: Color(0xFF8E44AD),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                exceptionText,
                                style: const TextStyle(fontSize: 11),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Donor Hospitals in Cluster (${group.hospitals.length})',
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  ...group.hospitals.map((h) {
                    return Card(
                      elevation: 0,
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      color: cs.surfaceContainerHighest.withAlpha(60),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(color: cs.outlineVariant.withAlpha(100)),
                      ),
                      child: ListTile(
                        dense: true,
                        title: Text(
                          h.name,
                          style: const TextStyle(
                              fontWeight: FontWeight.w600, fontSize: 13),
                        ),
                        subtitle: Text(
                          'Code: ${h.code} • Cohort: ${h.cohortBeginDate} – ${h.cohortEndDate}',
                          style: const TextStyle(fontSize: 11),
                        ),
                        trailing: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: MmatHeatmapView.getScoreColor(h.medianMeld)
                                .withAlpha(40),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            '${h.medianMeld}',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: MmatHeatmapView.getScoreColor(h.medianMeld),
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ],
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      if (mounted) {
        setState(() => _selectedGroup = null);
      }
    });
  }

  void _showHospitalSearch() {
    _stopPlayback();
    final cohort = _activeCohort;
    showSearch(
      context: context,
      delegate: _HospitalSearchDelegate(
        hospitals: _activeHospitals,
        historicalNote: cohort != null &&
                _statusOf(cohort) == _CohortStatus.historical
            ? 'Historical scores, effective ${cohort.longLabel}. '
                'Not currently in effect.'
            : null,
        onSelected: (h) {
          _flyTo(h.latitude, h.longitude, 10.0);
          final matchGroup = _activeGroups.firstWhere(
            (g) =>
                (g.latitude - h.latitude).abs() < 0.01 &&
                (g.longitude - h.longitude).abs() < 0.01,
            orElse: () => MmatLocationGroup(
              city: h.city,
              state: h.state,
              latitude: h.latitude,
              longitude: h.longitude,
              representativeScore: h.medianMeld,
              hospitals: [h],
            ),
          );
          _onGroupTapped(matchGroup);
        },
      ),
    );
  }

  void _showInfoDialog() {
    final service = MmatDataService.instance;
    final timeline = _timeline;
    // Same source as the panel's IN EFFECT pill and the sheet's banner.
    final activeDate = _activeDate;
    final inEffect =
        timeline == null || activeDate == null ? null : timeline[activeDate];
    final cohortText = inEffect == null
        ? '${service.cohortBeginDate} – ${service.cohortEndDate}'
        : '${inEffect.beginDate} – ${inEffect.endDate} (${inEffect.longLabel})';
    final syncStatus = service.isLiveSynced ? 'Online GitHub Sync (Active)' : 'Bundled Asset';
    final viewing = _activeCohort;
    final viewingStatus = _statusOf(viewing);
    final historyText = timeline == null
        ? ''
        : '• Time Machine: ${timeline.length} OPTN cohorts, '
            '${timeline.cohorts.first.longLabel} – ${timeline.latest.longLabel} '
            '(donor-hospital MMaT began June 2022)\n';
    final viewingText = viewing == null || viewingStatus == _CohortStatus.inEffect
        ? ''
        : '• Map is showing: ${viewing.longLabel} '
            '(${viewingStatus == _CohortStatus.historical ? 'historical, not in effect' : 'newer than the dataset in use'})\n';

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('OPTN MMaT Policy & Cohort'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Median MELD at Transplant (MMaT)',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              const SizedBox(height: 6),
              Text(
                'MMaT is calculated for each donor hospital in the United States based on a 365-day cohort of liver recipients age 12+ transplanted within a 150 nautical mile (NM) radius.\n\n'
                '• Active Cohort: $cohortText\n'
                '• Data Source: $syncStatus\n'
                '$viewingText'
                '$historyText'
                '• 150 Nautical Miles = ~172.6 statute miles (277.8 km)\n'
                '• Most exception scores are set from the MMaT of the donor hospital where the match is run (e.g. MMaT − 3), so the same candidate can carry a different score on different offers.\n\n'
                'Color the map by (layers button)\n'
                '• Circles: one translucent 150 NM circle per donor-hospital location; where circles overlap, higher bands are drawn on top.\n'
                '• Nearest: each area takes the band of the closest donor-hospital location within 150 NM, so every colored point shows one location\'s published band.\n'
                '• Hospital pins: one dot per donor-hospital location, colored by its band. Tap a pin for its score and history.',
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.sync, size: 16),
            label: const Text('Check for Updates'),
            onPressed: () async {
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Checking GitHub for latest OPTN MMaT cohort...'),
                  duration: Duration(seconds: 2),
                ),
              );
              final res = await service.checkForUpdates();
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(res.message),
                  behavior: SnackBarBehavior.floating,
                  duration: const Duration(seconds: 4),
                ),
              );
              if (res.updated) {
                _loadData();
              }
            },
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final legendExpanded = _legendExpanded(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Regional MMaT Heatmap',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        centerTitle: true,
        actions: [
          IconButton(
            icon: const Icon(Icons.search),
            tooltip: 'Search hospitals or cities',
            onPressed: _allHospitals.isEmpty ? null : _showHospitalSearch,
          ),
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: 'OPTN Policy Info',
            onPressed: _showInfoDialog,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 16),
                  Text('Loading OPTN MMaT dataset (5,887 hospitals)...'),
                ],
              ),
            )
          : _errorMessage != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _errorMessage!,
                      style: const TextStyle(color: Colors.red),
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : Stack(
                  children: [
                    // The Map Canvas
                    FlutterMap(
                      mapController: _mapController,
                      options: MapOptions(
                        initialCenter:
                            _hasLocation ? _currentLocation : _usaCenter,
                        initialZoom:
                            _hasLocation ? _initialZoom : _usaOverviewZoom,
                        minZoom: 3.0,
                        maxZoom: 16.0,
                        onMapReady: () {
                          _mapReady = true;
                          _recenter();
                          _updatePinScale();
                        },
                        onPositionChanged: (camera, hasGesture) {
                          if (hasGesture) _userMovedMap = true;
                          // ValueNotifier only notifies when the step changes.
                          _updatePinScale();
                        },
                      ),
                      children: [
                        // CARTO basemap (OpenStreetMap data)
                        TileLayer(
                          urlTemplate: MapTilesConfig.urlTemplate(
                              _basemapStyle, brightness),
                          retinaMode: RetinaMode.isHighDensity(context),
                          userAgentPackageName: 'com.bookmarc.meldcalculator',
                        ),

                        // 150 NM radius heatmap. Listens to the cohort
                        // notifier directly, so switching cohorts rebuilds
                        // only this layer; the tile layer is untouched.
                        if (_heatStyle != _HeatStyle.off)
                          ValueListenableBuilder<int>(
                            key: const ValueKey('mmat-radius'),
                            valueListenable: _cohortIndex,
                            builder: (context, index, child) {
                              final cohort = _activeCohort;
                              // Identity of the data source as well as its
                              // date, so a reload (OTA update) that keeps the
                              // same date and filter still refreshes.
                              final transitionKey =
                                  '${identityHashCode(cohort ?? _allGroups)}'
                                  '|${cohort?.cohortDate ?? 'active'}'
                                  '|$_scoreFilterMin';
                              if (_heatStyle == _HeatStyle.nearest) {
                                return MmatNearestLocationLayer(
                                  transitionKey: transitionKey,
                                  groups: _filteredGroups,
                                  colorForScore: MmatHeatmapView.getScoreColor,
                                );
                              }
                              return _CohortRadiusLayer(
                                transitionKey: transitionKey,
                                groups: _filteredGroups,
                                duration: _isScrubbing
                                    ? _CohortRadiusLayer.scrubDuration
                                    : _CohortRadiusLayer.stepDuration,
                              );
                            },
                          ),

                        // Interactive Center Markers
                        if (_showMarkers)
                          ListenableBuilder(
                            key: const ValueKey('mmat-pins'),
                            listenable: _pinInputs,
                            builder: (context, child) {
                              // Zoomed out, pins get smaller and their white
                              // ring thinner, so overlapping pins read as
                              // color rather than white outline.
                              final t = _pinScale.value;
                              double lerp(double a, double b) => a + (b - a) * t;
                              // White ring: none while the whole country is
                              // in view (zoom ≤ 4.5), full 1.5 pt by zoom 7.5.
                              final ring = ((t - _pinRingStart) /
                                          (1 - _pinRingStart))
                                      .clamp(0.0, 1.0) *
                                  1.5;
                              return MarkerLayer(
                                markers: _ascending(_filteredGroups).map((g) {
                                  final color = _getDisplayColor(g.representativeScore);
                                  final isSelected = _selectedGroup != null &&
                                      (_selectedGroup!.latitude - g.latitude).abs() < 0.001 &&
                                      (_selectedGroup!.longitude - g.longitude).abs() < 0.001;
                                  // Small dot inside a larger transparent tap
                                  // target; the score lives in the detail sheet.
                                  final dot =
                                      isSelected ? lerp(14, 18) : lerp(8, 12);
                                  return Marker(
                                    point: LatLng(g.latitude, g.longitude),
                                    width: 32,
                                    height: 32,
                                    child: Semantics(
                                      button: true,
                                      selected: isSelected,
                                      label:
                                          '${g.city}, ${g.state}, MMaT ${g.representativeScore}',
                                      child: GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: () => _onGroupTapped(g),
                                        child: Center(
                                          child: Container(
                                            width: dot,
                                            height: dot,
                                            decoration: BoxDecoration(
                                              color: color,
                                              shape: BoxShape.circle,
                                              // A zero-width BorderSide still
                                              // draws a hairline, so omit it.
                                              border: isSelected
                                                  ? Border.all(
                                                      color: Colors.amberAccent,
                                                      width: lerp(2, 3))
                                                  : ring < 0.1
                                                      ? null
                                                      : Border.all(
                                                          color: Colors.white,
                                                          width: ring),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.black.withAlpha(
                                                      lerp(45, 70).round()),
                                                  blurRadius: isSelected
                                                      ? lerp(4, 6)
                                                      : lerp(1, 2),
                                                  offset: Offset(0, lerp(0.5, 1)),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                }).toList(),
                              );
                            },
                          ),

                        // Current Location Marker
                        if (_hasLocation)
                          MarkerLayer(
                            markers: [
                              Marker(
                                point: _currentLocation,
                                width: 24,
                                height: 24,
                                child: Tooltip(
                                  message: widget.meldScore == null
                                      ? 'Current Location'
                                      : 'Current Location · MELD 3.0 ${widget.meldScore}',
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: _locationColor,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                          color: Colors.white, width: 2.5),
                                      boxShadow: [
                                        BoxShadow(
                                          color: _locationColor.withAlpha(120),
                                          blurRadius: 8,
                                          spreadRadius: 2,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),

                    // Score filter. Fixed thresholds matching the fixed
                    // color bands, so a filter means the same thing in every
                    // cohort. Display options live in the Map layers sheet.
                    Positioned(
                      top: 10,
                      left: 12,
                      right: 12,
                      child: Center(child: _buildScoreFilter(cs)),
                    ),

                    // Bottom controls: legend and quick actions, with the
                    // time-machine panel docked beneath once history loads.
                    // Empty space in this column passes touches to the map.
                    // AnimatedSize (top-aligned, unclipped) lets the legend
                    // and buttons glide up as the panel arrives, or as the
                    // legend expands, instead of jumping.
                    AnimatedPositioned(
                      duration: Duration(milliseconds: reduceMotion ? 0 : 320),
                      curve: Curves.easeOutCubic,
                      left: 12,
                      right: 12,
                      bottom: _timeline != null ? 32 : 36,
                      child: AnimatedSize(
                        duration: Duration(milliseconds: reduceMotion ? 0 : 420),
                        curve: Curves.easeOutCubic,
                        alignment: Alignment.topCenter,
                        clipBehavior: Clip.none,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                // Flexible so a large-text legend wraps instead
                                // of overflowing into the buttons.
                                Flexible(
                                  child: Padding(
                                    padding: const EdgeInsets.only(left: 4),
                                    child: _buildLegendCard(cs,
                                        expanded: legendExpanded),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Padding(
                                  padding: const EdgeInsets.only(right: 4),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Semantics(
                                        toggled: _showMarkers,
                                        child: FloatingActionButton.small(
                                          heroTag: 'toggle_pins',
                                          tooltip: _showMarkers
                                              ? 'Hide hospital pins'
                                              : 'Show hospital pins',
                                          backgroundColor: _showMarkers
                                              ? cs.primary
                                              : null,
                                          foregroundColor: _showMarkers
                                              ? cs.onPrimary
                                              : null,
                                          onPressed: () =>
                                              _setShowPins(!_showMarkers),
                                          child: Icon(_showMarkers
                                              ? Icons.place
                                              : Icons.place_outlined),
                                        ),
                                      ),
                                      const SizedBox(height: 8),
                                      FloatingActionButton.small(
                                        heroTag: 'map_layers',
                                        tooltip: 'Map layers',
                                        onPressed: _showLayersSheet,
                                        child: const Icon(Icons.layers_outlined),
                                      ),
                                      const SizedBox(height: 8),
                                      FloatingActionButton.small(
                                        heroTag: 'recenter_loc',
                                        tooltip: 'Center on My Location (1200 mi)',
                                        onPressed: _onMyLocationPressed,
                                        child: const Icon(Icons.my_location),
                                      ),
                                      const SizedBox(height: 8),
                                      FloatingActionButton.small(
                                        heroTag: 'zoom_in',
                                        tooltip: 'Zoom in',
                                        onPressed: () {
                                          final z = _mapController.camera.zoom + 1.0;
                                          _mapController.move(
                                              _mapController.camera.center, z);
                                        },
                                        child: const Icon(Icons.add),
                                      ),
                                      const SizedBox(height: 8),
                                      FloatingActionButton.small(
                                        heroTag: 'zoom_out',
                                        tooltip: 'Zoom out',
                                        onPressed: () {
                                          final z = _mapController.camera.zoom - 1.0;
                                          _mapController.move(
                                              _mapController.camera.center, z);
                                        },
                                        child: const Icon(Icons.remove),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            if (_timeline != null) ...[
                              const SizedBox(height: 12),
                              _PanelEntrance(
                                child: _TimeMachinePanel(
                                  timeline: _timeline!,
                                  collapsed: _timeMachineCollapsed,
                                  onToggleCollapsed: _toggleTimeMachine,
                                  inEffectDate: _inEffectDate,
                                  cohortIndex: _cohortIndex,
                                  isPlaying: _isPlaying,
                                  onSelect: _selectCohort,
                                  onTogglePlay: _togglePlayback,
                                  onScrubStart: _onScrubStart,
                                  onScrubEnd: _onScrubEnd,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),

                    // Map data attribution (required by OpenStreetMap and
                    // CARTO; must stay visible)
                    Positioned(
                      bottom: 6,
                      right: 8,
                      child: _buildAttribution(cs),
                    ),
                  ],
                ),
    );
  }

  Widget _buildAttribution(ColorScheme cs) {
    final style = TextStyle(fontSize: 10, color: cs.onSurface.withAlpha(200));
    final linkStyle = style.copyWith(decoration: TextDecoration.underline);
    Widget link(String text, Uri uri) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => launchUrl(uri, mode: LaunchMode.externalApplication),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Text(text, style: linkStyle),
          ),
        );
    return Semantics(
      label: 'Map data © OpenStreetMap contributors, © CARTO',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: cs.surface.withAlpha(210),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('© ', style: style),
            link('OpenStreetMap contributors', MapTilesConfig.osmCopyrightUri),
            Text('  © ', style: style),
            link('CARTO', MapTilesConfig.cartoAttributionUri),
          ],
        ),
      ),
    );
  }

  /// All / MMaT ≥ 31 / MMaT ≥ 34: pick one, so a segmented control.
  Widget _buildScoreFilter(ColorScheme cs) {
    Widget segment(String text, String semantics) => Semantics(
          label: semantics,
          excludeSemantics: true,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Text(text, style: const TextStyle(fontSize: 13)),
          ),
        );
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(9),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withAlpha(45),
              blurRadius: 6,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: CupertinoSlidingSegmentedControl<int>(
          groupValue: _scoreFilterMin,
          backgroundColor: cs.surfaceContainerHighest.withAlpha(240),
          thumbColor: cs.surface,
          onValueChanged: (v) {
            if (v != null) setState(() => _scoreFilterMin = v);
          },
          children: {
            0: segment('All', 'All hospitals'),
            31: segment('MMaT ≥ 31', 'Hospitals with MMaT 31 or higher'),
            34: segment('MMaT ≥ 34', 'Hospitals with MMaT 34 or higher'),
          },
        ),
      ),
    );
  }

  Widget _buildLegendCard(ColorScheme cs, {required bool expanded}) {
    final noteStyle = TextStyle(
      fontSize: 10,
      fontStyle: FontStyle.italic,
      color: cs.onSurface.withAlpha(150),
    );
    // Clamped so very large accessibility text sizes still leave room for
    // the map; the rows wrap rather than overflow.
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.5,
      child: Card(
        elevation: 4,
        color: cs.surface.withAlpha(235),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(
                button: true,
                expanded: expanded,
                child: InkWell(
                  onTap: () =>
                      setState(() => _legendExpandedOverride = !expanded),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Flexible(
                        child: Text(
                          'MMaT Legend',
                          style: TextStyle(
                              fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        expanded
                            ? Icons.keyboard_arrow_down
                            : Icons.keyboard_arrow_up,
                        size: 16,
                      ),
                    ],
                  ),
                ),
              ),
              if (expanded) ...[
                const SizedBox(height: 6),
                // Fixed bands, identical for every cohort (see getScoreColor).
                _buildLegendRow('≥ 34', 'Very high', const Color(0xFFC62828)),
                _buildLegendRow('32–33', 'High', const Color(0xFFFF7043)),
                _buildLegendRow('31', 'Intermediate', const Color(0xFFFBC02D)),
                _buildLegendRow('30', 'Moderate', const Color(0xFF00897B)),
                _buildLegendRow('< 30', 'Lower', const Color(0xFF1976D2)),
                if (_hasLocation && widget.meldScore != null) ...[
                  const SizedBox(height: 2),
                  _buildYouLegendRow(widget.meldScore!),
                ],
                const SizedBox(height: 4),
                Text('Same scale for every cohort', style: noteStyle),
                Text(
                  switch (_heatStyle) {
                    _HeatStyle.circles => '150 NM circles · higher bands on top',
                    _HeatStyle.nearest => 'Nearest hospital within 150 NM',
                    _HeatStyle.off => 'Pins colored by MMaT band',
                  },
                  style: noteStyle,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// Location dot color: the band of the last calculated MELD 3.0, or the
  /// system blue when the map was opened without one.
  Color get _locationColor => widget.meldScore == null
      ? const Color(0xFF007AFF)
      : MmatHeatmapView.getScoreColor(widget.meldScore!);

  /// Legend key for the location dot, drawn like the dot itself.
  Widget _buildYouLegendRow(int score) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 12,
            height: 12,
            decoration: BoxDecoration(
              color: _locationColor,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 2),
              boxShadow: [
                BoxShadow(color: Colors.black.withAlpha(60), blurRadius: 2),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              'You · MELD 3.0 $score',
              style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLegendRow(String range, String label, Color color) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 12,
            height: 12,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              '$range ($label)',
              style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}

/// Search delegate for finding hospitals by name, city, or state.
class _HospitalSearchDelegate extends SearchDelegate<MmatHospital?> {
  final List<MmatHospital> hospitals;
  final ValueChanged<MmatHospital> onSelected;

  /// Shown above the results when [hospitals] come from a historical cohort.
  final String? historicalNote;

  _HospitalSearchDelegate({
    required this.hospitals,
    required this.onSelected,
    this.historicalNote,
  });

  @override
  List<Widget>? buildActions(BuildContext context) {
    return [
      if (query.isNotEmpty)
        IconButton(icon: const Icon(Icons.clear), onPressed: () => query = ''),
    ];
  }

  @override
  Widget? buildLeading(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.arrow_back),
      onPressed: () => close(context, null),
    );
  }

  @override
  Widget buildResults(BuildContext context) => _buildSearchResults(context);

  @override
  Widget buildSuggestions(BuildContext context) => _buildSearchResults(context);

  Widget _buildSearchResults(BuildContext context) {
    final q = query.trim().toLowerCase();
    final results = q.isEmpty
        ? hospitals.take(20).toList()
        : hospitals
            .where((h) =>
                h.name.toLowerCase().contains(q) ||
                h.city.toLowerCase().contains(q) ||
                h.state.toLowerCase() == q ||
                h.code.toLowerCase().contains(q))
            .take(50)
            .toList();

    final note = historicalNote;
    final lead = note == null ? 0 : 1;
    return ListView.builder(
      itemCount: results.length + lead,
      itemBuilder: (ctx, index) {
        if (index < lead) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: _HistoricalBanner(text: note ?? ''),
          );
        }
        final h = results[index - lead];
        final color = MmatHeatmapView.getScoreColor(h.medianMeld);
        return ListTile(
          dense: true,
          title: Text(h.name, style: const TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text('${h.city}, ${h.state} • Code: ${h.code}'),
          trailing: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: color.withAlpha(35),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: color.withAlpha(120)),
            ),
            child: Text(
              '${h.medianMeld}',
              style: TextStyle(fontWeight: FontWeight.bold, color: color),
            ),
          ),
          onTap: () {
            close(context, h);
            onSelected(h);
          },
        );
      },
    );
  }
}


// ── Time machine: heatmap layer ─────────────────────────────────────────────

/// A radius circle at one map location, fading between two opacities during
/// a cohort transition.
class _RadiusSpot {
  const _RadiusSpot(
      this.key, this.point, this.color, this.band, this.from, this.to);

  /// [MmatLocationGroup.key] of the location.
  final String key;
  final LatLng point;
  final Color color;

  /// [MmatHeatmapView.scoreBand] of the location; circles are drawn in
  /// ascending band order.
  final int band;

  /// Opacity at the start / end of the current transition (0–1).
  final double from;
  final double to;

  double opacityAt(double t) => from + (to - from) * t;

  _RadiusSpot fading(double from, double to) =>
      _RadiusSpot(key, point, color, band, from, to);

  /// [spots] in drawing order: lowest band first, so higher bands end up on
  /// top. flutter_map's CirclePainter batches fills by color in the order
  /// colors first appear, so this fixes the band order on screen.
  static List<_RadiusSpot> ascending(Iterable<_RadiusSpot> spots) =>
      spots.toList()..sort((a, b) => a.band.compareTo(b.band));
}

/// The 150 NM MMaT radius heatmap, animated between cohorts.
///
/// When [transitionKey] changes, the new groups are diffed by location
/// against what is currently on screen. Circles whose color band is
/// unchanged stay put; only locations whose band changed (or that appeared
/// or disappeared) cross-fade, which keeps the eye on what actually moved.
///
/// The diff starts from the opacities on screen at that moment, so a
/// transition that interrupts another (scrubbing, playback) continues
/// smoothly instead of popping.
///
/// Rendering uses two [CircleLayer]s, each behind its own
/// [RepaintBoundary]: the settled circles, whose painter re-runs only when
/// the camera moves or the settled set changes, and (during a transition
/// only) the fading circles, which repaint every animation frame. flutter_map
/// 8.3's CirclePainter groups circles by color and pixel radius, but with
/// `useRadiusInMeter` the pixel radius varies with latitude and each
/// translucent circle's border is its own drawCircle, so little batching
/// happens; the saving here is not repainting the static circles per frame.
class _CohortRadiusLayer extends StatefulWidget {
  const _CohortRadiusLayer({
    required this.transitionKey,
    required this.groups,
    this.duration = stepDuration,
  });

  /// Cross-fade for a normal cohort change (tap, playback step).
  static const Duration stepDuration = Duration(milliseconds: 560);

  /// Short cross-fade while the user drags the scrubber.
  static const Duration scrubDuration = Duration(milliseconds: 160);

  /// Identifies what [groups] represents (data source + cohort + filter). A
  /// change in key, not list identity, triggers a transition, so unrelated
  /// rebuilds of the parent never restart the animation.
  final String transitionKey;
  final List<MmatLocationGroup> groups;

  /// Length of the transition started by the next key change.
  final Duration duration;

  @override
  State<_CohortRadiusLayer> createState() => _CohortRadiusLayerState();
}

class _CohortRadiusLayerState extends State<_CohortRadiusLayer>
    with SingleTickerProviderStateMixin {
  static const double _fillAlpha = 21 / 255;
  static const double _borderAlpha = 68 / 255;

  /// Opacities below this are treated as gone when a transition is
  /// interrupted.
  static const double _invisible = 0.004;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
    value: 1,
  )..addStatusListener(_onStatusChanged);
  late final CurvedAnimation _progress =
      CurvedAnimation(parent: _controller, curve: Curves.easeInOutCubic);

  /// Locations drawn at full opacity and not animating, by key.
  Map<String, _RadiusSpot> _stableSpots = const {};

  /// Circles for [_stableSpots]. Rebuilt only when that set changes, so the
  /// static layer's CirclePainter (which compares list identity in
  /// shouldRepaint) does not repaint during a transition.
  List<CircleMarker> _stable = const [];

  /// Locations fading in or out; drawn above [_stable].
  List<_RadiusSpot> _animating = const [];

  static CircleMarker _circle(LatLng point, Color color, double opacity) {
    return CircleMarker(
      point: point,
      radius: MmatHospital.allocationRadiusMeters,
      useRadiusInMeter: true,
      color: color.withValues(alpha: _fillAlpha * opacity),
      borderColor: color.withValues(alpha: _borderAlpha * opacity),
      borderStrokeWidth: 0.8,
    );
  }

  static _RadiusSpot _spotOf(MmatLocationGroup g) => _RadiusSpot(
        g.key,
        LatLng(g.latitude, g.longitude),
        MmatHeatmapView.getScoreColor(g.representativeScore),
        MmatHeatmapView.scoreBand(g.representativeScore),
        1,
        1,
      );

  static List<CircleMarker> _circlesOf(Iterable<_RadiusSpot> spots) => [
        for (final s in _RadiusSpot.ascending(spots))
          _circle(s.point, s.color, 1)
      ];

  @override
  void initState() {
    super.initState();
    _stableSpots = {for (final g in widget.groups) g.key: _spotOf(g)};
    _stable = _circlesOf(_stableSpots.values);
  }

  @override
  void didUpdateWidget(covariant _CohortRadiusLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.transitionKey == widget.transitionKey) return;
    _transitionTo(widget.groups);
  }

  void _transitionTo(List<MmatLocationGroup> groups) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduceMotion) {
      _stableSpots = {for (final g in groups) g.key: _spotOf(g)};
      _stable = _circlesOf(_stableSpots.values);
      _animating = const [];
      _controller.value = 1;
      return;
    }

    // Everything visible right now, by location, at its current opacity.
    final t = _progress.value;
    final onScreen = <String, List<_RadiusSpot>>{};
    for (final entry in _stableSpots.entries) {
      onScreen[entry.key] = [entry.value];
    }
    for (final s in _animating) {
      final o = s.opacityAt(t);
      if (o > _invisible) {
        (onScreen[s.key] ??= <_RadiusSpot>[]).add(s.fading(o, o));
      }
    }

    final stable = <String, _RadiusSpot>{};
    final animating = <_RadiusSpot>[];
    for (final g in groups) {
      final target = _spotOf(g);
      final current = onScreen.remove(g.key) ?? const <_RadiusSpot>[];
      _RadiusSpot? match;
      for (final s in current) {
        if (match == null && s.color == target.color) {
          match = s;
        } else {
          animating.add(s.fading(s.to, 0));
        }
      }
      if (match != null && match.to >= 1 && current.length == 1) {
        stable[g.key] = target;
      } else {
        // Fade in from wherever this color already is (0 if absent).
        animating.add(target.fading(match?.to ?? 0.0, 1));
      }
    }
    // Locations absent from the new groups fade out.
    for (final spots in onScreen.values) {
      for (final s in spots) {
        animating.add(s.fading(s.to, 0));
      }
    }

    _stableSpots = stable;
    _stable = _circlesOf(stable.values);
    _animating = _RadiusSpot.ascending(animating);
    _controller.duration = widget.duration;
    if (animating.isEmpty) {
      _controller.value = 1;
    } else {
      _controller.forward(from: 0);
    }
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        _animating.isNotEmpty &&
        mounted) {
      setState(_settle);
    }
  }

  /// Folds finished arrivals into the static set and drops finished
  /// departures, so the steady state is one cached list.
  void _settle() {
    if (_animating.isEmpty) return;
    final stable = Map<String, _RadiusSpot>.of(_stableSpots);
    for (final s in _animating) {
      if (s.to >= 1) stable[s.key] = s.fading(1, 1);
    }
    _stableSpots = stable;
    _stable = _circlesOf(stable.values);
    _animating = const [];
  }

  @override
  void dispose() {
    _progress.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // A Stack of two CircleLayers is fine as a FlutterMap child: each
    // CircleLayer sizes itself to the camera via MobileLayerTransformer's
    // OverflowBox, whatever the (loose) constraints from this Stack.
    return Stack(
      children: [
        RepaintBoundary(child: CircleLayer(circles: _stable)),
        if (_animating.isNotEmpty)
          RepaintBoundary(
            child: AnimatedBuilder(
              animation: _progress,
              builder: (context, child) {
                final t = _progress.value;
                return CircleLayer(
                  circles: [
                    for (final s in _animating)
                      _circle(s.point, s.color, s.opacityAt(t)),
                  ],
                );
              },
            ),
          ),
      ],
    );
  }
}

// ── Time machine: frosted-glass control panel ───────────────────────────────

String _formatCount(int n) {
  final digits = n.toString();
  final out = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}

/// Slides the panel up into place the first time it appears. (Opacity is
/// deliberately not animated: an opacity layer would starve the panel's
/// BackdropFilter of the map behind it, so the glass would flash blank.)
class _PanelEntrance extends StatelessWidget {
  const _PanelEntrance({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: reduceMotion ? 1 : 0, end: 1),
      duration: const Duration(milliseconds: 520),
      curve: Curves.easeOutCubic,
      builder: (context, v, child) => Transform.translate(
        offset: Offset(0, (1 - v) * 32),
        child: child,
      ),
      child: child,
    );
  }
}

/// Whether a cohort is the one the app uses as in effect, older, or newer.
enum _CohortStatus { inEffect, historical, newer }

/// Compares `YYYY-MM` dates, which order correctly as strings.
_CohortStatus _cohortStatus(String cohortDate, String inEffectDate) {
  final c = cohortDate.compareTo(inEffectDate);
  if (c == 0) return _CohortStatus.inEffect;
  return c < 0 ? _CohortStatus.historical : _CohortStatus.newer;
}

/// Floating frosted-glass panel for choosing the OPTN cohort on the map.
///
/// Rebuilds from [cohortIndex] / [isPlaying] on its own; the map does not.
class _TimeMachinePanel extends StatelessWidget {
  const _TimeMachinePanel({
    required this.timeline,
    required this.inEffectDate,
    required this.cohortIndex,
    required this.isPlaying,
    required this.onSelect,
    required this.onTogglePlay,
    required this.collapsed,
    required this.onToggleCollapsed,
    this.onScrubStart,
    this.onScrubEnd,
  });

  final MmatTimeline timeline;

  /// Folded to the title row: cohort, status and play stay visible.
  final bool collapsed;
  final VoidCallback onToggleCollapsed;

  /// `Cohort_Date` of the dataset the app uses as in effect.
  final String inEffectDate;
  final ValueListenable<int> cohortIndex;
  final ValueListenable<bool> isPlaying;
  final ValueChanged<int> onSelect;
  final VoidCallback onTogglePlay;
  final VoidCallback? onScrubStart;
  final VoidCallback? onScrubEnd;

  static const double _radius = 22;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(_radius);

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: DecoratedBox(
        // A light, tight shadow: a heavy one shows through the translucent
        // glass and muddies it.
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.20 : 0.08),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: radius,
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    cs.surface.withValues(alpha: isDark ? 0.66 : 0.78),
                    cs.surface.withValues(alpha: isDark ? 0.52 : 0.64),
                  ],
                ),
                border: Border.all(
                  color: Colors.white.withValues(alpha: isDark ? 0.10 : 0.65),
                  width: 0.8,
                ),
              ),
              // Transparent Material so ink ripples paint on the glass, not
              // on the Scaffold underneath it.
              child: Material(
                type: MaterialType.transparency,
                child: Padding(
                  // Top/right are tighter because the play button's 44 pt
                  // hit area already carries its own space.
                  padding: EdgeInsets.fromLTRB(16, 4, 6, collapsed ? 4 : 12),
                  child: ValueListenableBuilder<int>(
                    valueListenable: cohortIndex,
                    builder: (context, index, _) =>
                        _buildContent(context, cs, isDark, index),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context, ColorScheme cs, bool isDark, int index) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final safeIndex = index.clamp(0, timeline.length - 1);
    final cohort = timeline.cohorts[safeIndex];
    final previous = timeline.previousOf(cohort);
    final status = _cohortStatus(cohort.cohortDate, inEffectDate);
    final delta = previous == null ? null : cohort.meanScore - previous.meanScore;
    final secondary = cs.onSurface.withValues(alpha: 0.62);
    const tabular = [FontFeature.tabularFigures()];
    final statusText = switch (status) {
      _CohortStatus.inEffect => ', currently in effect',
      _CohortStatus.historical => ', historical, not currently in effect',
      _CohortStatus.newer => ', newer than the dataset in use',
    };

    return Semantics(
      container: true,
      label: 'MMaT time machine. Showing scores effective ${cohort.longLabel}'
          '$statusText.',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // The whole title row folds and unfolds the card; the play
              // button keeps its own tap target.
              Expanded(
                child: Semantics(
                  button: true,
                  expanded: !collapsed,
                  onTapHint: collapsed ? 'Expand' : 'Collapse',
                  child: InkWell(
                    onTap: onToggleCollapsed,
                    borderRadius: BorderRadius.circular(10),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 44),
                      child: Row(
                        children: [
                          // Loose flex children: each takes its natural width
                          // and truncates only when large text runs out of room.
                          Expanded(
                            child: Row(
                              children: [
                                Icon(CupertinoIcons.clock,
                                    size: 13, color: cs.primary),
                                const SizedBox(width: 5),
                                // Folded, the date takes the title's place:
                                // the clock icon still marks the card.
                                if (!collapsed)
                                  Flexible(
                                    child: Text(
                                      'TIME MACHINE',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: 1.1,
                                        color: secondary,
                                      ),
                                    ),
                                  ),
                                SizedBox(width: collapsed ? 2 : 8),
                                if (collapsed) ...[
                                  Flexible(
                                    child: Text(
                                      cohort.longLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 15,
                                        letterSpacing: -0.2,
                                        fontWeight: FontWeight.w700,
                                        color: cs.onSurface,
                                        fontFeatures: tabular,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                _StatusPill(status: status),
                              ],
                            ),
                          ),
                          Icon(
                            collapsed
                                ? CupertinoIcons.chevron_up
                                : CupertinoIcons.chevron_down,
                            size: 14,
                            color: secondary,
                          ),
                          const SizedBox(width: 2),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              _PlayButton(isPlaying: isPlaying, onPressed: onTogglePlay),
            ],
          ),
          if (!collapsed) ...[
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: Duration(milliseconds: reduceMotion ? 0 : 240),
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      layoutBuilder: (current, previous) => Stack(
                        alignment: Alignment.centerLeft,
                        children: [...previous, if (current != null) current],
                      ),
                      transitionBuilder: (child, animation) => FadeTransition(
                        opacity: animation,
                        child: SlideTransition(
                          position: Tween<Offset>(
                            begin: const Offset(0, 0.25),
                            end: Offset.zero,
                          ).animate(animation),
                          child: child,
                        ),
                      ),
                      child: Text(
                        cohort.longLabel,
                        key: ValueKey(cohort.cohortDate),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.4,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                  ),
                  Text('Mean ', style: TextStyle(fontSize: 11.5, color: secondary)),
                  Text(
                    cohort.meanScore.toStringAsFixed(1),
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                      fontFeatures: tabular,
                    ),
                  ),
                  if (delta != null && previous != null) ...[
                    const SizedBox(width: 6),
                    _DeltaBadge(delta: delta, since: previous.shortLabel),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 2),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Text(
                '${cohort.beginDate} – ${cohort.endDate} cohort  ·  '
                '${_formatCount(cohort.hospitals.length)} donor hospitals',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: secondary, fontFeatures: tabular),
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _CohortSelector(
                timeline: timeline,
                index: safeIndex,
                isDark: isDark,
                onSelect: onSelect,
                onScrubStart: onScrubStart,
                onScrubEnd: onScrubEnd,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// iOS sliding segmented control for a handful of cohorts; past five it
/// becomes a snapping scrubber with year markers, so the control scales as
/// OPTN keeps publishing twice a year.
class _CohortSelector extends StatelessWidget {
  const _CohortSelector({
    required this.timeline,
    required this.index,
    required this.isDark,
    required this.onSelect,
    this.onScrubStart,
    this.onScrubEnd,
  });

  final MmatTimeline timeline;

  /// Already clamped to the timeline.
  final int index;
  final bool isDark;
  final ValueChanged<int> onSelect;
  final VoidCallback? onScrubStart;
  final VoidCallback? onScrubEnd;

  static const int _maxSegments = 5;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const tabular = [FontFeature.tabularFigures()];

    if (timeline.length <= _maxSegments) {
      return SizedBox(
        width: double.infinity,
        child: CupertinoSlidingSegmentedControl<int>(
          groupValue: index,
          thumbColor: isDark ? const Color(0xFF636366) : Colors.white,
          backgroundColor: cs.onSurface.withValues(alpha: isDark ? 0.16 : 0.08),
          padding: const EdgeInsets.all(3),
          onValueChanged: (v) {
            if (v != null) onSelect(v);
          },
          children: {
            for (var i = 0; i < timeline.length; i++)
              i: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  timeline.cohorts[i].shortLabel,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: i == index ? FontWeight.w700 : FontWeight.w500,
                    color: cs.onSurface.withValues(alpha: i == index ? 1 : 0.7),
                    fontFeatures: tabular,
                  ),
                ),
              ),
          },
        ),
      );
    }

    return _CohortScrubber(
      timeline: timeline,
      index: index,
      onSelect: onSelect,
      onScrubStart: onScrubStart,
      onScrubEnd: onScrubEnd,
    );
  }
}

/// Snapping scrubber for longer timelines: one tick per cohort, a thumb that
/// snaps to the nearest tick as it is dragged or tapped ([onSelect] plays a
/// selection haptic each time the cohort actually changes), and a year
/// marker under the first cohort of each year.
///
/// Custom-built rather than a Material [Slider] so the year markers sit
/// exactly under their ticks (Slider's track inset depends on its theme and
/// Material version) and so it matches the iOS-styled panel. It exposes
/// slider semantics with increase/decrease actions for VoiceOver.
class _CohortScrubber extends StatefulWidget {
  const _CohortScrubber({
    required this.timeline,
    required this.index,
    required this.onSelect,
    this.onScrubStart,
    this.onScrubEnd,
  });

  final MmatTimeline timeline;
  final int index;
  final ValueChanged<int> onSelect;
  final VoidCallback? onScrubStart;
  final VoidCallback? onScrubEnd;

  @override
  State<_CohortScrubber> createState() => _CohortScrubberState();
}

class _CohortScrubberState extends State<_CohortScrubber> {
  /// Horizontal inset of the first/last tick: half the thumb plus a little.
  static const double _inset = 14;

  /// Height of the draggable track area (a full 44 pt touch target).
  static const double _trackAreaHeight = 44;
  static const double _thumbSize = 24;

  /// Width of a year marker's label box; markers closer than this are
  /// skipped so labels never collide (e.g. on an iPhone SE).
  static const double _markerWidth = 40;

  bool _dragging = false;

  int _indexAt(double dx, double width) {
    final n = widget.timeline.length;
    final usable = width - 2 * _inset;
    if (n < 2 || usable <= 0) return 0;
    final i = ((dx - _inset) / usable * (n - 1)).round();
    return i.clamp(0, n - 1);
  }

  void _select(double dx, double width) => widget.onSelect(_indexAt(dx, width));

  void _startDrag(double dx, double width) {
    setState(() => _dragging = true);
    widget.onScrubStart?.call();
    _select(dx, width);
  }

  void _endDrag() {
    if (!_dragging) return;
    setState(() => _dragging = false);
    widget.onScrubEnd?.call();
  }

  @override
  void dispose() {
    if (_dragging) widget.onScrubEnd?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final timeline = widget.timeline;
    final n = timeline.length;
    final index = widget.index.clamp(0, n - 1);
    final cohort = timeline.cohorts[index];
    final markerStyle = TextStyle(
      fontSize: 11,
      color: cs.onSurface.withValues(alpha: 0.6),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final currentMarkerStyle = markerStyle.copyWith(
      color: cs.primary,
      fontWeight: FontWeight.w700,
    );

    return Semantics(
      container: true,
      slider: true,
      label: 'Cohort',
      value: cohort.longLabel,
      increasedValue: index < n - 1 ? timeline.cohorts[index + 1].longLabel : null,
      decreasedValue: index > 0 ? timeline.cohorts[index - 1].longLabel : null,
      onIncrease: index < n - 1 ? () => widget.onSelect(index + 1) : null,
      onDecrease: index > 0 ? () => widget.onSelect(index - 1) : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final usable = math.max(0.0, width - 2 * _inset);
          double xOf(int i) => n < 2 ? width / 2 : _inset + usable * i / (n - 1);

          // A marker under the first cohort of each year, skipping any that
          // would collide with the previous one.
          final markers = <({double x, String year})>[];
          double? lastX;
          for (var i = 0; i < n; i++) {
            final year = timeline.cohorts[i].cohortDate.substring(0, 4);
            if (i > 0 && timeline.cohorts[i - 1].cohortDate.startsWith(year)) {
              continue;
            }
            final x = xOf(i);
            if (lastX != null && x - lastX < _markerWidth) continue;
            markers.add((x: x, year: year));
            lastX = x;
          }
          final currentYear = cohort.cohortDate.substring(0, 4);

          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                // Semantics come from the slider node above.
                excludeFromSemantics: true,
                onTapUp: (d) => _select(d.localPosition.dx, width),
                onHorizontalDragStart: (d) =>
                    _startDrag(d.localPosition.dx, width),
                onHorizontalDragUpdate: (d) =>
                    _select(d.localPosition.dx, width),
                onHorizontalDragEnd: (_) => _endDrag(),
                onHorizontalDragCancel: _endDrag,
                child: SizedBox(
                  width: width,
                  height: _trackAreaHeight,
                  child: TweenAnimationBuilder<double>(
                    tween: Tween<double>(begin: xOf(index), end: xOf(index)),
                    duration: Duration(
                      milliseconds: reduceMotion ? 0 : (_dragging ? 90 : 200),
                    ),
                    curve: Curves.easeOutCubic,
                    builder: (context, x, _) => Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _ScrubberTrackPainter(
                              count: n,
                              inset: _inset,
                              thumbX: x,
                              activeColor: cs.primary,
                              inactiveColor: cs.onSurface
                                  .withValues(alpha: isDark ? 0.22 : 0.14),
                              tickColor: cs.onSurface
                                  .withValues(alpha: isDark ? 0.45 : 0.32),
                              activeTickColor:
                                  Colors.white.withValues(alpha: 0.85),
                            ),
                          ),
                        ),
                        Positioned(
                          left: x - _thumbSize / 2,
                          top: (_trackAreaHeight - _thumbSize) / 2,
                          child: AnimatedScale(
                            scale: _dragging ? 1.15 : 1,
                            duration: Duration(
                                milliseconds: reduceMotion ? 0 : 120),
                            child: Container(
                              width: _thumbSize,
                              height: _thumbSize,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: isDark
                                    ? const Color(0xFFF2F2F7)
                                    : Colors.white,
                                border: Border.all(
                                  color: Colors.black.withValues(alpha: 0.06),
                                  width: 0.5,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.22),
                                    blurRadius: 6,
                                    offset: const Offset(0, 2),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              ExcludeSemantics(
                child: SizedBox(
                  width: width,
                  height: 16,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      for (final m in markers)
                        Positioned(
                          left: m.x - _markerWidth / 2,
                          width: _markerWidth,
                          top: 0,
                          child: Text(
                            m.year,
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.visible,
                            style: m.year == currentYear
                                ? currentMarkerStyle
                                : markerStyle,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Track, active fill and per-cohort tick dots for [_CohortScrubber].
class _ScrubberTrackPainter extends CustomPainter {
  _ScrubberTrackPainter({
    required this.count,
    required this.inset,
    required this.thumbX,
    required this.activeColor,
    required this.inactiveColor,
    required this.tickColor,
    required this.activeTickColor,
  });

  final int count;
  final double inset;
  final double thumbX;
  final Color activeColor;
  final Color inactiveColor;
  final Color tickColor;
  final Color activeTickColor;

  static const double _trackHeight = 4;
  static const double _tickRadius = 1.75;

  @override
  void paint(Canvas canvas, Size size) {
    final left = inset;
    final right = size.width - inset;
    if (right <= left) return;
    final cy = size.height / 2;
    const r = Radius.circular(_trackHeight / 2);
    const half = _trackHeight / 2;
    final activeRight = math.min(math.max(thumbX, left), right);

    canvas.drawRRect(
      RRect.fromLTRBR(left, cy - half, right, cy + half, r),
      Paint()..color = inactiveColor,
    );
    canvas.drawRRect(
      RRect.fromLTRBR(left, cy - half, activeRight, cy + half, r),
      Paint()..color = activeColor,
    );

    if (count < 2) return;
    final step = (right - left) / (count - 1);
    final inactiveTick = Paint()..color = tickColor;
    final activeTick = Paint()..color = activeTickColor;
    for (var i = 0; i < count; i++) {
      final x = left + step * i;
      canvas.drawCircle(
        Offset(x, cy),
        _tickRadius,
        x <= activeRight ? activeTick : inactiveTick,
      );
    }
  }

  @override
  bool shouldRepaint(_ScrubberTrackPainter oldDelegate) =>
      oldDelegate.count != count ||
      oldDelegate.inset != inset ||
      oldDelegate.thumbX != thumbX ||
      oldDelegate.activeColor != activeColor ||
      oldDelegate.inactiveColor != inactiveColor ||
      oldDelegate.tickColor != tickColor ||
      oldDelegate.activeTickColor != activeTickColor;
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.status});
  final _CohortStatus status;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final (color, text) = switch (status) {
      _CohortStatus.inEffect => (const Color(0xFF2E9D52), 'IN EFFECT'),
      _CohortStatus.historical => (_historicalColor, 'HISTORICAL'),
      _CohortStatus.newer => (const Color(0xFF1E88E5), 'NEWER'),
    };
    return AnimatedContainer(
      duration: Duration(milliseconds: reduceMotion ? 0 : 220),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 9,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.6,
          color: color,
        ),
      ),
    );
  }
}

/// Change in the mean donor-hospital MMaT since the previous cohort.
class _DeltaBadge extends StatelessWidget {
  const _DeltaBadge({required this.delta, required this.since});
  final double delta;
  final String since;

  @override
  Widget build(BuildContext context) {
    final rounded = double.parse(delta.toStringAsFixed(1));
    final up = rounded > 0;
    final flat = rounded == 0;
    final color = flat
        ? Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.55)
        : up
            ? const Color(0xFFE4572E)
            : const Color(0xFF1E88E5);
    final text = flat ? '0.0' : rounded.abs().toStringAsFixed(1);
    return Semantics(
      label: flat
          ? 'Mean unchanged since $since'
          : 'Mean ${up ? 'up' : 'down'} $text since $since',
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.13),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!flat) ...[
              Icon(
                up ? CupertinoIcons.arrow_up_right : CupertinoIcons.arrow_down_right,
                size: 10,
                color: color,
              ),
              const SizedBox(width: 2),
            ],
            Text(
              text,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PlayButton extends StatelessWidget {
  const _PlayButton({required this.isPlaying, required this.onPressed});
  final ValueListenable<bool> isPlaying;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return ValueListenableBuilder<bool>(
      valueListenable: isPlaying,
      builder: (context, playing, _) => Tooltip(
        message: playing ? 'Pause time-lapse' : 'Play time-lapse',
        // 44 × 44 pt hit area (Apple HIG minimum) around a 30 pt visual.
        child: InkResponse(
          onTap: onPressed,
          radius: 22,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Center(
              child: Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: cs.primary.withValues(alpha: 0.13),
                ),
                child: AnimatedSwitcher(
                  duration: Duration(milliseconds: reduceMotion ? 0 : 180),
                  transitionBuilder: (child, a) =>
                      ScaleTransition(scale: a, child: child),
                  child: Icon(
                    playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
                    key: ValueKey(playing),
                    size: 13,
                    color: cs.primary,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One cohort in the detail sheet's "MMaT Over Time" strip.
class _TrendCell extends StatelessWidget {
  const _TrendCell({
    required this.label,
    required this.score,
    required this.previous,
    required this.selected,
  });

  final String label;
  final int? score;
  final int? previous;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = score;
    final color = s == null ? cs.onSurface.withValues(alpha: 0.4) : MmatHeatmapView.getScoreColor(s);
    final p = previous;
    final change = (s != null && p != null) ? s - p : null;
    final changeText = change == null || change == 0
        ? ''
        : ', ${change > 0 ? 'up' : 'down'} ${change.abs()} from previous cohort';
    return Semantics(
      label: s == null
          ? '$label: no donor hospital'
          : '$label: MMaT $s$changeText',
      selected: selected,
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: selected ? color.withValues(alpha: 0.14) : cs.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? color : cs.outlineVariant.withValues(alpha: 0.4),
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Column(
          children: [
            Text(label, style: TextStyle(fontSize: 10.5, color: cs.onSurface.withValues(alpha: 0.65))),
            const SizedBox(height: 2),
            Text(
              s?.toString() ?? '—',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.bold,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            Text(
              change == null || change == 0 ? ' ' : (change > 0 ? '▲$change' : '▼${-change}'),
              style: TextStyle(
                fontSize: 9.5,
                fontWeight: FontWeight.w600,
                color: change == null || change == 0
                    ? Colors.transparent
                    : (change > 0 ? const Color(0xFFE4572E) : const Color(0xFF1E88E5)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Amber used for anything describing a cohort that is no longer in effect.
const Color _historicalColor = Color(0xFFC77700);

/// Notice that the scores on screen are from a past cohort.
class _HistoricalBanner extends StatelessWidget {
  const _HistoricalBanner({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: _historicalColor.withValues(alpha: 0.12),
          border: Border.all(color: _historicalColor.withValues(alpha: 0.45)),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            const Icon(Icons.history, size: 18, color: _historicalColor),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: _historicalColor,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// "MMaT over time" strip for the detail sheet: this location's score in
/// every cohort, with the cohort on screen outlined. Up to five cohorts fill
/// the width; beyond that the strip scrolls horizontally and opens scrolled
/// so the cohort on screen is centred (or the newest, if none is selected).
class _TrendStrip extends StatefulWidget {
  const _TrendStrip({
    required this.history,
    required this.viewingDate,
    required this.viewingLabel,
  });

  final List<({MmatCohort cohort, int? score})> history;
  final String? viewingDate;
  final String viewingLabel;

  @override
  State<_TrendStrip> createState() => _TrendStripState();
}

class _TrendStripState extends State<_TrendStrip> {
  static const int _maxFixedCells = 5;
  static const double _cellWidth = 64;
  static const double _gap = 6;

  ScrollController? _scroll;

  /// Created on first layout, when the viewport width is known, with an
  /// initial offset that brings the selected cohort into view (no jump).
  ScrollController _controllerFor(double viewport) {
    final existing = _scroll;
    if (existing != null) return existing;
    final n = widget.history.length;
    final selected =
        widget.history.indexWhere((h) => h.cohort.cohortDate == widget.viewingDate);
    final content = n * _cellWidth + math.max(0, n - 1) * _gap;
    final maxOffset = math.max(0.0, content - viewport);
    final target = selected < 0
        ? maxOffset
        : selected * (_cellWidth + _gap) + _cellWidth / 2 - viewport / 2;
    final controller = ScrollController(
      initialScrollOffset: math.min(math.max(target, 0.0), maxOffset),
    );
    _scroll = controller;
    return controller;
  }

  @override
  void dispose() {
    _scroll?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final history = widget.history;
    final cells = <Widget>[
      for (var i = 0; i < history.length; i++)
        _TrendCell(
          label: history[i].cohort.shortLabel,
          score: history[i].score,
          previous: i > 0 ? history[i - 1].score : null,
          selected: history[i].cohort.cohortDate == widget.viewingDate,
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'MMaT Over Time',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const Spacer(),
            Text(
              'Viewing ${widget.viewingLabel}',
              style: TextStyle(fontSize: 11, color: cs.onSurface.withValues(alpha: 0.6)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (cells.length <= _maxFixedCells)
          Row(
            children: [
              for (var i = 0; i < cells.length; i++) ...[
                if (i > 0) const SizedBox(width: _gap),
                Expanded(child: cells[i]),
              ],
            ],
          )
        else
          LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              controller: _controllerFor(constraints.maxWidth),
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < cells.length; i++) ...[
                    if (i > 0) const SizedBox(width: _gap),
                    SizedBox(width: _cellWidth, child: cells[i]),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

import 'package:flutter_test/flutter_test.dart';
import 'package:meldcalc/services/mmat_data_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MmatDataService loads and parses mmat_data.csv with coordinates and manifest', () async {
    final service = MmatDataService.instance;
    final hospitals = await service.loadHospitals();

    expect(hospitals.isNotEmpty, true);
    expect(hospitals.length >= 5000, true);

    // Verify first hospital (Providence Alaska Medical Center)
    final first = hospitals.first;
    expect(first.state, 'AK');
    expect(first.city, 'Anchorage');
    expect(first.code, '020001-NMB');
    expect(first.medianMeld >= 6 && first.medianMeld <= 40, true);
    expect(first.latitude > 60.0, true);
    expect(first.longitude < -140.0, true);

    // Verify dynamic cohort getters
    expect(service.cohortBeginDate.isNotEmpty, true);
    expect(service.cohortEndDate.isNotEmpty, true);
    expect(service.cohortYearRange.contains('–'), true);
    expect(service.activeCohortVersion.isNotEmpty, true);

    // Verify groups
    final groups = await service.loadLocationGroups();
    expect(groups.isNotEmpty, true);

    // Verify stats
    final stats = service.getScoreStatistics(hospitals);
    expect(stats.min >= 6, true);
    expect(stats.max <= 40, true);
    expect(stats.average > 20, true);
  });

  test('isVersionNewer handles semantic and cohort version comparisons accurately', () {
    // Two-digit vs single-digit month (lexicographical comparison would fail this)
    expect(MmatDataService.isVersionNewer('2025.10', '2025.9'), isTrue);
    expect(MmatDataService.isVersionNewer('2025.9', '2025.10'), isFalse);

    // Standard semver
    expect(MmatDataService.isVersionNewer('3.0.2', '3.0.1'), isTrue);
    expect(MmatDataService.isVersionNewer('3.1.0', '3.0.1'), isTrue);
    expect(MmatDataService.isVersionNewer('4.0.0', '3.9.9'), isTrue);
    expect(MmatDataService.isVersionNewer('3.0.1', '3.0.1'), isFalse);
    expect(MmatDataService.isVersionNewer('2.9.0', '3.0.1'), isFalse);

    // With prefixes and build metadata
    expect(MmatDataService.isVersionNewer('v3.0.2', '3.0.1'), isTrue);
    expect(MmatDataService.isVersionNewer('3.0.1+2', '3.0.1+1'), isTrue);
  });

  group('MMaT time machine', () {
    const sample =
        'Cohort_Date,state,city,donor_hospital_code,donor_hospital_name,median_meld,cohort_begin_date,cohort_end_date,latitude,longitude\r\n'
        '2026-03,CA,Palo alto,050441-NMB,Stanford health care,33,03/01/2025,02/28/2026,37.4419,-122.143\r\n'
        '2026-03,CA,Palo alto,05VA01-NMB,"Va palo alto, hcs",31,03/01/2025,02/28/2026,37.4419,-122.143\r\n'
        '2025-09,CA,Palo alto,050441-NMB,Stanford health care,32,09/01/2024,08/31/2025,37.4419,-122.143\r\n'
        '2025-09,AK,Nowhere,000000-NMB,No coordinates,30,09/01/2024,08/31/2025,,\r\n';

    test('parses rows, groups them by Cohort_Date and sorts cohorts', () {
      final cohorts = parseHistoricalMmatCsv(sample);
      expect(cohorts.map((c) => c.cohortDate), ['2025-09', '2026-03']);

      final sep = cohorts.first;
      expect(sep.hospitals, hasLength(1), reason: 'row without coordinates is skipped');
      expect(sep.beginDate, '09/01/2024');
      expect(sep.endDate, '08/31/2025');

      final mar = cohorts.last;
      expect(mar.hospitals, hasLength(2));
      expect(mar.hospitals[1].name, 'Va palo alto, hcs', reason: 'quoted comma survives');
      expect(mar.groups, hasLength(1), reason: 'shared coordinate becomes one location');
      expect(mar.groups.single.representativeScore, 33);
      expect(mar.meanScore, closeTo(32.0, 1e-9));
      expect(mar.shortLabel, 'Mar \u201926');
      expect(mar.longLabel, 'March 2026');
    });

    test('timeline lookup, ordering and per-location history', () {
      final timeline = MmatTimeline(parseHistoricalMmatCsv(sample));
      expect(timeline.cohortDates, ['2025-09', '2026-03']);
      expect(timeline['2026-03'], same(timeline.latest));
      expect(timeline.previousOf(timeline.latest)?.cohortDate, '2025-09');
      expect(timeline.previousOf(timeline.cohorts.first), isNull);

      final key = MmatLocationGroup.keyFor(37.4419, -122.143);
      expect(timeline.historyAt(key).map((h) => h.score), [32, 33]);
      expect(timeline.historyAt('0.000,0.000').map((h) => h.score), [null, null]);
    });

    test('Cohort_Date is the month after the cohort ends', () {
      expect(MmatCohort.cohortDateForEndDate('08/31/2026'), '2026-09');
      expect(MmatCohort.cohortDateForEndDate('02/28/2025'), '2025-03');
      expect(MmatCohort.cohortDateForEndDate('02/29/2028'), '2028-03');
      expect(MmatCohort.cohortDateForEndDate('12/31/2026'), '2027-01');
      expect(MmatCohort.cohortDateForEndDate('garbage'), isNull);
      // First donor-hospital table took effect at implementation (2022-06-28).
      expect(MmatCohort.cohortDateForEndDate('02/28/2022'), '2022-06');
    });

    test('rejects a history file missing a required column', () {
      expect(
        () => parseHistoricalMmatCsv('Cohort_Date,state\r\n2026-03,CA\r\n'),
        throwsFormatException,
      );
    });

    test('bundled history covers every published donor-hospital cohort', () async {
      final timeline = await MmatDataService.instance.loadTimeline();
      // OPTN began calculating MMaT around the donor hospital in June 2022;
      // earlier (transplant-program based) tables are intentionally excluded.
      expect(timeline.cohorts.first.cohortDate, '2022-06');
      expect(timeline.cohortDates, [
        '2022-06', '2022-09', '2023-03', '2023-09', '2024-03',
        '2024-09', '2025-03', '2025-09', '2026-03', '2026-09',
      ]);
      for (final c in timeline.cohorts) {
        expect(c.hospitals.length, greaterThanOrEqualTo(5000), reason: c.cohortDate);
        expect(
          c.hospitals.every((h) => h.medianMeld >= 6 && h.medianMeld <= 40),
          isTrue,
          reason: c.cohortDate,
        );
      }
    });
  });
}

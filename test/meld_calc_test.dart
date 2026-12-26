import 'package:flutter_test/flutter_test.dart';
import 'package:meldcalc/models/meld_calculator.dart';

void main() {
  group('MELD Calculator Verification Tests', () {
    void verifyCase(
      String name, {
      required double cr,
      required double inr,
      required double tb,
      required double na,
      required double alb,
      bool dialysis = false,
      bool female = false,
      required int expectedMeld,
      required int expectedNaMeld,
      required int expectedMeld3,
    }) {
      test(name, () {
        final r = MeldCalculator.calculate(
          cr: cr,
          inr: inr,
          tb: tb,
          na: na,
          alb: alb,
          dialysis: dialysis,
          female: female,
        );

        expect(r.meld, expectedMeld, reason: 'MELD mismatch');
        expect(r.nameld, expectedNaMeld, reason: 'Na-MELD mismatch');
        expect(r.meld3, expectedMeld3, reason: 'MELD 3.0 mismatch');
      });
    }

    // ────────────────────────────────────────────────
    // Test 1: All defaults — everything at baseline
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 1: Default values (all normal)',
      cr: 1.0, inr: 1.0, tb: 1.0, na: 140, alb: 3.5,
      expectedMeld: 6,
      expectedNaMeld: 6,
      expectedMeld3: 6,
    );

    // ────────────────────────────────────────────────
    // Test 2: Moderate disease, Male
    // Reference: UNOS MELD calculator / MDCalc
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 2: Moderate disease, Male',
      cr: 1.5, inr: 1.5, tb: 3.0, na: 130, alb: 2.8,
      expectedMeld: 19,
      expectedNaMeld: 24,
      expectedMeld3: 24,
    );

    // ────────────────────────────────────────────────
    // Test 3: Severe disease, Female
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 3: Severe disease, Female',
      cr: 3.0, inr: 3.0, tb: 10.0, na: 125, alb: 2.0,
      female: true,
      expectedMeld: 38,
      expectedNaMeld: 39,
      expectedMeld3: 40,
    );

    // ────────────────────────────────────────────────
    // Test 4: Dialysis case, Male
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 4: Dialysis, Male',
      cr: 2.0, inr: 1.2, tb: 2.0, na: 135, alb: 3.0,
      dialysis: true,
      expectedMeld: 24,
      expectedNaMeld: 25,
      expectedMeld3: 24,
    );

    // ────────────────────────────────────────────────
    // Test 5: Very low values (floor clamping)
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 5: Below-floor values (all clamped to 1.0)',
      cr: 0.5, inr: 0.8, tb: 0.3, na: 145, alb: 4.0,
      expectedMeld: 6,
      expectedNaMeld: 6,
      expectedMeld3: 6,
    );

    // ────────────────────────────────────────────────
    // Test 6: High Cr capping
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 6: High Cr (capped), Male',
      cr: 8.0, inr: 2.0, tb: 5.0, na: 128, alb: 2.5,
      expectedMeld: 34,
      expectedNaMeld: 36,
      expectedMeld3: 36,
    );

    // ────────────────────────────────────────────────
    // Test 7: Female correction only (+1.33)
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 7: Default values, Female (+1.33)',
      cr: 1.0, inr: 1.0, tb: 1.0, na: 140, alb: 3.5,
      female: true,
      expectedMeld: 6,
      expectedNaMeld: 6,
      expectedMeld3: 7,
    );

    // ────────────────────────────────────────────────
    // Test 8: Low albumin impact on MELD 3.0 (alb = 1.5 floor)
    // ────────────────────────────────────────────────
    verifyCase(
      'Test 8: Very low albumin, Male',
      cr: 1.0, inr: 1.0, tb: 1.0, na: 140, alb: 1.5,
      expectedMeld: 6,
      expectedNaMeld: 6,
      expectedMeld3: 10,
    );

    // ────────────────────────────────────────────────
    // Test 9: Kim et al. 2021 Table 4 Benchmark (Low-Risk Male, Albumin > 3.5 capped)
    // Cr=1.2, INR=1.0, TB=2.5, Na=131, Alb=3.8 -> MELD 3.0 = 16
    // ────────────────────────────────────────────────
    test('Test 9: Kim 2021 Table 4 Low-Risk Male (Albumin > 3.5 capped)', () {
      final r = MeldCalculator.calculate(
        cr: 1.2,
        inr: 1.0,
        tb: 2.5,
        na: 131,
        alb: 3.8,
      );
      expect(r.meld3, 16);
    });

    // ────────────────────────────────────────────────
    // Test 10: Reject invalid inputs
    // ────────────────────────────────────────────────
    test('Reject invalid labs instead of substituting normal values', () {
      for (final bad in [0.0, -1.0, double.nan, double.infinity]) {
        expect(() => MeldCalculator.calculate(
          cr: bad, inr: 1, tb: 1, na: 140, alb: 3.5, dialysis: true,
        ), throwsArgumentError);
      }
    });

    test('Historical sodium adjustment starts at rounded MELD 12', () {
      MeldResult score(double cr) => MeldCalculator.calculate(
          cr: cr, inr: 1, tb: 1, na: 125, alb: 3.5);
      expect(score(1).nameld, 6);
      expect(score(1.69).meld, 11);
      expect(score(1.69).nameld, 11);
      expect(score(1.71).meld, 12);
      expect(score(1.71).nameld, 23);
    });

    test('Kim supplement survival equation at MELD 14 and 26', () {
      final low = MeldCalculator.calculate(
          cr: 1, inr: 1.4, tb: 2.5, na: 137, alb: 3.2);
      expect(low.meld3, 14);
      expect(low.survival30, closeTo(99.352, .001));
      expect(low.survival60, closeTo(98.731, .001));
      expect(low.survival90, closeTo(98.137, .001));
      final high = MeldCalculator.calculate(
          cr: 1.5, inr: 1.8, tb: 5.7, na: 133, alb: 2.7);
      expect(high.meld3, 26);
      expect(high.mortality30, closeTo(5.290, .001));
      expect(high.mortality60, closeTo(10.132, .001));
      expect(high.mortality90, closeTo(14.554, .001));
    });

    test('Allocation ceiling leaves the survival model score uncapped', () {
      final r = MeldCalculator.calculate(
          cr: 3, inr: 3, tb: 10, na: 125, alb: 2, female: true);
      expect(r.meld3, 40);
      expect(r.meld3Double.round(), 43);
      expect(r.survival90, closeTo(4.131, .001));
      final extreme = MeldCalculator.calculate(
          cr: 4, inr: 5, tb: 30, na: 125, alb: 2);
      expect([extreme.meld, extreme.nameld, extreme.meld3], [40, 40, 40]);
    });
  });
}

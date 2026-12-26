import 'dart:math';

/// Immutable model representing the results of MELD, MELD-Na, and MELD 3.0 calculations,
/// along with 30-, 60-, and 90-day predicted survival and mortality.
class MeldResult {
  final int meld;
  final int nameld;
  final int meld3;
  final double meldDouble;
  final double meld3Double;
  final double survival30;
  final double survival60;
  final double survival90;

  const MeldResult({
    required this.meld,
    required this.nameld,
    required this.meld3,
    required this.meldDouble,
    required this.meld3Double,
    required this.survival30,
    required this.survival60,
    required this.survival90,
  });

  /// Convenient aliases for raw scores (matching test expectations)
  double get meldD => meldDouble;
  double get meld3D => meld3Double;

  double get mortality30 => 100 - survival30;
  double get mortality60 => 100 - survival60;
  double get mortality90 => 100 - survival90;

  /// Descriptive risk grouping used by this app.
  MeldRiskLevel get riskLevel {
    if (meld3 < 10) return MeldRiskLevel.low;
    if (meld3 < 20) return MeldRiskLevel.moderate;
    if (meld3 < 30) return MeldRiskLevel.high;
    return MeldRiskLevel.critical;
  }
}

enum MeldRiskLevel {
  low('Low'),
  moderate('Moderate'),
  high('High'),
  critical('Critical');

  final String label;
  const MeldRiskLevel(this.label);
}

/// Pure Dart calculator for MELD, MELD-Na, MELD 3.0, and predicted survival.
class MeldCalculator {
  const MeldCalculator._();

  /// Calculates Original MELD, MELD-Na, MELD 3.0, and predicted survival.
  ///
  /// [cr] Creatinine (mg/dL)
  /// [inr] International Normalized Ratio
  /// [tb] Total Bilirubin (mg/dL)
  /// [na] Serum Sodium (mEq/L)
  /// [alb] Serum Albumin (g/dL)
  /// [dialysis] Two treatments or 24 h CVVHD in the 7 days before testing
  /// [female] Biological sex is female (adds +1.33 in MELD 3.0)
  static MeldResult calculate({
    required double cr,
    required double inr,
    required double tb,
    required double na,
    required double alb,
    bool dialysis = false,
    bool female = false,
  }) {
    for (final value in [cr, inr, tb, na, alb]) {
      if (!value.isFinite || value <= 0) {
        throw ArgumentError('Laboratory values must be finite and positive.');
      }
    }

    final crAdjusted = dialysis ? 4.0 : cr.clamp(1.0, 4.0);
    final cr3Adjusted = dialysis ? 3.0 : cr.clamp(1.0, 3.0);
    final tbAdjusted = max(tb, 1.0);
    final inrAdjusted = max(inr, 1.0);
    final naAdjusted = na.clamp(125.0, 137.0);
    final albAdjusted = alb.clamp(1.5, 3.5);

    // Original MELD (Kamath PS, et al. Hepatology 2001)
    double meldDouble = (3.78 * (log(tbAdjusted)) +
        11.20 * (log(inrAdjusted)) +
        9.57 * (log(crAdjusted)) +
        6.43);
    if (meldDouble.isNaN || meldDouble < 6) meldDouble = 6;
    final meld = meldDouble.round().clamp(6, 40);

    // Historical OPTN policy 9.1.D uses the rounded initial MELD.
    final deltaNa = 137 - naAdjusted;
    final nameld = meld <= 11
        ? meld
        : (meld + 1.32 * deltaNa - 0.033 * meld * deltaNa)
            .round()
            .clamp(6, 40);

    // MELD 3.0 (Kim WR, et al. Gastroenterology 2021)
    double meld3Double = (4.56 * log(tbAdjusted) +
        0.82 * (137 - naAdjusted) -
        0.24 * (137 - naAdjusted) * log(tbAdjusted) +
        9.09 * log(inrAdjusted) +
        11.14 * log(cr3Adjusted) +
        1.85 * (3.5 - albAdjusted) -
        1.83 * (3.5 - albAdjusted) * log(cr3Adjusted) +
        6);

    if (female) {
      meld3Double += 1.33;
    }

    // OPTN 9.1.D caps allocation scores. Keep the uncapped model score
    // for waitlist survival (Kim et al. 2021, Supplementary Tables 4–5).
    final modelScore = meld3Double.round();
    final meld3 = modelScore.clamp(6, 40);
    final riskFactor = exp(0.17698 * modelScore - 3.56);
    double survival(double baseline) => pow(baseline, riskFactor) * 100.0;

    return MeldResult(
      meld: meld,
      nameld: nameld,
      meld3: meld3,
      meldDouble: meldDouble,
      meld3Double: meld3Double,
      survival30: survival(0.981),
      survival60: survival(0.963),
      survival90: survival(0.946),
    );
  }
}

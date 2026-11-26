/// Lightweight hit DTO and public score conversions shared between core query
/// execution and the optional WMBP text/sparse engine.
///
/// Keeping these tiny types outside `wmbp/` allows Dart AOT tree-shaking to
/// drop the WMBP engine when [ToStoreModules.textSparse] is omitted.
class WmbpHit {
  final String primaryKey;
  final int docId;
  final int rawUnits;
  final double score;

  const WmbpHit({
    required this.primaryKey,
    required this.docId,
    required this.rawUnits,
    required this.score,
  });
}

/// Public score scale conversions for text and neural sparse hits.
abstract final class WmbpPublicScore {
  /// Public text rawScore scale: idfMilli * weightMilli * q8 / this.
  static const double textRawScoreScale = 1000.0 * 1000.0 * 255.0;

  /// Public raw of one query-weight 1 feature stored at full q8 (255).
  static const double sparseFullFeatureRaw = 5.0;

  /// Public sparse rawScore scale: weightMilli * q8 / this.
  static const double sparseRawScoreScale =
      1000.0 * 255.0 / sparseFullFeatureRaw;

  /// Pivot for mapping a continuous raw score into [0, 1).
  static const double relevancePivot = 2.0;

  /// Continuous text relevance for API results (higher = more relevant).
  static double textRawScore(int rawUnits) => rawUnits / textRawScoreScale;

  /// Continuous sparse relevance for API results (higher = more relevant).
  static double sparseRawScore(int rawUnits) => rawUnits / sparseRawScoreScale;

  /// Absolute relevance in [0, 1) from a text or sparse [rawScore].
  static double relevanceFromRaw(double rawScore) {
    if (rawScore <= 0) return 0;
    return rawScore / (rawScore + relevancePivot);
  }
}

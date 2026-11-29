import 'dart:math' as math;

import '../../model/wmbp_hit.dart';

/// Doc-side q8 quantization and query-time exact additive scores.
///
/// Stored impact is a doc-side component in `1..255`. Collection statistics
/// are applied only while compiling a query, so prune bounds and heap scores
/// share one integer channel.
abstract final class WmbpScore {
  /// Maps a positive raw weight into doc-side q8. Non-positive yields 0.
  ///
  /// Contract for sparse / weighted-term storage: weights are expected in
  /// `(0, 1]`. Values `>= 1.0` saturate at 255. Callers with model activations
  /// outside that band (e.g. raw SPLADE logits) must normalize or saturate
  /// before upsert — this API does not invent a per-model scale.
  static int quantizePositive(num value) {
    if (value <= 0) return 0;
    final double v = value.toDouble();
    if (v >= 1.0) return 255;
    final int q = (v * 255.0).round();
    if (q < 1) return 1;
    if (q > 255) return 255;
    return q;
  }

  static final List<int> _tfTable = List<int>.generate(64, (tf) {
    if (tf <= 0) return 0;
    final double sat = tf / (tf + 1.2);
    var q = (sat * 255.0).round();
    if (q < 1) q = 1;
    if (q > 255) q = 255;
    return q;
  }, growable: false);

  /// Piecewise log-damped BM25 document-length normalization parameters for
  /// stateless doc-side q8 quantization.
  ///
  /// Anchored at `pivot = 32` effective words (`norm = 1.0`, matching legacy
  /// TF-only q8 = 116 at `tf = 1`): short titles (`<= 32`) scale gently in
  /// `[0.75, 1.00]`, while longer documents (`> 32`) damp logarithmically up
  /// to `1.85` so long-document saturation stays smooth without abrupt cliffs.
  static const double bm25K1 = 1.2;
  static const double bm25Slope = 0.25;
  static const double bm25PivotDocLen = 32.0;
  static const double bm25MinNorm = 0.75;
  static const double bm25MaxNorm = 1.85;

  /// Precomputes `k1 * norm(docLen)` once per document for [quantizeTermFrequencyWithNorm].
  @pragma('vm:prefer-inline')
  static double bm25K1Norm(int docLen) {
    if (docLen <= 0) return bm25K1 * bm25MinNorm;
    final double norm;
    if (docLen <= 32) {
      norm = bm25MinNorm + bm25Slope * (docLen / bm25PivotDocLen);
    } else {
      final double raw =
          1.0 + bm25Slope * (math.log(docLen / bm25PivotDocLen) / math.ln2);
      norm = raw > bm25MaxNorm ? bm25MaxNorm : raw;
    }
    return bm25K1 * norm;
  }

  /// Fast per-term BM25 q8 quantization using a precomputed [k1Norm].
  @pragma('vm:prefer-inline')
  static int quantizeTermFrequencyWithNorm(int tf, double k1Norm) {
    if (tf <= 0) return 0;
    final double sat = tf / (tf + k1Norm);
    var q = (sat * 255.0).round();
    if (q < 1) q = 1;
    if (q > 255) q = 255;
    return q;
  }

  /// Saturating term frequency mapped into doc-side q8.
  ///
  /// When [docLen] is supplied (`> 0`), applies stateless BM25 pivoted length
  /// normalization (`k1=1.2, b=0.5, pivot=64`) so concise exact matches are
  /// not outscored by incidental mentions inside very long documents.
  @pragma('vm:prefer-inline')
  static int quantizeTermFrequency(int tf, {int? docLen}) {
    if (tf <= 0) return 0;
    if (docLen == null || docLen <= 0) {
      if (tf < 64) return _tfTable[tf];
      final double sat = tf / (tf + bm25K1);
      var q = (sat * 255.0).round();
      if (q > 255) q = 255;
      return q;
    }
    return quantizeTermFrequencyWithNorm(tf, bm25K1Norm(docLen));
  }

  /// Query-time collection weight in milli-units. Zero df yields 0.
  static int idfMilli(int df, int activeDocs) {
    if (df <= 0 || activeDocs <= 0) return 0;
    final double v = math.log((activeDocs + 1) / (df + 0.5));
    if (v <= 0) return 1;
    final int m = (v * 1000.0).ceil();
    return m < 1 ? 1 : m;
  }

  /// Scales a query weight into milli-units. Non-positive yields 0.
  static int weightMilli(num weight) {
    if (weight <= 0) return 0;
    return (weight.toDouble() * 1000.0).round();
  }

  /// Solo CJK unigram query weight scale (`1/5`).
  ///
  /// Applied only while compiling [TextQuery.text] — the posting scan is
  /// unchanged. Targets public relevance near `0.30..0.40` for a rare
  /// single-character hit (vs ~0.71 for one strong exact word/bigram).
  static const int cjkUnigramQueryWeightNum = 1;
  static const int cjkUnigramQueryWeightDen = 5;

  /// CJK unigram scale when the same query also has a CJK bigram (`1/10`).
  ///
  /// Keeps unigrams as weak OR supplements so long Chinese queries do not
  /// drown bigram signal.
  static const int cjkUnigramWithBigramQueryWeightNum = 1;
  static const int cjkUnigramWithBigramQueryWeightDen = 10;

  /// Query-compile scale for CJK unigrams. Non-unigram [milli] is unchanged.
  /// Positive input never collapses to 0 (term stays searchable).
  ///
  /// When [emitCjkUnigrams] is `false`, any CJK unigram present in the query
  /// is an isolated single character (higher signal than split unigrams from
  /// multi-character runs), so a gentler scale (`1/2` solo, `1/3` with bigram)
  /// is applied.
  static int applyCjkUnigramQueryScale(
    int milli, {
    required bool isCjkUnigram,
    required bool queryHasCjkBigram,
    bool emitCjkUnigrams = true,
  }) {
    if (!isCjkUnigram || milli <= 0) return milli;
    final int scaled;
    if (!emitCjkUnigrams) {
      scaled = queryHasCjkBigram ? (milli ~/ 3) : (milli ~/ 2);
    } else {
      scaled = queryHasCjkBigram
          ? (milli * cjkUnigramWithBigramQueryWeightNum) ~/
              cjkUnigramWithBigramQueryWeightDen
          : (milli * cjkUnigramQueryWeightNum) ~/ cjkUnigramQueryWeightDen;
    }
    return scaled < 1 ? 1 : scaled;
  }

  /// Exact additive contribution of one impact. Linear in q8, so it is safe
  /// as both the heap score and the prune upper bound.
  @pragma('vm:prefer-inline')
  static int contrib(int unitMilli, int q8) {
    if (q8 <= 0 || unitMilli <= 0) return 0;
    return unitMilli * q8;
  }

  /// Public text [rawScore] scale: idfMilli × weightMilli × q8 / this.
  ///
  /// Typical short queries land near `0..30`; long multi-term queries may
  /// exceed `100`. There is no hard cap.
  static const double textRawScoreScale = WmbpPublicScore.textRawScoreScale;

  /// Public raw of one query-weight 1 feature stored at full q8 (255).
  ///
  /// Matches the text anchor `raw ≈ 5` (one strong exact term → score ~0.71),
  /// so a saturated sparse feature and a strong text term share the cosine
  /// discard band. Sparse has no collection IDF; extra features add raw.
  static const double sparseFullFeatureRaw =
      WmbpPublicScore.sparseFullFeatureRaw;

  /// Public sparse [rawScore] scale: weightMilli × q8 / this.
  static const double sparseRawScoreScale = WmbpPublicScore.sparseRawScoreScale;

  /// Continuous text relevance for API results (`higher` = more relevant).
  static double textRawScore(int rawUnits) =>
      WmbpPublicScore.textRawScore(rawUnits);

  /// Continuous sparse relevance for API results (`higher` = more relevant).
  static double sparseRawScore(int rawUnits) =>
      WmbpPublicScore.sparseRawScore(rawUnits);

  /// Pivot for mapping a continuous raw score into `[0, 1)`.
  static const double relevancePivot = WmbpPublicScore.relevancePivot;

  /// Absolute relevance in `[0, 1)` from a text or sparse [rawScore].
  static double relevanceFromRaw(double rawScore) =>
      WmbpPublicScore.relevanceFromRaw(rawScore);

  /// Smallest q8 whose contribution can reach [needUnits] (`>=`).
  static int minimumQ8(int unitMilli, int needUnits) {
    if (needUnits <= 0) return 1;
    if (unitMilli <= 0) return 256;
    final int q = (needUnits + unitMilli - 1) ~/ unitMilli;
    if (q < 1) return 1;
    return q;
  }
}

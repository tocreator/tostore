import 'dart:typed_data';

import '../../model/text_query.dart';

/// Kind of a compiled query unit produced by [WmbpTokenizer.analyzeQuery].
enum WmbpQueryUnitKind {
  /// Plain word, CJK/Hangul bigram or isolated unigram, or SEA cluster gram.
  plain,

  /// Single-segment symbol-distinguished atomic token (e.g. `c++`, `c#`,
  /// `.net`, `100%`, `$9.99`, `37°c`, `@openai`, `#tag`, `c++11`).
  ///
  /// Queried strictly by [WmbpQueryUnit.exact] without degrading to bare parts.
  symbolAtomic,

  /// Multi-part compound token joined by whitelisted intra-token separators
  /// (e.g. `tostore-v3.6.5`, `user's`, `alice@example.com`, `at&t`,
  /// `1920*1080`, `utf-8=true`, `tcp/ip`, `std::vector`, or overlong paths).
  ///
  /// Carries [WmbpQueryUnit.parts] for lossless AND-group recall across both
  /// legacy v1 and v2 indexes, plus [WmbpQueryUnit.exact] and
  /// [WmbpQueryUnit.tier1Boosts] as high-weight optional boosts.
  compound,
}

/// Structured query unit produced by [WmbpTokenizer.analyzeQuery].
final class WmbpQueryUnit {
  final WmbpQueryUnitKind kind;

  /// Exact normalized token (null only when an overlong compound exceeds
  /// [WmbpTokenizer.maxCompoundLength]).
  final String? exact;

  /// Constituent sub-tokens for [WmbpQueryUnitKind.compound].
  final List<String> parts;

  /// Tight inner sub-compounds (e.g. `v3.6.5` in `tostore-v3.6.5`,
  /// `example.com` in `alice@example.com`) eligible as optional boosts.
  final List<String> tier1Boosts;

  /// True when this unit is a single CJK/Hangul character (used for query-side
  /// unigram scaling).
  final bool isCjkUnigram;

  /// True when this unit is a CJK/Hangul bigram.
  final bool isCjkBigram;

  const WmbpQueryUnit.plain(
    String token, {
    this.isCjkUnigram = false,
    this.isCjkBigram = false,
  })  : kind = WmbpQueryUnitKind.plain,
        exact = token,
        parts = const <String>[],
        tier1Boosts = const <String>[];

  const WmbpQueryUnit.symbolAtomic(String token)
      : kind = WmbpQueryUnitKind.symbolAtomic,
        exact = token,
        parts = const <String>[],
        tier1Boosts = const <String>[],
        isCjkUnigram = false,
        isCjkBigram = false;

  const WmbpQueryUnit.compound({
    required this.exact,
    required this.parts,
    this.tier1Boosts = const <String>[],
  })  : kind = WmbpQueryUnitKind.compound,
        isCjkUnigram = false,
        isCjkBigram = false;
}

/// Zero-dependency universal multi-script tokenizer (v2).
///
/// Single-pass O(n) streaming state machine backed by a 128-byte ASCII lookup
/// table (zero regular expressions, zero external dictionaries):
/// - Whitespace-delimited scripts (Latin, Cyrillic, Greek, Arabic, Hebrew,
///   Indic/Devanagari, Vietnamese, Tibetan, etc.): whole words with full
///   Unicode case folding, script-aware punctuation, Arabic tashkeel/tatweel
///   stripping, and optional Latin diacritic folding.
/// - CJK ideographs, Japanese Kana (including halfwidth katakana folding and
///   iteration mark `々`), and Korean Hangul (including NFD Jamo composition):
///   overlapping bigrams by default with isolated single characters preserved
///   (optional [emitCjkUnigrams]).
/// - Spaceless Southeast Asian scripts (Thai, Lao, Myanmar, Khmer): grapheme
///   cluster aggregation + overlapping cluster bigrams (isolated single
///   cluster preserved).
/// - Fullwidth-to-halfwidth and symbol-variant folding (`Ａ-Ｚ`, `０-９`,
///   `￥`→`¥`, `℃`→`°c`, `℉`→`°f`, `’`→`'`, `×`→`*`).
/// - Two-tier whitelisted compound tokens (`C++`, `C#`, `.NET`, `AT&T`,
///   `100%`, `$9.99`, `alice@example.com`, `ToStore-v3.6.5`, `user's`,
///   `1920*1080`, `37°C`, `utf-8=true`, `TCP/IP`, `std::vector`) bounded by
///   [maxCompoundLength] to prevent term dictionary bloat.
abstract final class WmbpTokenizer {
  /// Maximum code-unit length for an emitted compound token.
  static const int maxCompoundLength = 64;

  /// Maximum code-unit length for an emitted single plain word token.
  static const int maxWordLength = 128;

  // ASCII LUT bit flags (0..127).
  static const int _fAlpha = 0x01;
  static const int _fDigit = 0x02;
  static const int _fUnderscore = 0x04;
  static const int _fWord = _fAlpha | _fDigit | _fUnderscore;
  static const int _fPrefix = 0x08; // . # @ $
  static const int _fSuffix = 0x10; // + # %
  static const int _fTier1Infix = 0x20; // . ' + #
  static const int _fTier2Infix = 0x40; // - / : @ & * =
  static const int _fUpper = 0x80; // A-Z

  static final Uint8List _asciiFlags = _buildAsciiFlags();

  static Uint8List _buildAsciiFlags() {
    final t = Uint8List(128);
    for (int c = 0x30; c <= 0x39; c++) {
      t[c] = _fDigit;
    }
    for (int c = 0x41; c <= 0x5A; c++) {
      t[c] = _fAlpha | _fUpper;
    }
    for (int c = 0x61; c <= 0x7A; c++) {
      t[c] = _fAlpha;
    }
    t[0x5F] = _fUnderscore; // _

    // Prefix joiners: . # @ $
    t[0x2E] |= _fPrefix | _fTier1Infix; // .
    t[0x23] |= _fPrefix | _fSuffix | _fTier1Infix; // #
    t[0x40] |= _fPrefix | _fTier2Infix; // @
    t[0x24] |= _fPrefix; // $

    // Suffix / Tier-1 joiners: + % '
    t[0x2B] |= _fSuffix | _fTier1Infix; // +
    t[0x25] |= _fSuffix; // %
    t[0x27] |= _fTier1Infix; // '

    // Tier-2 joiners: - / : & * =
    t[0x2D] |= _fTier2Infix; // -
    t[0x2F] |= _fTier2Infix; // /
    t[0x3A] |= _fTier2Infix; // :
    t[0x26] |= _fTier2Infix; // &
    t[0x2A] |= _fTier2Infix; // *
    t[0x3D] |= _fTier2Infix; // =

    return t;
  }

  /// Halfwidth Katakana (`U+FF66..U+FF9F`) → Fullwidth Katakana mapping.
  /// `0xFF9E` (voiced) and `0xFF9F` (semi-voiced) are handled specially.
  static final Uint16List _halfwidthKatakana = Uint16List.fromList(const <int>[
    0x30F2, // FF66 ｦ -> ヲ
    0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, // FF67..FF6B ｧｨｩｪｫ
    0x30E3, 0x30E5, 0x30E7, 0x30C3, // FF6C..FF6F ｬｭｮｯ
    0x30FC, // FF70 ｰ -> ー
    0x30A2, 0x30A4, 0x30A6, 0x30A8, 0x30AA, // FF71..FF75 アイウエオ
    0x30AB, 0x30AD, 0x30AF, 0x30B1, 0x30B3, // FF76..FF7A カキクケコ
    0x30B5, 0x30B7, 0x30B9, 0x30BB, 0x30BD, // FF7B..FF7F サシスセソ
    0x30BF, 0x30C1, 0x30C4, 0x30C6, 0x30C8, // FF80..FF84 タチツテト
    0x30CA, 0x30CB, 0x30CC, 0x30CD, 0x30CE, // FF85..FF89 ナニヌネノ
    0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB, // FF8A..FF8E ハヒフヘホ
    0x30DE, 0x30DF, 0x30E0, 0x30E1, 0x30E2, // FF8F..FF93 マミムメモ
    0x30E4, 0x30E6, 0x30E8, // FF94..FF96 ヤユヨ
    0x30E9, 0x30EA, 0x30EB, 0x30EC, 0x30ED, // FF97..FF9B ラリルレロ
    0x30EF, 0x30F3, // FF9C..FF9D ワン
    0x3099, 0x309A, // FF9E..FF9F dakuten / handakuten sentinels
  ]);

  /// Latin-1 Supplement (`U+00C0..U+00FF`) ASCII base lowercase fold table
  /// (used only when `foldDiacritics: true`). `0` means no single-char fold.
  static final Uint8List _latin1Fold = Uint8List.fromList(const <int>[
    // C0..CF: ÀÁÂÃÄÅÆÇÈÉÊËÌÍÎÏ
    0x61, 0x61, 0x61, 0x61, 0x61, 0x61, 0, 0x63,
    0x65, 0x65, 0x65, 0x65, 0x69, 0x69, 0x69, 0x69,
    // D0..DF: ÐÑÒÓÔÕÖ×ØÙÚÛÜÝÞß
    0x64, 0x6E, 0x6F, 0x6F, 0x6F, 0x6F, 0x6F, 0,
    0x6F, 0x75, 0x75, 0x75, 0x75, 0x79, 0, 0,
    // E0..EF: àáâãäåæçèéêëìíîï
    0x61, 0x61, 0x61, 0x61, 0x61, 0x61, 0, 0x63,
    0x65, 0x65, 0x65, 0x65, 0x69, 0x69, 0x69, 0x69,
    // F0..FF: ðñòóôõö÷øùúûüýþÿ
    0x64, 0x6E, 0x6F, 0x6F, 0x6F, 0x6F, 0x6F, 0,
    0x6F, 0x75, 0x75, 0x75, 0x75, 0x79, 0, 0x79,
  ]);

  /// Latin Extended-A (`U+0100..U+017F`) ASCII base lowercase fold table
  /// (used only when `foldDiacritics: true`). `0` means keep standard lowercase.
  static final Uint8List _latinExtAFold = Uint8List.fromList(const <int>[
    // 0100..010F: ĀāĂăĄąĆćĈĉĊċČčĎď
    0x61, 0x61, 0x61, 0x61, 0x61, 0x61, 0x63, 0x63,
    0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x64, 0x64,
    // 0110..011F: ĐđĒēĔĕĖėĘęĚěĜĝĞğ
    0x64, 0x64, 0x65, 0x65, 0x65, 0x65, 0x65, 0x65,
    0x65, 0x65, 0x65, 0x65, 0x67, 0x67, 0x67, 0x67,
    // 0120..012F: ĠġĢģĤĥĦħĨĩĪīĬĭĮį
    0x67, 0x67, 0x67, 0x67, 0x68, 0x68, 0x68, 0x68,
    0x69, 0x69, 0x69, 0x69, 0x69, 0x69, 0x69, 0x69,
    // 0130..013F: İıĲĳĴĵĶķĸĹĺĻļĽľĿ
    0x69, 0x69, 0, 0, 0x6A, 0x6A, 0x6B, 0x6B,
    0x6B, 0x6C, 0x6C, 0x6C, 0x6C, 0x6C, 0x6C, 0x6C,
    // 0140..014F: ŀŁłŃńŅņŇňŉŊŋŌōŎŏ
    0x6C, 0x6C, 0x6C, 0x6E, 0x6E, 0x6E, 0x6E, 0x6E,
    0x6E, 0x6E, 0, 0, 0x6F, 0x6F, 0x6F, 0x6F,
    // 0150..015F: ŐőŒœŔŕŖŗŘřŚśŜŝŞş
    0x6F, 0x6F, 0, 0, 0x72, 0x72, 0x72, 0x72,
    0x72, 0x72, 0x73, 0x73, 0x73, 0x73, 0x73, 0x73,
    // 0160..016F: ŠšŢţŤťŦŧŨũŪūŬŭŮů
    0x73, 0x73, 0x74, 0x74, 0x74, 0x74, 0x74, 0x74,
    0x75, 0x75, 0x75, 0x75, 0x75, 0x75, 0x75, 0x75,
    // 0170..017F: ŰűŲųŴŵŶŷŸŹźŻżŽžſ
    0x75, 0x75, 0x75, 0x75, 0x77, 0x77, 0x79, 0x79,
    0x79, 0x7A, 0x7A, 0x7A, 0x7A, 0x7A, 0x7A, 0x73,
  ]);

  // 4-slot reusable scratch buffer for building CJK bigrams without List alloc.
  static final Uint16List _bigramBuf = Uint16List(4);

  /// Maximum units emitted by [analyzeQuery] to bound pathological queries.
  static const int maxQueryUnits = 512;

  /// Streaming flush threshold inside [_scanWordOrCompound] for pathological
  /// multi-megabyte separator-chained runs (e.g. 1MB `a-b-c-...`).
  static const int _compoundStreamFlushParts = 32;

  static final _CompoundScratch _sharedScratch = _CompoundScratch();
  static bool _scratchInUse = false;

  /// Tokenizes [text] directly into [counts].
  static void tokenizeCounts(
    String text,
    Map<String, int> counts, {
    bool emitCjkUnigrams = false,
    bool foldDiacritics = false,
  }) {
    if (text.isEmpty) return;
    scanTokens(
      text,
      (String key) {
        counts[key] = (counts[key] ?? 0) + 1;
      },
      emitCjkUnigrams: emitCjkUnigrams,
      foldDiacritics: foldDiacritics,
    );
  }

  /// Tokenizes [text] into normalized index tokens.
  static List<String> tokenize(
    String text, {
    bool emitCjkUnigrams = false,
    bool foldDiacritics = false,
  }) {
    if (text.isEmpty) return const <String>[];
    final out = <String>[];
    scanTokens(
      text,
      out.add,
      emitCjkUnigrams: emitCjkUnigrams,
      foldDiacritics: foldDiacritics,
    );
    return out;
  }

  /// Streams normalized tokens with their UTF-16 character span `[start, end)`
  /// in [text]. Reserved for downstream highlighting, snippets, and two-stage
  /// phrase verification without duplicating tokenization logic.
  static int scanTokenSpans(
    String text,
    void Function(String token, int start, int end) onSpan, {
    bool emitCjkUnigrams = false,
    bool foldDiacritics = false,
  }) {
    if (text.isEmpty) return 0;
    return _scanCore(
      text,
      onToken: null,
      onSpan: onSpan,
      onBmpBigram: null,
      queryUnits: null,
      emitCjkUnigrams: emitCjkUnigrams,
      foldDiacritics: foldDiacritics,
    );
  }

  /// Streams normalized tokens for indexing directly to [onToken].
  ///
  /// When [onBmpBigram] is provided and [emitCjkUnigrams] is `false`, contiguous
  /// BMP CJK bigrams (`U+4E00..U+9FFF`) are delivered directly as `(cu1, cu2)`
  /// code-unit pairs without allocating intermediate 2-char [String]s.
  ///
  /// Returns the effective word-equivalent document length for BM25 length
  /// normalization without double-counting compound overlays or extra CJK
  /// unigrams.
  static int scanTokens(
    String text,
    void Function(String token) onToken, {
    void Function(int cu1, int cu2)? onBmpBigram,
    bool emitCjkUnigrams = false,
    bool foldDiacritics = false,
  }) {
    if (text.isEmpty) return 0;
    return _scanCore(
      text,
      onToken: onToken,
      onSpan: null,
      onBmpBigram: onBmpBigram,
      queryUnits: null,
      emitCjkUnigrams: emitCjkUnigrams,
      foldDiacritics: foldDiacritics,
    );
  }

  /// Analyzes raw query text or a single caller-supplied term into structured
  /// [WmbpQueryUnit]s for query compilation.
  static List<WmbpQueryUnit> analyzeQuery(
    String text, {
    bool emitCjkUnigrams = false,
    bool foldDiacritics = false,
  }) {
    if (text.isEmpty) return const <WmbpQueryUnit>[];
    final units = <WmbpQueryUnit>[];
    _scanCore(
      text,
      onToken: null,
      onSpan: null,
      onBmpBigram: null,
      queryUnits: units,
      emitCjkUnigrams: emitCjkUnigrams,
      foldDiacritics: foldDiacritics,
    );
    return units;
  }

  /// Core single-pass O(n) streaming tokenizer serving index writes, span
  /// extraction, and structured query analysis.
  static int _scanCore(
    String text, {
    required void Function(String token)? onToken,
    required void Function(String token, int start, int end)? onSpan,
    required void Function(int cu1, int cu2)? onBmpBigram,
    required List<WmbpQueryUnit>? queryUnits,
    required bool emitCjkUnigrams,
    required bool foldDiacritics,
  }) {
    final bool isQuery = queryUnits != null;
    final units = text.codeUnits;
    final int len = units.length;
    // Track document length in half-word units: whitespace words and isolated
    // single CJK/SEA chars count as 2 (1.0 word); CJK/SEA bigrams count as 1
    // (0.5 word) so Chinese/Japanese/SEA and English share one length scale.
    var halfWordUnits = 0;

    void emitRaw(String token, int start, int end) {
      if (onToken != null) onToken(token);
      if (onSpan != null) onSpan(token, start, end);
    }

    // CJK / Hangul run state (zero-alloc sliding window).
    var cjkRunLen = 0;
    var prevCjkCp = -1;
    var prevCjkStart = 0;
    var prevCjkEnd = 0;
    var prevCjkRawBmp = false;

    void flushCjkRun() {
      if (cjkRunLen == 1) {
        if (!emitCjkUnigrams) {
          final String single = prevCjkRawBmp
              ? text.substring(prevCjkStart, prevCjkEnd)
              : String.fromCharCode(prevCjkCp);
          if (isQuery) {
            queryUnits.add(WmbpQueryUnit.plain(single, isCjkUnigram: true));
          } else {
            emitRaw(single, prevCjkStart, prevCjkEnd);
          }
        }
        halfWordUnits += 2;
      }
      cjkRunLen = 0;
      prevCjkCp = -1;
      prevCjkRawBmp = false;
    }

    void pushCjkChar(int cp, int start, int end, bool rawBmp) {
      if (emitCjkUnigrams) {
        final String single =
            rawBmp ? text.substring(start, end) : String.fromCharCode(cp);
        if (isQuery) {
          queryUnits.add(WmbpQueryUnit.plain(single, isCjkUnigram: true));
        } else {
          emitRaw(single, start, end);
        }
      }
      if (cjkRunLen >= 1) {
        final String bigram;
        if (prevCjkRawBmp && rawBmp && prevCjkEnd == start) {
          // Zero-list-alloc direct slice on contiguous BMP CJK characters.
          bigram = text.substring(prevCjkStart, end);
        } else {
          bigram = _buildBigram(prevCjkCp, cp);
        }
        if (isQuery) {
          queryUnits.add(WmbpQueryUnit.plain(bigram, isCjkBigram: true));
        } else {
          emitRaw(bigram, prevCjkStart, end);
        }
        halfWordUnits += 1;
      }
      cjkRunLen++;
      prevCjkCp = cp;
      prevCjkStart = start;
      prevCjkEnd = end;
      prevCjkRawBmp = rawBmp;
    }

    // Southeast Asian spaceless script (Thai / Lao / Myanmar / Khmer) state.
    var seaScriptId = 0;
    var seaRunLen = 0;
    var prevSeaCluster = '';
    var prevSeaStart = 0;
    var prevSeaEnd = 0;

    void flushSeaRun() {
      if (seaRunLen == 1) {
        if (isQuery) {
          queryUnits.add(WmbpQueryUnit.plain(prevSeaCluster));
        } else {
          emitRaw(prevSeaCluster, prevSeaStart, prevSeaEnd);
        }
        halfWordUnits += 2;
      }
      seaScriptId = 0;
      seaRunLen = 0;
      prevSeaCluster = '';
    }

    void pushSeaCluster(int scriptId, String cluster, int start, int end) {
      if (seaScriptId != 0 && seaScriptId != scriptId) {
        flushSeaRun();
      }
      seaScriptId = scriptId;
      if (seaRunLen >= 1) {
        final String bigram = (prevSeaEnd == start)
            ? text.substring(prevSeaStart, end)
            : '$prevSeaCluster$cluster';
        if (isQuery) {
          queryUnits.add(WmbpQueryUnit.plain(bigram));
        } else {
          emitRaw(bigram, prevSeaStart, end);
        }
        halfWordUnits += 1;
      }
      seaRunLen++;
      prevSeaCluster = cluster;
      prevSeaStart = start;
      prevSeaEnd = end;
    }

    var i = 0;
    while (i < len) {
      if (isQuery && queryUnits.length >= maxQueryUnits) break;
      final int rawCu = units[i];

      // 1. Ultra-fast ASCII path (covers majority of code/English/numeric text).
      if (rawCu <= 0x7F) {
        final int fl = _asciiFlags[rawCu];
        if ((fl & _fWord) != 0) {
          if (cjkRunLen > 0) flushCjkRun();
          if (seaRunLen > 0) flushSeaRun();
          // Pure ASCII word fast-path: scan contiguous ASCII word chars.
          final int wordStart = i;
          var hasUpper = (fl & _fUpper) != 0;
          var j = i + 1;
          while (j < len) {
            final int c = units[j];
            if (c > 0x7F) break;
            final int f = _asciiFlags[c];
            if ((f & _fWord) == 0) break;
            if ((f & _fUpper) != 0) hasUpper = true;
            j++;
          }
          // If the next unit is neither a non-ASCII word/symbol nor a
          // whitelisted suffix/infix joiner, emit immediately with zero
          // compound state-machine overhead.
          if (j >= len || _isPlainAsciiWordEnd(units, j, len, foldDiacritics)) {
            if (j - wordStart <= maxWordLength) {
              final String w = text.substring(wordStart, j);
              final String norm = hasUpper ? w.toLowerCase() : w;
              if (isQuery) {
                queryUnits.add(WmbpQueryUnit.plain(norm));
              } else {
                emitRaw(norm, wordStart, j);
              }
              halfWordUnits += 2;
            }
            i = j;
            continue;
          }
          // Otherwise hand off to the compound/Unicode word scanner starting at i.
          final scanned = _scanWordOrCompound(
            text,
            units,
            i,
            len,
            foldDiacritics: foldDiacritics,
            onEmit: isQuery ? null : emitRaw,
            queryUnits: queryUnits,
          );
          halfWordUnits += scanned.baseCount * 2;
          i = scanned.nextIndex;
          continue;
        }
        if ((fl & _fPrefix) != 0 &&
            _canStartPrefix(units, i, len, rawCu, foldDiacritics)) {
          if (cjkRunLen > 0) flushCjkRun();
          if (seaRunLen > 0) flushSeaRun();
          final scanned = _scanWordOrCompound(
            text,
            units,
            i,
            len,
            foldDiacritics: foldDiacritics,
            onEmit: isQuery ? null : emitRaw,
            queryUnits: queryUnits,
          );
          halfWordUnits += scanned.baseCount * 2;
          i = scanned.nextIndex;
          continue;
        }
        // ASCII separator or non-triggering punctuation.
        if (cjkRunLen > 0) flushCjkRun();
        if (seaRunLen > 0) flushSeaRun();
        i++;
        continue;
      }

      // 2. Supplementary-plane surrogate pairs (CJK Ext B-I vs Emoji/other).
      if (rawCu >= 0xD800 && rawCu <= 0xDBFF && i + 1 < len) {
        final int cu2 = units[i + 1];
        if (cu2 >= 0xDC00 && cu2 <= 0xDFFF) {
          final int cp = 0x10000 + ((rawCu - 0xD800) << 10) + (cu2 - 0xDC00);
          if (isCjkCodePoint(cp)) {
            if (seaRunLen > 0) flushSeaRun();
            pushCjkChar(cp, i, i + 2, false);
          } else {
            if (cjkRunLen > 0) flushCjkRun();
            if (seaRunLen > 0) flushSeaRun();
          }
          i += 2;
          continue;
        }
      }

      // 3a. Ultra-fast contiguous BMP Han run (`0x4E00..0x9FFF`) on bigram-only
      // write path: avoids outer 7-way dispatch and (with [onBmpBigram]) skips
      // per-bigram String.substring allocations completely.
      if (rawCu >= 0x4E00 &&
          rawCu <= 0x9FFF &&
          !isQuery &&
          onSpan == null &&
          !emitCjkUnigrams) {
        if (seaRunLen > 0) flushSeaRun();
        var prev = prevCjkCp;
        var runLen = cjkRunLen;
        if (runLen >= 1) {
          if (onBmpBigram != null && prev <= 0xFFFF) {
            onBmpBigram(prev, rawCu);
          } else if (onToken != null) {
            onToken((prevCjkRawBmp && prevCjkEnd == i)
                ? text.substring(prevCjkStart, i + 1)
                : _buildBigram(prev, rawCu));
          }
          halfWordUnits += 1;
        }
        prev = rawCu;
        runLen++;
        i++;
        while (i < len) {
          final int c = units[i];
          if (c < 0x4E00 || c > 0x9FFF) break;
          if (onBmpBigram != null) {
            onBmpBigram(prev, c);
          } else if (onToken != null) {
            onToken(text.substring(i - 1, i + 1));
          }
          halfWordUnits += 1;
          prev = c;
          runLen++;
          i++;
        }
        cjkRunLen = runLen;
        prevCjkCp = prev;
        prevCjkStart = i - 1;
        prevCjkEnd = i;
        prevCjkRawBmp = true;
        continue;
      }

      // 3b. BMP CJK ideographs, Hiragana, Katakana, Hangul Syllables, `々`.
      if (isCjk(rawCu)) {
        if (seaRunLen > 0) flushSeaRun();
        pushCjkChar(rawCu, i, i + 1, true);
        i++;
        continue;
      }

      // 4. Halfwidth Katakana (`U+FF66..U+FF9F`) -> Fullwidth Katakana.
      if (rawCu >= 0xFF66 && rawCu <= 0xFF9F) {
        if (seaRunLen > 0) flushSeaRun();
        final int start = i;
        var mapped = _halfwidthKatakana[rawCu - 0xFF66];
        i++;
        if (rawCu != 0xFF9E && rawCu != 0xFF9F && i < len) {
          final int next = units[i];
          if (next == 0xFF9E) {
            final int voiced = _applyDakuten(mapped);
            if (voiced != 0) {
              mapped = voiced;
              i++;
            }
          } else if (next == 0xFF9F) {
            final int semi = _applyHandakuten(mapped);
            if (semi != 0) {
              mapped = semi;
              i++;
            }
          }
        }
        if (mapped != 0x3099 && mapped != 0x309A) {
          pushCjkChar(mapped, start, i, false);
        }
        continue;
      }

      // 5. Hangul NFD Jamo (`U+1100..U+11FF`) -> NFC syllable composition.
      if (rawCu >= 0x1100 && rawCu <= 0x1112 && i + 1 < len) {
        final int v = units[i + 1];
        if (v >= 0x1161 && v <= 0x1175) {
          if (seaRunLen > 0) flushSeaRun();
          final int start = i;
          final int lIdx = rawCu - 0x1100;
          final int vIdx = v - 0x1161;
          var tIdx = 0;
          i += 2;
          if (i < len) {
            final int t = units[i];
            if (t >= 0x11A8 && t <= 0x11C2) {
              tIdx = t - 0x11A7;
              i++;
            }
          }
          final int composed = 0xAC00 + (lIdx * 21 + vIdx) * 28 + tIdx;
          pushCjkChar(composed, start, i, false);
          continue;
        }
      }
      if ((rawCu >= 0x1100 && rawCu <= 0x11FF) ||
          (rawCu >= 0x3130 && rawCu <= 0x318F)) {
        if (seaRunLen > 0) flushSeaRun();
        pushCjkChar(rawCu, i, i + 1, true);
        i++;
        continue;
      }

      // 6. Spaceless Southeast Asian scripts (Thai, Lao, Myanmar, Khmer).
      final int sea = _seaScript(rawCu);
      if (sea != 0) {
        if (cjkRunLen > 0) flushCjkRun();
        final int clusterStart = i;
        i++;
        var clusterCount = 1;
        // Absorb trailing dependent vowels, tone marks, and Myanmar Virama /
        // Khmer Coeng subjoined consonants into one grapheme cluster.
        while (i < len && clusterCount < 12) {
          final int next = units[i];
          if (_isSeaViramaOrCoeng(sea, next)) {
            i++;
            clusterCount++;
            if (i < len && _seaScript(units[i]) == sea) {
              i++;
              clusterCount++;
            }
            continue;
          }
          if (_isSeaAttach(sea, next)) {
            i++;
            clusterCount++;
            continue;
          }
          break;
        }
        pushSeaCluster(sea, text.substring(clusterStart, i), clusterStart, i);
        continue;
      }

      // 7. Fullwidth ASCII (`U+FF01..U+FF5E`), currency prefixes, or
      // non-ASCII whitespace-delimited words (Latin ext, Cyrillic, Arabic,
      // Indic, Greek, Hebrew, Vietnamese, Tibetan, etc.).
      if (cjkRunLen > 0) flushCjkRun();
      if (seaRunLen > 0) flushSeaRun();

      final int folded = _foldSymbolOrFullwidth(rawCu);
      if (folded <= 0x7F) {
        final int fl = _asciiFlags[folded];
        if ((fl & _fWord) != 0 ||
            ((fl & _fPrefix) != 0 &&
                _canStartPrefix(units, i, len, folded, foldDiacritics))) {
          final scanned = _scanWordOrCompound(
            text,
            units,
            i,
            len,
            foldDiacritics: foldDiacritics,
            onEmit: isQuery ? null : emitRaw,
            queryUnits: queryUnits,
          );
          halfWordUnits += scanned.baseCount * 2;
          i = scanned.nextIndex;
          continue;
        }
        i++;
        continue;
      }

      if (_isCurrencyPrefixNonAscii(folded) &&
          _nextIsFoldedDigit(units, i + 1, len)) {
        final scanned = _scanWordOrCompound(
          text,
          units,
          i,
          len,
          foldDiacritics: foldDiacritics,
          onEmit: isQuery ? null : emitRaw,
          queryUnits: queryUnits,
        );
        halfWordUnits += scanned.baseCount * 2;
        i = scanned.nextIndex;
        continue;
      }

      if (_isNonAsciiWordStart(folded, foldDiacritics)) {
        final scanned = _scanWordOrCompound(
          text,
          units,
          i,
          len,
          foldDiacritics: foldDiacritics,
          onEmit: isQuery ? null : emitRaw,
          queryUnits: queryUnits,
        );
        halfWordUnits += scanned.baseCount * 2;
        i = scanned.nextIndex;
        continue;
      }

      i++;
    }

    if (cjkRunLen > 0) flushCjkRun();
    if (seaRunLen > 0) flushSeaRun();
    return (halfWordUnits + 1) >> 1;
  }

  /// Fast check whether an ASCII word ending at [j] terminates cleanly without
  /// entering the compound/Unicode scanner.
  ///
  /// Performs a 1-char lookahead on common punctuation (`.`, `:`, `-`, `/`,
  /// `'`, etc.) so sentence-final words (`world.`), headings (`Note: `), and
  /// spaced operators (`a - b`) stay on the zero-allocation ASCII fast-path.
  @pragma('vm:prefer-inline')
  static bool _isPlainAsciiWordEnd(
    List<int> units,
    int j,
    int len,
    bool foldDiacritics,
  ) {
    final int c = units[j];
    if (c <= 0x7F) {
      final int f = _asciiFlags[c];
      if ((f & (_fSuffix | _fTier1Infix | _fTier2Infix)) == 0) return true;
      // Suffixes (`+`, `#`, `%`) can attach without a following word char.
      if ((f & _fSuffix) != 0) return false;
      // Pure infix (`.`, `'`, `-`, `/`, `:`, `@`, `&`, `*`, `=`): if at EOF
      // or followed by ASCII whitespace, it cannot form a compound token.
      if (j + 1 >= len) return true;
      final int next = units[j + 1];
      if (next <= 0x20) return true;
      // Sentence dot / colon followed by closing bracket/quote/comma/semicolon.
      if (next <= 0x7F &&
          (_asciiFlags[next] & (_fWord | _fPrefix)) == 0 &&
          next != 0x3A &&
          next != 0x2F) {
        return true;
      }
      return false;
    }
    // Non-ASCII immediately following ASCII word: check if it is a separator
    // or CJK/SEA boundary so `ToStore版本` still takes the fast path!
    if (isCjk(c) || _seaScript(c) != 0) return true;
    if (c == 0x3000 || (c >= 0x3001 && c <= 0x303F && c != 0x3005)) {
      return true;
    }
    return false;
  }

  /// Checks whether prefix symbol [sym] at [index] starts a valid prefixed
  /// atomic token (`.NET`, `#tag`, `@openai`, `$100`, `$HOME`).
  static bool _canStartPrefix(
    List<int> units,
    int index,
    int len,
    int sym,
    bool foldDiacritics,
  ) {
    if (index + 1 >= len) return false;
    final int next = _foldSymbolOrFullwidth(units[index + 1]);
    if (sym == 0x2E) {
      // '.' prefix requires a following letter (`.NET`, `.env`, `.gitignore`).
      if (next <= 0x7F) return (_asciiFlags[next] & _fAlpha) != 0;
      return _isNonAsciiWordStart(next, foldDiacritics);
    }
    // '#' / '@' / '$' prefix requires any word char (`#tag`, `@openai`, `$100`).
    if (next <= 0x7F) return (_asciiFlags[next] & _fWord) != 0;
    return _isNonAsciiWordStart(next, foldDiacritics);
  }

  @pragma('vm:prefer-inline')
  static bool _isCurrencyPrefixNonAscii(int cu) =>
      cu == 0x00A5 || // ¥
      cu == 0x20AC || // €
      cu == 0x00A3 || // £
      cu == 0x0E3F; // ฿

  @pragma('vm:prefer-inline')
  static bool _nextIsFoldedDigit(List<int> units, int idx, int len) {
    if (idx >= len) return false;
    final int f = _foldSymbolOrFullwidth(units[idx]);
    return f >= 0x30 && f <= 0x39;
  }

  @pragma('vm:prefer-inline')
  static bool _isFoldedWordChar(int cu, bool foldDiacritics) {
    if (cu <= 0x7F) return (_asciiFlags[cu] & _fWord) != 0;
    return _isNonAsciiWordStart(cu, foldDiacritics);
  }

  @pragma('vm:prefer-inline')
  static bool _isFoldedAlpha(int cu, bool foldDiacritics) {
    if (cu <= 0x7F) return (_asciiFlags[cu] & _fAlpha) != 0;
    return _isNonAsciiWordStart(cu, foldDiacritics);
  }

  @pragma('vm:prefer-inline')
  static bool _isFoldedDigit(int cu) => cu >= 0x30 && cu <= 0x39;

  /// Scans a single Unicode word or two-tier whitelisted compound token
  /// starting at [startIndex]. Uses a reusable scratch buffer to keep the hot
  /// path allocation-free and bounds memory strictly O(1) on overlong inputs.
  static ({int nextIndex, int baseCount}) _scanWordOrCompound(
    String text,
    List<int> units,
    int startIndex,
    int len, {
    required bool foldDiacritics,
    required void Function(String token, int start, int end)? onEmit,
    required List<WmbpQueryUnit>? queryUnits,
  }) {
    final bool ownShared = !_scratchInUse;
    final _CompoundScratch scratch =
        ownShared ? _sharedScratch : _CompoundScratch();
    if (ownShared) _scratchInUse = true;
    scratch.clear();
    try {
      return _scanWordOrCompoundWithScratch(
        text,
        units,
        startIndex,
        len,
        scratch: scratch,
        foldDiacritics: foldDiacritics,
        onEmit: onEmit,
        queryUnits: queryUnits,
      );
    } finally {
      if (ownShared) _scratchInUse = false;
    }
  }

  static ({int nextIndex, int baseCount}) _scanWordOrCompoundWithScratch(
    String text,
    List<int> units,
    int startIndex,
    int len, {
    required _CompoundScratch scratch,
    required bool foldDiacritics,
    required void Function(String token, int start, int end)? onEmit,
    required List<WmbpQueryUnit>? queryUnits,
  }) {
    final bool isQuery = queryUnits != null;
    final buf = scratch.buf;
    final partStarts = scratch.partStarts;
    final partEnds = scratch.partEnds;
    final partSrcStarts = scratch.partSrcStarts;
    final partSrcEnds = scratch.partSrcEnds;
    final tier1SegStarts = scratch.tier1SegStarts;
    final tier1SegEnds = scratch.tier1SegEnds;
    final tier1SegSrcStarts = scratch.tier1SegSrcStarts;
    final tier1SegSrcEnds = scratch.tier1SegSrcEnds;
    final tier1SegFlags = scratch.tier1SegFlags;

    var hasAnyPrefix = false;
    var hasAnySuffix = false;
    var hasTechPlusHashInfix = false;
    var hasTier2 = false;
    var hasNonAsciiCase = false;
    var compoundOverflowed = false;
    var streamedBaseCount = 0;

    void appendNormalizedWordChar(int rawCu) {
      final int cu = _foldSymbolOrFullwidth(rawCu);
      if (_isIgnoredInWord(cu, foldDiacritics)) return;
      if (cu <= 0x7F) {
        buf.add((cu >= 0x41 && cu <= 0x5A) ? (cu | 0x20) : cu);
        return;
      }
      if (cu == 0x0130) {
        buf.add(0x69); // Turkish İ -> i
        return;
      }
      if (cu == 0x03C2) {
        buf.add(0x03C3); // Greek final ς -> σ
        return;
      }
      // Arabic / Persian lightweight orthographic normalization.
      if (cu >= 0x0622 && cu <= 0x06CC) {
        if (cu == 0x0622 || cu == 0x0623 || cu == 0x0625) {
          buf.add(0x0627); // آ/أ/إ -> ا
          return;
        }
        if (cu == 0x0649 || cu == 0x06CC) {
          buf.add(0x064A); // ى/ی -> ي
          return;
        }
        if (cu == 0x0629) {
          buf.add(0x0647); // ة -> ه
          return;
        }
        if (cu == 0x06A9) {
          buf.add(0x0643); // ک -> ك
          return;
        }
      }
      if (foldDiacritics) {
        if (cu >= 0x00C0 && cu <= 0x00FF) {
          final int mapped = _latin1Fold[cu - 0x00C0];
          if (mapped != 0) {
            buf.add(mapped);
            return;
          }
          if (cu == 0x00DF) {
            buf.add(0x73);
            buf.add(0x73); // ß -> ss
            return;
          }
        } else if (cu >= 0x0100 && cu <= 0x017F) {
          final int mapped = _latinExtAFold[cu - 0x0100];
          if (mapped != 0) {
            buf.add(mapped);
            return;
          }
        }
      }
      buf.add(cu);
      hasNonAsciiCase = true;
    }

    var i = startIndex;
    var segBufStart = 0;
    var segSrcStart = startIndex;
    var segHasSymbol = false;
    var segHasAffix = false;

    void closeTier1Seg(int srcEndPos) {
      tier1SegStarts.add(segBufStart);
      tier1SegEnds.add(buf.length);
      tier1SegSrcStarts.add(segSrcStart);
      tier1SegSrcEnds.add(srcEndPos);
      tier1SegFlags.add((segHasSymbol ? 1 : 0) | (segHasAffix ? 2 : 0));
    }

    String sliceNorm(int bStart, int bEnd) {
      final raw = String.fromCharCodes(buf, bStart, bEnd);
      return hasNonAsciiCase ? raw.toLowerCase() : raw;
    }

    /// Streams accumulated parts + Tier-1 segments on the write path when a
    /// pathological separator-chained span grows beyond bounds, keeping memory
    /// strictly O(1).
    void flushOverflowWriteBatch() {
      compoundOverflowed = true;
      if (onEmit != null) {
        for (int p = 0; p < partStarts.length; p++) {
          final int pLen = partEnds[p] - partStarts[p];
          if (pLen <= 0 || pLen > maxWordLength) continue;
          onEmit(
            sliceNorm(partStarts[p], partEnds[p]),
            partSrcStarts[p],
            partSrcEnds[p],
          );
          streamedBaseCount++;
        }
        for (int s = 0; s < tier1SegStarts.length; s++) {
          if ((tier1SegFlags[s] & 1) == 0) continue;
          final int st = tier1SegStarts[s];
          final int en = tier1SegEnds[s];
          if (en - st <= 0 || en - st > maxCompoundLength) continue;
          onEmit(sliceNorm(st, en), tier1SegSrcStarts[s], tier1SegSrcEnds[s]);
        }
      }
      scratch.clear();
      hasNonAsciiCase = false;
      segBufStart = 0;
    }

    // Helper: consume an optional valid prefix at current position `i`.
    void consumeOptionalPrefix() {
      if (i >= len) return;
      final int cu = _foldSymbolOrFullwidth(units[i]);
      if (cu <= 0x7F &&
          (_asciiFlags[cu] & _fPrefix) != 0 &&
          _canStartPrefix(units, i, len, cu, foldDiacritics)) {
        buf.add(cu);
        hasAnyPrefix = true;
        segHasSymbol = true;
        segHasAffix = true;
        i++;
      } else if (_isCurrencyPrefixNonAscii(cu) &&
          _nextIsFoldedDigit(units, i + 1, len)) {
        buf.add(cu);
        hasAnyPrefix = true;
        segHasSymbol = true;
        segHasAffix = true;
        i++;
      }
    }

    consumeOptionalPrefix();

    var lastPartEndedDigit = false;
    var lastPartEndedAlpha = false;

    while (i < len) {
      // Scan one core word part (`W+`). Cap buffered length at maxWordLength + 1
      // so megabyte-scale base64 / noise runs never grow [buf] unboundedly.
      final int pBufStart = buf.length;
      final int pSrcStart = i;
      var lastWordFolded = 0;
      var partOverlong = false;
      while (i < len) {
        final int raw = units[i];
        if (raw <= 0x7F) {
          final int fl = _asciiFlags[raw];
          if ((fl & _fWord) == 0) break;
          final int low = (fl & _fUpper) != 0 ? (raw | 0x20) : raw;
          if (!partOverlong) {
            if (buf.length - pBufStart < maxWordLength) {
              buf.add(low);
            } else {
              partOverlong = true;
              compoundOverflowed = true;
            }
          }
          lastWordFolded = low;
          i++;
          continue;
        }
        // Never absorb CJK / Hangul / SEA into a whitespace word.
        if (isCjk(raw) ||
            (raw >= 0xFF66 && raw <= 0xFF9F) ||
            (raw >= 0x1100 && raw <= 0x11FF) ||
            (raw >= 0x3130 && raw <= 0x318F) ||
            _seaScript(raw) != 0) {
          break;
        }
        final int folded = _foldSymbolOrFullwidth(raw);
        if (folded <= 0x7F) {
          final int fl = _asciiFlags[folded];
          if ((fl & _fWord) == 0) break;
          final int low = (fl & _fUpper) != 0 ? (folded | 0x20) : folded;
          if (!partOverlong) {
            if (buf.length - pBufStart < maxWordLength) {
              buf.add(low);
            } else {
              partOverlong = true;
              compoundOverflowed = true;
            }
          }
          lastWordFolded = low;
          i++;
          continue;
        }
        if (_isIgnoredInWord(folded, foldDiacritics)) {
          i++;
          continue;
        }
        if (_isNonAsciiWordStart(folded, foldDiacritics)) {
          if (!partOverlong) {
            if (buf.length - pBufStart < maxWordLength) {
              appendNormalizedWordChar(raw);
            } else {
              partOverlong = true;
              compoundOverflowed = true;
            }
          }
          lastWordFolded = folded;
          i++;
          continue;
        }
        break;
      }

      if (partOverlong) {
        // Drop the truncated overlong part from buf while advancing cursor.
        buf.length = pBufStart;
      }

      final int pBufEnd = buf.length;
      if (pBufEnd == pBufStart && !partOverlong) {
        // Roll back any dangling infix symbol appended just before this empty part.
        if (partEnds.isNotEmpty && buf.length > partEnds.last) {
          buf.length = partEnds.last;
        }
        if (i == startIndex) i++;
        break;
      }

      if (!partOverlong) {
        partStarts.add(pBufStart);
        partEnds.add(pBufEnd);
        partSrcStarts.add(pSrcStart);
        partSrcEnds.add(i);
      }
      lastPartEndedDigit = _isFoldedDigit(lastWordFolded);
      lastPartEndedAlpha = _isFoldedAlpha(lastWordFolded, foldDiacritics);

      // Query-side cap: stop accumulating pathological separator-chained runs.
      if (isQuery && partStarts.length >= maxQueryUnits) break;

      if (i >= len) break;

      // Inspect lookahead symbol(s) at `i` for Suffix vs Infix continuation.
      final int nextRaw = units[i];

      // Special temperature single-codepoint suffixes `℃` (U+2103) / `℉` (U+2109).
      if ((nextRaw == 0x2103 || nextRaw == 0x2109) && lastPartEndedDigit) {
        buf.add(0x00B0); // °
        buf.add(nextRaw == 0x2103 ? 0x63 : 0x66); // c / f
        hasAnySuffix = true;
        segHasSymbol = true;
        segHasAffix = true;
        i++;
        break;
      }

      // Degree sign `°` (U+00B0) suffix after digit (`90°`, `37°C`, `98.6°F`).
      if (nextRaw == 0x00B0 && lastPartEndedDigit) {
        buf.add(0x00B0);
        hasAnySuffix = true;
        segHasSymbol = true;
        segHasAffix = true;
        i++;
        if (i < len) {
          final int unitChar = _foldSymbolOrFullwidth(units[i]);
          if (unitChar == 0x43 ||
              unitChar == 0x63 ||
              unitChar == 0x46 ||
              unitChar == 0x66) {
            final bool endAfterUnit = i + 1 >= len ||
                !_isFoldedWordChar(
                    _foldSymbolOrFullwidth(units[i + 1]), foldDiacritics);
            if (endAfterUnit) {
              buf.add(unitChar | 0x20);
              i++;
            }
          }
        }
        break;
      }

      final int sym = _foldSymbolOrFullwidth(nextRaw);
      if (sym > 0x7F) break;
      final int symFl = _asciiFlags[sym];

      // 1. Check multi-char infix sequences first:
      //    `://` (URL scheme), `::` (C++/Rust namespace), `++` (C++11).
      if (sym == 0x3A &&
          i + 3 < len &&
          _foldSymbolOrFullwidth(units[i + 1]) == 0x2F &&
          _foldSymbolOrFullwidth(units[i + 2]) == 0x2F &&
          _isFoldedWordChar(
              _foldSymbolOrFullwidth(units[i + 3]), foldDiacritics)) {
        closeTier1Seg(i);
        if (!isQuery &&
            (buf.length > maxCompoundLength || compoundOverflowed) &&
            partStarts.length >= _compoundStreamFlushParts) {
          flushOverflowWriteBatch();
        } else {
          buf.add(0x3A);
          buf.add(0x2F);
          buf.add(0x2F);
        }
        i += 3;
        hasTier2 = true;
        segBufStart = buf.length;
        segSrcStart = i;
        segHasSymbol = false;
        segHasAffix = false;
        continue;
      }

      if (sym == 0x3A &&
          i + 2 < len &&
          _foldSymbolOrFullwidth(units[i + 1]) == 0x3A &&
          _isFoldedWordChar(
              _foldSymbolOrFullwidth(units[i + 2]), foldDiacritics)) {
        closeTier1Seg(i);
        if (!isQuery &&
            (buf.length > maxCompoundLength || compoundOverflowed) &&
            partStarts.length >= _compoundStreamFlushParts) {
          flushOverflowWriteBatch();
        } else {
          buf.add(0x3A);
          buf.add(0x3A);
        }
        i += 2;
        hasTier2 = true;
        segBufStart = buf.length;
        segSrcStart = i;
        segHasSymbol = false;
        segHasAffix = false;
        continue;
      }

      // `+` / `++`: can be infix (`c++11`, `a+b`) or suffix (`c++`, `g++`, `a+`).
      if (sym == 0x2B) {
        var plusCount = 1;
        if (i + 1 < len && _foldSymbolOrFullwidth(units[i + 1]) == 0x2B) {
          plusCount = 2;
        }
        final int afterPlus = i + plusCount;
        // Reject `+++` spam as separator.
        if (afterPlus < len &&
            _foldSymbolOrFullwidth(units[afterPlus]) == 0x2B) {
          break;
        }
        if (afterPlus < len &&
            _isFoldedWordChar(
                _foldSymbolOrFullwidth(units[afterPlus]), foldDiacritics)) {
          if (!isQuery &&
              (buf.length > maxCompoundLength || compoundOverflowed) &&
              partStarts.length >= _compoundStreamFlushParts) {
            flushOverflowWriteBatch();
            i = afterPlus;
            segSrcStart = i;
            segHasSymbol = false;
            segHasAffix = false;
            continue;
          }
          for (int k = 0; k < plusCount; k++) {
            buf.add(0x2B);
          }
          i = afterPlus;
          hasTechPlusHashInfix = true;
          segHasSymbol = true;
          segHasAffix = true;
          continue;
        }
        for (int k = 0; k < plusCount; k++) {
          buf.add(0x2B);
        }
        i = afterPlus;
        hasAnySuffix = true;
        segHasSymbol = true;
        segHasAffix = true;
        if (i + 1 < len &&
            _foldSymbolOrFullwidth(units[i]) == 0x2F &&
            _isFoldedWordChar(
                _foldSymbolOrFullwidth(units[i + 1]), foldDiacritics)) {
          closeTier1Seg(i);
          buf.add(0x2F);
          i++;
          hasTier2 = true;
          segBufStart = buf.length;
          segSrcStart = i;
          segHasSymbol = false;
          segHasAffix = false;
          continue;
        }
        break;
      }

      // `#`: suffix (`C#`, `F#`) or infix (`foo#1`).
      if (sym == 0x23) {
        final int afterHash = i + 1;
        if (afterHash < len &&
            _foldSymbolOrFullwidth(units[afterHash]) == 0x23) {
          break;
        }
        if (afterHash < len &&
            _isFoldedWordChar(
                _foldSymbolOrFullwidth(units[afterHash]), foldDiacritics)) {
          if (!isQuery &&
              (buf.length > maxCompoundLength || compoundOverflowed) &&
              partStarts.length >= _compoundStreamFlushParts) {
            flushOverflowWriteBatch();
            i = afterHash;
            segSrcStart = i;
            segHasSymbol = false;
            segHasAffix = false;
            continue;
          }
          buf.add(0x23);
          i = afterHash;
          hasTechPlusHashInfix = true;
          segHasSymbol = true;
          segHasAffix = true;
          continue;
        }
        buf.add(0x23);
        i = afterHash;
        hasAnySuffix = true;
        segHasSymbol = true;
        segHasAffix = true;
        if (i + 1 < len &&
            _foldSymbolOrFullwidth(units[i]) == 0x2F &&
            _isFoldedWordChar(
                _foldSymbolOrFullwidth(units[i + 1]), foldDiacritics)) {
          closeTier1Seg(i);
          buf.add(0x2F);
          i++;
          hasTier2 = true;
          segBufStart = buf.length;
          segSrcStart = i;
          segHasSymbol = false;
          segHasAffix = false;
          continue;
        }
        break;
      }

      // `%`: suffix only after a digit (`100%`, `99.9%`).
      if (sym == 0x25) {
        if (lastPartEndedDigit) {
          buf.add(0x25);
          i++;
          hasAnySuffix = true;
          segHasSymbol = true;
          segHasAffix = true;
        }
        break;
      }

      // `'` (apostrophe): Tier-1 infix only when flanked by letters (`user's`, `l'homme`).
      if (sym == 0x27) {
        if (lastPartEndedAlpha &&
            i + 1 < len &&
            _isFoldedAlpha(
                _foldSymbolOrFullwidth(units[i + 1]), foldDiacritics)) {
          if (!isQuery &&
              (buf.length > maxCompoundLength || compoundOverflowed) &&
              partStarts.length >= _compoundStreamFlushParts) {
            flushOverflowWriteBatch();
            i++;
            segSrcStart = i;
            segHasSymbol = false;
            segHasAffix = false;
            continue;
          }
          buf.add(0x27);
          i++;
          segHasSymbol = true;
          continue;
        }
        break;
      }

      // `.`: Tier-1 infix when followed by a word char (`v3.6.5`, `example.com`, `99.9`).
      if (sym == 0x2E) {
        if (i + 1 < len &&
            _isFoldedWordChar(
                _foldSymbolOrFullwidth(units[i + 1]), foldDiacritics)) {
          if (!isQuery &&
              (buf.length > maxCompoundLength || compoundOverflowed) &&
              partStarts.length >= _compoundStreamFlushParts) {
            flushOverflowWriteBatch();
            i++;
            segSrcStart = i;
            segHasSymbol = false;
            segHasAffix = false;
            continue;
          }
          buf.add(0x2E);
          i++;
          segHasSymbol = true;
          continue;
        }
        break;
      }

      // Tier-2 infix joiners: `-`, `/`, `:`, `@`, `&`, `*`, `=`.
      if ((symFl & _fTier2Infix) != 0) {
        if (i + 1 < len) {
          final int afterSym = _foldSymbolOrFullwidth(units[i + 1]);
          final bool nextIsWord = _isFoldedWordChar(afterSym, foldDiacritics);
          final bool nextIsValidPrefix = !nextIsWord &&
              ((afterSym <= 0x7F &&
                      (_asciiFlags[afterSym] & _fPrefix) != 0 &&
                      _canStartPrefix(
                          units, i + 1, len, afterSym, foldDiacritics)) ||
                  (_isCurrencyPrefixNonAscii(afterSym) &&
                      _nextIsFoldedDigit(units, i + 2, len)));
          if (nextIsWord || nextIsValidPrefix) {
            closeTier1Seg(i);
            if (!isQuery &&
                (buf.length > maxCompoundLength || compoundOverflowed) &&
                partStarts.length >= _compoundStreamFlushParts) {
              flushOverflowWriteBatch();
              i++;
              hasTier2 = true;
              segSrcStart = i;
              segHasSymbol = false;
              segHasAffix = false;
              if (nextIsValidPrefix) {
                consumeOptionalPrefix();
              }
              continue;
            }
            buf.add(sym);
            i++;
            hasTier2 = true;
            segBufStart = buf.length;
            segSrcStart = i;
            segHasSymbol = false;
            segHasAffix = false;
            if (nextIsValidPrefix) {
              consumeOptionalPrefix();
            }
            continue;
          }
        }
        break;
      }

      break;
    }

    // Close final Tier-1 segment.
    if (buf.length > segBufStart) {
      closeTier1Seg(i);
    }

    final int srcEnd = i;
    if (partStarts.isEmpty) {
      return (nextIndex: srcEnd, baseCount: streamedBaseCount);
    }

    // Pure single plain word (no prefixes, suffixes, or infixes).
    final bool isPlainSingleWord = !compoundOverflowed &&
        partStarts.length == 1 &&
        !hasAnyPrefix &&
        !hasAnySuffix;
    if (isPlainSingleWord) {
      final int wLen = partEnds[0] - partStarts[0];
      if (wLen <= 0 || wLen > maxWordLength) {
        return (nextIndex: srcEnd, baseCount: streamedBaseCount);
      }
      final String word = sliceNorm(partStarts[0], partEnds[0]);
      if (isQuery) {
        queryUnits.add(WmbpQueryUnit.plain(word));
      } else if (onEmit != null) {
        onEmit(word, startIndex, srcEnd);
      }
      return (nextIndex: srcEnd, baseCount: streamedBaseCount + 1);
    }

    // Compound or symbol-atomic token.
    final String? wholeCompound =
        (!compoundOverflowed && buf.length <= maxCompoundLength)
            ? sliceNorm(0, buf.length)
            : null;

    if (isQuery) {
      // Determine symbolAtomic vs multi-part compound.
      // Single-segment tokens distinguished by prefix/suffix/+/#: `c++`, `c#`,
      // `.net`, `100%`, `99.9%`, `$100`, `$9.99`, `37°c`, `90°`, `@openai`,
      // `#tag`, `c++11` -> symbolAtomic (strict exact match, never degrade).
      final bool isSymbolAtomic = !hasTier2 &&
          (hasAnyPrefix || hasAnySuffix || hasTechPlusHashInfix) &&
          wholeCompound != null;
      if (isSymbolAtomic) {
        queryUnits.add(WmbpQueryUnit.symbolAtomic(wholeCompound));
        return (nextIndex: srcEnd, baseCount: 1);
      }
      final parts = <String>[];
      final boostList = <String>[];
      final seenBoosts = <String>{};
      if (tier1SegStarts.length > 1) {
        // For segments carrying affix symbols (e.g. `c++` in `c/c++`, `.env`
        // in `foo/.env`, `$100` in `price=$100`), require the affixed Tier-1
        // token itself instead of degrading to bare `c`/`env`/`100`.
        var pIdx = 0;
        for (int s = 0; s < tier1SegStarts.length; s++) {
          final int st = tier1SegStarts[s];
          final int en = tier1SegEnds[s];
          final int flags = tier1SegFlags[s];
          if ((flags & 2) != 0 && en - st > 0 && en - st <= maxCompoundLength) {
            parts.add(sliceNorm(st, en));
            while (pIdx < partStarts.length && partEnds[pIdx] <= en) {
              pIdx++;
            }
          } else {
            while (pIdx < partStarts.length && partEnds[pIdx] <= en) {
              final int pLen = partEnds[pIdx] - partStarts[pIdx];
              if (pLen > 0 && pLen <= maxWordLength) {
                parts.add(sliceNorm(partStarts[pIdx], partEnds[pIdx]));
              }
              pIdx++;
            }
            if ((flags & 1) != 0 &&
                en - st > 0 &&
                en - st <= maxCompoundLength) {
              final String sub = sliceNorm(st, en);
              if (sub != wholeCompound && seenBoosts.add(sub)) {
                boostList.add(sub);
              }
            }
          }
        }
      } else {
        for (int p = 0; p < partStarts.length; p++) {
          final int pLen = partEnds[p] - partStarts[p];
          if (pLen <= 0 || pLen > maxWordLength) continue;
          parts.add(sliceNorm(partStarts[p], partEnds[p]));
        }
      }
      if (parts.isEmpty) {
        if (wholeCompound != null) {
          queryUnits.add(WmbpQueryUnit.plain(wholeCompound));
          return (nextIndex: srcEnd, baseCount: 1);
        }
        return (nextIndex: srcEnd, baseCount: 0);
      }
      if (parts.length == 1 && wholeCompound == parts.first) {
        queryUnits.add(WmbpQueryUnit.plain(parts.first));
        return (nextIndex: srcEnd, baseCount: 1);
      }
      queryUnits.add(WmbpQueryUnit.compound(
        exact: wholeCompound,
        parts: parts,
        tier1Boosts: boostList,
      ));
      return (nextIndex: srcEnd, baseCount: parts.length);
    }

    // Write path: emit constituent parts + Tier-1 tight atoms + whole compound
    // directly without intermediate String/Range lists.
    var emittedBase = streamedBaseCount;
    if (onEmit != null) {
      for (int p = 0; p < partStarts.length; p++) {
        final int pStart = partStarts[p];
        final int pEnd = partEnds[p];
        final int pLen = pEnd - pStart;
        if (pLen <= 0 || pLen > maxWordLength) continue;
        // Suppress bare 1-char stem directly followed by `+` or `#`
        // (e.g. `C++`, `C#`, `F#`, `g++`, `A+`) so searching `C` does not
        // falsely recall `C++`/`C#`, while preserving `@openai`->`openai`,
        // `#tag`->`tag`, `$100`->`100`, `.NET`->`net`, and `C/C++`->`c`.
        if (pLen == 1 &&
            pEnd < buf.length &&
            (buf[pEnd] == 0x2B || buf[pEnd] == 0x23) &&
            (wholeCompound != null || tier1SegStarts.length > 1)) {
          continue;
        }
        onEmit(
          sliceNorm(pStart, pEnd),
          partSrcStarts[p],
          partSrcEnds[p],
        );
        emittedBase++;
      }
      if (tier1SegStarts.length > 1 || compoundOverflowed) {
        for (int s = 0; s < tier1SegStarts.length; s++) {
          if ((tier1SegFlags[s] & 1) == 0) continue;
          final int st = tier1SegStarts[s];
          final int en = tier1SegEnds[s];
          if (en - st <= 0 || en - st > maxCompoundLength) continue;
          final String sub = sliceNorm(st, en);
          if (sub == wholeCompound) continue;
          onEmit(sub, tier1SegSrcStarts[s], tier1SegSrcEnds[s]);
        }
      }
      if (wholeCompound != null) {
        onEmit(wholeCompound, startIndex, srcEnd);
        if (emittedBase == streamedBaseCount) emittedBase++;
      }
    }
    return (nextIndex: srcEnd, baseCount: emittedBase);
  }

  /// Trims whitespace and applies universal case/fullwidth/symbol folding.
  static String normalizeTerm(String term) => TextQuery.normalizeTerm(term);

  /// Folds fullwidth ASCII (`U+FF01..U+FF5E`), fullwidth currency, curly
  /// apostrophes, hyphens, `×`→`*`, and Arabic percent sign `٪`→`%`.
  @pragma('vm:prefer-inline')
  static int _foldSymbolOrFullwidth(int cu) {
    if (cu <= 0x7F) return cu;
    if (cu >= 0xFF01 && cu <= 0xFF5E) return cu - 0xFEE0;
    if (cu == 0x2018 || cu == 0x2019 || cu == 0x02BC) return 0x0027; // '
    if (cu == 0x2010 || cu == 0x2011) return 0x002D; // -
    if (cu == 0x00D7) return 0x002A; // × -> *
    if (cu == 0xFFE5) return 0x00A5; // ￥ -> ¥
    if (cu == 0xFFE1) return 0x00A3; // ￡ -> £
    if (cu == 0x066A) return 0x0025; // ٪ -> %
    return cu;
  }

  /// Characters silently ignored inside a word (soft hyphen, Arabic tashkeel /
  /// tatweel, and Latin combining diacritics when [foldDiacritics] is enabled).
  @pragma('vm:prefer-inline')
  static bool _isIgnoredInWord(int cu, bool foldDiacritics) {
    if (cu == 0x00AD) return true; // soft hyphen
    if (cu == 0x0640 || (cu >= 0x064B && cu <= 0x065F) || cu == 0x0670) {
      return true; // Arabic tatweel + tashkeel
    }
    if (foldDiacritics && cu >= 0x0300 && cu <= 0x036F) return true;
    return false;
  }

  /// True for non-ASCII BMP characters belonging to whitespace-delimited word
  /// scripts (not CJK/Hangul, not spaceless SEA, not punctuation/symbols).
  @pragma('vm:prefer-inline')
  static bool _isNonAsciiWordStart(int cu, bool foldDiacritics) {
    if (cu <= 0x7F) return false;
    if (isCjk(cu) || _seaScript(cu) != 0) return false;
    if ((cu >= 0xFF66 && cu <= 0xFF9F) ||
        (cu >= 0x1100 && cu <= 0x11FF) ||
        (cu >= 0x3130 && cu <= 0x318F)) {
      return false;
    }
    if (_isIgnoredInWord(cu, foldDiacritics)) return false;
    return !_isNonAsciiSeparator(cu);
  }

  static bool _isNonAsciiSeparator(int cu) {
    if (cu >= 0x00A0 && cu <= 0x00BF) {
      return cu != 0x00AA && cu != 0x00B5 && cu != 0x00BA;
    }
    if (cu == 0x00D7 || cu == 0x00F7) return true;
    // Armenian / Hebrew punctuation
    if ((cu >= 0x055A && cu <= 0x055F) ||
        cu == 0x0589 ||
        cu == 0x058A ||
        cu == 0x05BE ||
        cu == 0x05C0 ||
        cu == 0x05C3 ||
        cu == 0x05C6 ||
        cu == 0x05F3 ||
        cu == 0x05F4) {
      return true;
    }
    // Arabic / Urdu punctuation
    if (cu == 0x060C ||
        cu == 0x061B ||
        cu == 0x061F ||
        cu == 0x06D4 ||
        cu == 0x06DD ||
        cu == 0x06DE ||
        cu == 0x06E9) {
      return true;
    }
    // Devanagari / Indic Danda & Double Danda
    if (cu == 0x0964 || cu == 0x0965 || cu == 0x0970) return true;
    // Thai / Lao / Myanmar / Khmer punctuation
    if (cu == 0x0E2F ||
        cu == 0x0E3F ||
        cu == 0x0E46 ||
        cu == 0x0E4F ||
        cu == 0x0E5A ||
        cu == 0x0E5B ||
        cu == 0x0EAF ||
        cu == 0x0EC6 ||
        cu == 0x104A ||
        cu == 0x104B ||
        (cu >= 0x17D4 && cu <= 0x17DB)) {
      return true;
    }
    // Tibetan syllable tsheg & sentence shad
    if (cu >= 0x0F04 && cu <= 0x0F14) return true;
    // Ethiopic punctuation
    if (cu >= 0x1360 && cu <= 0x1368) return true;
    // General punctuation, currency/math/box/arrows/dingbats, CJK symbols
    if ((cu >= 0x2000 && cu <= 0x206F) ||
        (cu >= 0x20A0 && cu <= 0x214F) ||
        (cu >= 0x2190 && cu <= 0x23FF) ||
        (cu >= 0x2500 && cu <= 0x27BF) ||
        (cu >= 0x2E00 && cu <= 0x2E7F) ||
        (cu >= 0x3000 && cu <= 0x303F && cu != 0x3005) ||
        cu == 0x30A0 ||
        cu == 0x30FB ||
        (cu >= 0xD800 && cu <= 0xDFFF) ||
        (cu >= 0xFE10 && cu <= 0xFE1F) ||
        (cu >= 0xFE30 && cu <= 0xFE6F) ||
        cu == 0xFEFF ||
        (cu >= 0xFF01 && cu <= 0xFF0F) ||
        (cu >= 0xFF1A && cu <= 0xFF20) ||
        (cu >= 0xFF3B && cu <= 0xFF40) ||
        (cu >= 0xFF5B && cu <= 0xFF65) ||
        (cu >= 0xFFE0 && cu <= 0xFFEF)) {
      return true;
    }
    return false;
  }

  /// Returns non-zero script id for spaceless Southeast Asian scripts:
  /// `1` Thai, `2` Lao, `3` Myanmar, `4` Khmer; `0` otherwise.
  @pragma('vm:prefer-inline')
  static int _seaScript(int cu) {
    if (cu < 0x0E00) return 0;
    if (cu <= 0x0E7F) {
      if (cu == 0x0E2F ||
          cu == 0x0E3F ||
          cu == 0x0E46 ||
          cu == 0x0E4F ||
          cu == 0x0E5A ||
          cu == 0x0E5B) {
        return 0;
      }
      return 1; // Thai
    }
    if (cu <= 0x0EFF) {
      if (cu == 0x0EAF || cu == 0x0EC6) return 0;
      return 2; // Lao
    }
    if (cu >= 0x1000 && cu <= 0x109F) {
      if (cu == 0x104A || cu == 0x104B) return 0;
      return 3; // Myanmar
    }
    if (cu >= 0x1780 && cu <= 0x17FF) {
      if (cu >= 0x17D4 && cu <= 0x17DB) return 0;
      return 4; // Khmer
    }
    if (cu >= 0x19E0 && cu <= 0x19FF) return 4; // Khmer Symbols
    if ((cu >= 0xA9E0 && cu <= 0xA9FF) || (cu >= 0xAA60 && cu <= 0xAA7F)) {
      return 3; // Myanmar Extended-A/B
    }
    return 0;
  }

  @pragma('vm:prefer-inline')
  static bool _isSeaViramaOrCoeng(int script, int cu) {
    if (script == 3) return cu == 0x1039; // Myanmar Virama
    if (script == 4) return cu == 0x17D2; // Khmer Coeng
    return false;
  }

  @pragma('vm:prefer-inline')
  static bool _isSeaAttach(int script, int cu) {
    switch (script) {
      case 1: // Thai combining vowels & tone marks
        return cu == 0x0E31 ||
            (cu >= 0x0E34 && cu <= 0x0E3A) ||
            (cu >= 0x0E47 && cu <= 0x0E4E);
      case 2: // Lao combining vowels & tone marks
        return cu == 0x0EB1 ||
            (cu >= 0x0EB4 && cu <= 0x0EBC) ||
            (cu >= 0x0EC8 && cu <= 0x0ECD);
      case 3: // Myanmar medials, dependent vowels, tones, asat
        return (cu >= 0x102B && cu <= 0x103E && cu != 0x1039) ||
            (cu >= 0x1056 && cu <= 0x1059) ||
            (cu >= 0x105E && cu <= 0x1060) ||
            (cu >= 0x1062 && cu <= 0x1064) ||
            (cu >= 0x1067 && cu <= 0x106D) ||
            (cu >= 0x1071 && cu <= 0x1074) ||
            (cu >= 0x1082 && cu <= 0x108D) ||
            cu == 0x108F ||
            (cu >= 0x109A && cu <= 0x109D) ||
            (cu >= 0xAA7B && cu <= 0xAA7D);
      case 4: // Khmer dependent vowels & signs
        return (cu >= 0x17B4 && cu <= 0x17D1) || cu == 0x17D3 || cu == 0x17DD;
      default:
        return false;
    }
  }

  static int _applyDakuten(int fullKana) {
    if (fullKana == 0x30A6) return 0x30F4; // ウ -> ヴ
    // カキクケコ / サシスセソ / タチツテト (even/odd pairs)
    if ((fullKana >= 0x30AB && fullKana <= 0x30C1 && (fullKana & 1) == 1) ||
        (fullKana >= 0x30C4 && fullKana <= 0x30C8 && (fullKana & 1) == 0)) {
      return fullKana + 1;
    }
    // ハヒフヘホ
    if (fullKana == 0x30CF ||
        fullKana == 0x30D2 ||
        fullKana == 0x30D5 ||
        fullKana == 0x30D8 ||
        fullKana == 0x30DB) {
      return fullKana + 1;
    }
    return 0;
  }

  static int _applyHandakuten(int fullKana) {
    if (fullKana == 0x30CF ||
        fullKana == 0x30D2 ||
        fullKana == 0x30D5 ||
        fullKana == 0x30D8 ||
        fullKana == 0x30DB) {
      return fullKana + 2;
    }
    return 0;
  }

  /// Builds a 2-code-point string without allocating a temporary `List<int>`.
  static String _buildBigram(int cp1, int cp2) {
    var n = 0;
    if (cp1 <= 0xFFFF) {
      _bigramBuf[n++] = cp1;
    } else {
      final int v = cp1 - 0x10000;
      _bigramBuf[n++] = 0xD800 | (v >> 10);
      _bigramBuf[n++] = 0xDC00 | (v & 0x3FF);
    }
    if (cp2 <= 0xFFFF) {
      _bigramBuf[n++] = cp2;
    } else {
      final int v = cp2 - 0x10000;
      _bigramBuf[n++] = 0xD800 | (v >> 10);
      _bigramBuf[n++] = 0xDC00 | (v & 0x3FF);
    }
    return String.fromCharCodes(_bigramBuf, 0, n);
  }

  static bool isWordUnit(int cu) {
    if (cu <= 0x7F) return (_asciiFlags[cu] & _fWord) != 0;
    return _isNonAsciiWordStart(_foldSymbolOrFullwidth(cu), false);
  }

  /// True for BMP CJK ideographs, Japanese Kana, `々`, and Hangul Syllables.
  /// Excludes Katakana punctuation `゠` (U+30A0) and `・` (U+30FB).
  @pragma('vm:prefer-inline')
  static bool isCjk(int cu) {
    return (cu >= 0x4E00 && cu <= 0x9FFF) ||
        (cu >= 0x3400 && cu <= 0x4DBF) ||
        (cu >= 0x3040 && cu <= 0x30FF && cu != 0x30FB && cu != 0x30A0) ||
        (cu >= 0xAC00 && cu <= 0xD7AF) ||
        (cu >= 0xF900 && cu <= 0xFAFF) ||
        (cu >= 0x31F0 && cu <= 0x31FF) ||
        cu == 0x3005;
  }

  /// True for BMP and supplementary-plane CJK ideographs (Extension B–I),
  /// Kana, and Hangul Syllables.
  @pragma('vm:prefer-inline')
  static bool isCjkCodePoint(int cp) {
    return isCjk(cp) ||
        (cp >= 0x20000 && cp <= 0x2EBEF) ||
        (cp >= 0x2F800 && cp <= 0x2FA1F) ||
        (cp >= 0x30000 && cp <= 0x323AF);
  }

  /// True when [term] is a single CJK/Hangul character (BMP or supplementary).
  static bool isCjkUnigram(String term) {
    if (term.length == 1) return isCjk(term.codeUnitAt(0));
    if (term.length == 2) {
      final int cu0 = term.codeUnitAt(0);
      final int cu1 = term.codeUnitAt(1);
      if (cu0 >= 0xD800 && cu0 <= 0xDBFF && cu1 >= 0xDC00 && cu1 <= 0xDFFF) {
        final int cp = 0x10000 + ((cu0 - 0xD800) << 10) + (cu1 - 0xDC00);
        return isCjkCodePoint(cp);
      }
    }
    return false;
  }

  /// True when [term] is two consecutive CJK/Hangul characters.
  static bool isCjkBigram(String term) {
    final int n = term.length;
    if (n < 2 || n > 4) return false;
    if (n == 2) {
      return isCjk(term.codeUnitAt(0)) && isCjk(term.codeUnitAt(1));
    }
    var count = 0;
    for (final cp in term.runes) {
      if (!isCjkCodePoint(cp)) return false;
      count++;
      if (count > 2) return false;
    }
    return count == 2;
  }

  /// True when [term] is a pure CJK/Hangul run of `>= 3` characters.
  static bool isLongPureCjk(String term) {
    if (term.length < 3) return false;
    final units = term.codeUnits;
    final int n = units.length;
    var count = 0;
    for (int i = 0; i < n; i++) {
      final int cu = units[i];
      if (cu >= 0xD800 && cu <= 0xDBFF && i + 1 < n) {
        final int cu2 = units[i + 1];
        if (cu2 >= 0xDC00 && cu2 <= 0xDFFF) {
          final int cp = 0x10000 + ((cu - 0xD800) << 10) + (cu2 - 0xDC00);
          if (!isCjkCodePoint(cp)) return false;
          i++;
          count++;
          continue;
        }
      }
      if (!isCjk(cu)) return false;
      count++;
    }
    return count >= 3;
  }

  /// Adds overlapping CJK/Hangul bigrams from a pure CJK [term] into [counts].
  static void addOverlappingCjkBigrams(String term, Map<String, int> counts) {
    if (!isLongPureCjk(term)) return;
    final units = term.codeUnits;
    final int n = units.length;
    var prev = -1;
    for (int i = 0; i < n; i++) {
      int cp = units[i];
      if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < n) {
        final int cu2 = units[i + 1];
        if (cu2 >= 0xDC00 && cu2 <= 0xDFFF) {
          cp = 0x10000 + ((cp - 0xD800) << 10) + (cu2 - 0xDC00);
          i++;
        }
      }
      if (prev >= 0) {
        final key = _buildBigram(prev, cp);
        counts[key] = (counts[key] ?? 0) + 1;
      }
      prev = cp;
    }
  }
}

/// Reusable scratch buffers for [WmbpTokenizer._scanWordOrCompound] so
/// non-ASCII words and compound tokens incur zero per-token List allocations.
final class _CompoundScratch {
  final List<int> buf = <int>[];
  final List<int> partStarts = <int>[];
  final List<int> partEnds = <int>[];
  final List<int> partSrcStarts = <int>[];
  final List<int> partSrcEnds = <int>[];
  final List<int> tier1SegStarts = <int>[];
  final List<int> tier1SegEnds = <int>[];
  final List<int> tier1SegSrcStarts = <int>[];
  final List<int> tier1SegSrcEnds = <int>[];

  /// Packed bit flags per Tier-1 segment: bit 0 = hasSymbol, bit 1 = hasAffix.
  final List<int> tier1SegFlags = <int>[];

  void clear() {
    buf.clear();
    partStarts.clear();
    partEnds.clear();
    partSrcStarts.clear();
    partSrcEnds.clear();
    tier1SegStarts.clear();
    tier1SegEnds.clear();
    tier1SegSrcStarts.clear();
    tier1SegSrcEnds.clear();
    tier1SegFlags.clear();
  }
}

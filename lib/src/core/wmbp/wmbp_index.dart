import 'dart:typed_data';

import '../../model/sparse_vector_data.dart';
import '../../model/table_schema.dart';
import '../../model/text_query.dart';
import '../../model/wal_pointer.dart';
import '../compute/yield_controller.dart';
import 'wmbp_constants.dart';
import 'wmbp_scheduler.dart';
import 'wmbp_score.dart';
import 'wmbp_store.dart';
import 'wmbp_tokenizer.dart';
import 'wmbp_window.dart';

/// In-memory WMBP corpus: pending read cache plus sealed tri-state windows.
class WmbpCorpus implements WmbpPostingSource {
  TextIndexConfig _textConfig;

  WmbpCorpus({TextIndexConfig? textConfig})
      : _textConfig = textConfig ?? TextIndexConfig.defaultConfig;

  /// Active text tokenization configuration for writes and query compilation.
  TextIndexConfig get textConfig => _textConfig;

  /// Updates [textConfig] in place for subsequent writes and queries without
  /// requiring a full-table index rebuild.
  void updateTextConfig(TextIndexConfig? config) {
    final effective = config ?? TextIndexConfig.defaultConfig;
    if (_textConfig == effective) return;
    _textConfig = effective;
    _queryPlanCache.clear();
    // Clear cached rawValue on unsealed local overlays so an explicit update
    // with the same text re-tokenizes under the new config instead of being
    // skipped as unchanged.
    for (final doc in _pending.values) {
      doc.rawValue = null;
    }
  }

  int _nextDocId = 0;
  int _activeDocs = 0;

  /// Newly minted term ids not yet durable on sealed dict (id → name).
  final Map<int, String> _pendingTermNames = <int, String>{};

  /// Reverse of [_pendingTermNames] for assign / compile.
  final Map<String, int> _pendingTermIds = <String, int>{};

  /// Bounded overlay for sealed-resolved names (avoids reminting after cache miss).
  final Map<String, int> _hotTermIds = <String, int>{};
  static const int _hotTermCap = 65536;

  /// Packed `(cu1 << 16) | cu2 -> termId` cache for BMP CJK bigrams so repeat
  /// bigrams skip `String.substring` allocation and String hashing on writes.
  final Map<int, int> _cjkBigramTermIds = <int, int>{};
  static const int _cjkBigramCacheCap = 131072;
  final Uint16List _bigramPairBuf = Uint16List(2);

  /// Dense local DF counters for `termId < _denseDfMaxCap` (1-cycle array
  /// inc/dec on writes without allocating `_TermChain` objects or Map lookups).
  static const int _denseDfMaxCap = 1 << 20;
  Int32List _denseDf = Int32List(1024);
  bool _hasDenseDf = false;

  int _nextTermId = 1;
  final Map<String, int> _pkToDoc = <String, int>{};
  final Map<String, int> _pkSig = <String, int>{};
  final Map<int, _Doc> _docs = <int, _Doc>{};
  final Map<int, _TermChain> _terms = <int, _TermChain>{};
  final Map<int, Uint32List> _masks = <int, Uint32List>{};
  final Map<int, int> _activeCount = <int, int>{};

  /// Resident `_docs` count per window — O(1) empty-window checks on evict.
  final Map<int, int> _windowDocCounts = <int, int>{};
  final Map<int, _Doc> _pending = <int, _Doc>{};
  final Set<int> _inactive = <int>{};
  final Map<int, WalPointer> _deleteMarks = <int, WalPointer>{};

  /// PK for each inactive sealed docId (scoped seal filters by flush PKs).
  final Map<int, String> _inactivePkByDoc = <int, String>{};
  int _deleteSeq = 1;
  final Map<int, int> _inactiveWindows = <int, int>{};
  final Set<String> _removedPks = <String>{};

  /// Cold-rev DML deactivations deferred until commit (zero await on DML path).
  final Map<String, WalPointer?> _pendingDeactivatePks =
      <String, WalPointer?>{};
  final Set<String> _missingTerms = <String>{};
  final Map<Object, ({List<WmbpQueryTerm> terms, int missing})>
      _queryPlanCache = <Object, ({List<WmbpQueryTerm> terms, int missing})>{};
  WmbpSealedView? _sealed;

  /// Sealed already counts these local docs during chunked `_evictFlushed`.
  int _handoffLocalDocs = 0;

  /// Sealed already subtracted these; they may still sit in [_inactive].
  int _handoffInactiveExtra = 0;

  /// Inactive docIds compensated during handoff; cleared in [_evictFlushed].
  /// May include sealed PK-overwrite expands that were still in [_inactive].
  List<int>? _handoffInactiveClear;

  /// Local df still includes these term credits that sealed already published.
  Map<int, int>? _handoffDfCredit;

  static const int _queryPlanCacheCap = 8192;

  WmbpSearchStats lastStats = WmbpSearchStats();

  int get nextDocId => _nextDocId;

  int get residentDocCount => _docs.length;

  /// Coarse overlay heap for ResourceManager polls (O(1) lengths only).
  ///
  /// Intentionally rough — covers the large residents (`_docs` / `_terms` /
  /// `_pkToDoc` / `_masks`). Smaller maps are ignored; OS low-memory still
  /// triggers eviction as a backstop when this under-reports.
  int get estimatedResidentBytes =>
      _docs.length * 512 +
      _terms.length * 48 +
      _pkToDoc.length * 64 +
      _masks.length * WmbpConstants.activeMaskBytes +
      _denseDf.lengthInBytes +
      _cjkBigramTermIds.length * 48;

  bool get prefersPagedSearch => _sealed != null;

  WmbpSealedView? get sealedView => _sealed;

  void attachSealed(WmbpSealedView view) {
    _sealed = view;
    _cjkBigramTermIds.clear();
    if (view.nextDocId > _nextDocId) _nextDocId = view.nextDocId;
    if (view.nextTermId > _nextTermId) _nextTermId = view.nextTermId;
  }

  @override
  int get activeDocCount {
    final int sealed = _sealed?.activeDocs ?? 0;
    final int total = _activeDocs +
        sealed -
        _inactive.length -
        _handoffLocalDocs +
        _handoffInactiveExtra;
    return total < 0 ? 0 : total;
  }

  static const int _docHashInitialCap = 8192;
  int _docHashCap = _docHashInitialCap;
  int _docHashMask = _docHashInitialCap - 1;
  Int32List _docHashTermIds = Int32List(_docHashInitialCap);
  Uint8List _docHashTfs = Uint8List(_docHashInitialCap);
  Int32List _docHashStamps = Int32List(_docHashInitialCap);
  Int32List _docHashSlots = Int32List(_docHashInitialCap);
  int _docHashStamp = 0;

  void _growDocHash(int stamp) {
    final int oldCap = _docHashCap;
    final oldTermIds = _docHashTermIds;
    final oldTfs = _docHashTfs;
    final oldStamps = _docHashStamps;
    final int newCap = oldCap << 1;
    final newTermIds = Int32List(newCap);
    final newTfs = Uint8List(newCap);
    final newStamps = Int32List(newCap);
    final int newMask = newCap - 1;
    for (int i = 0; i < oldCap; i++) {
      if (oldStamps[i] != stamp) continue;
      final int id = oldTermIds[i];
      var slot = (id * 2654435761) & newMask;
      while (newStamps[slot] == stamp) {
        slot = (slot + 1) & newMask;
      }
      newStamps[slot] = stamp;
      newTermIds[slot] = id;
      newTfs[slot] = oldTfs[i];
    }
    _docHashCap = newCap;
    _docHashMask = newMask;
    _docHashTermIds = newTermIds;
    _docHashTfs = newTfs;
    _docHashStamps = newStamps;
    _docHashSlots = Int32List(newCap);
  }

  void upsertText(String primaryKey, String? text) {
    if (text == null || text.isEmpty) {
      remove(primaryKey);
      return;
    }

    _docHashStamp++;
    if (_docHashStamp >= 0x7FFFFFFF) {
      _docHashStamps.fillRange(0, _docHashCap, 0);
      _docHashStamp = 1;
    }
    final int stamp = _docHashStamp;
    var docTermCount = 0;

    void addTermId(int id) {
      // Grow before insert so unique-term count never fills the table
      // (linear probing would otherwise spin forever).
      if (docTermCount >= (_docHashCap * 3) ~/ 4) {
        _growDocHash(stamp);
        // Rebuild slot index after rehash.
        docTermCount = 0;
        final stamps = _docHashStamps;
        final slots = _docHashSlots;
        for (int i = 0; i < _docHashCap; i++) {
          if (stamps[i] == stamp) {
            slots[docTermCount++] = i;
          }
        }
      }
      final stamps = _docHashStamps;
      final termIds = _docHashTermIds;
      final tfs = _docHashTfs;
      final slots = _docHashSlots;
      final int mask = _docHashMask;
      var slot = (id * 2654435761) & mask;
      while (stamps[slot] == stamp) {
        if (termIds[slot] == id) {
          if (tfs[slot] < 255) tfs[slot]++;
          return;
        }
        slot = (slot + 1) & mask;
      }
      stamps[slot] = stamp;
      termIds[slot] = id;
      tfs[slot] = 1;
      slots[docTermCount++] = slot;
    }

    void addTerm(String key) {
      addTermId(_termId(key));
    }

    void addBmpBigram(int cu1, int cu2) {
      // Exact non-negative 32-bit key on both Dart VM and Web (dart2js).
      final int packed = cu1 * 65536 + cu2;
      int? id = _cjkBigramTermIds[packed];
      if (id == null) {
        _bigramPairBuf[0] = cu1;
        _bigramPairBuf[1] = cu2;
        id = _termId(String.fromCharCodes(_bigramPairBuf));
        if (_cjkBigramTermIds.length < _cjkBigramCacheCap) {
          _cjkBigramTermIds[packed] = id;
        }
      }
      addTermId(id);
    }

    final int docLen = WmbpTokenizer.scanTokens(
      text,
      addTerm,
      onBmpBigram: _textConfig.emitCjkUnigrams ? null : addBmpBigram,
      emitCjkUnigrams: _textConfig.emitCjkUnigrams,
      foldDiacritics: _textConfig.foldDiacritics,
    );

    if (docTermCount == 0) {
      remove(primaryKey);
      return;
    }

    final docTermIds = Int32List(docTermCount);
    final docQ8s = Uint8List(docTermCount);
    var outCount = 0;
    var sig = 0;
    final termIds = _docHashTermIds;
    final tfs = _docHashTfs;
    final slots = _docHashSlots;
    final double k1Norm = WmbpScore.bm25K1Norm(docLen);
    final int q1 = WmbpScore.quantizeTermFrequencyWithNorm(1, k1Norm);
    for (int t = 0; t < docTermCount; t++) {
      final int slot = slots[t];
      final int id = termIds[slot];
      final int tf = tfs[slot];
      final int q =
          tf == 1 ? q1 : WmbpScore.quantizeTermFrequencyWithNorm(tf, k1Norm);
      if (q <= 0) continue;
      docTermIds[outCount] = id;
      docQ8s[outCount] = q;
      outCount++;
      sig = (sig * 31 + id * 101 + q) & 0x7FFFFFFF;
    }
    if (outCount == 0) {
      remove(primaryKey);
      return;
    }
    _upsertCompact(
      primaryKey,
      outCount == docTermCount
          ? docTermIds
          : Int32List.sublistView(docTermIds, 0, outCount),
      outCount == docTermCount
          ? docQ8s
          : Uint8List.sublistView(docQ8s, 0, outCount),
      sig,
      rawValue: text,
    );
  }

  void upsertWeightedTerms(String primaryKey, Map<String, double> terms) {
    final impacts = <int, int>{};
    for (final entry in terms.entries) {
      final int q = WmbpScore.quantizePositive(entry.value);
      if (q <= 0) continue;
      impacts[_termId(entry.key)] = q;
    }
    if (impacts.isEmpty) {
      remove(primaryKey);
      return;
    }
    _upsert(primaryKey, impacts);
  }

  void upsertSparse(String primaryKey, SparseVectorData data) {
    final impacts = <int, int>{};
    final int n = data.nnz;
    var maxDim = -1;
    for (int i = 0; i < n; i++) {
      final int q = WmbpScore.quantizePositive(data.values[i]);
      if (q <= 0) continue;
      final int dim = data.indices[i];
      impacts[dim] = q;
      if (dim > maxDim) maxDim = dim;
    }
    if (impacts.isEmpty) {
      remove(primaryKey);
      return;
    }
    // Sparse dimensions are raw termIds; keep nextTermId above the high-water
    // so meta / allocation bounds stay consistent across flushes.
    if (maxDim >= _nextTermId) _nextTermId = maxDim + 1;
    // Snapshot typed arrays so later in-place caller mutations cannot silently
    // match the stored pending overlay via identical/shared storage.
    final snapshot = SparseVectorData(
      Uint32List.fromList(data.indices),
      Float32List.fromList(data.values),
    );
    _upsertWithSig(
      primaryKey,
      impacts,
      _signature(impacts),
      rawValue: snapshot,
    );
  }

  void remove(String primaryKey) {
    final int? docId = _pkToDoc.remove(primaryKey);
    _pkSig.remove(primaryKey);
    if (docId == null) return;
    final doc = _docs.remove(docId);
    _pending.remove(docId);
    if (doc == null) return;
    _subDfDoc(doc);
    _decWindowDocCount(WmbpConstants.windowIdOf(docId));
    if (doc.sealed) {
      _setActiveBit(docId, false);
      final int windowId = WmbpConstants.windowIdOf(docId);
      final int left = (_activeCount[windowId] ?? 1) - 1;
      if (left <= 0) {
        _activeCount.remove(windowId);
      } else {
        _activeCount[windowId] = left;
      }
    }
    if (_activeDocs > 0) _activeDocs--;
  }

  void _incWindowDocCount(int windowId) {
    _windowDocCounts[windowId] = (_windowDocCounts[windowId] ?? 0) + 1;
  }

  void _decWindowDocCount(int windowId) {
    final int? cur = _windowDocCounts[windowId];
    if (cur == null) return;
    if (cur <= 1) {
      _windowDocCounts.remove(windowId);
    } else {
      _windowDocCounts[windowId] = cur - 1;
    }
  }

  /// Moves every pending document into sealed windows.
  void sealAll() {
    if (_pending.isEmpty) return;
    final docs = _pending.values.toList();
    _pending.clear();
    for (final doc in docs) {
      _installSealed(doc);
    }
  }

  /// Seals one primary key when it is still pending.
  void sealPrimaryKey(String primaryKey) {
    final int? docId = _pkToDoc[primaryKey];
    if (docId == null) return;
    final doc = _pending.remove(docId);
    if (doc == null) return;
    _installSealed(doc);
  }

  List<WmbpHit> searchText(
    TextQuery query, {
    required int topK,
    TextMatchOperator operator = TextMatchOperator.or,
    bool exhaustive = false,
  }) {
    final compiled = _compileText(query);
    if (operator == TextMatchOperator.and && compiled.missing > 0) {
      return const <WmbpHit>[];
    }
    return _search(
      compiled.terms,
      topK: topK,
      useIdf: true,
      exhaustive: exhaustive,
      conjunctive: operator == TextMatchOperator.and,
    );
  }

  List<WmbpHit> searchSparse(
    SparseVectorData query, {
    required int topK,
    bool exhaustive = false,
  }) {
    final terms = <WmbpQueryTerm>[];
    for (int i = 0; i < query.nnz; i++) {
      final int milli = WmbpScore.weightMilli(query.values[i]);
      if (milli <= 0) continue;
      terms.add(WmbpQueryTerm(termId: query.indices[i], weightMilli: milli));
    }
    return _search(terms, topK: topK, useIdf: false, exhaustive: exhaustive);
  }

  /// Sync sparse path mirroring [searchTextSync] (heads resident + prune-then-ensure).
  List<WmbpHit>? searchSparseSync(
    SparseVectorData query, {
    required int topK,
  }) {
    final view = _sealed;
    if (view == null) return null;
    final terms = <WmbpQueryTerm>[];
    for (int i = 0; i < query.nnz; i++) {
      final int milli = WmbpScore.weightMilli(query.values[i]);
      if (milli <= 0) continue;
      final int termId = query.indices[i];
      if (!view.ensureHeadSync(termId)) return null;
      terms.add(WmbpQueryTerm(termId: termId, weightMilli: milli));
    }
    if (terms.isEmpty) return const <WmbpHit>[];
    final stats = WmbpSearchStats();
    lastStats = stats;
    final hits = wmbpSearchTopK(
      source: this,
      terms: terms,
      topK: topK,
      useIdf: false,
      stats: stats,
      ensureWindowSync: view.ensureWindowSync,
      ensureMacroSync: view.ensureMacroSync,
    );
    if (stats.coldPrimaryKeyMisses > 0) return null;
    for (final hit in hits) {
      if (currentDocIdOf(hit.primaryKey) == null &&
          sealedDocIdOfSync(hit.primaryKey) == null &&
          !isLocalDoc(hit.docId)) {
        return null;
      }
    }
    return hits;
  }

  /// Coerces a stored or incoming sparse field value into [SparseVectorData].
  static SparseVectorData? coerceSparseVector(dynamic value) {
    if (value is SparseVectorData) return value;
    if (value is Map) {
      try {
        return SparseVectorData.fromMap(
          value.map((key, item) => MapEntry(key as Object, item as num)),
        );
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  static bool _sparseEquals(SparseVectorData a, SparseVectorData b) {
    final int n = a.nnz;
    if (n != b.nnz) return false;
    for (int i = 0; i < n; i++) {
      if (a.indices[i] != b.indices[i] || a.values[i] != b.values[i]) {
        return false;
      }
    }
    return true;
  }

  static bool _rawValueEquals(Object? a, Object? b) {
    if (a == null || b == null) return false;
    if (a is String && b is String) return identical(a, b) || a == b;
    if (a is SparseVectorData && b is SparseVectorData) {
      return _sparseEquals(a, b);
    }
    return false;
  }

  /// True when [primaryKey] already has an unsealed local overlay generated
  /// from the exact same [newValue] (avoids redundant re-tokenization at flush).
  bool hasMatchingLocalOverlay(
    String primaryKey,
    IndexType type,
    dynamic newValue,
  ) {
    final int? docId = _pkToDoc[primaryKey];
    if (docId == null) return false;
    final _Doc? doc = _docs[docId];
    if (doc == null || doc.sealed) return false;
    final Object? stored = doc.rawValue;
    if (stored == null) return false;
    if (type == IndexType.text) {
      return stored is String &&
          newValue is String &&
          newValue.isNotEmpty &&
          (identical(stored, newValue) || stored == newValue);
    }
    if (stored is! SparseVectorData) return false;
    final SparseVectorData? incoming = coerceSparseVector(newValue);
    if (incoming == null || incoming.nnz == 0) return false;
    return _sparseEquals(stored, incoming);
  }

  /// True when an update leaves the indexed [field] unchanged relative to either
  /// the live local overlay or known [oldValues].
  bool isIndexedFieldUnchanged({
    required String primaryKey,
    required IndexType type,
    required String field,
    required Map<String, dynamic>? oldValues,
    required Map<String, dynamic> newValues,
  }) {
    final dynamic newVal = newValues[field];
    if (_pkToDoc.containsKey(primaryKey)) {
      return hasMatchingLocalOverlay(primaryKey, type, newVal);
    }
    if (_removedPks.contains(primaryKey) ||
        _pendingDeactivatePks.containsKey(primaryKey)) {
      return false;
    }
    if (oldValues == null) return false;
    final dynamic oldVal = oldValues[field];
    if (type == IndexType.text) {
      final bool oldEmpty =
          oldVal == null || (oldVal is String && oldVal.isEmpty);
      final bool newEmpty =
          newVal == null || (newVal is String && newVal.isEmpty);
      if (oldEmpty && newEmpty) return true;
      return oldVal is String &&
          newVal is String &&
          (identical(oldVal, newVal) || oldVal == newVal);
    }
    final SparseVectorData? oldSparse = coerceSparseVector(oldVal);
    final SparseVectorData? newSparse = coerceSparseVector(newVal);
    final bool oldEmpty = oldSparse == null || oldSparse.nnz == 0;
    final bool newEmpty = newSparse == null || newSparse.nnz == 0;
    if (oldEmpty && newEmpty) return true;
    if (oldEmpty || newEmpty) return false;
    return identical(oldSparse, newSparse) ||
        _sparseEquals(oldSparse, newSparse);
  }

  bool hasLocalPk(String primaryKey) => _pkToDoc.containsKey(primaryKey);

  void _markSealedInactive(
    int docId,
    String primaryKey,
    WalPointer? flushedAt,
  ) {
    if (docId < 0) return;
    final bool newlyInactive = _inactive.add(docId);
    if (newlyInactive) {
      final int windowId = WmbpConstants.windowIdOf(docId);
      _inactiveWindows[windowId] = (_inactiveWindows[windowId] ?? 0) + 1;
    }
    if (newlyInactive || !_deleteMarks.containsKey(docId)) {
      _inactivePkByDoc[docId] = primaryKey;
      _deleteMarks[docId] =
          flushedAt ?? WalPointer(partitionIndex: 0, entrySeq: _deleteSeq++);
    }
    if (!_pkToDoc.containsKey(primaryKey)) {
      _removedPks.add(primaryKey);
    }
  }

  Future<void> deactivatePrimaryKey(
    String primaryKey, {
    WalPointer? flushedAt,
    bool removeLocal = true,
  }) async {
    // Drop any local/pending doc first (unless preserving a matching local
    // overlay), then retire the sealed reverse mapping so older sealed docIds
    // cannot stay live as ghosts.
    if (removeLocal && _pkToDoc.containsKey(primaryKey)) {
      remove(primaryKey);
    }
    final sealed = _sealed;
    if (sealed == null) return;
    int docId = sealed.lookupPkResident(primaryKey);
    if (docId == WmbpSealedView.revLookupNeedsIo) {
      docId = await sealed.lookupPk(primaryKey) ?? -1;
    }
    _markSealedInactive(docId, primaryKey, flushedAt);
  }

  /// Resident-only fast path to retire the older sealed docId for [primaryKey]
  /// without removing a matching local overlay doc. Cold rev misses are
  /// recorded in [_pendingDeactivatePks] so DML never awaits.
  bool tryDeactivateSealedPrimaryKeySync(
    String primaryKey, {
    WalPointer? flushedAt,
  }) {
    final sealed = _sealed;
    if (sealed == null) return true;
    final int docId = sealed.lookupPkResident(primaryKey);
    if (docId == WmbpSealedView.revLookupNeedsIo) {
      _pendingDeactivatePks[primaryKey] = flushedAt;
      if (!_pkToDoc.containsKey(primaryKey)) {
        _removedPks.add(primaryKey);
      }
      return true;
    }
    _markSealedInactive(docId, primaryKey, flushedAt);
    return true;
  }

  /// Resident-only fast path for [deactivatePrimaryKey]. Returns `true` when
  /// handled synchronously. Cold rev misses are recorded in
  /// [_pendingDeactivatePks] so DML never awaits.
  bool tryDeactivatePrimaryKeySync(
    String primaryKey, {
    WalPointer? flushedAt,
  }) {
    if (_pkToDoc.containsKey(primaryKey)) {
      remove(primaryKey);
    }
    final sealed = _sealed;
    if (sealed == null) return true;
    final int docId = sealed.lookupPkResident(primaryKey);
    if (docId == WmbpSealedView.revLookupNeedsIo) {
      _pendingDeactivatePks[primaryKey] = flushedAt;
      _removedPks.add(primaryKey);
      return true;
    }
    _markSealedInactive(docId, primaryKey, flushedAt);
    return true;
  }

  @override
  bool isPkPendingRemoval(String primaryKey) =>
      _pendingDeactivatePks.containsKey(primaryKey);

  /// Resolve cold-rev pending deactivations during seal (batch I/O).
  ///
  /// When [sealPks] is set, only those PKs are resolved; others stay queued
  /// for a later flush-scoped seal.
  Future<void> resolvePendingDeactivations({Set<String>? sealPks}) async {
    if (_pendingDeactivatePks.isEmpty) return;
    final pending = <String, WalPointer?>{};
    if (sealPks == null) {
      pending.addAll(_pendingDeactivatePks);
      _pendingDeactivatePks.clear();
    } else {
      for (final pk in sealPks) {
        if (!_pendingDeactivatePks.containsKey(pk)) continue;
        pending[pk] = _pendingDeactivatePks.remove(pk);
      }
      if (pending.isEmpty) return;
    }
    final yc = YieldController(
      'wmbp_resolve_pending_deactivations',
      checkInterval: 128,
      minCheckInterval: 64,
    );
    for (final entry in pending.entries) {
      final y = yc.maybeYield();
      if (y != null) await y;
      // Preserve any live local overlay while retiring the old sealed docId
      // on disk so it cannot linger in ActiveMask or resurface during flush.
      await deactivatePrimaryKey(
        entry.key,
        flushedAt: entry.value,
        removeLocal: false,
      );
    }
  }

  /// Remap reminted pending term ids onto sealed dictionary ids (async I/O).
  ///
  /// When [termIds] is set, only those pending names are probed (flush-scoped).
  Future<void> _canonicalizePendingTerms({Set<int>? termIds}) async {
    final view = _sealed;
    if (view == null || _pendingTermNames.isEmpty) return;
    final pending = <int, String>{};
    if (termIds == null) {
      pending.addAll(_pendingTermNames);
    } else {
      for (final id in termIds) {
        final name = _pendingTermNames[id];
        if (name != null) pending[id] = name;
      }
      if (pending.isEmpty) return;
    }
    final folds = <int, int>{};
    final yc = YieldController(
      'wmbp_canonicalize_pending_terms',
      checkInterval: 64,
      minCheckInterval: 32,
    );
    for (final entry in pending.entries) {
      final y = yc.maybeYield();
      if (y != null) await y;
      // Dropped while we awaited — already folded or sealed away.
      if (!_pendingTermNames.containsKey(entry.key)) continue;
      final int? found = await view.lookupName(entry.value);
      if (found != null && found != entry.key) {
        folds[entry.key] = found;
      }
    }
    if (folds.isEmpty) return;
    // One pass over pending docs + chain merges (never M×N full scans).
    _foldTermIds(folds);
  }

  /// Persist pending corpus to durable sealed pages.
  ///
  /// [sealPks] scopes the commit to primary keys touched by the current table
  /// flush batch. Omitting it seals the entire resident corpus (maintenance).
  Future<void> commitDurable({Set<String>? sealPks}) async {
    final view = _sealed;
    if (view == null) return;
    await resolvePendingDeactivations(sealPks: sealPks);
    // Fold reminted pending term ids onto durable dictionary ids before seal.
    // Sync upserts can mint duplicates when name pages are cold; sealing those
    // ids would overwrite the dict and orphan the historical chain.
    Set<int>? canonTermIds;
    if (sealPks != null) {
      canonTermIds = <int>{};
      for (final pk in sealPks) {
        final int? docId = _pkToDoc[pk];
        if (docId == null) continue;
        final doc = _docs[docId];
        if (doc == null) continue;
        canonTermIds.addAll(doc.impacts.keys);
      }
    }
    await _canonicalizePendingTerms(termIds: canonTermIds);
    final batch = _peekBatch(sealPks: sealPks);
    if (batch.added.isEmpty &&
        batch.deactivated.isEmpty &&
        batch.removedPks.isEmpty) {
      return;
    }
    await view.commit(
      batch,
      handoff: ({
        required List<int> deactivated,
        required void Function() publish,
      }) async {
        // Compensation first, then O(1)/O(windows) publish, then chunked evict
        // with yields — search stays correct across the handoff.
        await _beginPublishHandoff(batch, deactivated);
        publish();
        try {
          await _evictFlushed(batch);
        } finally {
          _clearPublishHandoff();
        }
        await view.drainPublishOverlay();
      },
    );
  }

  ({List<WmbpQueryTerm> terms, int missing})? _compileTextSync(
      TextQuery query) {
    final cachedPlan = _queryPlanCache[query];
    if (cachedPlan != null) return cachedPlan;
    final slots = _querySlots(query);
    // Sync path: any cold name miss (including optional boosts not yet known
    // missing) aborts to async paged lookup so cold dictionary pages are read.
    for (final slot in slots) {
      if (_missingTerms.contains(slot.term)) continue;
      if (_resolvedTermIdSync(slot.term) == null) return null;
    }
    final resolved = _resolveQuerySlots(
      slots,
      _resolvedTermIdSync,
      isKnownMissing: _missingTerms.contains,
    );
    final compiled = (
      terms: resolved.terms,
      missing: resolved.missingExtra,
    );
    _storeQueryPlan(query, compiled);
    return compiled;
  }

  /// Warms the synchronous Top-K search context pool and scoring hot path.
  void prewarmSearchContext() {
    final view = _sealed;
    if (view == null) return;
    final int? termId = view.firstWarmTermId;
    if (termId == null) return;
    final stats = WmbpSearchStats();
    final hits = wmbpSearchTopK(
      source: this,
      terms: <WmbpQueryTerm>[WmbpQueryTerm(termId: termId, weightMilli: 1000)],
      topK: 1,
      useIdf: true,
      stats: stats,
      ensureWindowSync: view.ensureWindowSync,
      ensureMacroSync: view.ensureMacroSync,
    );
    for (final hit in hits) {
      sealedDocIdOfSync(hit.primaryKey);
    }
  }

  List<WmbpHit>? searchTextSync(
    TextQuery query, {
    required int topK,
    TextMatchOperator operator = TextMatchOperator.or,
  }) {
    final view = _sealed;
    if (view == null) return null;
    final compiled = _compileTextSync(query);
    if (compiled == null) return null;
    if (operator == TextMatchOperator.and && compiled.missing > 0) {
      return const <WmbpHit>[];
    }
    final terms = compiled.terms;
    for (final term in terms) {
      if (!view.ensureHeadSync(term.termId)) return null;
    }
    // Window bodies are ensured lazily after Stage-2 prune inside the
    // scheduler — do not pre-touch every cold window here.
    final stats = WmbpSearchStats();
    lastStats = stats;
    final hits = wmbpSearchTopK(
      source: this,
      terms: terms,
      topK: topK,
      useIdf: true,
      conjunctive: operator == TextMatchOperator.and,
      stats: stats,
      ensureWindowSync: view.ensureWindowSync,
      ensureMacroSync: view.ensureMacroSync,
    );
    if (stats.coldPrimaryKeyMisses > 0) {
      return null;
    }
    // Sync path can only retire superseded docIds when the rev PK / node cache
    // is warm. Escalate so orphan sealed ghosts are filtered via lookupPk.
    for (final hit in hits) {
      if (currentDocIdOf(hit.primaryKey) == null &&
          sealedDocIdOfSync(hit.primaryKey) == null &&
          !isLocalDoc(hit.docId)) {
        return null;
      }
    }
    return hits;
  }

  Future<List<WmbpHit>> searchTextPaged(
    TextQuery query, {
    required int topK,
    TextMatchOperator operator = TextMatchOperator.or,
    bool exhaustive = false,
  }) async {
    if (_sealed == null) {
      return searchText(query,
          topK: topK, operator: operator, exhaustive: exhaustive);
    }
    final compiled = await _compileTextPaged(query);
    if (operator == TextMatchOperator.and && compiled.missing > 0) {
      return const <WmbpHit>[];
    }
    return _searchPaged(
      compiled.terms,
      topK: topK,
      useIdf: true,
      exhaustive: exhaustive,
      conjunctive: operator == TextMatchOperator.and,
    );
  }

  Future<List<WmbpHit>> searchSparsePaged(
    SparseVectorData query, {
    required int topK,
    bool exhaustive = false,
  }) async {
    if (_sealed == null) {
      return searchSparse(query, topK: topK, exhaustive: exhaustive);
    }
    final terms = <WmbpQueryTerm>[];
    for (int i = 0; i < query.nnz; i++) {
      final int milli = WmbpScore.weightMilli(query.values[i]);
      if (milli <= 0) continue;
      terms.add(WmbpQueryTerm(termId: query.indices[i], weightMilli: milli));
    }
    return _searchPaged(terms,
        topK: topK, useIdf: false, exhaustive: exhaustive);
  }

  List<WmbpHit> _search(
    List<WmbpQueryTerm> terms, {
    required int topK,
    required bool useIdf,
    required bool exhaustive,
    bool conjunctive = false,
  }) {
    lastStats = WmbpSearchStats();
    // [exhaustive] previously scanned only the local overlay with the wrong
    // IDF denominator; the shared Top-K scheduler is already lossless for the
    // same scoring model, so both flags share that path.
    if (exhaustive) {
      // Same path — flag retained for call-site compatibility.
    }
    return wmbpSearchTopK(
      source: this,
      terms: terms,
      topK: topK,
      useIdf: useIdf,
      conjunctive: conjunctive,
      stats: lastStats,
    );
  }

  static const double _compoundExactBoostFactor = 2.5;
  static const double _compoundTier1BoostFactor = 1.5;

  ({List<WmbpQueryTerm> terms, int missing}) _compileText(TextQuery query) {
    final slots = _querySlots(query);
    final resolved = _resolveQuerySlots(
      slots,
      _resolvedTermIdSync,
      isKnownMissing: (_) => false,
    );
    return (
      terms: resolved.terms,
      missing: resolved.missingExtra,
    );
  }

  /// Query-compile weight for [TextQuery.text] tokens (scan path untouched).
  int _engineTextTokenMilli(
    String term,
    int tf, {
    required bool hasCjkBigram,
    required bool isCjkUnigram,
  }) {
    return WmbpScore.applyCjkUnigramQueryScale(
      WmbpScore.weightMilli(tf),
      isCjkUnigram: isCjkUnigram,
      queryHasCjkBigram: hasCjkBigram,
      emitCjkUnigrams: _textConfig.emitCjkUnigrams,
    );
  }

  /// Compiles either raw [TextQuery.text] or pre-tokenized [TextQuery.terms]
  /// into unified `(term, milli, groupId, optional)` query slots.
  List<({String term, int milli, int groupId, bool optional})> _querySlots(
    TextQuery query,
  ) {
    if (query.weightedTerms != null) {
      return _buildPreTokenizedSlots(query.weightedTerms!);
    }
    return _buildRawTextSlots(query.text ?? '');
  }

  List<({String term, int milli, int groupId, bool optional})>
      _buildRawTextSlots(String rawText) {
    final units = WmbpTokenizer.analyzeQuery(
      rawText,
      emitCjkUnigrams: _textConfig.emitCjkUnigrams,
      foldDiacritics: _textConfig.foldDiacritics,
    );
    if (units.isEmpty) {
      return const <({String term, int milli, int groupId, bool optional})>[];
    }

    var hasCjkBigram = false;
    for (final u in units) {
      if (u.isCjkBigram) {
        hasCjkBigram = true;
        break;
      }
    }

    final plainCounts = <String, int>{};
    final plainIsUnigram = <String, bool>{};
    final compounds = <WmbpQueryUnit>[];
    final compoundCounts = <int>[];
    final compoundKeyToIdx = <String, int>{};

    for (final u in units) {
      if (u.kind == WmbpQueryUnitKind.compound) {
        final String key = u.exact ?? u.parts.join('\u0000');
        final int? existing = compoundKeyToIdx[key];
        if (existing != null) {
          compoundCounts[existing]++;
        } else {
          compoundKeyToIdx[key] = compounds.length;
          compounds.add(u);
          compoundCounts.add(1);
        }
        continue;
      }
      final String? token = u.exact;
      if (token == null || token.isEmpty) continue;
      plainCounts[token] = (plainCounts[token] ?? 0) + 1;
      if (u.isCjkUnigram) {
        plainIsUnigram[token] = true;
      }
    }

    final out = <({String term, int milli, int groupId, bool optional})>[];
    for (final entry in plainCounts.entries) {
      final int milli = _engineTextTokenMilli(
        entry.key,
        entry.value,
        hasCjkBigram: hasCjkBigram,
        isCjkUnigram: plainIsUnigram[entry.key] == true,
      );
      if (milli <= 0) continue;
      out.add((term: entry.key, milli: milli, groupId: 0, optional: false));
    }

    var nextGroupId = 1;
    for (int c = 0; c < compounds.length; c++) {
      final unit = compounds[c];
      final int count = compoundCounts[c];
      final partCounts = <String, int>{};
      for (final p in unit.parts) {
        if (p.isEmpty) continue;
        partCounts[p] = (partCounts[p] ?? 0) + 1;
      }
      if (partCounts.isEmpty) {
        final exact = unit.exact;
        if (exact != null && exact.isNotEmpty) {
          final int milli = WmbpScore.weightMilli(count);
          if (milli > 0) {
            out.add((term: exact, milli: milli, groupId: 0, optional: false));
          }
        }
        continue;
      }

      final optBoosts = <String, double>{};
      final String? exact = unit.exact;
      if (exact != null && exact.isNotEmpty && !partCounts.containsKey(exact)) {
        optBoosts[exact] = _compoundExactBoostFactor;
      }
      for (final t1 in unit.tier1Boosts) {
        if (t1.isEmpty || partCounts.containsKey(t1)) continue;
        final double prev = optBoosts[t1] ?? 0.0;
        if (_compoundTier1BoostFactor > prev) {
          optBoosts[t1] = _compoundTier1BoostFactor;
        }
      }

      final reqMembers = <({String term, int milli})>[];
      for (final entry in partCounts.entries) {
        final int milli = WmbpScore.weightMilli(count * entry.value);
        if (milli > 0) {
          reqMembers.add((term: entry.key, milli: milli));
        }
      }
      if (reqMembers.isEmpty) continue;

      final int groupId =
          (reqMembers.length >= 2 || optBoosts.isNotEmpty) ? nextGroupId++ : 0;
      for (final m in reqMembers) {
        out.add((
          term: m.term,
          milli: m.milli,
          groupId: groupId,
          optional: false,
        ));
      }
      for (final b in optBoosts.entries) {
        final int milli = WmbpScore.weightMilli(count * b.value);
        if (milli <= 0) continue;
        out.add((
          term: b.key,
          milli: milli,
          groupId: groupId,
          optional: true,
        ));
      }
    }
    return out;
  }

  /// Compiles pre-tokenized caller weights into `(term, milli, groupId, optional)`
  /// slots.
  ///
  /// Single atomic terms (plain words, 1-2 char CJK, or symbol-distinguished
  /// atoms like `C++`, `C#`, `.NET`, `100%`, `$100`) map to a direct ungrouped
  /// lookup. Compound and mixed/long strings (e.g. `ToStore-v3.6.5`,
  /// `Jean-Luc`, long URLs) compile into an
  /// AND-group over their required constituents plus optional high-weight
  /// boosts for exact compound forms.
  @pragma('vm:prefer-inline')
  static bool _isSimpleLowerAsciiWord(String s) {
    final int len = s.length;
    if (len == 0 || len > WmbpTokenizer.maxWordLength) return false;
    for (int i = 0; i < len; i++) {
      final int cu = s.codeUnitAt(i);
      if ((cu >= 0x61 && cu <= 0x7A) ||
          (cu >= 0x30 && cu <= 0x39) ||
          cu == 0x5F) {
        continue;
      }
      return false;
    }
    return true;
  }

  List<({String term, int milli, int groupId, bool optional})>
      _buildPreTokenizedSlots(Map<String, double> weightedTerms) {
    final out = <({String term, int milli, int groupId, bool optional})>[];
    var nextGroupId = 1;
    for (final entry in weightedTerms.entries) {
      final double weight = entry.value;
      if (weight <= 0) continue;
      // Zero-alloc fast path for already-normalized plain lowercase ASCII terms.
      if (_isSimpleLowerAsciiWord(entry.key)) {
        final int milli = WmbpScore.weightMilli(weight);
        if (milli > 0) {
          out.add((term: entry.key, milli: milli, groupId: 0, optional: false));
        }
        continue;
      }
      final units = WmbpTokenizer.analyzeQuery(
        entry.key,
        emitCjkUnigrams: false,
        foldDiacritics: _textConfig.foldDiacritics,
      );
      if (units.isEmpty) {
        final String fallback = WmbpTokenizer.normalizeTerm(entry.key);
        if (fallback.isEmpty) continue;
        final int milli = WmbpScore.weightMilli(weight);
        if (milli > 0) {
          out.add((term: fallback, milli: milli, groupId: 0, optional: false));
        }
        continue;
      }

      if (units.length == 1 && units.first.kind != WmbpQueryUnitKind.compound) {
        final String? token = units.first.exact;
        if (token == null || token.isEmpty) continue;
        final int milli = WmbpScore.weightMilli(weight);
        if (milli > 0) {
          out.add((term: token, milli: milli, groupId: 0, optional: false));
        }
        continue;
      }

      // Multi-unit or compound caller term: compile into one AND-group.
      final reqCounts = <String, int>{};
      final optBoosts = <String, double>{};
      for (final u in units) {
        if (u.kind == WmbpQueryUnitKind.compound) {
          for (final p in u.parts) {
            if (p.isEmpty) continue;
            reqCounts[p] = (reqCounts[p] ?? 0) + 1;
          }
          final String? exact = u.exact;
          if (exact != null && exact.isNotEmpty) {
            final double prev = optBoosts[exact] ?? 0.0;
            if (_compoundExactBoostFactor > prev) {
              optBoosts[exact] = _compoundExactBoostFactor;
            }
          }
          for (final t1 in u.tier1Boosts) {
            if (t1.isEmpty) continue;
            final double prev = optBoosts[t1] ?? 0.0;
            if (_compoundTier1BoostFactor > prev) {
              optBoosts[t1] = _compoundTier1BoostFactor;
            }
          }
        } else {
          final String? token = u.exact;
          if (token == null || token.isEmpty) continue;
          reqCounts[token] = (reqCounts[token] ?? 0) + 1;
        }
      }
      // Never emit the same token as both required and optional inside one group.
      for (final reqKey in reqCounts.keys) {
        optBoosts.remove(reqKey);
      }

      final reqMembers = <({String term, int milli})>[];
      for (final r in reqCounts.entries) {
        final int milli = WmbpScore.weightMilli(weight * r.value);
        if (milli > 0) {
          reqMembers.add((term: r.key, milli: milli));
        }
      }
      if (reqMembers.isEmpty) continue;

      final int groupId =
          (reqMembers.length >= 2 || optBoosts.isNotEmpty) ? nextGroupId++ : 0;
      for (final m in reqMembers) {
        out.add((
          term: m.term,
          milli: m.milli,
          groupId: groupId,
          optional: false,
        ));
      }
      for (final b in optBoosts.entries) {
        final int milli = WmbpScore.weightMilli(weight * b.value);
        if (milli <= 0) continue;
        out.add((
          term: b.key,
          milli: milli,
          groupId: groupId,
          optional: true,
        ));
      }
    }
    return out;
  }

  /// Resolves query slots; incomplete AND-groups (missing any required member)
  /// are dropped and counted in [missingExtra] so AND queries fail closed.
  /// Missing optional boosts are silently ignored without affecting [missingExtra].
  static ({List<WmbpQueryTerm> terms, int missingExtra}) _resolveQuerySlots(
    List<({String term, int milli, int groupId, bool optional})> slots,
    int? Function(String term) resolveId, {
    required bool Function(String term) isKnownMissing,
  }) {
    Map<int, int>? expected;
    for (final slot in slots) {
      if (slot.groupId != 0 && !slot.optional) {
        final map = expected ??= <int, int>{};
        map[slot.groupId] = (map[slot.groupId] ?? 0) + 1;
      }
    }
    final resolved = <WmbpQueryTerm>[];
    Map<int, int>? ungroupedReqIdx;
    Map<int, int>? got;
    var missingExtra = 0;
    for (final slot in slots) {
      if (isKnownMissing(slot.term)) {
        if (!slot.optional) missingExtra++;
        continue;
      }
      final int? id = resolveId(slot.term);
      if (id == null) {
        if (!slot.optional) missingExtra++;
        continue;
      }
      if (slot.groupId == 0 && !slot.optional) {
        if (slots.length > 1) {
          final map = ungroupedReqIdx ??= <int, int>{};
          final int? existingIdx = map[id];
          if (existingIdx != null) {
            final prev = resolved[existingIdx];
            resolved[existingIdx] = WmbpQueryTerm(
              termId: id,
              weightMilli: prev.weightMilli + slot.milli,
              groupId: 0,
              optional: false,
            );
            continue;
          }
          map[id] = resolved.length;
        }
      }
      resolved.add(WmbpQueryTerm(
        termId: id,
        weightMilli: slot.milli,
        groupId: slot.groupId,
        optional: slot.optional,
      ));
      if (slot.groupId != 0 && !slot.optional) {
        final map = got ??= <int, int>{};
        map[slot.groupId] = (map[slot.groupId] ?? 0) + 1;
      }
    }
    if (expected == null) {
      return (terms: resolved, missingExtra: missingExtra);
    }
    final dead = <int>{};
    for (final entry in expected.entries) {
      if ((got?[entry.key] ?? 0) != entry.value) {
        dead.add(entry.key);
        missingExtra++;
      }
    }
    if (dead.isEmpty) {
      return (terms: resolved, missingExtra: missingExtra);
    }
    return (
      terms: [
        for (final t in resolved)
          if (t.groupId == 0 || !dead.contains(t.groupId)) t,
      ],
      missingExtra: missingExtra,
    );
  }

  void _upsert(String primaryKey, Map<int, int> impacts, {Object? rawValue}) {
    _upsertWithSig(
      primaryKey,
      impacts,
      _signature(impacts),
      rawValue: rawValue,
    );
  }

  void _growDenseDf(int needed) {
    var cap = _denseDf.length;
    while (cap < needed && cap < _denseDfMaxCap) {
      cap <<= 1;
    }
    if (cap > _denseDfMaxCap) cap = _denseDfMaxCap;
    final next = Int32List(cap);
    next.setRange(0, _denseDf.length, _denseDf);
    _denseDf = next;
  }

  @pragma('vm:prefer-inline')
  void _incDfId(int termId) {
    if (termId >= 0 && termId < _denseDfMaxCap) {
      if (termId >= _denseDf.length) _growDenseDf(termId + 1);
      _denseDf[termId]++;
      _hasDenseDf = true;
      return;
    }
    final chain = _terms[termId] ?? (_terms[termId] = _TermChain());
    chain.df++;
  }

  @pragma('vm:prefer-inline')
  void _decDfId(int termId) {
    if (termId >= 0 && termId < _denseDf.length) {
      if (_denseDf[termId] > 0) _denseDf[termId]--;
      return;
    }
    final chain = _terms[termId];
    if (chain != null && chain.df > 0) chain.df--;
  }

  @pragma('vm:prefer-inline')
  int _localDfOf(int termId) {
    if (termId >= 0 && termId < _denseDf.length) {
      return _denseDf[termId];
    }
    return _terms.isEmpty ? 0 : (_terms[termId]?.df ?? 0);
  }

  void _upsertCompact(
    String primaryKey,
    Int32List termIds,
    Uint8List q8s,
    int sig, {
    Object? rawValue,
  }) {
    final oldDocId = _pkToDoc[primaryKey];
    if (oldDocId != null) {
      if (_pkSig[primaryKey] == sig) {
        final existing = _docs[oldDocId];
        if (existing != null &&
            !existing.sealed &&
            _rawValueEquals(existing.rawValue, rawValue)) {
          return;
        }
      }
      remove(primaryKey);
    }
    final int n = termIds.length;
    if (n == 0) return;
    if (_removedPks.isNotEmpty) _removedPks.remove(primaryKey);
    final int docId = _nextDocId++;
    final doc = _Doc.compact(
      docId: docId,
      primaryKey: primaryKey,
      termIds: termIds,
      q8s: q8s,
      rawValue: rawValue,
      sealed: false,
    );
    _docs[docId] = doc;
    _pending[docId] = doc;
    _pkToDoc[primaryKey] = docId;
    _pkSig[primaryKey] = sig;
    _incWindowDocCount(WmbpConstants.windowIdOf(docId));
    for (int i = 0; i < n; i++) {
      _incDfId(termIds[i]);
    }
    _activeDocs++;
  }

  void _upsertWithSig(
    String primaryKey,
    Map<int, int> impacts,
    int sig, {
    Object? rawValue,
  }) {
    final oldDocId = _pkToDoc[primaryKey];
    if (oldDocId != null) {
      if (_pkSig[primaryKey] == sig) {
        final existing = _docs[oldDocId];
        if (existing != null &&
            !existing.sealed &&
            _rawValueEquals(existing.rawValue, rawValue)) {
          return;
        }
      }
      remove(primaryKey);
    }
    if (impacts.isEmpty) return;
    // Update path: deactivatePrimaryKey then upsert same PK. Cancel the pending
    // rev-map delete so a later seal of a *different* PK cannot forget this one.
    // Keep cold-rev [_pendingDeactivatePks] until seal or search resolution so
    // the superseded sealed docId still gets retired with [removeLocal: false]
    // instead of remaining active when ActiveMask is warm.
    if (_removedPks.isNotEmpty) _removedPks.remove(primaryKey);
    final int docId = _nextDocId++;
    final doc = _Doc(
      docId: docId,
      primaryKey: primaryKey,
      impacts: impacts,
      rawValue: rawValue,
      sealed: false,
    );
    _docs[docId] = doc;
    _pending[docId] = doc;
    _pkToDoc[primaryKey] = docId;
    _pkSig[primaryKey] = sig;
    _incWindowDocCount(WmbpConstants.windowIdOf(docId));
    for (final termId in impacts.keys) {
      _incDfId(termId);
    }
    _activeDocs++;
  }

  void _installSealed(_Doc doc) {
    doc.sealed = true;
    doc.rawValue = null;
    final int windowId = WmbpConstants.windowIdOf(doc.docId);
    final int offset = WmbpConstants.docOffsetOf(doc.docId);
    _activeCount[windowId] = (_activeCount[windowId] ?? 0) + 1;
    final mask = _masks[windowId];
    if (mask != null) {
      mask[offset >> 5] |= 1 << (offset & 31);
    }
    for (final entry in doc.impacts.entries) {
      final chain = _terms[entry.key] ?? (_terms[entry.key] = _TermChain());
      final wins = chain.windows ??= <int, _WindowAcc>{};
      final window = wins.putIfAbsent(windowId, _WindowAcc.new);
      window.offsets.add(offset);
      window.impacts.add(entry.value);
      if (entry.value > window.maxImpact) window.maxImpact = entry.value;
      window.encoded = null;
      chain.sortedWindowIds = null;
      _pushChampion(chain, doc.docId, entry.value);
    }
  }

  void _pushChampion(_TermChain chain, int docId, int q8) {
    final list = chain.champion ??= <WmbpChampionPosting>[];
    WmbpChampionPosting.pushOrdered(list, docId, q8);
  }

  int? _localTermId(String term) {
    return _pendingTermIds[term] ??
        _hotTermIds[term] ??
        _sealed?.cachedName(term);
  }

  /// Sync compile/search: prefer durable dict id over a reminted pending/hot id.
  int? _resolvedTermIdSync(String term) {
    final int? durable = _sealed?.lookupNameSync(term);
    if (durable != null) {
      final int? pending = _pendingTermIds[term];
      if (pending != null && pending != durable) {
        _foldTermId(pending, durable);
      }
      _rememberHot(term, durable);
      return durable;
    }
    return _localTermId(term);
  }

  void _rememberHot(String term, int id) {
    if (_hotTermIds.length >= _hotTermCap && !_hotTermIds.containsKey(term)) {
      _hotTermIds.remove(_hotTermIds.keys.first);
    }
    _hotTermIds[term] = id;
  }

  int _termId(String term) {
    final int? pending = _pendingTermIds[term];
    if (pending != null) {
      if (_missingTerms.isNotEmpty) _clearMissingTerm(term);
      return pending;
    }
    final int? hot = _hotTermIds.isEmpty ? null : _hotTermIds[term];
    if (hot != null) {
      if (_missingTerms.isNotEmpty) _clearMissingTerm(term);
      return hot;
    }
    final sealed = _sealed;
    if (sealed != null) {
      final int? cached = sealed.cachedName(term);
      if (cached != null) {
        if (_missingTerms.isNotEmpty) _clearMissingTerm(term);
        _rememberHot(term, cached);
        return cached;
      }
      // Never mint a parallel id for a name that already has a durable posting
      // chain. Cold name/hot LRU misses at multi-million scale used to remint,
      // then overwrite the dict entry on seal — after which only the updated
      // (and later) docs remained searchable under that term.
      final int? durable = sealed.lookupNameSync(term);
      if (durable != null) {
        if (_missingTerms.isNotEmpty) _clearMissingTerm(term);
        _rememberHot(term, durable);
        if (durable >= _nextTermId) _nextTermId = durable + 1;
        return durable;
      }
    }
    // A prior miss may have cached an empty query plan; drop it when the term
    // becomes real so later matchText does not keep returning no hits.
    if (_missingTerms.isNotEmpty) _clearMissingTerm(term);
    final int id = _nextTermId++;
    _pendingTermIds[term] = id;
    _pendingTermNames[id] = term;
    return id;
  }

  Future<int?> _resolveTerm(String term, {required bool assign}) async {
    if (_missingTerms.contains(term) && _localTermId(term) == null) {
      return null;
    }
    // Prefer the durable dictionary id over a reminted pending/hot id so a
    // cold-cache remint cannot hide the historical posting chain from search.
    final int? found = await _sealed?.lookupName(term);
    if (found != null) {
      final int? pending = _pendingTermIds[term];
      if (pending != null && pending != found) {
        _foldTermId(pending, found);
      }
      _rememberHot(term, found);
      if (found >= _nextTermId) _nextTermId = found + 1;
      return found;
    }
    final int? local = _localTermId(term);
    if (local != null) {
      if (!_pendingTermIds.containsKey(term)) _rememberHot(term, local);
      return local;
    }
    if (!assign) {
      _rememberMissing(term);
      return null;
    }
    return _termId(term);
  }

  /// Collapse a reminted pending term id onto the durable dictionary id.
  void _foldTermId(int fromId, int toId) {
    if (fromId == toId) return;
    _foldTermIds(<int, int>{fromId: toId});
  }

  /// Batch remint collapse: one doc scan + per-from chain merge.
  void _foldTermIds(Map<int, int> folds) {
    if (folds.isEmpty) return;
    final resolved = <int, int>{};
    for (final entry in folds.entries) {
      if (entry.key == entry.value) continue;
      resolved[entry.key] = entry.value;
    }
    if (resolved.isEmpty) return;
    for (final entry in resolved.entries) {
      final name = _pendingTermNames.remove(entry.key);
      if (name != null) {
        if (_pendingTermIds[name] == entry.key) {
          _pendingTermIds.remove(name);
        }
        _rememberHot(name, entry.value);
      }
    }
    for (final doc in _docs.values) {
      // Avoid allocating keys.toList() on every doc: only remap hits.
      var hit = false;
      for (final fromId in resolved.keys) {
        if (doc.impacts.containsKey(fromId)) {
          hit = true;
          break;
        }
      }
      if (!hit) continue;
      for (final entry in resolved.entries) {
        final int? q = doc.impacts.remove(entry.key);
        if (q == null) continue;
        final int toId = entry.value;
        final int prev = doc.impacts[toId] ?? 0;
        doc.impacts[toId] = q > prev ? q : prev;
      }
    }
    for (final entry in resolved.entries) {
      final int fromId = entry.key;
      final int toId = entry.value;
      // Transfer dense local DF if present.
      if (fromId >= 0 && fromId < _denseDf.length) {
        final int moved = _denseDf[fromId];
        if (moved > 0) {
          _denseDf[fromId] = 0;
          if (toId >= 0 && toId < _denseDfMaxCap) {
            if (toId >= _denseDf.length) _growDenseDf(toId + 1);
            _denseDf[toId] += moved;
            _hasDenseDf = true;
          } else {
            final toChain = _terms.putIfAbsent(toId, _TermChain.new);
            toChain.df += moved;
          }
        }
      }
      final fromChain = _terms.remove(fromId);
      if (fromChain == null) continue;
      if (fromChain.df > 0) {
        if (toId >= 0 && toId < _denseDfMaxCap) {
          if (toId >= _denseDf.length) _growDenseDf(toId + 1);
          _denseDf[toId] += fromChain.df;
          _hasDenseDf = true;
        } else {
          final toChain = _terms.putIfAbsent(toId, _TermChain.new);
          toChain.df += fromChain.df;
        }
      }
      final fromWins = fromChain.windows;
      if (fromWins != null && fromWins.isNotEmpty) {
        final toChain = _terms.putIfAbsent(toId, _TermChain.new);
        final dest = toChain.windows ??= <int, _WindowAcc>{};
        dest.addAll(fromWins);
        toChain.sortedWindowIds = null;
      }
      final fromChamp = fromChain.champion;
      if (fromChamp != null && fromChamp.isNotEmpty) {
        final toChain = _terms.putIfAbsent(toId, _TermChain.new);
        final dest = toChain.champion ??= <WmbpChampionPosting>[];
        for (final p in fromChamp) {
          WmbpChampionPosting.pushOrdered(dest, p.docId, p.q8);
        }
      }
    }
    _cjkBigramTermIds.clear();
    _queryPlanCache.clear();
  }

  void _clearMissingTerm(String term) {
    if (!_missingTerms.remove(term)) return;
    _queryPlanCache.clear();
  }

  void _rememberMissing(String term) {
    if (_localTermId(term) != null || _missingTerms.contains(term)) return;
    while (_missingTerms.length >= WmbpConstants.missingTermsCacheCap) {
      _missingTerms.remove(_missingTerms.first);
    }
    _missingTerms.add(term);
  }

  void _storeQueryPlan(
    Object query,
    ({List<WmbpQueryTerm> terms, int missing}) compiled,
  ) {
    if (_queryPlanCache.length >= _queryPlanCacheCap) {
      _queryPlanCache.remove(_queryPlanCache.keys.first);
    }
    _queryPlanCache[query] = compiled;
  }

  /// Memory-pressure trim: ephemeral overlays first, then sealed tiers.
  ///
  /// See [WmbpSealedView.evictCaches] for tier order and stop-on-relief.
  Future<void> evictCaches({
    required double ratio,
    Future<bool> Function()? shouldContinue,
    bool protectFlushNav = false,
  }) async {
    if (ratio <= 0.0) return;
    // T0 — query/compile overlays (cheap, fully rebuildable).
    _pruneHotTermIds(ratio);
    _cjkBigramTermIds.clear();
    if (_docs.isEmpty && _hasDenseDf) {
      _hasDenseDf = false;
      if (_denseDf.length > 4096) {
        _denseDf = Int32List(1024);
      }
    }
    _dropSetRatio(_missingTerms, ratio);
    _dropMapRatio(_queryPlanCache, ratio);
    if (shouldContinue != null && !await shouldContinue()) return;
    await _sealed?.evictCaches(
      ratio: ratio,
      shouldContinue: shouldContinue,
      protectFlushNav: protectFlushNav,
    );
  }

  /// Drop sealed-resolved hot names not referenced by resident docs.
  void _pruneHotTermIds(double ratio) {
    if (_hotTermIds.isEmpty || ratio <= 0.0) return;
    final liveIds = <int>{};
    for (final doc in _docs.values) {
      liveIds.addAll(doc.impacts.keys);
    }
    final candidates = <String>[];
    for (final entry in _hotTermIds.entries) {
      if (liveIds.contains(entry.value)) continue;
      candidates.add(entry.key);
    }
    final int drop = (candidates.length * ratio).ceil();
    for (int i = 0; i < drop; i++) {
      _hotTermIds.remove(candidates[i]);
    }
  }

  static void _dropSetRatio(Set<String> set, double ratio) {
    final int drop = (set.length * ratio).ceil();
    if (drop <= 0) return;
    final keys = set.take(drop).toList();
    for (final k in keys) {
      set.remove(k);
    }
  }

  static void _dropMapRatio<K, V>(Map<K, V> map, double ratio) {
    final int drop = (map.length * ratio).ceil();
    if (drop <= 0) return;
    final keys = map.keys.take(drop).toList();
    for (final k in keys) {
      map.remove(k);
    }
  }

  Future<({List<WmbpQueryTerm> terms, int missing})> _compileTextPaged(
    TextQuery query,
  ) async {
    final cachedPlan = _queryPlanCache[query];
    if (cachedPlan != null) return cachedPlan;
    final slots = _querySlots(query);
    final idByTerm = <String, int?>{};
    for (final slot in slots) {
      if (idByTerm.containsKey(slot.term)) continue;
      if (_missingTerms.contains(slot.term)) {
        idByTerm[slot.term] = null;
        continue;
      }
      // Always go through [_resolveTerm] so a reminted pending/hot id cannot
      // hide the durable posting chain after a cold name-cache miss.
      idByTerm[slot.term] = await _resolveTerm(slot.term, assign: false);
    }
    final resolved = _resolveQuerySlots(
      slots,
      (term) => idByTerm[term],
      isKnownMissing: _missingTerms.contains,
    );
    final compiled = (
      terms: resolved.terms,
      missing: resolved.missingExtra,
    );
    _storeQueryPlan(query, compiled);
    return compiled;
  }

  Future<List<WmbpHit>> _searchPaged(
    List<WmbpQueryTerm> terms, {
    required int topK,
    required bool useIdf,
    required bool exhaustive,
    bool conjunctive = false,
  }) async {
    final view = _sealed;
    if (view == null) {
      return _search(
        terms,
        topK: topK,
        useIdf: useIdf,
        exhaustive: exhaustive,
        conjunctive: conjunctive,
      );
    }
    lastStats = WmbpSearchStats();
    // Must use the async searcher: sync wmbpSearchTopK only resolves PKs from
    // the fwd cache; overflow / unwarmed PKs need [_lookupFwd] via paged path.
    return wmbpSearchTopKPaged(
      source: this,
      terms: terms,
      topK: topK,
      useIdf: useIdf,
      conjunctive: conjunctive,
      stats: lastStats,
      ensureHead: view.loadHead,
      ensureHeadSync: view.ensureHeadSync,
      ensureWindow: view.ensureWindow,
      ensureWindowSync: view.ensureWindowSync,
      ensureMacro: view.ensureMacroForTerm,
      ensureMacroSync: view.ensureMacroSync,
    );
  }

  /// Build a durable seal batch.
  ///
  /// When [sealPks] is set (flush path), only those PKs are packed — O(batch)
  /// via [_pkToDoc], not O(resident). Survivors stay searchable in pending.
  WmbpCommitBatch _peekBatch({Set<String>? sealPks}) {
    // Share impact maps: commit only reads them, then [_evictFlushed] drops
    // the docs. Copying every map dominated long-document seal CPU.
    final added = <WmbpSealDoc>[];
    if (sealPks == null) {
      for (final doc in _docs.values) {
        added.add(WmbpSealDoc(
          docId: doc.docId,
          primaryKey: doc.primaryKey,
          impacts: doc.impacts,
        ));
      }
    } else {
      for (final pk in sealPks) {
        final int? docId = _pkToDoc[pk];
        if (docId == null) continue;
        final doc = _docs[docId];
        if (doc == null) continue;
        added.add(WmbpSealDoc(
          docId: doc.docId,
          primaryKey: doc.primaryKey,
          impacts: doc.impacts,
        ));
      }
    }
    final addedPks = <String>{for (final doc in added) doc.primaryKey};
    WalPointer? flushedDelete;
    final deactivated = <int>[];
    if (sealPks == null) {
      for (final id in _inactive) {
        final mark = _deleteMarks[id];
        if (mark == null) continue;
        deactivated.add(id);
        if (flushedDelete == null || mark.isNewerThan(flushedDelete, 1 << 30)) {
          flushedDelete = mark;
        }
      }
    } else {
      for (final id in _inactive) {
        final mark = _deleteMarks[id];
        if (mark == null) continue;
        final pk = _inactivePkByDoc[id];
        if (pk == null || !sealPks.contains(pk)) continue;
        deactivated.add(id);
        if (flushedDelete == null || mark.isNewerThan(flushedDelete, 1 << 30)) {
          flushedDelete = mark;
        }
      }
    }
    // Pending names referenced by this batch's added docs only (scoped seal
    // must not strip survivor reminted names from [_pendingTermNames]).
    // Also track impact-term high-water here so scoped nextTermId needs no
    // second O(postings) pass (_peekBatch is sync; cannot YieldController).
    final termNames = <int, String>{};
    var scopedTermHigh = (_sealed?.nextTermId ?? 1) - 1;
    if (sealPks == null) {
      termNames.addAll(_pendingTermNames);
    } else {
      for (final doc in added) {
        for (final termId in doc.impacts.keys) {
          if (termId > scopedTermHigh) scopedTermHigh = termId;
          final name = _pendingTermNames[termId];
          if (name != null) termNames[termId] = name;
        }
      }
    }
    final removedPks = <String>[];
    if (sealPks == null) {
      for (final pk in _removedPks) {
        if (!addedPks.contains(pk)) removedPks.add(pk);
      }
    } else {
      for (final pk in sealPks) {
        if (!_removedPks.contains(pk) || addedPks.contains(pk)) continue;
        removedPks.add(pk);
      }
    }
    // Scoped seal must not advance sealed nextDocId past survivor windows:
    // openWindow = windowIdOf(nextDocId-1), and closed windows are w < open.
    // Advancing into/past a window that still has unflushed residents would
    // force OPEN_RAW→closed rebuild / premature micro-seal. Use
    // [_windowDocCounts] (O(windows)) — never scan residents.
    final int batchNextDocId;
    if (sealPks == null) {
      batchNextDocId = _nextDocId;
    } else if (added.isEmpty) {
      batchNextDocId = _sealed?.nextDocId ?? 0;
    } else {
      var maxDocId = -1;
      final sealedPerWindow = <int, int>{};
      for (final doc in added) {
        if (doc.docId > maxDocId) maxDocId = doc.docId;
        final int w = WmbpConstants.windowIdOf(doc.docId);
        sealedPerWindow[w] = (sealedPerWindow[w] ?? 0) + 1;
      }
      var proposed = maxDocId + 1;
      int? minSurvivorWindow;
      for (final entry in _windowDocCounts.entries) {
        final int rem = entry.value - (sealedPerWindow[entry.key] ?? 0);
        if (rem <= 0) continue;
        final int w = entry.key;
        if (minSurvivorWindow == null || w < minSurvivorWindow) {
          minSurvivorWindow = w;
        }
      }
      if (minSurvivorWindow != null) {
        // windowIdOf(nextDocId - 1) <= minSurvivorWindow
        // <=> nextDocId <= (minSurvivorWindow + 1) * windowSize
        final int maxSafeNext =
            (minSurvivorWindow + 1) * WmbpConstants.windowSize;
        if (proposed > maxSafeNext) proposed = maxSafeNext;
      }
      batchNextDocId = proposed;
    }
    // Scoped seal: only raise the durable term watermark to cover ids this
    // batch actually persists (names + postings). Corpus [_nextTermId] may
    // sit far ahead for reminted survivors still awaiting a later flush.
    // [scopedTermHigh] was folded into the termNames scan above.
    final int batchNextTermId;
    if (sealPks == null) {
      batchNextTermId = _nextTermId;
    } else {
      final int proposed = scopedTermHigh + 1;
      final int sealedNext = _sealed?.nextTermId ?? 1;
      batchNextTermId = proposed < sealedNext ? sealedNext : proposed;
    }
    return WmbpCommitBatch(
      nextDocId: batchNextDocId,
      nextTermId: batchNextTermId,
      added: added,
      termNames: termNames,
      deactivated: deactivated,
      removedPks: removedPks,
      flushedDelete: flushedDelete,
    );
  }

  Future<void> _beginPublishHandoff(
    WmbpCommitBatch batch,
    List<int> deactivated,
  ) async {
    final yc = YieldController(
      'wmbp_begin_publish_handoff',
      checkInterval: 256,
      minCheckInterval: 64,
    );
    var localDocs = 0;
    final credit = <int, int>{};
    for (final sealDoc in batch.added) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final doc = _docs[sealDoc.docId];
      if (doc == null) continue;
      localDocs++;
      for (final termId in doc.impacts.keys) {
        credit[termId] = (credit[termId] ?? 0) + 1;
      }
    }
    // [deactivated] may be expanded by sealed PK-overwrite discovery. Any of
    // those still in [_inactive] must be compensated AND cleared on evict —
    // otherwise sealed already subtracted while local keeps counting them.
    final inactiveClear = <int>[];
    for (final id in deactivated) {
      final y = yc.maybeYield();
      if (y != null) await y;
      if (!_inactive.contains(id)) continue;
      inactiveClear.add(id);
    }
    _handoffLocalDocs = localDocs;
    _handoffInactiveExtra = inactiveClear.length;
    _handoffInactiveClear = inactiveClear;
    _handoffDfCredit = credit;
    // Drop soon-to-clear inactive credits now; [_evictFlushed] removes the
    // matching [_inactive] entries and does not rebuild this map.
    for (final id in inactiveClear) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final int wid = WmbpConstants.windowIdOf(id);
      final int? cur = _inactiveWindows[wid];
      if (cur == null) continue;
      if (cur <= 1) {
        _inactiveWindows.remove(wid);
      } else {
        _inactiveWindows[wid] = cur - 1;
      }
    }
  }

  void _clearPublishHandoff() {
    _handoffLocalDocs = 0;
    _handoffInactiveExtra = 0;
    _handoffInactiveClear = null;
    _handoffDfCredit = null;
  }

  Future<void> _evictFlushed(WmbpCommitBatch batch) async {
    // Evict exactly [batch.added] and subtract their term dfs in place.
    // Survivors stay in [_docs]/[_pending] — never clear+rebuild O(resident).
    // Yields are safe: [_handoffLocalDocs] / [_handoffDfCredit] keep search
    // counters correct while sealed is already published.
    final yc = YieldController(
      'wmbp_evict_flushed',
      checkInterval: 256,
      minCheckInterval: 64,
    );
    final touchedWindows = <int>{};
    for (final sealDoc in batch.added) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final int id = sealDoc.docId;
      final int windowId = WmbpConstants.windowIdOf(id);
      touchedWindows.add(windowId);
      final doc = _docs.remove(id);
      _pending.remove(id);
      if (doc == null) continue;
      _decWindowDocCount(windowId);
      _subDfDoc(doc);
      final credit = _handoffDfCredit;
      if (credit != null) {
        doc.forEachTermId((termId) {
          final int left = (credit[termId] ?? 0) - 1;
          if (left <= 0) {
            credit.remove(termId);
          } else {
            credit[termId] = left;
          }
        });
      }
      if (_handoffLocalDocs > 0) _handoffLocalDocs--;
      if (_pkToDoc[doc.primaryKey] == id) {
        _pkToDoc.remove(doc.primaryKey);
        _pkSig.remove(doc.primaryKey);
      }
      if (_activeDocs > 0) _activeDocs--;
    }
    // Drop inactive entries compensated in [_beginPublishHandoff] (batch
    // deactivated ∪ sealed overwrite expands that were still local-inactive).
    // A flushedDelete watermark sweep would clear unrelated older marks still
    // awaiting a later flush-scoped seal. [_inactiveWindows] was already
    // decremented in handoff — do not clear+rebuild from [_inactive].
    final inactiveClear = _handoffInactiveClear ?? batch.deactivated;
    for (final id in inactiveClear) {
      final y = yc.maybeYield();
      if (y != null) await y;
      if (_inactive.remove(id) && _handoffInactiveExtra > 0) {
        _handoffInactiveExtra--;
      }
      _deleteMarks.remove(id);
      _inactivePkByDoc.remove(id);
    }
    // Batch-declared deactivations without a live [_inactive] entry still
    // drop their delete marks / PK map (e.g. already cleared races).
    // Size tracks the flush batch — yield like the inactiveClear loop above.
    if (!identical(inactiveClear, batch.deactivated)) {
      for (final id in batch.deactivated) {
        final y = yc.maybeYield();
        if (y != null) await y;
        _deleteMarks.remove(id);
        _inactivePkByDoc.remove(id);
      }
    }
    // O(flush) — same scale as added/removedPks; no intermediate Set.
    for (final pk in batch.removedPks) {
      final y = yc.maybeYield();
      if (y != null) await y;
      _removedPks.remove(pk);
    }
    for (final doc in batch.added) {
      final y = yc.maybeYield();
      if (y != null) await y;
      _removedPks.remove(doc.primaryKey);
    }
    // O(1) per touched window via [_windowDocCounts].
    for (final windowId in touchedWindows) {
      if ((_windowDocCounts[windowId] ?? 0) > 0) continue;
      _masks.remove(windowId);
      _activeCount.remove(windowId);
    }
    // Only strip names that this batch wrote; survivors keep pending names
    // and remain in [_pending] without a full rebuild.
    for (final entry in batch.termNames.entries) {
      final y = yc.maybeYield();
      if (y != null) await y;
      _pendingTermNames.remove(entry.key);
      _pendingTermIds.remove(entry.value);
      _rememberHot(entry.value, entry.key);
    }
    if (_docs.isEmpty && _hasDenseDf) {
      _hasDenseDf = false;
      if (_denseDf.length > 65536) {
        _denseDf = Int32List(1024);
      }
    }
  }

  List<int> _sparseUnionIds(List<int> left, List<int> right) {
    final out = <int>[];
    var i = 0;
    var j = 0;
    while (i < left.length || j < right.length) {
      final int? a = i < left.length ? left[i] : null;
      final int? b = j < right.length ? right[j] : null;
      late final int pick;
      if (a == null) {
        pick = b!;
        j++;
      } else if (b == null || a < b) {
        pick = a;
        i++;
      } else if (b < a) {
        pick = b;
        j++;
      } else {
        pick = a;
        i++;
        j++;
      }
      if (out.isEmpty || out.last != pick) out.add(pick);
    }
    return out;
  }

  void _subDfDoc(_Doc doc) {
    final ids = doc._termIds;
    if (ids != null && doc._impactsMap == null) {
      for (int i = 0; i < ids.length; i++) {
        _decDfId(ids[i]);
      }
      return;
    }
    for (final termId in doc.impacts.keys) {
      _decDfId(termId);
    }
  }

  void _setActiveBit(int docId, bool active) {
    final int windowId = WmbpConstants.windowIdOf(docId);
    final int offset = WmbpConstants.docOffsetOf(docId);
    final mask = _masks.putIfAbsent(windowId, () {
      final words = Uint32List(WmbpConstants.activeMaskWords);
      for (int i = 0; i < words.length; i++) {
        words[i] = 0xFFFFFFFF;
      }
      return words;
    });
    final int word = offset >> 5;
    final int bit = 1 << (offset & 31);
    if (active) {
      mask[word] |= bit;
    } else {
      mask[word] = (mask[word] & ~bit) & 0xFFFFFFFF;
    }
  }

  static int _signature(Map<int, int> impacts) {
    var h = 0;
    for (final entry in impacts.entries) {
      h = (h * 31 + entry.key * 101 + entry.value) & 0x7FFFFFFF;
    }
    return h;
  }

  @override
  int dfOf(int termId) {
    if (!_hasDenseDf && _terms.isEmpty && _handoffDfCredit == null) {
      return _sealed?.loadedDf(termId) ?? 0;
    }
    final int local = _localDfOf(termId);
    final int sealed = _sealed?.loadedDf(termId) ?? 0;
    final int credit = _handoffDfCredit?[termId] ?? 0;
    final int total = local + sealed - credit;
    return total < 0 ? 0 : total;
  }

  @override
  int maxImpact(int termId, int windowId) {
    final int remote = _sealed?.loadedMaxImpact(termId, windowId) ?? 0;
    if (_terms.isEmpty) return remote;
    final int local = _terms[termId]?.windows?[windowId]?.maxImpact ?? 0;
    return local > remote ? local : remote;
  }

  @override
  int macroCountOf(int termId) {
    final int sealed = _sealed?.loadedMacroCount(termId) ?? 0;
    if (_terms.isEmpty) return sealed;
    final chain = _terms[termId];
    if (chain?.windows == null || chain!.windows!.isEmpty) return sealed;
    var maxM = -1;
    for (final w in chain.windows!.keys) {
      final int m = WmbpConstants.macroIdOfWindow(w);
      if (m > maxM) maxM = m;
    }
    final int local = maxM + 1;
    return local > sealed ? local : sealed;
  }

  @override
  int macroMaxImpactOf(int termId, int macroId) {
    final int sealed = _sealed?.loadedMacroMaxImpact(termId, macroId) ?? 0;
    if (_terms.isEmpty) return sealed;
    final chain = _terms[termId];
    if (chain?.windows == null) return sealed;
    var local = 0;
    for (final entry in chain!.windows!.entries) {
      if (WmbpConstants.macroIdOfWindow(entry.key) != macroId) continue;
      final int q = entry.value.maxImpact;
      if (q > local) local = q;
    }
    return local > sealed ? local : sealed;
  }

  @override
  List<int> windowIdsOfMacro(int termId, int macroId) {
    final remote =
        _sealed?.loadedWindowIdsOfMacro(termId, macroId) ?? const <int>[];
    if (_terms.isEmpty) return remote;
    final chain = _terms[termId];
    if (chain?.windows == null || chain!.windows!.isEmpty) return remote;
    final local = <int>[];
    for (final w in chain.windows!.keys) {
      if (WmbpConstants.macroIdOfWindow(w) == macroId) local.add(w);
    }
    if (local.isEmpty) return remote;
    local.sort();
    if (remote.isEmpty) return local;
    return _sparseUnionIds(local, remote);
  }

  @override
  List<int> windowIdsOf(int termId) {
    final remote = _sealed?.loadedWindowIds(termId) ?? const <int>[];
    if (_terms.isEmpty) return remote;
    final chain = _terms[termId];
    List<int> local = const <int>[];
    if (chain != null && chain.windows != null) {
      final cached = chain.sortedWindowIds;
      if (cached != null) {
        local = cached;
      } else {
        local = chain.windows!.keys.toList()..sort();
        chain.sortedWindowIds = local;
      }
    }
    if (remote.isEmpty) return local;
    if (local.isEmpty) return remote;
    return _sparseUnionIds(local, remote);
  }

  @override
  WmbpEncodedWindow? windowOf(int termId, int windowId) {
    final remote = _sealed?.loadedWindow(termId, windowId);
    if (_terms.isEmpty) return remote;
    final window = _terms[termId]?.windows?[windowId];
    final local = window == null || window.offsets.isEmpty
        ? null
        : (window.encoded ??=
            WmbpEncodedWindow.encode(window.offsets, window.impacts));
    if (local == null) return remote;
    if (remote == null) return local;
    return WmbpEncodedWindow.encode(
      <int>[...local.offsets, ...remote.offsets],
      <int>[...local.impacts, ...remote.impacts],
    );
  }

  @override
  List<WmbpChampionPosting> championOf(int termId) {
    final remote =
        _sealed?.loadedChampions(termId) ?? const <WmbpChampionPosting>[];
    if (_terms.isEmpty) return remote;
    final local = _terms[termId]?.champion ?? const <WmbpChampionPosting>[];
    if (local.isEmpty) return remote;
    if (remote.isEmpty) return local;
    final merged = <WmbpChampionPosting>[...local, ...remote];
    merged.sort((a, b) {
      final int byQ = b.q8.compareTo(a.q8);
      if (byQ != 0) return byQ;
      return a.docId.compareTo(b.docId);
    });
    if (merged.length > WmbpConstants.championPrefixSize) {
      merged.removeRange(WmbpConstants.championPrefixSize, merged.length);
    }
    return merged;
  }

  @override
  bool isDocActive(int docId) => isDocActiveKnown(docId) ?? false;

  @override
  bool? isDocActiveKnown(int docId) {
    if (_inactive.isNotEmpty && _inactive.contains(docId)) return false;
    final doc = _docs.isEmpty ? null : _docs[docId];
    // A newer local doc for the same PK supersedes any older sealed docId.
    // Covers upsert-without-deactivate until commit rewrites the reverse map.
    final String? pk = doc?.primaryKey ?? _sealed?.loadedPrimaryKey(docId);
    if (pk != null) {
      if (_pkToDoc.isNotEmpty) {
        final int? current = _pkToDoc[pk];
        if (current != null && current != docId) return false;
      }
      if (doc == null) {
        if ((_pendingDeactivatePks.isNotEmpty &&
                _pendingDeactivatePks.containsKey(pk)) ||
            (_removedPks.isNotEmpty && _removedPks.contains(pk))) {
          return false;
        }
        final int? sealedDoc = sealedDocIdOfSync(pk);
        if (sealedDoc != null && sealedDoc != docId) return false;
      }
    }
    if (doc != null) {
      if (!doc.sealed) return true;
      final mask = _masks[WmbpConstants.windowIdOf(docId)];
      if (mask == null) return true;
      final int offset = WmbpConstants.docOffsetOf(docId);
      return (mask[offset >> 5] & (1 << (offset & 31))) != 0;
    }
    // Sealed-only: null means ActiveMask page not in cache yet.
    return _sealed?.loadedActiveBit(docId);
  }

  @override
  void noteSupersededSealedDoc(int docId, String primaryKey) {
    if (docId < 0) return;
    final doc = _docs[docId];
    if (doc != null && !doc.sealed) return;
    // Only retire this specific superseded docId in [_inactive]; never add
    // [primaryKey] to [_removedPks] or [_deleteMarks], which would hide a
    // newer live sealed doc for the same PK or delete it on the next flush.
    if (_inactive.add(docId)) {
      final int windowId = WmbpConstants.windowIdOf(docId);
      _inactiveWindows[windowId] = (_inactiveWindows[windowId] ?? 0) + 1;
    }
  }

  @override
  int activeCountOf(int windowId) {
    final int sealed = _sealed?.sealedActiveCount(windowId) ?? 0;
    if (_activeCount.isEmpty && _inactiveWindows.isEmpty) return sealed;
    final int total =
        (_activeCount.isEmpty ? 0 : (_activeCount[windowId] ?? 0)) +
            sealed -
            (_inactiveWindows.isEmpty ? 0 : (_inactiveWindows[windowId] ?? 0));
    return total < 0 ? 0 : total;
  }

  @override
  String? primaryKeyOf(int docId) =>
      (_docs.isEmpty ? null : _docs[docId]?.primaryKey) ??
      _sealed?.loadedPrimaryKey(docId);

  @override
  int? currentDocIdOf(String primaryKey) =>
      _pkToDoc.isEmpty ? null : _pkToDoc[primaryKey];

  @override
  int? sealedDocIdOfSync(String primaryKey) {
    final view = _sealed;
    if (view == null) return null;
    final int docId = view.lookupPkResident(primaryKey);
    return docId >= 0 ? docId : null;
  }

  @override
  Future<int?> sealedDocIdOf(String primaryKey) async =>
      _sealed?.lookupPk(primaryKey);

  @override
  bool isLocalDoc(int docId) => _docs.isNotEmpty && _docs.containsKey(docId);

  @override
  Future<String?> primaryKeyOfAsync(int docId) async {
    final local = _docs.isEmpty ? null : _docs[docId]?.primaryKey;
    if (local != null) return local;
    final cached = _sealed?.loadedPrimaryKey(docId);
    if (cached != null) return cached;
    return _sealed?.lookupFwd(docId);
  }

  @override
  int impactOf(int docId, int termId) {
    if (_docs.isNotEmpty) {
      final doc = _docs[docId];
      if (doc != null) return doc.impactOf(termId);
    }
    final window = windowOf(termId, WmbpConstants.windowIdOf(docId));
    return window?.impactAt(WmbpConstants.docOffsetOf(docId)) ?? 0;
  }

  @override
  Iterable<WmbpPendingView> get pendingDocs => _pending.isEmpty
      ? const <WmbpPendingView>[]
      : _pending.values.map(
          (doc) => WmbpPendingView(
            docId: doc.docId,
            primaryKey: doc.primaryKey,
            impacts: doc.impacts,
          ),
        );
}

class _Doc {
  final int docId;
  final String primaryKey;
  Map<int, int>? _impactsMap;
  final Int32List? _termIds;
  final Uint8List? _q8s;
  Object? rawValue;
  bool sealed;

  _Doc({
    required this.docId,
    required this.primaryKey,
    required Map<int, int> impacts,
    this.rawValue,
    required this.sealed,
  })  : _impactsMap = impacts,
        _termIds = null,
        _q8s = null;

  _Doc.compact({
    required this.docId,
    required this.primaryKey,
    required Int32List termIds,
    required Uint8List q8s,
    this.rawValue,
    required this.sealed,
  })  : _impactsMap = null,
        _termIds = termIds,
        _q8s = q8s;

  Map<int, int> get impacts {
    final existing = _impactsMap;
    if (existing != null) return existing;
    final ids = _termIds!;
    final qs = _q8s!;
    final map = <int, int>{};
    for (int i = 0; i < ids.length; i++) {
      map[ids[i]] = qs[i];
    }
    _impactsMap = map;
    return map;
  }

  int impactOf(int termId) {
    final existing = _impactsMap;
    if (existing != null) return existing[termId] ?? 0;
    final ids = _termIds!;
    if (ids.length <= 32) {
      final qs = _q8s!;
      for (int i = 0; i < ids.length; i++) {
        if (ids[i] == termId) return qs[i];
      }
      return 0;
    }
    return impacts[termId] ?? 0;
  }

  void forEachTermId(void Function(int termId) fn) {
    final existing = _impactsMap;
    if (existing != null) {
      for (final id in existing.keys) {
        fn(id);
      }
      return;
    }
    final ids = _termIds!;
    for (int i = 0; i < ids.length; i++) {
      fn(ids[i]);
    }
  }
}

class _WindowAcc {
  final List<int> offsets = <int>[];
  final List<int> impacts = <int>[];
  int maxImpact = 0;
  WmbpEncodedWindow? encoded;
}

class _TermChain {
  int df = 0;
  List<WmbpChampionPosting>? champion;
  Map<int, _WindowAcc>? windows;
  List<int>? sortedWindowIds;
}

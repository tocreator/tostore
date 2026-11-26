import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../handler/logger.dart';
import '../../handler/platform_handler.dart';
import '../../interface/vector_engine_port.dart';
import '../../model/buffer_entry.dart';
import '../../model/global_config.dart';
import '../../model/index_entry.dart';
import '../../model/ngh_index_meta.dart';
import '../../model/parallel_journal_entry.dart';
import '../../model/query_result.dart';
import '../../model/read_consistency.dart';
import '../../model/table_context.dart';
import '../../model/table_identity.dart';
import '../../model/table_schema.dart';
import '../../upgrade/legacy_ngh/legacy_ngh_io.dart';
import '../../upgrade/legacy_ngh/legacy_ngh_search.dart';
import '../btree/buffer_tree_store.dart';
import '../compute/workload_scheduler.dart';
import '../compute/yield_controller.dart';
import '../engine/data_store_impl.dart';
import '../maintenance/prewarm_budget_ledger.dart';
import '../maintenance/resource_manager.dart';
import '../txn/transaction_context.dart';
import 'ngh_graph_engine.dart';
import 'ngh_null_floor_estimator.dart';
import 'ngh_page.dart';
import 'ngh_partition_manager.dart';
import 'ngh_pending_overlay_index.dart';
import 'vector_cache.dart';
import 'vector_quantizer.dart';
import 'vector_score_calibrator.dart';

/// Manages all NGH vector indexes for the data store.
class VectorIndexManager implements VectorEnginePort {
  final DataStoreImpl _dataStore;

  /// Soft ceiling on leaf page-redo bytes staged in one apply chunk.
  static const int _vectorApplyTargetLeafRedoBytes = 32 * 1024 * 1024;

  /// Floor/ceiling on vectors per insertBatch/deleteBatch + writeChanges.
  static const int _vectorApplyChunkMin = 2048;
  static const int _vectorApplyChunkMax = 16384;

  /// Width for a new empty NGH meta from [fieldSchema].
  ///
  /// New tables must declare `vectorConfig.dimensions > 0` at create/schema
  /// validation. This path still accepts legacy schemas that omitted it so
  /// existing corpora remain usable — do not re-throw here.
  static const int _legacyDefaultDimensions = 128;

  int _dimensionsFromField(FieldSchema fieldSchema) {
    final d = fieldSchema.vectorConfig?.dimensions;
    if (d != null && d > 0) return d;
    return _legacyDefaultDimensions;
  }

  /// Vectors/PKs per apply cycle from leaf page size × slots/page.
  ///
  /// Caps dirty-leaf redo ≈ [_vectorApplyTargetLeafRedoBytes], then
  /// `chunk ≈ maxDirtyLeaves * slotsPerPage`. Higher-D (larger pages, fewer
  /// slots) naturally yields smaller chunks; too-small chunks are floored so
  /// the same pages are not rewritten every few hundred vectors.
  int _vectorApplyChunkSizeForMeta(NghIndexMeta meta) {
    final basePs = _partitionManager.configuredPageSize;
    final dims = meta.dimensions > 0 ? meta.dimensions : 768;
    final leafPs = meta.resolvedLeafPageSize(basePs);
    final pageSize =
        leafPs > 0 ? leafPs : NghPageSizer.chooseLeafPageSize(dims, basePs);
    final slots = max(
      1,
      NghPageSizer.estimateLeafSlotsPerPage(pageSize, dims),
    );
    final maxDirtyLeaves = max(32, _vectorApplyTargetLeafRedoBytes ~/ pageSize);
    final raw = maxDirtyLeaves * slots;
    if (raw < _vectorApplyChunkMin) return _vectorApplyChunkMin;
    if (raw > _vectorApplyChunkMax) return _vectorApplyChunkMax;
    return raw;
  }

  late final NghPartitionManager _partitionManager;
  late final NghGraphEngine _graphEngine;
  NghGraphEngine get graphEngine => _graphEngine;
  late final LegacyNghIo _legacyIo;
  late final LegacyNghSearch _legacySearch;
  late final VectorCache _vectorCache;

  /// In-flight meta loads -- prevents parallel readers from each hitting disk.
  /// Key: "$tableUid/$indexUid", value: the single in-progress Future.
  final Map<String, Future<NghIndexMeta?>> _metaLoadingFutures = {};

  /// Pending-delete PK sets while PK locator backfill is incomplete.
  final Map<String, Set<String>> _pendingDeleteCache = {};

  /// Hot field → vector descriptor resolution cache.
  /// Key: "$tableUid/$fieldName"
  final Map<String, _VectorFieldDescriptor?> _fieldDescriptorCache = {};

  /// Disk-meta negative cache for newly created / never-flushed vector indexes.
  /// Key: "$tableUid/$indexUid"
  final Set<String> _knownMissingMetaKeys = <String>{};

  /// Tables that currently have an activated in-memory pending vector overlay.
  /// Unactivated tables bypass write-path notifications in O(1) (~3ns).
  final Set<TableUid> _activePendingTables = <TableUid>{};

  /// Activated pending overlays by "$tableUid/$indexUid" (LinkedHashMap in
  /// LRU order: oldest at head, most-recently-accessed at tail).
  final Map<String, _PendingOverlayState> _pendingOverlays =
      <String, _PendingOverlayState>{};

  /// Tracks the tail (MRU) overlay to skip redundant LinkedHashMap moves on
  /// consecutive queries against the same hot vector index.
  _PendingOverlayState? _mruOverlay;

  /// Fast table-level lookup for write-path dirty-PK tracking and flush evict.
  final Map<TableUid, List<_PendingOverlayState>> _overlaysByTable =
      <TableUid, List<_PendingOverlayState>>{};

  /// Coalesces concurrent async initial-hydration / large-delta syncs per index.
  final Map<String, Future<void>> _overlaySyncInFlight =
      <String, Future<void>>{};

  /// Max pending/dirty/txn entries handled on the zero-await synchronous path.
  static const int _syncOverlayWorkLimit = 512;

  /// Max unconsumed dirty PK mutations tolerated on an idle hydrated overlay
  /// before releasing the derived tree and de-registering until next search.
  static const int _maxIdleDirtyPks = 4096;

  /// Hard upper bound for [dirtyPks] while an async hydration/sync is in flight,
  /// preventing unbounded growth, sync livelock, or frame spikes under heavy
  /// concurrent writes.
  static const int _maxSyncDirtyPks = 8192;

  /// Idle duration (ms) after which a pending overlay becomes eligible for
  /// early reclamation under [ResourceStatus.warning] memory pressure.
  static const int _idleOverlayEvictMs = 30000;

  /// Monotonic clock shared by O(1) ring-buffer write/build activity trackers
  /// (shift by 10 ≈ 1.024s per bucket; immune to wall-clock adjustments).
  final Stopwatch _activityClock = Stopwatch()..start();

  /// Optional test-only clock offset (ms) to exercise window expiry/recovery
  /// deterministically without wall-clock sleeps. Zero in production.
  int _activityClockOffsetMs = 0;

  /// Per-table O(1) sliding-window write & overlay-build activity trackers
  /// used by [ReadConsistency.auto] to detect sustained/bulk write pressure.
  final Map<TableUid, _VectorWriteActivityTracker> _writeActivityByTable =
      <TableUid, _VectorWriteActivityTracker>{};

  /// Sliding-window thresholds for [ReadConsistency.auto] frequency protection.
  static const int _autoQuietRecoverySec = 8;
  static const int _autoMaxBuildsPerWindow = 6;
  static const int _autoMaxActiveWriteSeconds = 6;
  static const int _autoMaxWriteOpsPerWindow = 32;

  @pragma('vm:prefer-inline')
  int _currentActivitySec() =>
      (_activityClock.elapsedMilliseconds + _activityClockOffsetMs) >> 10;

  /// Dimension-aware pending-record cap for [ReadConsistency.auto] cold build.
  @pragma('vm:prefer-inline')
  static int _autoMaxColdPendingForDims(int dims) =>
      dims <= 128 ? 256 : (dims <= 512 ? 128 : 64);

  /// Dimension-aware dirty-PK cap for [ReadConsistency.auto] incremental sync.
  @pragma('vm:prefer-inline')
  static int _autoMaxDirtySyncForDims(int dims) =>
      dims <= 128 ? 64 : (dims <= 512 ? 32 : 16);

  /// Dimension-aware sliding-window cumulative write-row cap for
  /// [ReadConsistency.auto] (ensures bulk batches with thousands of rows are
  /// caught immediately even when recorded as a single batch op).
  @pragma('vm:prefer-inline')
  static int _autoMaxWriteRowsForDims(int dims) =>
      dims <= 128 ? 512 : (dims <= 512 ? 256 : 128);

  /// Test helper: advance the monotonic activity clock without real sleeps.
  void advanceActivityClockForTest(Duration delta) {
    _activityClockOffsetMs += delta.inMilliseconds;
  }

  /// Record O(1) write activity for a vector-indexed table.
  @pragma('vm:prefer-inline')
  void _recordTableWriteActivity(TableUid tableUid, {required int rows}) {
    final tracker =
        _writeActivityByTable[tableUid] ??= _VectorWriteActivityTracker();
    tracker.recordWrite(_currentActivitySec(), rows: rows);
  }

  /// Record O(1) overlay build/sync activity for a vector-indexed table.
  @pragma('vm:prefer-inline')
  void _recordOverlayBuildActivity(TableUid tableUid) {
    final tracker =
        _writeActivityByTable[tableUid] ??= _VectorWriteActivityTracker();
    tracker.recordBuild(_currentActivitySec());
  }

  /// Last applied budgets; skip reconfigure when ResourceManager re-syncs
  /// with unchanged thresholds.
  int? _lastSyncedIndexBudget;
  int? _lastSyncedVectorBudget;
  int? _lastSyncedNavBudget;
  int? _lastSyncedLeafBudget;

  VectorIndexManager(this._dataStore) {
    _partitionManager = NghPartitionManager(_dataStore);
    _graphEngine = NghGraphEngine(_partitionManager);
    _legacyIo = LegacyNghIo(_dataStore);
    _legacySearch = LegacyNghSearch(_legacyIo);
    _vectorCache = VectorCache();
    syncVectorSearchCacheBudget();
  }

  int _resolveIndexCacheBudget() {
    final sized = _dataStore.resourceManager?.getIndexCacheSize() ?? 0;
    if (sized > 0) return sized;
    return 128 * 1024 * 1024;
  }

  /// SQ8 search-hot leaf cache budget.
  ///
  /// Anchors to [vectorCacheBudgetRatio] (default 50%) of the total memory
  /// threshold. Floor 64MB matches the former configure-side lift so engine
  /// apply can take the resolved value as-is.
  int _resolveVectorLeafCacheBudget() {
    final totalBudgetMB = _dataStore.resourceManager?.memoryThresholdInMB ?? 0;
    final resolvedMB = totalBudgetMB > 0
        ? totalBudgetMB
        : (_dataStore.config.cacheMemoryBudgetMB ?? 1024);
    final ratio =
        (_dataStore.config.vectorCacheBudgetRatio ?? 0.50).clamp(0.10, 0.85);
    final targetBytes = (resolvedMB * 1024 * 1024 * ratio).round();
    return max(64 * 1024 * 1024, targetBytes);
  }

  /// Public leaf/cluster warm ceiling (same as [_resolveVectorLeafCacheBudget]).
  int resolveVectorLeafCacheBudget() => _resolveVectorLeafCacheBudget();

  /// Shared startup ledger for Phase 3 leaf/cluster fill across indexes.
  @override
  PrewarmBudgetLedger createLeafPrewarmLedger({int? maxBytes}) {
    final leafBudget = _resolveVectorLeafCacheBudget();
    final cap = maxBytes != null ? min(maxBytes, leafBudget) : leafBudget;
    return PrewarmBudgetLedger(
      capBytes: cap,
      initialCommittedBytes:
          _graphEngine.btreeLeafCacheBytes + _legacySearch.clusterCacheBytes,
    );
  }

  /// Resolve navigating centroid graph cache budget from [vectorBudget].
  ///
  /// Legacy flat nav_graph may stay fully resident under this budget.
  /// Paged Centroid B+Tree: L0 always-hot; Mid-1/Mid-2 full-prewarmed at open;
  /// leaf-nav / deeper mid share this LRU ceiling (stop at budget — no thrash).
  /// Platform floor: 32MB mobile / 128MB desktop; absolute floor 64MB.
  /// Dynamically expands to ~15% of the vector cache budget.
  int _resolveNavGraphCacheBudget(int vectorBudget) {
    final platformFloor =
        PlatformHandler.isMobile ? 32 * 1024 * 1024 : 128 * 1024 * 1024;
    final targetBytes = (vectorBudget * 0.15).round();
    return max(64 * 1024 * 1024, max(platformFloor, targetBytes));
  }

  /// Re-apply cache ceilings after ResourceManager computes real quotas.
  ///
  /// Vector ANN must not inherit only `indexCache * 30%` — that thrashs the
  /// leaf I/O layer after a few tens of thousands of inserts. Leaf I/O fill
  /// and search-hot leaves share the dedicated vector budget from
  /// [vectorCacheBudgetRatio].
  @override
  void syncVectorSearchCacheBudget() {
    final indexBudget = _resolveIndexCacheBudget();
    final vectorBudget = _resolveVectorLeafCacheBudget();
    final navBudget = _resolveNavGraphCacheBudget(vectorBudget);
    // Leaf I/O fill layer: max(index*30%, vector*45%) so paged search survives
    // large insert bursts without immediate TreeCache eviction.
    final leafBudget = max(
      (indexBudget * 0.30).round(),
      (vectorBudget * 0.45).round(),
    );
    if (_lastSyncedIndexBudget == indexBudget &&
        _lastSyncedVectorBudget == vectorBudget &&
        _lastSyncedNavBudget == navBudget &&
        _lastSyncedLeafBudget == leafBudget) {
      return;
    }
    _lastSyncedIndexBudget = indexBudget;
    _lastSyncedVectorBudget = vectorBudget;
    _lastSyncedNavBudget = navBudget;
    _lastSyncedLeafBudget = leafBudget;

    _graphEngine.configureVectorSearchCacheBudget(vectorBudget);
    _graphEngine.configureNavGraphCacheBudget(navBudget);
    _legacySearch.configureClusterCacheBudget(vectorBudget);
    _partitionManager.syncCacheBudget(
      indexBudget: indexBudget,
      vectorLeafBudget: leafBudget,
    );
  }

  _VectorFieldDescriptor? _resolveVectorDescriptor(
    TableContext table,
    String fieldName,
  ) {
    final cacheKey = '${table.tableUid.value}/$fieldName';
    if (_fieldDescriptorCache.containsKey(cacheKey)) {
      return _fieldDescriptorCache[cacheKey];
    }
    final vectorIndexes =
        _dataStore.tableMetaManager?.getVectorIndexesFor(table.schema) ??
            const <IndexSchema>[];
    _VectorFieldDescriptor? resolved;
    for (final idx in vectorIndexes) {
      if (idx.fields.contains(fieldName)) {
        FieldSchema? fieldSchema;
        for (final f in table.schema.fields) {
          if (f.name == fieldName) {
            fieldSchema = f;
            break;
          }
        }
        final dims = fieldSchema != null
            ? _dimensionsFromField(fieldSchema)
            : _legacyDefaultDimensions;
        final metric =
            idx.vectorConfig?.distanceMetric ?? VectorDistanceMetric.cosine;
        resolved = _VectorFieldDescriptor(
          indexUid: idx.indexUid,
          dimensions: dims,
          metric: metric,
        );
        break;
      }
    }
    _fieldDescriptorCache[cacheKey] = resolved;
    return resolved;
  }

  IndexUid? _resolveVectorIndexUid(TableContext table, String fieldName) =>
      _resolveVectorDescriptor(table, fieldName)?.indexUid;

  // =====================================================================
  // Pending Overlay Lifecycle Hooks (Zero I/O, O(1) Unactivated Fast-Path)
  // =====================================================================

  /// O(1) check whether [tableUid] has an activated pending vector overlay.
  @override
  @pragma('vm:prefer-inline')
  bool hasActivePendingOverlay(TableUid tableUid) =>
      _activePendingTables.isNotEmpty &&
      _activePendingTables.contains(tableUid);

  /// Record a single pending PK mutation for activated vector overlays.
  ///
  /// Unactivated tables return immediately in O(1) with zero allocations.
  /// Hydrated overlays that stop being queried and accumulate excessive delta
  /// PKs automatically deactivate to prevent unbounded [dirtyPks] growth.
  @override
  void notifyPendingPkMutated(TableUid tableUid, String pk) {
    final hasVector =
        _dataStore.tableMetaManager?.hasVectorIndexForUid(tableUid) ?? false;
    if (hasVector) {
      _recordTableWriteActivity(tableUid, rows: 1);
    }
    if (_activePendingTables.isEmpty ||
        !_activePendingTables.contains(tableUid)) {
      return;
    }
    final list = _overlaysByTable[tableUid];
    if (list == null) return;
    for (int i = list.length - 1; i >= 0; i--) {
      final state = list[i];
      final syncBusy = _overlaySyncInFlight.containsKey(state.key);
      if (!state.hydrated && !syncBusy) {
        continue;
      }
      if (syncBusy) {
        if (state.pendingRebuildAfterSync) continue;
        if (state.dirtyPks.length >= _maxSyncDirtyPks) {
          state.generation++;
          state.dirtyPks.clear();
          state.pendingRebuildAfterSync = true;
          continue;
        }
        state.dirtyPks.add(pk);
        continue;
      }
      state.dirtyPks.add(pk);
      if (state.dirtyPks.length > _maxIdleDirtyPks) {
        _removeOverlayState(state);
      }
    }
  }

  /// Record a batch of pending PK mutations for activated vector overlays.
  ///
  /// Non-vector tables return immediately in O(1) with zero allocations.
  @override
  void notifyPendingBatchMutated(TableUid tableUid, List<String> pks) {
    if (pks.isEmpty) return;
    final hasVector =
        _dataStore.tableMetaManager?.hasVectorIndexForUid(tableUid) ?? false;
    if (hasVector) {
      _recordTableWriteActivity(tableUid, rows: pks.length);
    }
    if (_activePendingTables.isEmpty ||
        !_activePendingTables.contains(tableUid)) {
      return;
    }
    final list = _overlaysByTable[tableUid];
    if (list == null) return;
    for (int i = list.length - 1; i >= 0; i--) {
      final state = list[i];
      final syncBusy = _overlaySyncInFlight.containsKey(state.key);
      if (!state.hydrated && !syncBusy) {
        continue;
      }
      if (syncBusy) {
        if (state.pendingRebuildAfterSync) continue;
        if (state.dirtyPks.length + pks.length > _maxSyncDirtyPks) {
          state.generation++;
          state.dirtyPks.clear();
          state.pendingRebuildAfterSync = true;
          continue;
        }
        state.dirtyPks.addAll(pks);
        continue;
      }
      if (state.dirtyPks.length + pks.length > _maxIdleDirtyPks) {
        _removeOverlayState(state);
        continue;
      }
      state.dirtyPks.addAll(pks);
    }
  }

  /// Immediately evict [pk] from all activated pending overlays in the exact
  /// same synchronous block as `pendingRecordCache.removePoint2`.
  ///
  /// Eliminates any mid-yield race window between `pendingRecordCache` removal
  /// and batch-end cleanup where sync searches could otherwise see Disk release
  /// [pk] while the overlay slot is still live (causing duplicate PKs or
  /// evictee slots crowding remaining pending vectors out of topK).
  @override
  void onPendingPkEvictedSync(TableUid tableUid, String pk) {
    if (_activePendingTables.isEmpty ||
        !_activePendingTables.contains(tableUid)) {
      return;
    }
    final list = _overlaysByTable[tableUid];
    if (list == null || list.isEmpty) {
      _activePendingTables.remove(tableUid);
      return;
    }
    for (int i = 0; i < list.length; i++) {
      final state = list[i];
      state.dirtyPks.remove(pk);
      state.index.removePk(pk);
    }
  }

  /// Finalize activated pending overlays after [BufferTreeStore] finishes or
  /// yields out of a flushed-eviction batch.
  ///
  /// When [tableStillHasPending] is false, completely destroys and de-registers
  /// the overlays so all scratch buffers are freed and subsequent writes return
  /// to the zero-overhead unactivated fast path. Otherwise resets fragmented
  /// trees (`needsRebuild`) or runs cooperative tombstone compaction using
  /// [YieldController] so UI frames stay smooth.
  @override
  Future<void> onPendingEvictionFinishedAsync(
    TableUid tableUid, {
    required bool tableStillHasPending,
    YieldController? yieldController,
  }) async {
    if (_activePendingTables.isEmpty ||
        !_activePendingTables.contains(tableUid)) {
      return;
    }
    final list = _overlaysByTable[tableUid];
    if (list == null || list.isEmpty) {
      _activePendingTables.remove(tableUid);
      return;
    }
    if (!tableStillHasPending) {
      // Pending buffer drained: completely release all tree and scratch memory
      // and de-register the table so pure-write workloads stay zero-overhead.
      onPendingTableCleared(tableUid);
      return;
    }
    // Snapshot states and generations before awaiting cooperative compaction so
    // concurrent clears or table drops cannot mutate the iteration list.
    final snapshot = List<_PendingOverlayState>.of(list, growable: false);
    for (int i = snapshot.length - 1; i >= 0; i--) {
      final state = snapshot[i];
      if (!identical(_pendingOverlays[state.key], state)) continue;
      if (state.index.needsRebuild) {
        if (!_overlaySyncInFlight.containsKey(state.key)) {
          _removeOverlayState(state);
        } else {
          state.pendingRebuildAfterSync = true;
        }
        continue;
      }
      final gen = state.generation;
      await state.index.compactIfNeededAsync(
        yieldController: yieldController,
        shouldAbort: () =>
            _dataStore.isClosing ||
            state.generation != gen ||
            !identical(_pendingOverlays[state.key], state),
      );
    }
  }

  /// Destroy all activated pending overlays for [tableUid] (clear/drop/empty).
  @override
  void onPendingTableCleared(TableUid tableUid) {
    if (_activePendingTables.isEmpty &&
        !_overlaysByTable.containsKey(tableUid)) {
      return;
    }
    _activePendingTables.remove(tableUid);
    final list = _overlaysByTable.remove(tableUid);
    if (list == null) return;
    for (int i = 0; i < list.length; i++) {
      final state = list[i];
      state.generation++;
      state.dirtyPks.clear();
      state.index.clear();
      _pendingOverlays.remove(state.key);
      if (identical(_mruOverlay, state)) {
        _mruOverlay = null;
      }
    }
  }

  /// Destroy all activated pending overlays across all tables.
  @override
  void onAllPendingCleared() {
    if (_pendingOverlays.isEmpty && _activePendingTables.isEmpty) return;
    for (final state in _pendingOverlays.values) {
      state.generation++;
      state.dirtyPks.clear();
      state.index.clear();
    }
    _pendingOverlays.clear();
    _mruOverlay = null;
    _overlaysByTable.clear();
    _activePendingTables.clear();
  }

  /// Diagnostic / test helper: check if an index has an active pending overlay.
  bool hasPendingOverlayForIndex(TableUid tableUid, IndexUid indexUid) =>
      _pendingOverlays.containsKey(_pendingKey(tableUid, indexUid));

  /// Diagnostic / test helper: live vector count in the pending overlay.
  int pendingOverlayLiveCount(TableUid tableUid, IndexUid indexUid) =>
      _pendingOverlays[_pendingKey(tableUid, indexUid)]?.index.liveCount ?? 0;

  /// Diagnostic / test helper: whether the pending overlay promoted to IVF.
  bool isPendingOverlayIvfEnabled(TableUid tableUid, IndexUid indexUid) =>
      _pendingOverlays[_pendingKey(tableUid, indexUid)]?.index.isIvfEnabled ??
      false;

  ({List<Float32List> vectors, List<String> primaryKeys})
      _prepareInsertVectorsBatch({
    required List<Map<String, dynamic>> records,
    required String fieldName,
    required String primaryKeyField,
    required int dimensions,
  }) {
    if (records.isEmpty) {
      return (vectors: const <Float32List>[], primaryKeys: const <String>[]);
    }

    final vectors = <Float32List>[];
    final primaryKeys = <String>[];

    for (int i = 0; i < records.length; i++) {
      final record = records[i];
      final rawVec = record[fieldName];
      final pk = record[primaryKeyField]?.toString();
      if (rawVec == null || pk == null) continue;

      final Float32List f32;
      if (rawVec is VectorData) {
        f32 = _toFloat32(rawVec.values, dimensions);
      } else if (rawVec is Float32List) {
        f32 = rawVec.length == dimensions
            ? rawVec
            : _toFloat32(rawVec, dimensions);
      } else if (rawVec is List) {
        f32 = _toFloat32(rawVec, dimensions);
      } else {
        continue;
      }

      vectors.add(f32);
      primaryKeys.add(pk);
    }

    return (vectors: vectors, primaryKeys: primaryKeys);
  }

  // =====================================================================
  // Write Changes -- Called by ParallelJournalManager during flush
  // =====================================================================

  /// Apply vector index changes for a table during the flush pipeline.
  ///
  /// Extracts vector fields from records, encodes them, inserts into the
  /// NGH graph, and flushes dirty pages to disk -- all batched.
  @override
  Future<void> writeChanges({
    required TableContext table,
    List<Map<String, dynamic>> inserts = const [],
    List<IndexRecordUpdate> updates = const [],
    List<Map<String, dynamic>> deletes = const [],
    BatchContext? batchContext,
    int? concurrency,
    TableSchema? schemaOverride,
    List<IndexSchema>? targetIndexesOverride,
  }) async {
    final schema = schemaOverride ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return;

    final vectorIndexes = List<IndexSchema>.from(
      targetIndexesOverride?.where((index) => index.type == IndexType.vector) ??
          (_dataStore.tableMetaManager?.getVectorIndexesFor(schema) ??
              const <IndexSchema>[]),
    );
    if (vectorIndexes.isEmpty) return;
    final pkName = schema.primaryKey;

    final yc = YieldController(
      'VectorIndexManager.writeChanges',
      checkInterval: 30,
      budgetMs: 50,
    );

    for (final idx in vectorIndexes) {
      final y4 = yc.maybeYield();
      if (y4 != null) await y4;
      final indexLogName = idx.actualIndexName;
      final sw = Stopwatch()..start();
      var graphDeleteMs = 0;
      var graphInsertMs = 0;
      var persistMs = 0;
      var promoteMs = 0;
      var persistMetaMs = 0;
      var pkBackfillMs = 0;
      var batchDeletes = 0;
      var batchInserts = 0;
      var dirtyLeaves = 0;
      var dirtyNav = 0;
      var dirtyPkmap = 0;
      final indexUid = idx.indexUid;
      final fieldName = idx.fields.first; // vector index is single-field
      FieldSchema? fieldSchema;
      try {
        fieldSchema = schema.fields.firstWhere((f) => f.name == fieldName);
      } catch (_) {
        continue;
      }

      var meta =
          await _getOrCreateMeta(table, indexUid, fieldName, fieldSchema, idx);

      final insertRecords = <Map<String, dynamic>>[...inserts];
      final deleteRecords = <Map<String, dynamic>>[...deletes];
      for (final update in updates) {
        final changed = update.changedFields;
        final fieldChanged = changed == null ||
            changed.contains(fieldName) ||
            changed.contains(pkName);
        if (!fieldChanged) continue;
        final oldRow = <String, dynamic>{
          ...?update.oldValues,
          pkName: update.primaryKey,
        };
        deleteRecords.add(oldRow);
        insertRecords.add({
          ...?update.oldValues,
          ...update.newValues,
          pkName: update.primaryKey,
        });
      }

      if (deleteRecords.isNotEmpty) {
        final deletePks = <String>[];
        for (final row in deleteRecords) {
          final pk = row[pkName]?.toString();
          if (pk != null && pk.isNotEmpty) deletePks.add(pk);
        }
        if (deletePks.isNotEmpty) {
          batchDeletes = deletePks.length;
          final applyChunk = _vectorApplyChunkSizeForMeta(meta);
          Future<void> flushDelete() async {
            // Chunk so dirty leaf/nav + page-redo peak stays bounded.
            // Always thread the progressive [meta] across chunks — never prefer
            // a stale _vectorCache snapshot (would reuse page numbers / corrupt nav).
            for (var offset = 0;
                offset < deletePks.length;
                offset += applyChunk) {
              final end = min(offset + applyChunk, deletePks.length);
              final chunkPks = deletePks.sublist(offset, end);
              final phase = Stopwatch()..start();
              final result = await _graphEngine.deleteBatch(
                table: table,
                indexUid: indexUid,
                meta: meta,
                primaryKeys: chunkPks,
              );
              graphDeleteMs += phase.elapsedMilliseconds;
              dirtyLeaves += result.dirtyLeafPages.length;
              dirtyNav += result.dirtyNavPages.length +
                  result.dirtyNavBTreePages.length +
                  (result.dirtyNavRootPage != null ? 1 : 0);
              dirtyPkmap += result.dirtyPkmapPages.length;
              meta = result.meta;
              if (result.unresolvedPks.isNotEmpty) {
                await _mergePendingDeletes(
                    table, indexUid, result.unresolvedPks);
              }
              phase.reset();
              phase.start();
              meta = await _partitionManager.writeChanges(
                table: table,
                indexUid: indexUid,
                meta: meta,
                dirtyLeafPages: result.dirtyLeafPages,
                dirtyNavPages: result.dirtyNavPages,
                dirtyNavBTreePages: result.dirtyNavBTreePages,
                dirtyNavRootPage: result.dirtyNavRootPage,
                dirtyPkmapPages: result.dirtyPkmapPages,
                deleteLegacyNavGraph: result.deleteLegacyNavGraph,
                vectorsDelta: -result.deletedCount,
                deletedDelta: result.deletedCount,
                batchContext: batchContext,
                concurrency: concurrency,
              );
              _vectorCache.putMeta(table, indexUid, meta);
              persistMs += phase.elapsedMilliseconds;
            }
          }

          await flushDelete();
        }
      }

      if (insertRecords.isNotEmpty) {
        final preparedVectors = _prepareInsertVectorsBatch(
          records: insertRecords,
          fieldName: fieldName,
          primaryKeyField: pkName,
          dimensions: meta.dimensions,
        );
        final vectors = preparedVectors.vectors;
        final pks = preparedVectors.primaryKeys;

        if (vectors.isNotEmpty) {
          batchInserts = vectors.length;
          final applyChunk = _vectorApplyChunkSizeForMeta(meta);
          Future<void> flushInsert() async {
            // Chunk apply: each cycle stages/flushes dirty pages then drops them.
            // Always thread the progressive [meta] across chunks — never prefer
            // a stale _vectorCache snapshot (would reuse page numbers / corrupt nav).
            for (var offset = 0;
                offset < vectors.length;
                offset += applyChunk) {
              final end = min(offset + applyChunk, vectors.length);
              final chunkVectors = vectors.sublist(offset, end);
              final chunkPks = pks.sublist(offset, end);
              final phase = Stopwatch()..start();
              final insertResult = await _graphEngine.insertBatch(
                table: table,
                indexUid: indexUid,
                meta: meta,
                vectors: chunkVectors,
                primaryKeys: chunkPks,
                yieldBudgetMs: 100,
              );
              graphInsertMs += phase.elapsedMilliseconds;
              dirtyLeaves += insertResult.dirtyLeafPages.length;
              dirtyNav += insertResult.dirtyNavPages.length +
                  insertResult.dirtyNavBTreePages.length +
                  (insertResult.dirtyNavRootPage != null ? 1 : 0);
              dirtyPkmap += insertResult.dirtyPkmapPages.length;
              meta = insertResult.meta;
              phase.reset();
              phase.start();
              meta = await _partitionManager.writeChanges(
                table: table,
                indexUid: indexUid,
                meta: meta,
                dirtyLeafPages: insertResult.dirtyLeafPages,
                dirtyNavPages: insertResult.dirtyNavPages,
                dirtyNavBTreePages: insertResult.dirtyNavBTreePages,
                dirtyNavRootPage: insertResult.dirtyNavRootPage,
                dirtyPkmapPages: insertResult.dirtyPkmapPages,
                deleteLegacyNavGraph: insertResult.deleteLegacyNavGraph,
                vectorsDelta: insertResult.insertedCount,
                concurrency: concurrency,
                batchContext: batchContext,
              );
              _vectorCache.putMeta(table, indexUid, meta);
              persistMs += phase.elapsedMilliseconds;
              await _removePendingDeletes(table, indexUid, chunkPks);
              if (!_dataStore.shouldAbortBackgroundScan &&
                  (insertResult.dirtyLeafPages.isNotEmpty ||
                      insertResult.dirtyNavBTreePages.isNotEmpty ||
                      insertResult.touchedNavPages.isNotEmpty)) {
                phase.reset();
                phase.start();
                await _graphEngine.promotePagedLeavesAfterInsert(
                  table: table,
                  indexUid: indexUid,
                  meta: meta,
                  dirtyLeafPages: insertResult.dirtyLeafPages,
                  dirtyNavBTreePages: insertResult.dirtyNavBTreePages,
                  touchedNavPages: insertResult.touchedNavPages,
                  shouldAbort: () => _dataStore.shouldAbortBackgroundScan,
                );
                promoteMs += phase.elapsedMilliseconds;
              }
            }
          }

          await flushInsert();
        }
      }

      if (!meta.hasPkLocator) {
        final phase = Stopwatch()..start();
        meta = await _runPkBackfill(
          table,
          indexUid,
          meta,
          batchContext: batchContext,
        );
        pkBackfillMs += phase.elapsedMilliseconds;
      }

      final persistMetaPhase = Stopwatch()..start();
      await _persistMeta(table, indexUid, meta, batchContext: batchContext);
      persistMetaMs += persistMetaPhase.elapsedMilliseconds;
      _vectorCache.putMeta(table, indexUid, meta);

      if (InternalConfig.showInternalLogs &&
          (batchInserts > 0 ||
              batchDeletes > 0 ||
              persistMs > 0 ||
              pkBackfillMs > 0)) {
        final now = DateTime.now();
        final at =
            '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}.${now.millisecond.toString().padLeft(3, '0')}';
        Logger.debug(
            'Vector persistence: table=${table.tableName}, index=$indexLogName, partitions=${meta.leafPartitionCount}, batchInserts=$batchInserts, batchDeletes=$batchDeletes, dirtyPages=leaves=$dirtyLeaves/nav=$dirtyNav/pkmap=$dirtyPkmap, totalVectors=${meta.totalVectors}, totalSize=${(meta.totalSizeBytes / 1024 / 1024).toStringAsFixed(2)}MB, concurrency=${concurrency ?? 1}, graphDelete=${graphDeleteMs}ms, graphInsert=${graphInsertMs}ms, persist=${persistMs}ms, promote=${promoteMs}ms, pkBackfill=${pkBackfillMs}ms, persistMeta=${persistMetaMs}ms, cost=${sw.elapsedMilliseconds}ms, at: $at');
      }
    }
  }

  // =====================================================================
  // Memory mode -- cache-only apply (no writeChanges / no disk)
  // =====================================================================

  /// Apply vector mutations directly into search-resident caches.
  ///
  /// Pure memory mode never runs the flush pipeline, so [writeChanges] never
  /// lands pages/meta. Callers must gate with
  /// [TableMetaManager.hasVectorIndexes] before entering this branch.
  @override
  Future<void> applyMemoryChanges({
    required TableContext table,
    List<Map<String, dynamic>> inserts = const [],
    List<IndexRecordUpdate> updates = const [],
    List<Map<String, dynamic>> deletes = const [],
    TableSchema? schemaOverride,
  }) async {
    if (inserts.isEmpty && updates.isEmpty && deletes.isEmpty) return;

    final schema = schemaOverride ?? table.schema;
    final vectorIndexes =
        _dataStore.tableMetaManager?.getVectorIndexesFor(schema) ??
            const <IndexSchema>[];
    if (vectorIndexes.isEmpty) return;

    final pkName = schema.primaryKey;

    for (final idx in vectorIndexes) {
      final indexUid = idx.indexUid;
      final fieldName = idx.fields.first;
      FieldSchema? fieldSchema;
      try {
        fieldSchema = schema.fields.firstWhere((f) => f.name == fieldName);
      } catch (_) {
        continue;
      }

      var meta =
          _getOrCreateMetaSync(table, indexUid, fieldName, fieldSchema, idx);

      final insertRecords = <Map<String, dynamic>>[...inserts];
      final deleteRecords = <Map<String, dynamic>>[...deletes];
      for (final update in updates) {
        final changed = update.changedFields;
        final fieldChanged = changed == null ||
            changed.contains(fieldName) ||
            changed.contains(pkName);
        if (!fieldChanged) continue;
        final oldRow = <String, dynamic>{
          ...?update.oldValues,
          pkName: update.primaryKey,
        };
        deleteRecords.add(oldRow);
        insertRecords.add({
          ...?update.oldValues,
          ...update.newValues,
          pkName: update.primaryKey,
        });
      }

      if (deleteRecords.isNotEmpty) {
        final deletePks = <String>[];
        for (final row in deleteRecords) {
          final pk = row[pkName]?.toString();
          if (pk != null && pk.isNotEmpty) deletePks.add(pk);
        }
        if (deletePks.isNotEmpty) {
          // Prefer progressive [meta] — never a possibly-stale cache snapshot.
          final result = await _graphEngine.deleteBatch(
            table: table,
            indexUid: indexUid,
            meta: meta,
            primaryKeys: deletePks,
          );
          meta = result.meta;
          if (result.unresolvedPks.isNotEmpty) {
            _mergePendingDeletesMemory(
              table.tableUid,
              indexUid,
              result.unresolvedPks,
            );
          }
          meta = _partitionManager.applyDirtyPagesToCache(
            table: table,
            indexUid: indexUid,
            meta: meta,
            dirtyLeafPages: result.dirtyLeafPages,
            dirtyNavPages: result.dirtyNavPages,
            dirtyPkmapPages: result.dirtyPkmapPages,
            vectorsDelta: -result.deletedCount,
            deletedDelta: result.deletedCount,
          );
          if (result.dirtyLeafPages.isNotEmpty ||
              result.dirtyNavBTreePages.isNotEmpty) {
            _graphEngine.promotePagedLeavesAfterInsertSync(
              table: table,
              indexUid: indexUid,
              meta: meta,
              dirtyLeafPages: result.dirtyLeafPages,
              dirtyNavBTreePages: result.dirtyNavBTreePages,
            );
          }
          _vectorCache.putMeta(table, indexUid, meta);
        }
      }

      if (insertRecords.isNotEmpty) {
        final prepared = _prepareInsertVectorsBatch(
          records: insertRecords,
          fieldName: fieldName,
          primaryKeyField: pkName,
          dimensions: meta.dimensions,
        );
        if (prepared.vectors.isNotEmpty) {
          // Prefer progressive [meta] — never a possibly-stale cache snapshot.
          final insertResult = await _graphEngine.insertBatch(
            table: table,
            indexUid: indexUid,
            meta: meta,
            vectors: prepared.vectors,
            primaryKeys: prepared.primaryKeys,
            yieldBudgetMs: 100,
          );
          meta = insertResult.meta;
          meta = _partitionManager.applyDirtyPagesToCache(
            table: table,
            indexUid: indexUid,
            meta: meta,
            dirtyLeafPages: insertResult.dirtyLeafPages,
            dirtyNavPages: insertResult.dirtyNavPages,
            dirtyPkmapPages: insertResult.dirtyPkmapPages,
            vectorsDelta: insertResult.insertedCount,
          );
          if (insertResult.dirtyLeafPages.isNotEmpty ||
              insertResult.dirtyNavBTreePages.isNotEmpty ||
              insertResult.touchedNavPages.isNotEmpty) {
            _graphEngine.promotePagedLeavesAfterInsertSync(
              table: table,
              indexUid: indexUid,
              meta: meta,
              dirtyLeafPages: insertResult.dirtyLeafPages,
              dirtyNavBTreePages: insertResult.dirtyNavBTreePages,
              touchedNavPages: insertResult.touchedNavPages,
            );
          }
          _removePendingDeletesMemory(
            table.tableUid,
            indexUid,
            prepared.primaryKeys,
          );
          _vectorCache.putMeta(table, indexUid, meta);
        }
      }
    }
  }

  /// Cache-only meta create for pure memory mode (never touches disk).
  NghIndexMeta _getOrCreateMetaSync(
    TableContext table,
    IndexUid indexUid,
    String fieldName,
    FieldSchema fieldSchema,
    IndexSchema idx,
  ) {
    var meta = _vectorCache.getMeta(table, indexUid);
    if (meta != null) {
      final sized = _withPageSizes(meta);
      if (!identical(sized, meta)) {
        _vectorCache.putMeta(table, indexUid, sized);
      }
      return sized;
    }

    final dims = _dimensionsFromField(fieldSchema);
    final vc = idx.vectorConfig;
    meta = _withPageSizes(NghIndexMeta.createEmpty(
      indexUid: indexUid,
      tableUid: table.tableUid,
      dimensions: dims,
      distanceMetric: vc?.distanceMetric ?? VectorDistanceMetric.cosine,
    ));
    _vectorCache.putMeta(table, indexUid, meta);
    _knownMissingMetaKeys.remove(_pendingKey(table.tableUid, indexUid));
    return meta;
  }

  void _mergePendingDeletesMemory(
    TableUid tableUid,
    IndexUid indexUid,
    List<String> extra,
  ) {
    if (extra.isEmpty) return;
    final cacheKey = _pendingKey(tableUid, indexUid);
    final current = _pendingDeleteCache.putIfAbsent(cacheKey, () => <String>{});
    current.addAll(extra);
  }

  void _removePendingDeletesMemory(
    TableUid tableUid,
    IndexUid indexUid,
    List<String> pks,
  ) {
    if (pks.isEmpty) return;
    final cacheKey = _pendingKey(tableUid, indexUid);
    final current = _pendingDeleteCache[cacheKey];
    if (current == null || current.isEmpty) return;
    for (final pk in pks) {
      current.remove(pk);
    }
  }

  // =====================================================================
  // vectorSearch -- Public Search API
  // =====================================================================

  /// Perform approximate nearest neighbor search on a vector field.
  ///
  /// Returns the top-[topK] most similar records, sorted by similarity.
  /// When [minScore] is set, drops hits whose normalized score is below
  /// the floor (same semantics as `matchVector`).
  ///
  /// Visibility of unflushed pending writes follows [consistency]
  /// (default [DataStoreConfig.defaultVectorReadConsistency]). Uncommitted
  /// transaction writes are merged under `auto` / `strong`. When no pending/txn
  /// overlay is used, takes the zero-overhead NGH hot path.
  @override
  Future<List<VectorSearchResult>> vectorSearch({
    required TableContext table,
    required String fieldName,
    required VectorData queryVector,
    int topK = 10,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
    bool readFromFileOnly = false,
  }) {
    if (topK <= 0) {
      return Future<List<VectorSearchResult>>.value(const []);
    }
    final desc = _resolveVectorDescriptor(table, fieldName);
    if (desc == null) {
      return Future<List<VectorSearchResult>>.value(const []);
    }
    final indexUid = desc.indexUid;
    final tableUid = table.tableUid;

    final effectiveConsistency =
        consistency ?? _dataStore.config.defaultVectorReadConsistency;

    // Eventual consistency or explicit file-only read bypasses all pending
    // overlay / transaction layers and takes the zero-overhead hot path.
    if (readFromFileOnly || effectiveConsistency == ReadConsistency.eventual) {
      return _vectorSearchDiskOnly(
        table: table,
        fieldName: fieldName,
        indexUid: indexUid,
        queryVector: queryVector,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
      );
    }

    final trees = _dataStore.writeBufferManager.bufferTrees;
    bool usePending = trees.hasPendingWritesForUid(tableUid);
    final String? txId = TransactionContext.getCurrentTransactionId();
    final bool useTxn = txId != null &&
        !TransactionContext.isApplyingCommit() &&
        trees.hasTxnWritesForUid(txId, tableUid);

    if (usePending && effectiveConsistency == ReadConsistency.auto) {
      usePending = _shouldUsePendingOverlayForAuto(
        table: table,
        desc: desc,
        trees: trees,
      );
    }

    // Zero-overhead fast path when no pending overlay / uncommitted txn is used.
    if (!usePending && !useTxn) {
      return _vectorSearchDiskOnly(
        table: table,
        fieldName: fieldName,
        indexUid: indexUid,
        queryVector: queryVector,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
      );
    }

    return _vectorSearchWithOverlay(
      table: table,
      fieldName: fieldName,
      desc: desc,
      queryVector: queryVector,
      topK: topK,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      minScore: minScore,
      trees: trees,
      hasPending: usePending,
      txId: useTxn ? txId : null,
      // Strong joins in-flight sync for full dirty visibility; auto searches
      // the current hydrated tree without stalling on a peer sync.
      joinInFlightOverlaySync: effectiveConsistency == ReadConsistency.strong,
    );
  }

  /// Pure synchronous O(1) gate for [ReadConsistency.auto].
  ///
  /// Balances two independent dimensions:
  /// 1. Pending volume cap (catches large single-shot bulk batches immediately).
  /// 2. Sliding-window write/build frequency & cumulative row rate (catches
  ///    sustained server-side write streams even when flushes keep pending
  ///    counts small), with fast quiet-period recovery once writes subside.
  bool _shouldUsePendingOverlayForAuto({
    required TableContext table,
    required _VectorFieldDescriptor desc,
    required BufferTreeStore trees,
  }) {
    final tableUid = table.tableUid;
    final indexUid = desc.indexUid;
    final indexKey = _pendingKey(tableUid, indexUid);
    final syncBusy = _overlaySyncInFlight.containsKey(indexKey);
    final existingOverlay = _pendingOverlays[indexKey];
    final bool overlayNeedsRebuild = existingOverlay != null &&
        (existingOverlay.pendingRebuildAfterSync ||
            existingOverlay.index.needsRebuild);

    // 1. Hydrated overlay is searchable without waiting. Even when another
    // query holds an in-flight sync, serve the current tree (may miss only the
    // still-applying dirty delta) instead of dropping all pending hits.
    if (existingOverlay != null &&
        existingOverlay.hydrated &&
        !overlayNeedsRebuild) {
      if (existingOverlay.dirtyPks.isEmpty || syncBusy) {
        return true;
      }
    }

    // 2. Cold / rebuild sync in flight: do not stall auto on that build.
    if (syncBusy) {
      return false;
    }

    final meta = _vectorCache.getMeta(table, indexUid);
    final int dims =
        meta != null && meta.dimensions > 0 ? meta.dimensions : desc.dimensions;

    // 3. Volume strategy: guard against large pending backlogs or big dirty
    // deltas (e.g. a single bulk insert of thousands of rows).
    final bool isColdOrRebuild = existingOverlay == null ||
        !existingOverlay.hydrated ||
        overlayNeedsRebuild;
    if (isColdOrRebuild) {
      final pendingCount = trees.pendingRecordCountForUid(tableUid);
      if (pendingCount > _autoMaxColdPendingForDims(dims)) {
        if (existingOverlay != null) {
          _removeOverlayState(existingOverlay);
        }
        return false;
      }
    } else {
      if (existingOverlay.dirtyPks.length > _autoMaxDirtySyncForDims(dims)) {
        _removeOverlayState(existingOverlay);
        return false;
      }
    }

    // 4. Frequency strategy: check O(1) sliding-window write/build activity.
    final tracker = _writeActivityByTable[tableUid];
    if (tracker != null) {
      final nowSec = _currentActivitySec();
      if (tracker.isSustainedWritePressure(
        nowSec: nowSec,
        quietRecoverySec: _autoQuietRecoverySec,
        maxBuilds: _autoMaxBuildsPerWindow,
        maxActiveSeconds: _autoMaxActiveWriteSeconds,
        maxWriteOps: _autoMaxWriteOpsPerWindow,
        maxWriteRows: _autoMaxWriteRowsForDims(dims),
      )) {
        if (existingOverlay != null) {
          _removeOverlayState(existingOverlay);
        }
        return false;
      }
    }

    return true;
  }

  /// Original disk/resident-NGH-only search path (zero overlay overhead).
  Future<List<VectorSearchResult>> _vectorSearchDiskOnly({
    required TableContext table,
    required String fieldName,
    required IndexUid indexUid,
    required VectorData queryVector,
    required int topK,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
  }) {
    final indexKey = _pendingKey(table.tableUid, indexUid);
    final meta = _vectorCache.getMeta(table, indexUid);
    if (meta == null) {
      if (_knownMissingMetaKeys.contains(indexKey)) {
        return Future<List<VectorSearchResult>>.value(const []);
      }
      return _vectorSearchCold(
        table: table,
        fieldName: fieldName,
        indexUid: indexUid,
        queryVector: queryVector,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
      );
    }
    if (meta.isBuilding) {
      return _vectorSearchLegacy(
        table: table,
        indexUid: indexUid,
        queryVector: queryVector,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
      );
    }
    if (meta.totalVectors == 0) {
      return Future<List<VectorSearchResult>>.value(const []);
    }
    if (!_graphEngine.isNavGraphCached(table, indexUid, meta: meta)) {
      return _vectorSearchCold(
        table: table,
        fieldName: fieldName,
        indexUid: indexUid,
        queryVector: queryVector,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
      );
    }

    final queryF32 = _queryAsFloat32(queryVector, meta.dimensions);

    Set<String>? pending;
    if (!meta.hasPkLocator) {
      pending = _pendingDeleteCache[indexKey];
      if (pending == null) {
        pending = const <String>{};
        _pendingDeleteCache[indexKey] = pending;
      }
    }

    final hot = _graphEngine.searchHotSync(
      table: table,
      indexUid: indexUid,
      meta: meta,
      query: queryF32,
      topK: topK,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      queryAlreadyNormalized: false,
      pendingDeletePks: pending,
    );
    if (hot != null) {
      return Future<List<VectorSearchResult>>.value(
        _mapNghHits(hot, minScore: minScore),
      );
    }

    return _vectorSearchCold(
      table: table,
      fieldName: fieldName,
      indexUid: indexUid,
      queryVector: queryVector,
      topK: topK,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      minScore: minScore,
    );
  }

  /// Combined search over Disk NGH + Pending Growing ANN + optional Txn layer.
  ///
  /// Stays completely synchronous (zero `await`) whenever the pending delta,
  /// txn delta, and disk cache are all hot within [_syncOverlayWorkLimit].
  Future<List<VectorSearchResult>> _vectorSearchWithOverlay({
    required TableContext table,
    required String fieldName,
    required _VectorFieldDescriptor desc,
    required VectorData queryVector,
    required int topK,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    required BufferTreeStore trees,
    required bool hasPending,
    required String? txId,
    bool joinInFlightOverlaySync = true,
  }) {
    final tableUid = table.tableUid;
    final indexUid = desc.indexUid;
    final indexKey = _pendingKey(tableUid, indexUid);
    final bool useTxn = txId != null;

    bool excludePk(String pk) {
      if (useTxn && trees.getTxnRecord(txId, tableUid, pk) != null) {
        return true;
      }
      if (hasPending && trees.getPendingRecord(tableUid, pk) != null) {
        return true;
      }
      return false;
    }

    final meta = _vectorCache.getMeta(table, indexUid);
    final bool diskKnownEmpty =
        meta == null && _knownMissingMetaKeys.contains(indexKey);
    final bool diskSyncReady = diskKnownEmpty ||
        (meta != null &&
            !meta.isBuilding &&
            (meta.totalVectors == 0 ||
                _graphEngine.isNavGraphCached(table, indexUid, meta: meta)));

    final existingOverlay = hasPending ? _pendingOverlays[indexKey] : null;
    final bool overlayNeedsRebuild = existingOverlay != null &&
        (existingOverlay.pendingRebuildAfterSync ||
            existingOverlay.index.needsRebuild);
    final bool overlaySyncReady = !hasPending ||
        (!_overlaySyncInFlight.containsKey(indexKey) &&
            (existingOverlay != null && !overlayNeedsRebuild
                ? (existingOverlay.hydrated &&
                    existingOverlay.dirtyPks.length <= _syncOverlayWorkLimit)
                : (trees.pendingRecordCountForUid(tableUid) <=
                    _syncOverlayWorkLimit)));

    final bool txnSyncReady = !useTxn ||
        trees.txnRecordCountForUid(txId, tableUid) <= _syncOverlayWorkLimit;

    if (diskSyncReady && overlaySyncReady && txnSyncReady) {
      final int dims = meta != null && meta.dimensions > 0
          ? meta.dimensions
          : desc.dimensions;
      final VectorDistanceMetric metric = meta?.distanceMetric ?? desc.metric;
      final queryF32 = _queryAsFloat32(queryVector, dims);

      // 1) Disk NGH hot sync (skip when disk is known empty).
      List<VectorSearchResult> diskResults = const <VectorSearchResult>[];
      if (meta != null && meta.totalVectors > 0) {
        Set<String>? pendingDel;
        if (!meta.hasPkLocator) {
          pendingDel = _pendingDeleteCache[indexKey];
          if (pendingDel == null) {
            pendingDel = const <String>{};
            _pendingDeleteCache[indexKey] = pendingDel;
          }
        }
        final hot = _graphEngine.searchHotSync(
          table: table,
          indexUid: indexUid,
          meta: meta,
          query: queryF32,
          topK: topK,
          searchDepth: searchDepth,
          distanceThreshold: distanceThreshold,
          queryAlreadyNormalized: false,
          pendingDeletePks: pendingDel,
          excludePk: excludePk,
        );
        if (hot == null) {
          // Leaf cache miss -> fall back to async path.
          return _vectorSearchWithOverlayAsync(
            table: table,
            fieldName: fieldName,
            desc: desc,
            queryVector: queryVector,
            topK: topK,
            searchDepth: searchDepth,
            distanceThreshold: distanceThreshold,
            minScore: minScore,
            trees: trees,
            hasPending: hasPending,
            txId: txId,
            excludePk: excludePk,
          );
        }
        diskResults = _mapNghHits(hot, minScore: minScore);
      }

      // 2) Transaction uncommitted layer (highest precedence).
      Set<String>? txnShadowedPks;
      List<VectorSearchResult> txnResults = const <VectorSearchResult>[];
      if (useTxn) {
        final scanned = _scanTxnOverlaySync(
          trees: trees,
          txId: txId,
          tableUid: tableUid,
          fieldName: fieldName,
          dimensions: dims,
          metric: metric,
          queryF32: queryF32,
          topK: topK,
          distanceThreshold: distanceThreshold,
          minScore: minScore,
        );
        txnShadowedPks = scanned.shadowedPks;
        txnResults = scanned.results;
      }

      // 3) Pending Growing ANN overlay (middle precedence).
      List<VectorSearchResult> pendingResults = const <VectorSearchResult>[];
      if (hasPending) {
        final state = _getOrCreateOverlayState(
          tableUid: tableUid,
          indexUid: indexUid,
          fieldName: fieldName,
          dimensions: dims,
          metric: metric,
        );
        _syncOverlaySync(state, trees);
        _touchOverlay(state);
        pendingResults = state.index.searchSync(
          query: queryF32,
          topK: topK,
          searchDepth: searchDepth,
          distanceThreshold: distanceThreshold,
          minScore: minScore,
          excludedPks: txnShadowedPks,
        );
        _reconcileOverlayAfterSearch(state);
      }

      final mergedDiskPending = _mergeVectorSearchResults(
        diskResults,
        pendingResults,
        topK,
      );
      final finalResults = useTxn
          ? _mergeVectorSearchResults(
              mergedDiskPending,
              txnResults,
              topK,
            )
          : mergedDiskPending;
      return Future<List<VectorSearchResult>>.value(finalResults);
    }

    return _vectorSearchWithOverlayAsync(
      table: table,
      fieldName: fieldName,
      desc: desc,
      queryVector: queryVector,
      topK: topK,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      minScore: minScore,
      trees: trees,
      hasPending: hasPending,
      txId: txId,
      excludePk: excludePk,
      joinInFlightOverlaySync: joinInFlightOverlaySync,
    );
  }

  Future<List<VectorSearchResult>> _vectorSearchWithOverlayAsync({
    required TableContext table,
    required String fieldName,
    required _VectorFieldDescriptor desc,
    required VectorData queryVector,
    required int topK,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    required BufferTreeStore trees,
    required bool hasPending,
    required String? txId,
    required bool Function(String pk) excludePk,
    bool joinInFlightOverlaySync = true,
  }) async {
    final tableUid = table.tableUid;
    final indexUid = desc.indexUid;
    final indexKey = _pendingKey(tableUid, indexUid);
    final bool useTxn = txId != null;

    var meta = _vectorCache.getMeta(table, indexUid);
    final int dims =
        meta != null && meta.dimensions > 0 ? meta.dimensions : desc.dimensions;
    final VectorDistanceMetric metric = meta?.distanceMetric ?? desc.metric;
    final queryF32 = _queryAsFloat32(queryVector, dims);

    // 1) Transaction uncommitted layer (highest precedence).
    Set<String>? txnShadowedPks;
    List<VectorSearchResult> txnResults = const <VectorSearchResult>[];
    if (useTxn && trees.hasTxnWritesForUid(txId, tableUid)) {
      final txnCount = trees.txnRecordCountForUid(txId, tableUid);
      final scanned = txnCount <= _syncOverlayWorkLimit
          ? _scanTxnOverlaySync(
              trees: trees,
              txId: txId,
              tableUid: tableUid,
              fieldName: fieldName,
              dimensions: dims,
              metric: metric,
              queryF32: queryF32,
              topK: topK,
              distanceThreshold: distanceThreshold,
              minScore: minScore,
            )
          : await _scanTxnOverlayAsync(
              trees: trees,
              txId: txId,
              tableUid: tableUid,
              fieldName: fieldName,
              dimensions: dims,
              metric: metric,
              queryF32: queryF32,
              topK: topK,
              distanceThreshold: distanceThreshold,
              minScore: minScore,
            );
      txnShadowedPks = scanned.shadowedPks;
      txnResults = scanned.results;
    }

    // 2) Pending Growing ANN overlay BEFORE disk lookup so a concurrent flush
    // eviction between awaits can never drop a record (worst case it appears in
    // both and deduplicate=true keeps the higher-precedence Pending hit).
    List<VectorSearchResult> pendingResults = const <VectorSearchResult>[];
    if (hasPending && trees.hasPendingWritesForUid(tableUid)) {
      var state = _getOrCreateOverlayState(
        tableUid: tableUid,
        indexUid: indexUid,
        fieldName: fieldName,
        dimensions: dims,
        metric: metric,
      );
      final syncBusy = _overlaySyncInFlight.containsKey(indexKey);
      if (state.hydrated &&
          !state.pendingRebuildAfterSync &&
          !state.index.needsRebuild &&
          state.dirtyPks.length <= _syncOverlayWorkLimit &&
          !syncBusy) {
        _syncOverlaySync(state, trees);
      } else if (!joinInFlightOverlaySync &&
          syncBusy &&
          state.hydrated &&
          !state.pendingRebuildAfterSync &&
          !state.index.needsRebuild) {
        // Auto: search the current hydrated tree without joining peer sync.
      } else {
        await _syncOverlayAsync(state, trees);
        // Peer eviction may have cleared this state after the await; recreate
        // once so strong (and any join path) does not search a detached empty
        // index.
        if (!identical(_pendingOverlays[indexKey], state)) {
          state = _getOrCreateOverlayState(
            tableUid: tableUid,
            indexUid: indexUid,
            fieldName: fieldName,
            dimensions: dims,
            metric: metric,
          );
          await _syncOverlayAsync(state, trees);
        }
      }
      _touchOverlay(state);
      pendingResults = state.index.searchSync(
        query: queryF32,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
        excludedPks: txnShadowedPks,
      );
      _reconcileOverlayAfterSearch(state);
    }

    // 3) Disk NGH / legacy search (if disk index exists).
    meta = _vectorCache.getMeta(table, indexUid);
    List<VectorSearchResult> diskResults;
    if (meta == null && _knownMissingMetaKeys.contains(indexKey)) {
      diskResults = const <VectorSearchResult>[];
    } else {
      diskResults = await _vectorSearchCold(
        table: table,
        fieldName: fieldName,
        indexUid: indexUid,
        queryVector: queryVector,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
        excludePk: excludePk,
      );
    }

    final mergedDiskPending = _mergeVectorSearchResults(
      diskResults,
      pendingResults,
      topK,
    );
    return useTxn
        ? _mergeVectorSearchResults(
            mergedDiskPending,
            txnResults,
            topK,
          )
        : mergedDiskPending;
  }

  _PendingOverlayState _getOrCreateOverlayState({
    required TableUid tableUid,
    required IndexUid indexUid,
    required String fieldName,
    required int dimensions,
    required VectorDistanceMetric metric,
  }) {
    final key = _pendingKey(tableUid, indexUid);
    final existing = _pendingOverlays[key];
    if (existing != null &&
        existing.index.dimensions == dimensions &&
        existing.index.metric == metric &&
        existing.fieldName == fieldName) {
      return existing;
    }
    if (existing != null) {
      _removeOverlayState(existing);
    }
    final state = _PendingOverlayState(
      key: key,
      tableUid: tableUid,
      indexUid: indexUid,
      fieldName: fieldName,
      index: NghPendingOverlayIndex(
        dimensions: dimensions,
        metric: metric,
      ),
    );
    _pendingOverlays[key] = state;
    _mruOverlay = state;
    _overlaysByTable
        .putIfAbsent(tableUid, () => <_PendingOverlayState>[])
        .add(state);
    _activePendingTables.add(tableUid);
    return state;
  }

  /// O(1) LRU promotion in [_pendingOverlays] (no-op when already MRU).
  void _touchOverlay(_PendingOverlayState state) {
    state.lastAccessMs = DateTime.now().millisecondsSinceEpoch;
    if (identical(_mruOverlay, state)) return;
    if (!identical(_pendingOverlays[state.key], state)) return;
    if (_pendingOverlays.length > 1) {
      _pendingOverlays.remove(state.key);
      _pendingOverlays[state.key] = state;
    }
    _mruOverlay = state;
  }

  void _removeOverlayState(_PendingOverlayState state) {
    state.generation++;
    state.hydrated = false;
    state.pendingRebuildAfterSync = false;
    state.dirtyPks.clear();
    state.index.clear();
    _pendingOverlays.remove(state.key);
    if (identical(_mruOverlay, state)) {
      _mruOverlay = null;
    }
    final list = _overlaysByTable[state.tableUid];
    if (list != null) {
      list.remove(state);
      if (list.isEmpty) {
        _overlaysByTable.remove(state.tableUid);
        _activePendingTables.remove(state.tableUid);
      }
    }
  }

  void _syncOverlaySync(_PendingOverlayState state, BufferTreeStore trees) {
    final dims = state.index.dimensions;
    final fieldName = state.fieldName;
    if (state.pendingRebuildAfterSync || state.index.needsRebuild) {
      state.index.clear();
      state.hydrated = false;
      state.pendingRebuildAfterSync = false;
      state.dirtyPks.clear();
    }
    if (!state.hydrated) {
      _recordOverlayBuildActivity(state.tableUid);
      state.dirtyPks.clear();
      final pks = <String>[];
      final vecs = <Float32List>[];
      trees.forEachPendingRecordFastSync(state.tableUid, (pk, entry) {
        if (entry.operation == BufferOperationType.delete) {
          state.index.removePk(pk);
          return true;
        }
        final rawVec = entry.data[fieldName];
        if (rawVec == null) {
          state.index.removePk(pk);
          return true;
        }
        final f32 = _extractRawVectorAsFloat32(rawVec, dims);
        if (f32 == null) {
          state.index.removePk(pk);
          return true;
        }
        pks.add(pk);
        vecs.add(f32);
        return true;
      });
      if (pks.isNotEmpty) {
        state.index.upsertBatch(pks, vecs);
      }
      state.hydrated = true;
      return;
    }
    if (state.dirtyPks.isEmpty) return;
    _recordOverlayBuildActivity(state.tableUid);
    final dirty = state.dirtyPks.toList(growable: false);
    state.dirtyPks.clear();
    final pks = <String>[];
    final vecs = <Float32List>[];
    for (int i = 0; i < dirty.length; i++) {
      final pk = dirty[i];
      final entry = trees.getPendingRecord(state.tableUid, pk);
      if (entry == null || entry.operation == BufferOperationType.delete) {
        state.index.removePk(pk);
        continue;
      }
      final rawVec = entry.data[fieldName];
      if (rawVec == null) {
        state.index.removePk(pk);
        continue;
      }
      final f32 = _extractRawVectorAsFloat32(rawVec, dims);
      if (f32 == null) {
        state.index.removePk(pk);
        continue;
      }
      pks.add(pk);
      vecs.add(f32);
    }
    if (pks.isNotEmpty) {
      state.index.upsertBatch(pks, vecs);
    }
    state.index.compactIfNeeded(maxLeaves: 64);
    if (state.index.needsRebuild &&
        trees.pendingRecordCountForUid(state.tableUid) <=
            _syncOverlayWorkLimit) {
      // Rebuild small fragmented trees in-place synchronously (<1ms) so
      // memory mode or continuous small-batch churn never inflates nodeIds/pages.
      state.index.clear();
      state.hydrated = false;
      state.pendingRebuildAfterSync = false;
      _syncOverlaySync(state, trees);
    }
  }

  /// Release fragmented or overflow-flagged overlays right after a search
  /// finishes so the current query returns complete hits while preventing
  /// unbounded nodeId/page retention in memory mode or ReadView-blocked runs.
  @pragma('vm:prefer-inline')
  void _reconcileOverlayAfterSearch(_PendingOverlayState state) {
    if (!identical(_pendingOverlays[state.key], state)) return;
    if ((state.pendingRebuildAfterSync || state.index.needsRebuild) &&
        !_overlaySyncInFlight.containsKey(state.key)) {
      _removeOverlayState(state);
    }
  }

  Future<void> _syncOverlayAsync(
    _PendingOverlayState state,
    BufferTreeStore trees,
  ) async {
    final existing = _overlaySyncInFlight[state.key];
    if (existing != null) {
      await existing;
      // State may have been evicted after the in-flight future completed.
      if (!identical(_pendingOverlays[state.key], state)) return;
      if (state.hydrated &&
          state.dirtyPks.isEmpty &&
          !state.pendingRebuildAfterSync &&
          !state.index.needsRebuild) {
        return;
      }
    }

    // Allow at most 1 bounded retry when a concurrent write storm aborts an
    // in-flight sync via generation++, preventing stale hits without livelock.
    for (int attempt = 0; attempt < 2; attempt++) {
      if (!identical(_pendingOverlays[state.key], state)) return;
      final future = _doSyncOverlayAsync(state, trees);
      _overlaySyncInFlight[state.key] = future;
      try {
        await future;
      } finally {
        if (identical(_overlaySyncInFlight[state.key], future)) {
          _overlaySyncInFlight.remove(state.key);
        }
      }
      if (!state.pendingRebuildAfterSync) return;
    }
  }

  /// Synchronously re-verify a buffered chunk against live [BufferTreeStore]
  /// right before [NghPendingOverlayIndex.upsertBatch] (zero await gap),
  /// preventing ghost resurrection of records evicted during prior yields.
  void _commitVerifiedChunkToOverlay(
    _PendingOverlayState state,
    BufferTreeStore trees,
    List<String> chunkPks,
    List<Float32List> chunkVecs,
    List<BufferEntry> chunkEntries,
  ) {
    if (chunkPks.isEmpty) return;
    final tableUid = state.tableUid;
    final verifiedPks = <String>[];
    final verifiedVecs = <Float32List>[];
    for (int i = 0; i < chunkPks.length; i++) {
      final pk = chunkPks[i];
      final live = trees.getPendingRecord(tableUid, pk);
      if (live == null) {
        // Evicted while this chunk was yielding -> never resurrect.
        state.index.removePk(pk);
        continue;
      }
      if (!identical(live, chunkEntries[i])) {
        // Concurrently mutated -> defer to dirtyPks reconciliation.
        state.dirtyPks.add(pk);
        continue;
      }
      verifiedPks.add(pk);
      verifiedVecs.add(chunkVecs[i]);
    }
    if (verifiedPks.isNotEmpty) {
      state.index.upsertBatch(verifiedPks, verifiedVecs);
    }
  }

  Future<void> _doSyncOverlayAsync(
    _PendingOverlayState state,
    BufferTreeStore trees,
  ) async {
    if (state.pendingRebuildAfterSync || state.index.needsRebuild) {
      state.index.clear();
      state.hydrated = false;
      state.pendingRebuildAfterSync = false;
      state.dirtyPks.clear();
    }
    final gen = state.generation;
    final tableUid = state.tableUid;
    final dims = state.index.dimensions;
    final fieldName = state.fieldName;
    // Keep per-chunk synchronous upsertBatch within an 8ms UI frame budget
    // even for 100k+ batches of high-dimensional vectors.
    final int chunkSize = dims <= 128 ? 512 : (dims <= 512 ? 256 : 128);

    // Count at most one build event per sync invocation (avoid dirty-loop
    // inflation poisoning ReadConsistency.auto frequency gates).
    final bool recordBuild = !state.hydrated || state.dirtyPks.isNotEmpty;
    if (recordBuild) {
      _recordOverlayBuildActivity(tableUid);
    }

    if (!state.hydrated) {
      // Activated before snapshotting: any concurrent writes during async yields
      // land in [state.dirtyPks] and are reconciled right after hydration.
      final snapKeys = trees.snapshotPendingKeysForUid(tableUid);
      final yc = YieldController(
        'VectorIndexManager.hydratePendingOverlay',
        checkInterval: 128,
        budgetMs: 8,
      );
      final chunkPks = <String>[];
      final chunkVecs = <Float32List>[];
      final chunkEntries = <BufferEntry>[];
      for (int i = 0; i < snapKeys.length; i++) {
        final y = yc.maybeYield();
        if (y != null) await y;
        if (state.generation != gen) return;

        final pk = snapKeys[i];
        final entry = trees.getPendingRecord(tableUid, pk);
        if (entry == null || entry.operation == BufferOperationType.delete) {
          state.index.removePk(pk);
          continue;
        }
        final rawVec = entry.data[fieldName];
        if (rawVec == null) {
          state.index.removePk(pk);
          continue;
        }
        final f32 = _extractRawVectorAsFloat32(rawVec, dims);
        if (f32 == null) {
          state.index.removePk(pk);
          continue;
        }
        chunkPks.add(pk);
        chunkVecs.add(f32);
        chunkEntries.add(entry);
        if (chunkPks.length >= chunkSize) {
          _commitVerifiedChunkToOverlay(
            state,
            trees,
            chunkPks,
            chunkVecs,
            chunkEntries,
          );
          chunkPks.clear();
          chunkVecs.clear();
          chunkEntries.clear();
          final yAfter = yc.maybeYield();
          if (yAfter != null) await yAfter;
          if (state.generation != gen) return;
        }
      }
      if (chunkPks.isNotEmpty && state.generation == gen) {
        _commitVerifiedChunkToOverlay(
          state,
          trees,
          chunkPks,
          chunkVecs,
          chunkEntries,
        );
      }
      if (state.generation != gen) return;
      state.hydrated = true;
    }

    final yc = YieldController(
      'VectorIndexManager.syncPendingOverlayDelta',
      checkInterval: 128,
      budgetMs: 8,
    );
    final chunkPks = <String>[];
    final chunkVecs = <Float32List>[];
    final chunkEntries = <BufferEntry>[];
    while (state.dirtyPks.isNotEmpty && state.generation == gen) {
      final batch = state.dirtyPks.toList(growable: false);
      state.dirtyPks.clear();
      chunkPks.clear();
      chunkVecs.clear();
      chunkEntries.clear();
      for (int i = 0; i < batch.length; i++) {
        final y = yc.maybeYield();
        if (y != null) await y;
        if (state.generation != gen) return;
        final pk = batch[i];
        final entry = trees.getPendingRecord(tableUid, pk);
        if (entry == null || entry.operation == BufferOperationType.delete) {
          state.index.removePk(pk);
          continue;
        }
        final rawVec = entry.data[fieldName];
        if (rawVec == null) {
          state.index.removePk(pk);
          continue;
        }
        final f32 = _extractRawVectorAsFloat32(rawVec, dims);
        if (f32 == null) {
          state.index.removePk(pk);
          continue;
        }
        chunkPks.add(pk);
        chunkVecs.add(f32);
        chunkEntries.add(entry);
        if (chunkPks.length >= chunkSize) {
          _commitVerifiedChunkToOverlay(
            state,
            trees,
            chunkPks,
            chunkVecs,
            chunkEntries,
          );
          chunkPks.clear();
          chunkVecs.clear();
          chunkEntries.clear();
          final yAfter = yc.maybeYield();
          if (yAfter != null) await yAfter;
          if (state.generation != gen) return;
        }
      }
      if (chunkPks.isNotEmpty && state.generation == gen) {
        _commitVerifiedChunkToOverlay(
          state,
          trees,
          chunkPks,
          chunkVecs,
          chunkEntries,
        );
      }
    }
    if (state.generation == gen) {
      await state.index.compactIfNeededAsync(
        yieldController: yc,
        shouldAbort: () => state.generation != gen || _dataStore.isClosing,
      );
    }
  }

  ({Set<String> shadowedPks, List<VectorSearchResult> results})
      _scanTxnOverlaySync({
    required BufferTreeStore trees,
    required String txId,
    required TableUid tableUid,
    required String fieldName,
    required int dimensions,
    required VectorDistanceMetric metric,
    required Float32List queryF32,
    required int topK,
    double? distanceThreshold,
    double? minScore,
  }) {
    final shadowed = <String>{};
    final candidates = <VectorSearchResult>[];
    final qSqNorm = _computeFloat32SquaredNorm(queryF32, dimensions);

    trees.forEachTxnRecordFastSync(txId, tableUid, (pk, entry) {
      shadowed.add(pk);
      if (entry.operation == BufferOperationType.delete) return true;
      final hit = _scoreRawVectorCandidate(
        pk: pk,
        rawVec: entry.data[fieldName],
        queryF32: queryF32,
        querySqNorm: qSqNorm,
        dimensions: dimensions,
        metric: metric,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
      );
      if (hit != null) candidates.add(hit);
      return true;
    });

    return (
      shadowedPks: shadowed,
      results: _sortAndCapResults(candidates, topK),
    );
  }

  Future<({Set<String> shadowedPks, List<VectorSearchResult> results})>
      _scanTxnOverlayAsync({
    required BufferTreeStore trees,
    required String txId,
    required TableUid tableUid,
    required String fieldName,
    required int dimensions,
    required VectorDistanceMetric metric,
    required Float32List queryF32,
    required int topK,
    double? distanceThreshold,
    double? minScore,
  }) async {
    final snap = trees.snapshotTxnRecordsForUid(txId, tableUid);
    final shadowed = <String>{};
    final candidates = <VectorSearchResult>[];
    final qSqNorm = _computeFloat32SquaredNorm(queryF32, dimensions);
    final yc = YieldController(
      'VectorIndexManager.scanTxnOverlay',
      checkInterval: 128,
      budgetMs: 8,
    );

    for (int i = 0; i < snap.length; i++) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final item = snap[i];
      shadowed.add(item.key);
      if (item.value.operation == BufferOperationType.delete) continue;
      final hit = _scoreRawVectorCandidate(
        pk: item.key,
        rawVec: item.value.data[fieldName],
        queryF32: queryF32,
        querySqNorm: qSqNorm,
        dimensions: dimensions,
        metric: metric,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
      );
      if (hit != null) candidates.add(hit);
    }

    return (
      shadowedPks: shadowed,
      results: _sortAndCapResults(candidates, topK),
    );
  }

  VectorSearchResult? _scoreRawVectorCandidate({
    required String pk,
    required dynamic rawVec,
    required Float32List queryF32,
    required double querySqNorm,
    required int dimensions,
    required VectorDistanceMetric metric,
    double? distanceThreshold,
    double? minScore,
  }) {
    if (rawVec == null || dimensions <= 0) return null;

    double dot = 0.0;
    double candSqNorm = 0.0;

    if (rawVec is VectorData) {
      final vals = rawVec.values;
      final n = min(dimensions, vals.length);
      var d = 0;
      final unroll = n - 3;
      double d0 = 0.0, d1 = 0.0, n0 = 0.0, n1 = 0.0;
      while (d < unroll) {
        final v0 = vals[d];
        final v1 = vals[d + 1];
        final v2 = vals[d + 2];
        final v3 = vals[d + 3];
        d0 += queryF32[d] * v0 + queryF32[d + 2] * v2;
        d1 += queryF32[d + 1] * v1 + queryF32[d + 3] * v3;
        n0 += v0 * v0 + v2 * v2;
        n1 += v1 * v1 + v3 * v3;
        d += 4;
      }
      while (d < n) {
        final v = vals[d];
        d0 += queryF32[d] * v;
        n0 += v * v;
        d++;
      }
      dot = d0 + d1;
      candSqNorm = n0 + n1;
    } else if (rawVec is Float32List) {
      final n = min(dimensions, rawVec.length);
      for (int d = 0; d < n; d++) {
        final v = rawVec[d];
        dot += queryF32[d] * v;
        candSqNorm += v * v;
      }
    } else if (rawVec is List) {
      final n = min(dimensions, rawVec.length);
      for (int d = 0; d < n; d++) {
        final e = rawVec[d];
        if (e is num) {
          final v = e.toDouble();
          dot += queryF32[d] * v;
          candSqNorm += v * v;
        }
      }
    } else {
      return null;
    }

    final scored = VectorScoreCalibrator.evaluate(
      metric: metric,
      innerProduct: dot,
      querySquaredNorm: querySqNorm,
      candidateSquaredNorm: candSqNorm,
    );

    if (distanceThreshold != null && scored.distance > distanceThreshold) {
      return null;
    }
    if (minScore != null && scored.score < minScore) {
      return null;
    }
    return VectorSearchResult(
      primaryKey: pk,
      distance: scored.distance,
      score: scored.score,
      rawScore: scored.rawScore,
    );
  }

  static double _computeFloat32SquaredNorm(Float32List vec, int dimensions) {
    final n = min(dimensions, vec.length);
    var sq = 0.0;
    for (int d = 0; d < n; d++) {
      final v = vec[d];
      sq += v * v;
    }
    return sq;
  }

  static int _compareVectorResults(VectorSearchResult a, VectorSearchResult b) {
    final d = a.distance.compareTo(b.distance);
    if (d != 0) return d;
    final s = b.score.compareTo(a.score);
    if (s != 0) return s;
    return a.primaryKey.compareTo(b.primaryKey);
  }

  static List<VectorSearchResult> _sortAndCapResults(
    List<VectorSearchResult> list,
    int topK,
  ) {
    if (list.isEmpty) return const <VectorSearchResult>[];
    if (list.length > 1) {
      list.sort(_compareVectorResults);
    }
    if (list.length > topK) {
      return list.sublist(0, topK);
    }
    return list;
  }

  static List<VectorSearchResult> _mergeVectorSearchResults(
    List<VectorSearchResult> a,
    List<VectorSearchResult> b,
    int topK,
  ) {
    if (a.isEmpty) {
      return b.length <= topK ? b : b.sublist(0, topK);
    }
    if (b.isEmpty) {
      return a.length <= topK ? a : a.sublist(0, topK);
    }
    // Higher-precedence channel [b] overrides any overlapping PK from [a]
    // as defense-in-depth on both sync and async paths.
    final bPks = <String>{
      for (int j = 0; j < b.length; j++) b[j].primaryKey,
    };
    final out = <VectorSearchResult>[];
    var i = 0;
    var j = 0;
    final aLen = a.length;
    final bLen = b.length;
    while (out.length < topK && (i < aLen || j < bLen)) {
      while (i < aLen && bPks.contains(a[i].primaryKey)) {
        i++;
      }
      if (j >= bLen) {
        if (i < aLen) out.add(a[i++]);
      } else if (i >= aLen) {
        out.add(b[j++]);
      } else if (_compareVectorResults(a[i], b[j]) <= 0) {
        out.add(a[i++]);
      } else {
        out.add(b[j++]);
      }
    }
    return out;
  }

  static List<VectorSearchResult> _mapNghHits(
    List<NghSearchResult> hits, {
    double? minScore,
  }) {
    if (hits.isEmpty) return const <VectorSearchResult>[];
    final entries = <VectorSearchResult>[];
    for (int i = 0; i < hits.length; i++) {
      final r = hits[i];
      final pk = r.primaryKey;
      if (pk == null || pk.isEmpty) continue;
      if (minScore != null && r.score < minScore) continue;
      entries.add(VectorSearchResult(
        primaryKey: pk,
        distance: r.distance,
        score: r.score,
        rawScore: r.rawScore,
      ));
    }
    return entries;
  }

  Float32List? _extractRawVectorAsFloat32(dynamic rawVec, int dimensions) {
    if (rawVec is VectorData) {
      return _toFloat32(rawVec.values, dimensions);
    }
    if (rawVec is Float32List) {
      return rawVec.length == dimensions
          ? rawVec
          : _toFloat32(rawVec, dimensions);
    }
    if (rawVec is List) {
      return _toFloat32(rawVec, dimensions);
    }
    if (rawVec is Uint8List) {
      try {
        return _toFloat32(VectorData.fromBytes(rawVec).values, dimensions);
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  Future<List<VectorSearchResult>> _vectorSearchCold({
    required TableContext table,
    required String fieldName,
    required IndexUid indexUid,
    required VectorData queryVector,
    required int topK,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    bool Function(String pk)? excludePk,
  }) async {
    var meta = _vectorCache.getMeta(table, indexUid);
    meta ??= await _loadMeta(table, indexUid);
    if (meta == null || meta.isBuilding) {
      return _vectorSearchLegacy(
        table: table,
        indexUid: indexUid,
        queryVector: queryVector,
        topK: topK,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
        excludePk: excludePk,
      );
    }
    if (meta.totalVectors == 0) {
      return const [];
    }
    if (!_graphEngine.isNavGraphCached(table, indexUid, meta: meta)) {
      await _graphEngine.prefetchNavGraph(table, indexUid, meta: meta);
    }

    final queryF32 = _queryAsFloat32(queryVector, meta.dimensions);

    final pending =
        meta.hasPkLocator ? null : await _loadPendingDeletes(table, indexUid);
    final results = await _graphEngine.search(
      table: table,
      indexUid: indexUid,
      meta: meta,
      query: queryF32,
      topK: topK,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      queryAlreadyNormalized: false,
      pendingDeletePks: pending,
      excludePk: excludePk,
    );
    return _mapNghHits(results, minScore: minScore);
  }

  Future<List<VectorSearchResult>> _vectorSearchLegacy({
    required TableContext table,
    required IndexUid indexUid,
    required VectorData queryVector,
    required int topK,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    bool Function(String pk)? excludePk,
  }) async {
    if (!await _legacyIo.hasOldIndex(table, indexUid)) {
      return const [];
    }
    final meta = await _legacyIo.readMeta(table, indexUid);
    if (meta == null || meta.totalVectors <= 0) {
      return const [];
    }
    final queryF32 = _queryAsFloat32(queryVector, meta.dimensions);
    final results = await _legacySearch.search(
      table: table,
      indexUid: indexUid,
      meta: meta,
      query: queryF32,
      topK: topK,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
    );
    if (results.isEmpty) return const [];
    final entries = <VectorSearchResult>[];
    for (final r in results) {
      final pk = r.primaryKey;
      if (pk == null || pk.isEmpty) continue;
      if (excludePk != null && excludePk(pk)) continue;
      if (minScore != null && r.score < minScore) continue;
      entries.add(VectorSearchResult(
        primaryKey: pk,
        distance: r.distance,
        score: r.score,
        rawScore: r.rawScore,
      ));
    }
    return entries;
  }

  /// Prewarm vector index meta, nav, and leaves into search-hot caches.
  ///
  /// **Open / explicit prewarm only**. Navigation always warms; leaf/cluster
  /// payload fill runs only when the corpus is within
  /// [prewarmPayloadWorthlessRatio] of the vector budget (unless [navOnly]).
  /// [leafLedger] charges are monotonic so eviction cannot reopen the budget.
  @override
  Future<int> prewarmVectorIndex(
    TableContext table,
    IndexUid indexUid, {
    int? maxBytes,
    bool navOnly = false,
    PrewarmBudgetLedger? leafLedger,
  }) async {
    try {
      if (_dataStore.shouldAbortPrewarmForTable(table.tableUid)) return 0;

      final meta = await _loadMeta(table, indexUid);
      if (_dataStore.shouldAbortPrewarmForTable(table.tableUid)) return 0;
      if (meta == null || meta.isBuilding) {
        if (!await _legacyIo.hasOldIndex(table, indexUid)) return 0;
        final oldMeta = await _legacyIo.readMeta(table, indexUid);
        if (oldMeta == null || oldMeta.totalVectors <= 0) return 0;
        await _legacySearch.prefetchNavGraph(table, indexUid);
        final leafBudget = _resolveVectorLeafCacheBudget();
        final skipPayload = navOnly ||
            isPrewarmPayloadWorthless(
              dataBytes: oldMeta.totalSizeBytes > 0
                  ? oldMeta.totalSizeBytes
                  : oldMeta.totalVectors * max(1, oldMeta.dimensions + 24),
              budgetBytes: leafBudget,
            );
        if (skipPayload) return 0;
        final ledger = leafLedger ??
            PrewarmBudgetLedger(
              capBytes:
                  maxBytes != null ? min(maxBytes, leafBudget) : leafBudget,
              initialCommittedBytes: _legacySearch.clusterCacheBytes,
            );
        if (ledger.isExhausted) return 0;
        return await _legacySearch.prewarmClusters(
          table: table,
          indexUid: indexUid,
          meta: oldMeta,
          ledger: ledger,
        );
      }
      if (meta.totalVectors <= 0) {
        return 0;
      }
      await _graphEngine.prefetchNavGraph(table, indexUid, meta: meta);

      final leafBudget = _resolveVectorLeafCacheBudget();
      final skipPayload = navOnly ||
          isPrewarmPayloadWorthless(
            dataBytes: meta.totalSizeBytes > 0
                ? meta.totalSizeBytes
                : meta.totalVectors * max(1, meta.dimensions + 24),
            budgetBytes: leafBudget,
          );
      if (skipPayload) {
        if (!_dataStore.shouldAbortPrewarmForTable(table.tableUid)) {
          await _graphEngine.warmSearchPath(
            table: table,
            indexUid: indexUid,
            meta: meta,
          );
        }
        return 0;
      }

      final ledger = leafLedger ??
          PrewarmBudgetLedger(
            capBytes: maxBytes != null ? min(maxBytes, leafBudget) : leafBudget,
            initialCommittedBytes: _graphEngine.btreeLeafCacheBytes,
          );
      if (ledger.isExhausted) return 0;

      final added = await _graphEngine.prewarmLeaves(
        table: table,
        indexUid: indexUid,
        meta: meta,
        ledger: ledger,
        shouldAbort: () =>
            _dataStore.shouldAbortPrewarmForTable(table.tableUid),
      );

      if (_dataStore.shouldAbortPrewarmForTable(table.tableUid)) return added;

      await _graphEngine.warmSearchPath(
        table: table,
        indexUid: indexUid,
        meta: meta,
      );

      return added;
    } catch (e) {
      Logger.warn(
        'Vector index prewarm failed for index "$indexUid" in table "${table.tableName}"',
        rawError: e,
      );
      return 0;
    }
  }

  /// Prewarm vector indexes for a given table context.
  Future<int> prewarmVectorIndexByContext(
    TableContext table, {
    String? fieldName,
    int? maxBytes,
    bool navOnly = false,
    PrewarmBudgetLedger? leafLedger,
  }) async {
    final schema = await _dataStore.tableMetaManager
        ?.getTableSchemaByName(TableName(table.tableName));
    if (schema == null) return 0;
    final vectorIndexes = _dataStore.tableMetaManager
        ?.getVectorIndexesFor(schema)
        .where((idx) => fieldName == null || idx.fields.contains(fieldName))
        .toList(growable: false);
    if (vectorIndexes == null || vectorIndexes.isEmpty) return 0;

    var totalLoaded = 0;
    for (final vIdx in vectorIndexes) {
      if (_dataStore.shouldAbortPrewarmForTable(table.tableUid)) break;
      if (leafLedger != null && leafLedger.isExhausted) break;
      totalLoaded += await prewarmVectorIndex(
        table,
        vIdx.indexUid,
        maxBytes: maxBytes,
        navOnly: navOnly,
        leafLedger: leafLedger,
      );
    }
    return totalLoaded;
  }

  NghIndexMeta _withPageSizes(NghIndexMeta meta) =>
      NghPageSizer.ensureIndexPageSizes(
        meta,
        _dataStore.configuredPageSize,
      );

  // =====================================================================
  // Meta Persistence
  // =====================================================================

  /// Public read of NGH index meta (coalesced disk load).
  @override
  Future<NghIndexMeta?> getNghIndexMeta(
          TableContext table, IndexUid indexUid) =>
      _loadMeta(table, indexUid);

  /// Collect live primary keys from NGPK structure+PK redo payloads.
  ///
  /// Used by page-redo Pass2 to preload table records in one batch before
  /// materializing many leaf pages (avoids per-slot B+Tree walks).
  @override
  List<String> collectLivePksFromPkStructureRedoPayloads(
    Iterable<Uint8List> pkRedoPayloads,
  ) {
    final out = <String>[];
    final seen = <String>{};
    for (final payload in pkRedoPayloads) {
      if (payload.isEmpty || !NghLeafPage.isPkStructureRedoPayload(payload)) {
        continue;
      }
      final decoded = NghLeafPage.tryDecodePkStructureRedoPayload(payload);
      if (decoded == null) continue;
      for (final s in decoded.slots) {
        if ((s.flags & NghLeafSlot.flagDeleted) != 0) continue;
        final pk = utf8.decode(s.pkBytes, allowMalformed: true);
        if (pk.isEmpty || !seen.add(pk)) continue;
        out.add(pk);
      }
    }
    return out;
  }

  /// Batch-load table records needed to materialize NGPK redo pages.
  ///
  /// Prefer this over per-slot [getRecordByPrimaryKey]: one tree walk batch
  /// with leaf grouping + page cache, instead of N cold root-to-leaf IO paths.
  ///
  @override
  Future<Map<String, Map<String, dynamic>>?> preloadRecordsForPkRedo({
    required TableContext table,
    required IndexUid indexUid,
    required List<String> primaryKeys,
  }) async {
    if (primaryKeys.isEmpty) {
      return const <String, Map<String, dynamic>>{};
    }
    final schema =
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return null;
    final fieldName = _vectorFieldNameForIndex(table, schema, indexUid);
    if (fieldName == null) return null;
    return _dataStore.tableDataManager.queryRecordsMapBatch(
      table,
      primaryKeys,
      decodeSchema: schema,
      neededFields: <String>{schema.primaryKey, fieldName},
    );
  }

  String? _vectorFieldNameForIndex(
    TableContext table,
    TableSchema schema,
    IndexUid indexUid,
  ) {
    final vectorIndexes =
        _dataStore.tableMetaManager?.getVectorIndexesFor(schema) ??
            const <IndexSchema>[];
    for (final idx in vectorIndexes) {
      final uid = _resolveVectorIndexUid(table, idx.fields.first);
      if (uid == indexUid) return idx.fields.first;
    }
    // Unambiguous single vector index: allow legacy uid/name mismatch.
    if (vectorIndexes.length == 1) return vectorIndexes.first.fields.first;
    return null;
  }

  /// Rebuild a leaf page image from an NGPK structure+PK redo payload.
  ///
  /// Loads live vectors from the table by primary key, re-quantizes to SQ8,
  /// and returns a full TPG2 page suitable for partition write. Returns null
  /// when the payload is not NGPK or meta/schema is missing.
  ///
  /// Pass [recordsByPk] from [preloadRecordsForPkRedo] when materializing many
  /// pages so table IO is shared across the whole Pass2 set.
  @override
  Future<Uint8List?> materializeLeafPkRedoPage({
    required TableContext table,
    required IndexUid indexUid,
    required Uint8List pkRedoPayload,
    Map<String, Map<String, dynamic>>? recordsByPk,
  }) async {
    final decoded = NghLeafPage.tryDecodePkStructureRedoPayload(pkRedoPayload);
    if (decoded == null) return null;

    final meta = await _loadMeta(table, indexUid);
    if (meta == null) return null;
    final schema =
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return null;

    final fieldName = _vectorFieldNameForIndex(table, schema, indexUid);
    if (fieldName == null) return null;

    final pkName = schema.primaryKey;
    final dims = decoded.dimensions;
    final slots = <NghLeafSlot>[];
    final emptyCodes = Uint8List(dims);

    // One batch for this page when caller did not preload.
    Map<String, Map<String, dynamic>> records =
        recordsByPk ?? const <String, Map<String, dynamic>>{};
    if (recordsByPk == null) {
      final livePks = <String>[];
      for (final s in decoded.slots) {
        if ((s.flags & NghLeafSlot.flagDeleted) != 0) continue;
        final pk = utf8.decode(s.pkBytes, allowMalformed: true);
        if (pk.isNotEmpty) livePks.add(pk);
      }
      if (livePks.isNotEmpty) {
        records = await preloadRecordsForPkRedo(
              table: table,
              indexUid: indexUid,
              primaryKeys: livePks,
            ) ??
            const <String, Map<String, dynamic>>{};
      }
    }

    for (final s in decoded.slots) {
      final pk = utf8.decode(s.pkBytes, allowMalformed: true);
      if ((s.flags & NghLeafSlot.flagDeleted) != 0) {
        slots.add(NghLeafSlot(
          nodeId: s.nodeId,
          flags: s.flags,
          primaryKeyBytes: Uint8List.fromList(s.pkBytes),
          sq8Codes: emptyCodes,
          offset: 0,
          scale: 1,
          squaredNorm: 0,
        ));
        continue;
      }

      final rec = records[pk];
      Float32List? f32;
      if (rec != null) {
        final prepared = _prepareInsertVectorsBatch(
          records: [rec],
          fieldName: fieldName,
          primaryKeyField: pkName,
          dimensions: dims,
        );
        if (prepared.vectors.isNotEmpty) {
          f32 = prepared.vectors.first;
        }
      }
      if (f32 == null) {
        Logger.warn(
          'NGH PK-redo missing table vector for pk="$pk" '
          '(table=${table.tableUid}, index=$indexUid); slot kept empty',
        );
        slots.add(NghLeafSlot(
          nodeId: s.nodeId,
          flags: s.flags,
          primaryKeyBytes: Uint8List.fromList(s.pkBytes),
          sq8Codes: emptyCodes,
          offset: 0,
          scale: 1,
          squaredNorm: 0,
        ));
        continue;
      }

      final sq8 = ScalarQuantizer.quantize(f32);
      slots.add(NghLeafSlot(
        nodeId: s.nodeId,
        flags: s.flags,
        primaryKeyBytes: Uint8List.fromList(s.pkBytes),
        sq8Codes: sq8.codes,
        offset: sq8.offset,
        scale: sq8.scale,
        squaredNorm: sq8.squaredNorm,
      ));
    }

    final page = NghLeafPage(
      centroidId: decoded.centroidId,
      nextLeafPage: decoded.nextLeafPage,
      dimensions: dims,
      slots: slots,
    );
    page.ensureLow48Ready();
    final pageSize = _partitionManager.pageSizeFor(
      NghDataCategory.leaf,
      meta,
    );
    final encrypt =
        _dataStore.config.encryptionConfig?.shouldEncryptVectorIndex ?? false;
    return _partitionManager.buildLeafPageBytes(
      page: page,
      pageSize: pageSize,
      encrypt: encrypt,
    );
  }

  /// Load meta from disk with coalesce: concurrent callers share a single I/O.
  Future<NghIndexMeta?> _loadMeta(TableContext table, IndexUid indexUid) {
    final loadKey = '${table.tableUid}/$indexUid';
    final existing = _metaLoadingFutures[loadKey];
    if (existing != null) return existing;

    final future = _doLoadMeta(table, indexUid).whenComplete(() {
      _metaLoadingFutures.remove(loadKey);
    });
    _metaLoadingFutures[loadKey] = future;
    return future;
  }

  Future<NghIndexMeta?> _doLoadMeta(
      TableContext table, IndexUid indexUid) async {
    final key = _pendingKey(table.tableUid, indexUid);
    try {
      final diskLoad = await _readNghMetaFromDisk(table, indexUid);
      if (diskLoad == null) {
        _knownMissingMetaKeys.add(key);
        return null;
      }

      _knownMissingMetaKeys.remove(key);
      final reconciled = _reconcileLoadedNghMeta(diskLoad, indexUid);
      // Recovery replay holds partition file locks / torn page0; a side-effect
      // persist here can nest page-redo writes into the same startup path.
      if (reconciled != diskLoad &&
          !_dataStore.parallelJournalManager.isInRecoveryMode) {
        _persistMeta(table, indexUid, reconciled);
      }
      _vectorCache.putMeta(table, indexUid, reconciled);
      return reconciled;
    } catch (e) {
      Logger.warn('Failed to load NGH meta for $indexUid', rawError: e);
      return null;
    }
  }

  Future<NghIndexMeta?> _readNghMetaFromDisk(
      TableContext table, IndexUid pathKey) async {
    return _dataStore.treeMetaPageService.readNghGlobalMeta(
      table,
      pathKey,
    );
  }

  /// Align in-memory meta with stable [pathKey].
  NghIndexMeta _reconcileLoadedNghMeta(NghIndexMeta meta, IndexUid pathKey) {
    var next = _withPageSizes(meta);
    if (pathKey.isNotEmpty && next.indexUid != pathKey) {
      next = next.copyWith(indexUid: pathKey);
    }
    return next;
  }

  Future<bool> _persistMeta(
    TableContext table,
    IndexUid indexUid,
    NghIndexMeta meta, {
    BatchContext? batchContext,
  }) async {
    try {
      await _dataStore.treeMetaPageService.persistNghGlobalMeta(
        table: table,
        indexUid: indexUid,
        meta: meta,
        batchContext: batchContext,
        flush: false,
      );
      _knownMissingMetaKeys.remove(_pendingKey(table.tableUid, indexUid));
      return true;
    } catch (e) {
      Logger.error('Failed to persist NGH meta', rawError: e);
      return false;
    }
  }

  Future<NghIndexMeta> _getOrCreateMeta(
    TableContext table,
    IndexUid indexUid,
    String fieldName,
    FieldSchema fieldSchema,
    IndexSchema idx,
  ) async {
    // Check cache
    var meta = _vectorCache.getMeta(table, indexUid);
    if (meta != null) {
      final sized = _withPageSizes(meta);
      if (!identical(sized, meta)) {
        _vectorCache.putMeta(table, indexUid, sized);
      }
      return sized;
    }

    // Try load from disk
    meta = await _loadMeta(table, indexUid);
    if (meta != null) {
      _vectorCache.putMeta(table, indexUid, meta);
      return meta;
    }

    // Create new (schema gate for dimensions is create-table / validate only).
    final dims = _dimensionsFromField(fieldSchema);
    final vc = idx.vectorConfig;

    meta = _withPageSizes(NghIndexMeta.createEmpty(
      indexUid: indexUid,
      tableUid: table.tableUid,
      dimensions: dims,
      distanceMetric: vc?.distanceMetric ?? VectorDistanceMetric.cosine,
    ));

    _vectorCache.putMeta(table, indexUid, meta);
    return meta;
  }

  // =====================================================================
  // Migration Lifecycle (beginIndexBuild / endIndexBuild)
  // =====================================================================

  /// Deletes all physical vector index files on disk and clears in-memory caches.
  @override
  Future<void> deletePhysicalIndexArtifacts(
    TableContext table,
    IndexUid indexUid,
  ) async {
    _vectorCache.clearForIndex(table.tableUid, indexUid);
    _legacySearch.clearCacheForIndex(table.tableUid, indexUid);
    await _legacyIo.deleteOldIndex(table, indexUid);
    await _partitionManager.deletePhysicalIndexArtifacts(table, indexUid);
  }

  /// Begins vector index build during migration (sets isBuilding = true).
  @override
  Future<void> beginIndexBuild(
    TableContext table,
    IndexSchema indexSchema,
  ) async {
    final indexUid = indexSchema.indexUid;
    if (indexUid.isEmpty) return;

    _vectorCache.clearForIndex(table.tableUid, indexUid);
    _graphEngine.clearCacheForIndex(table.tableUid, indexUid);
    await _partitionManager.deleteLiveNghRoot(table, indexUid);

    var dims = _legacyDefaultDimensions;
    if (indexSchema.fields.isNotEmpty) {
      final fieldName = indexSchema.fields.first;
      final fieldSchema = table.schema.fields
          .cast<FieldSchema?>()
          .firstWhere((f) => f?.name == fieldName, orElse: () => null);
      if (fieldSchema != null) {
        dims = _dimensionsFromField(fieldSchema);
      }
    }
    final metric =
        indexSchema.vectorConfig?.distanceMetric ?? VectorDistanceMetric.cosine;

    final initialMeta = _withPageSizes(NghIndexMeta.createEmpty(
      indexUid: indexUid,
      tableUid: table.tableUid,
      dimensions: dims,
      distanceMetric: metric,
      isBuilding: true,
    ));

    await _persistMeta(table, indexUid, initialMeta);
    _vectorCache.putMeta(table, indexUid, initialMeta);
  }

  /// Ends vector index build after migration finishes (sets isBuilding = false).
  @override
  Future<void> endIndexBuild(
    TableContext table,
    IndexUid indexUid,
  ) async {
    if (indexUid.isEmpty) return;
    var meta = _vectorCache.getMeta(table, indexUid);
    meta ??= await _loadMeta(table, indexUid);

    if (meta != null && meta.isBuilding) {
      final updated = meta.copyWith(isBuilding: false);
      if (await _persistMeta(table, indexUid, updated)) {
        _vectorCache.putMeta(table, indexUid, updated);
      }
    }
    await _legacyIo.deleteOldIndex(table, indexUid);
    _legacySearch.clearCacheForIndex(table.tableUid, indexUid);
  }

  /// Resume-safe: set isBuilding without wiping live NGH artifacts.
  ///
  /// If meta is missing (crash before begin finished), falls back to a full
  /// [beginIndexBuild]. Never use btree IndexMeta APIs for vector indexes.
  @override
  Future<void> ensureIndexBuilding(
    TableContext table,
    IndexSchema indexSchema,
  ) async {
    final indexUid = indexSchema.indexUid;
    if (indexUid.isEmpty) return;

    var meta = _vectorCache.getMeta(table, indexUid);
    meta ??= await _loadMeta(table, indexUid);
    if (meta == null) {
      await beginIndexBuild(table, indexSchema);
      return;
    }
    if (meta.isBuilding) return;

    final updated = meta.copyWith(isBuilding: true);
    if (await _persistMeta(table, indexUid, updated)) {
      _vectorCache.putMeta(table, indexUid, updated);
    }
  }

  /// Empty-table authority: clear artifacts and leave meta with isBuilding=false.
  @override
  Future<void> resetEmptyIndexMeta(
    TableContext table,
    IndexSchema indexSchema,
  ) async {
    final indexUid = indexSchema.indexUid;
    if (indexUid.isEmpty) return;

    await deletePhysicalIndexArtifacts(table, indexUid);

    var dims = _legacyDefaultDimensions;
    if (indexSchema.fields.isNotEmpty) {
      final fieldName = indexSchema.fields.first;
      final fieldSchema = table.schema.fields
          .cast<FieldSchema?>()
          .firstWhere((f) => f?.name == fieldName, orElse: () => null);
      if (fieldSchema != null) {
        dims = _dimensionsFromField(fieldSchema);
      }
    }
    final metric =
        indexSchema.vectorConfig?.distanceMetric ?? VectorDistanceMetric.cosine;

    final emptyMeta = _withPageSizes(NghIndexMeta.createEmpty(
      indexUid: indexUid,
      tableUid: table.tableUid,
      dimensions: dims,
      distanceMetric: metric,
      isBuilding: false,
    ));
    await _persistMeta(table, indexUid, emptyMeta);
    _vectorCache.putMeta(table, indexUid, emptyMeta);
  }

  // =====================================================================
  // Background Maintenance
  // =====================================================================

  /// Run background tombstone compaction for all vector indexes in a table.
  ///
  /// Repairs graph edges around deleted nodes and reclaims tombstone slots.
  /// Should be called periodically by the compaction manager, using
  /// [WorkloadType.maintenance] tokens. Also refreshes low-D null-floor stats.
  Future<void> compactTombstones(TableContext table,
      {int maxVisitedPages = 100}) async {
    final vectorIndexes =
        _dataStore.tableMetaManager?.getVectorIndexesFor(table.schema);
    if (vectorIndexes == null || vectorIndexes.isEmpty) return;

    final yc = YieldController(
      'VectorIndexManager.compactTombstones',
      checkInterval: 20,
      budgetMs: 40,
    );
    for (final idx in vectorIndexes) {
      final y9 = yc.maybeYield();
      if (y9 != null) await y9;
      final indexUid = idx.indexUid;
      var meta = _vectorCache.getMeta(table, indexUid);
      meta ??= await _loadMeta(table, indexUid);
      if (meta == null || meta.isBuilding) continue;

      // Skip compaction if deletion ratio is low (< 10%), but still try
      // null-floor estimation for eligible low-D indexes.
      final needsCompact =
          meta.totalVectors > 0 && meta.deletedCount / meta.totalVectors >= 0.1;
      if (needsCompact) {
        final result = await _graphEngine.compactTombstones(
          table: table,
          indexUid: indexUid,
          meta: meta,
          maxVisitedPages: maxVisitedPages,
        );

        if (result.dirtyLeafPages.isNotEmpty ||
            result.dirtyNavPages.isNotEmpty ||
            result.dirtyPkmapPages.isNotEmpty ||
            result.freeLeafPages.isNotEmpty) {
          final compactedMeta = result.meta;
          await _dataStore.parallelJournalManager.runWithPageRedoBatch(
            table: table,
            action: (ctx, {required bool ownedBatch}) async {
              final next = await _partitionManager.writeChanges(
                table: table,
                indexUid: indexUid,
                meta: compactedMeta,
                dirtyLeafPages: result.dirtyLeafPages,
                dirtyNavPages: result.dirtyNavPages,
                dirtyPkmapPages: result.dirtyPkmapPages,
                freeLeafPages: result.freeLeafPages,
                deletedDelta: -result.compactedCount,
                batchContext: ctx,
              );
              await _persistMeta(table, indexUid, next, batchContext: ctx);
              _vectorCache.putMeta(table, indexUid, next);
            },
          );
          meta = _vectorCache.getMeta(table, indexUid) ?? meta;
        }
      }

      await _maybeEstimateNullFloor(table, indexUid, meta, yc);
    }
  }

  /// O(1) cached meta peek for query calibration injection.
  NghIndexMeta? peekMetaForField(TableContext table, String fieldName) {
    final indexUid = _resolveVectorIndexUid(table, fieldName);
    if (indexUid == null) return null;
    return _vectorCache.getMeta(table, indexUid);
  }

  Future<void> _maybeEstimateNullFloor(
    TableContext table,
    IndexUid indexUid,
    NghIndexMeta meta,
    YieldController yc,
  ) async {
    if (!NghNullFloorEstimator.shouldEstimate(meta)) return;
    try {
      final samples = await _sampleLiveUnitVectors(table, indexUid, meta, yc);
      if (samples.length < 64) return;
      final rng = Random(
        NghNullFloorEstimator.seedFor(indexUid.value, meta.totalVectors),
      );
      final fit = NghNullFloorEstimator.fitMomentMatching(
        unitSamples: samples,
        dimensions: meta.dimensions,
        rng: rng,
      );
      if (fit == null) return;
      final next = meta.copyWith(
        nullFloorMu: fit.mu,
        nullFloorDEff: fit.dEff,
        nullFloorAtVectors: meta.totalVectors,
        nullFloorVersion: NghNullFloorEstimator.algorithmVersion,
      );
      await _persistMeta(table, indexUid, next);
      _vectorCache.putMeta(table, indexUid, next);
    } catch (e) {
      Logger.warn(
        'Null-floor estimate failed: table=${table.tableName}, index=$indexUid',
        rawError: e,
      );
    }
  }

  Future<List<Float32List>> _sampleLiveUnitVectors(
    TableContext table,
    IndexUid indexUid,
    NghIndexMeta meta,
    YieldController yc,
  ) async {
    final int target = NghNullFloorEstimator.sampleSize(meta.dimensions);
    final int dim = meta.dimensions;
    final out = <Float32List>[];
    final rng = Random(
      NghNullFloorEstimator.seedFor(indexUid.value, meta.totalVectors),
    );
    final int partCount = max(1, meta.leafPartitionCount);
    final int maxPage = max(NghIndexMeta.firstDataPageNo, meta.leafNextPageNo);
    final int maxAttempts = min(512, target * 2 + 16);

    for (int attempt = 0;
        attempt < maxAttempts && out.length < target;
        attempt++) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final part = rng.nextInt(partCount);
      final pageNo = NghIndexMeta.firstDataPageNo +
          rng.nextInt(max(1, maxPage - NghIndexMeta.firstDataPageNo + 1));
      final page = await _partitionManager.readLeafPage(
        table,
        indexUid,
        meta,
        part,
        pageNo,
      );
      if (page == null) continue;
      for (final slot in page.slots) {
        if (slot.isDeleted) continue;
        if (out.length >= target) break;
        final raw = ScalarQuantizer.reconstructSq8(
          slot.sq8Codes,
          slot.offset,
          slot.scale,
        );
        // Truncate / pad to declared dimensions.
        Float32List vec;
        if (raw.length == dim) {
          vec = raw;
        } else {
          vec = Float32List(dim);
          final n = min(dim, raw.length);
          for (int i = 0; i < n; i++) {
            vec[i] = raw[i];
          }
        }
        final unit = NghNullFloorEstimator.toUnit(vec);
        if (unit != null) out.add(unit);
      }
    }
    return out;
  }

  // =====================================================================
  // Cache Management
  // =====================================================================

  int _pendingOverlayCacheBytes() {
    if (_pendingOverlays.isEmpty) return 0;
    var total = 0;
    for (final state in _pendingOverlays.values) {
      total += state.index.estimatedBytes + state.dirtyPks.length * 64;
    }
    return total;
  }

  /// Evict derived pending overlays only (safe in [PersistenceMode.memory],
  /// since overlays are always rebuildable from [BufferTreeStore]).
  @override
  void evictPendingOverlaysUnderPressure({bool force = false}) {
    if (_pendingOverlays.isEmpty) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final toDrop = <_PendingOverlayState>[];
    for (final state in _pendingOverlays.values) {
      if (_overlaySyncInFlight.containsKey(state.key)) continue;
      if (force ||
          !state.hydrated ||
          state.index.needsRebuild ||
          nowMs - state.lastAccessMs >= _idleOverlayEvictMs) {
        toDrop.add(state);
      }
    }
    if (toDrop.isEmpty) {
      // _pendingOverlays is a LinkedHashMap in LRU order (oldest at head);
      // evict the first non-busy overlay in O(1) without scanning or sorting.
      for (final state in _pendingOverlays.values) {
        if (!_overlaySyncInFlight.containsKey(state.key)) {
          _removeOverlayState(state);
          return;
        }
      }
      return;
    }
    for (int i = 0; i < toDrop.length; i++) {
      _removeOverlayState(toDrop[i]);
    }
  }

  /// Total estimated cache size (bytes).
  @override
  int getCurrentCacheSize() {
    return _vectorCache.estimatedSizeBytes +
        _partitionManager.getCurrentPageCacheSize() +
        _graphEngine.btreeLeafCacheBytes +
        _graphEngine.navInternalCacheBytes +
        _graphEngine.navGraphCacheBytes +
        _legacySearch.clusterCacheBytes +
        _pendingOverlayCacheBytes();
  }

  /// Tiered eviction under memory pressure.
  ///
  /// Warning / headroom: reclaim leaf payload (+ pkmap) only — navigation
  /// stays under TreeCache capacity ceilings. CRITICAL / [force]: also trim
  /// nav I/O fill, Mid/leaf-nav working set, and idle derived pending overlays
  /// (rebuildable from BufferTreeStore on next query). Meta is never LRU-trimmed
  /// here (tiny, always needed).
  @override
  Future<void> evictCache({
    double ratio = 0.3,
    bool force = false,
    Future<bool> Function()? shouldContinue,
  }) async {
    if (ratio <= 0.0) return;

    Future<bool> stillNeed() async {
      if (force) return true;
      if (shouldContinue != null) return shouldContinue();
      final status = _dataStore.resourceManager?.status;
      return status != null && status != ResourceStatus.normal;
    }

    // T1 — leaf payload (largest reclaim; cold-read cost is per-leaf).
    await _partitionManager.evictLeafPageCache(ratio: ratio);
    await _graphEngine.evictHotSearchCaches(ratio: ratio);
    _legacySearch.evictClusterCache(ratio: ratio);
    if (!await stillNeed()) return;

    // T1.5 — derived pending overlays (rebuildable from BufferTreeStore):
    // drop idle / unhydrated / fragmented overlays first, then LRU-trim active
    // overlays if memory pressure remains above the safe ceiling.
    if (_pendingOverlays.isNotEmpty) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final toDropIdle = <_PendingOverlayState>[];
      for (final state in _pendingOverlays.values) {
        if (!_overlaySyncInFlight.containsKey(state.key) &&
            (nowMs - state.lastAccessMs >= _idleOverlayEvictMs ||
                !state.hydrated ||
                state.index.needsRebuild)) {
          toDropIdle.add(state);
        }
      }
      for (int i = 0; i < toDropIdle.length; i++) {
        _removeOverlayState(toDropIdle[i]);
      }
      if (!await stillNeed()) return;

      if (_pendingOverlays.isNotEmpty) {
        // _pendingOverlays is maintained in LinkedHashMap LRU order (oldest
        // first), so we evict from the head directly with zero sorting.
        final dropTarget = max(1, (_pendingOverlays.length * ratio).ceil());
        final toDropActive = <_PendingOverlayState>[];
        for (final state in _pendingOverlays.values) {
          if (_overlaySyncInFlight.containsKey(state.key)) continue;
          toDropActive.add(state);
          if (toDropActive.length >= dropTarget) break;
        }
        for (int i = 0; i < toDropActive.length; i++) {
          _removeOverlayState(toDropActive[i]);
          if (!await stillNeed()) return;
        }
      }
    }

    // T2 — pkmap burst (small; write/lookup, not ANN routing).
    await _partitionManager.evictPkmapPageCache(ratio: ratio);

    // T3 — navigation & idle derived pending overlays only under CRITICAL / force.
    final isCritical =
        force || _dataStore.resourceManager?.status == ResourceStatus.critical;
    if (!isCritical) return;
    if (_pendingOverlays.isNotEmpty) {
      final toDrop = <_PendingOverlayState>[];
      for (final state in _pendingOverlays.values) {
        if (!_overlaySyncInFlight.containsKey(state.key)) {
          toDrop.add(state);
        }
      }
      for (int i = 0; i < toDrop.length; i++) {
        _removeOverlayState(toDrop[i]);
      }
    }
    await _partitionManager.evictNavPageCache(ratio: ratio);
    await _graphEngine.evictNavWorkingSet(ratio: ratio);
  }

  /// Clear all caches for a table.
  @override
  void clearCacheForTable(TableUid tableUid) {
    final prefix = '${tableUid.value}/';
    _fieldDescriptorCache.removeWhere((k, _) => k.startsWith(prefix));
    _knownMissingMetaKeys.removeWhere((k) => k.startsWith(prefix));
    _pendingDeleteCache.removeWhere((k, _) => k.startsWith(prefix));
    _metaLoadingFutures.removeWhere((k, _) => k.startsWith(prefix));
    _writeActivityByTable.remove(tableUid);
    onPendingTableCleared(tableUid);
    _vectorCache.clearForTable(tableUid);
    _partitionManager.clearPageCacheForTable(tableUid);
    _graphEngine.clearCacheForTable(tableUid);
    _legacySearch.clearCacheForTable(tableUid);
  }

  /// Clear all caches for a specific index.
  @override
  void clearCacheForIndex(TableUid tableUid, IndexUid indexUid) {
    final key = _pendingKey(tableUid, indexUid);
    _knownMissingMetaKeys.remove(key);
    _pendingDeleteCache.remove(key);
    final existingOverlay = _pendingOverlays[key];
    if (existingOverlay != null) {
      _removeOverlayState(existingOverlay);
    }
    final metaPrefix = '${tableUid.value}/';
    _metaLoadingFutures.removeWhere(
      (k, _) =>
          k == key || (k.startsWith(metaPrefix) && k.contains(indexUid.value)),
    );
    _fieldDescriptorCache.removeWhere(
      (k, v) => k.startsWith(metaPrefix) && v?.indexUid == indexUid,
    );
    _vectorCache.clearForIndex(tableUid, indexUid);
    _partitionManager.clearFullyCachedForIndex(tableUid, indexUid);
    _partitionManager.clearPageCacheForIndex(tableUid, indexUid);
    _graphEngine.clearCacheForIndex(tableUid, indexUid);
    _legacySearch.clearCacheForIndex(tableUid, indexUid);
  }

  /// Clear all caches.
  @override
  Future<void> dispose() async {
    // Wait for all ongoing metadata loading
    if (_metaLoadingFutures.isNotEmpty) {
      try {
        await Future.wait(_metaLoadingFutures.values);
      } catch (_) {}
    }
    if (_overlaySyncInFlight.isNotEmpty) {
      try {
        await Future.wait(_overlaySyncInFlight.values);
      } catch (_) {}
    }
    await _partitionManager.dispose();
    _metaLoadingFutures.clear();
    _overlaySyncInFlight.clear();
    _fieldDescriptorCache.clear();
    _knownMissingMetaKeys.clear();
    _writeActivityByTable.clear();
    onAllPendingCleared();
    _vectorCache.clear();
    _partitionManager.clearPageCacheSync();
    _graphEngine.clearCache();
    _legacySearch.clearCache();
    _pendingDeleteCache.clear();
  }

  /// Re-encrypt NGH TPG2 pages for key migration (nav/pkmap/leaf).
  @override
  Future<void> rewriteEncryptedPages(
    TableContext table,
    IndexUid indexUid,
  ) async {
    final meta = _vectorCache.getMeta(table, indexUid) ??
        await _loadMeta(table, indexUid);
    if (meta == null) return;
    await _partitionManager.rewriteEncryptedPages(table, indexUid, meta);
  }

  // =====================================================================
  // Private Helpers
  // =====================================================================

  String _pendingKey(TableUid tableUid, IndexUid indexUid) =>
      '${tableUid.value}/${indexUid.value}';

  String _pendingPath(TableContext table, IndexUid indexUid) =>
      _dataStore.pathManager.getNghPendingDeletePathByContext(table, indexUid);

  Future<Set<String>> _loadPendingDeletes(
    TableContext table,
    IndexUid indexUid,
  ) async {
    final cacheKey = _pendingKey(table.tableUid, indexUid);
    final cached = _pendingDeleteCache[cacheKey];
    if (cached != null) return cached;
    final path = _pendingPath(table, indexUid);
    try {
      if (!await _dataStore.storage.existsFile(path)) {
        final empty = <String>{};
        _pendingDeleteCache[cacheKey] = empty;
        return empty;
      }
      final bytes = await _dataStore.storage.readAsBytes(path);
      final set = _decodePendingDeletes(bytes);
      _pendingDeleteCache[cacheKey] = set;
      return set;
    } catch (_) {
      final empty = <String>{};
      _pendingDeleteCache[cacheKey] = empty;
      return empty;
    }
  }

  Future<void> _persistPendingDeletes(
    TableContext table,
    IndexUid indexUid,
    Set<String> pks,
  ) async {
    final cacheKey = _pendingKey(table.tableUid, indexUid);
    _pendingDeleteCache[cacheKey] = pks;
    final path = _pendingPath(table, indexUid);
    if (pks.isEmpty) {
      try {
        if (await _dataStore.storage.existsFile(path)) {
          await _dataStore.storage.deleteFile(path);
        }
      } catch (_) {}
      return;
    }
    await _dataStore.storage.ensureDirectoryExists(p.dirname(path));
    await _dataStore.storage.writeAsBytes(path, _encodePendingDeletes(pks));
  }

  Future<void> _mergePendingDeletes(
    TableContext table,
    IndexUid indexUid,
    List<String> extra,
  ) async {
    if (extra.isEmpty) return;
    final current = await _loadPendingDeletes(table, indexUid);
    current.addAll(extra);
    await _persistPendingDeletes(table, indexUid, current);
  }

  Future<void> _removePendingDeletes(
    TableContext table,
    IndexUid indexUid,
    List<String> pks,
  ) async {
    if (pks.isEmpty) return;
    final current = await _loadPendingDeletes(table, indexUid);
    if (current.isEmpty) return;
    var changed = false;
    for (final pk in pks) {
      if (current.remove(pk)) changed = true;
    }
    if (changed) {
      await _persistPendingDeletes(table, indexUid, current);
    }
  }

  Uint8List _encodePendingDeletes(Set<String> pks) {
    final encoded = [for (final pk in pks) utf8.encode(pk)];
    var total = 4;
    for (final e in encoded) {
      total += 4 + e.length;
    }
    final out = Uint8List(total);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, encoded.length, Endian.little);
    var off = 4;
    for (final e in encoded) {
      bd.setUint32(off, e.length, Endian.little);
      off += 4;
      out.setRange(off, off + e.length, e);
      off += e.length;
    }
    return out;
  }

  Set<String> _decodePendingDeletes(Uint8List bytes) {
    if (bytes.length < 4) return <String>{};
    final bd = ByteData.sublistView(bytes);
    final n = bd.getUint32(0, Endian.little);
    var off = 4;
    final out = <String>{};
    for (int i = 0; i < n; i++) {
      if (off + 4 > bytes.length) break;
      final len = bd.getUint32(off, Endian.little);
      off += 4;
      if (len < 0 || off + len > bytes.length) break;
      out.add(utf8.decode(bytes.sublist(off, off + len)));
      off += len;
    }
    return out;
  }

  Future<NghIndexMeta> _runPkBackfill(
    TableContext table,
    IndexUid indexUid,
    NghIndexMeta meta, {
    BatchContext? batchContext,
  }) async {
    final pending = await _loadPendingDeletes(table, indexUid);
    final result = await _graphEngine.backfillPkLocator(
      table: table,
      indexUid: indexUid,
      meta: meta,
      pendingDeletePks: pending,
    );
    var next = result.meta;
    if (result.dirtyLeafPages.isNotEmpty ||
        result.dirtyPkmapPages.isNotEmpty ||
        result.dirtyNavBTreePages.isNotEmpty ||
        result.dirtyNavRootPage != null) {
      next = await _partitionManager.writeChanges(
        table: table,
        indexUid: indexUid,
        meta: next,
        dirtyLeafPages: result.dirtyLeafPages,
        dirtyPkmapPages: result.dirtyPkmapPages,
        dirtyNavBTreePages: result.dirtyNavBTreePages,
        dirtyNavRootPage: result.dirtyNavRootPage,
        vectorsDelta: -result.tombstonedCount,
        deletedDelta: result.tombstonedCount,
        batchContext: batchContext,
      );
    }
    if (next.hasPkLocator) {
      await _persistPendingDeletes(table, indexUid, <String>{});
    }
    return next;
  }

  Float32List _queryAsFloat32(VectorData queryVector, int dimensions) {
    final rawValues = queryVector.values;
    if (rawValues is Float32List && rawValues.length == dimensions) {
      return rawValues;
    }
    return _toFloat32(rawValues, dimensions);
  }

  /// Convert double list to Float32List, ensuring correct dimensions.
  Float32List _toFloat32(List<dynamic> values, int dimensions) {
    final f32 = Float32List(dimensions);
    final len = min(values.length, dimensions);
    for (int i = 0; i < len; i++) {
      final v = values[i];
      if (v is num) {
        f32[i] = v.toDouble();
      }
    }
    return f32;
  }
}

final class _VectorFieldDescriptor {
  final IndexUid indexUid;
  final int dimensions;
  final VectorDistanceMetric metric;

  const _VectorFieldDescriptor({
    required this.indexUid,
    required this.dimensions,
    required this.metric,
  });
}

final class _PendingOverlayState {
  final String key;
  final TableUid tableUid;
  final IndexUid indexUid;
  final String fieldName;
  final NghPendingOverlayIndex index;
  final Set<String> dirtyPks = <String>{};
  bool hydrated = false;
  bool pendingRebuildAfterSync = false;
  int generation = 0;
  int lastAccessMs = DateTime.now().millisecondsSinceEpoch;

  _PendingOverlayState({
    required this.key,
    required this.tableUid,
    required this.indexUid,
    required this.fieldName,
    required this.index,
  });
}

/// Zero-allocation O(1) fixed-size ring-buffer tracker for per-table vector
/// write & overlay-build activity over a ~65-second sliding window
/// (64 buckets × 1024ms).
final class _VectorWriteActivityTracker {
  static const int _bucketCount = 64;
  static const int _bucketMask = _bucketCount - 1;

  final Uint32List _writeOps = Uint32List(_bucketCount);
  final Uint32List _writeRows = Uint32List(_bucketCount);
  final Uint32List _builds = Uint32List(_bucketCount);

  int _lastSec = -1;
  int _lastWriteSec = -1;
  int _windowWriteOps = 0;
  int _windowWriteRows = 0;
  int _windowBuilds = 0;
  int _activeWriteSeconds = 0;

  void _resetAll(int nowSec) {
    _writeOps.fillRange(0, _bucketCount, 0);
    _writeRows.fillRange(0, _bucketCount, 0);
    _builds.fillRange(0, _bucketCount, 0);
    _windowWriteOps = 0;
    _windowWriteRows = 0;
    _windowBuilds = 0;
    _activeWriteSeconds = 0;
    _lastSec = nowSec;
  }

  void _advanceTo(int nowSec) {
    if (_lastSec < 0) {
      _lastSec = nowSec;
      return;
    }
    if (nowSec <= _lastSec) return;
    final delta = nowSec - _lastSec;
    if (delta >= _bucketCount) {
      _resetAll(nowSec);
      return;
    }
    for (int i = 1; i <= delta; i++) {
      final slot = (_lastSec + i) & _bucketMask;
      final ops = _writeOps[slot];
      if (ops != 0) {
        _windowWriteOps -= ops;
        _writeOps[slot] = 0;
        _activeWriteSeconds--;
      }
      final rows = _writeRows[slot];
      if (rows != 0) {
        _windowWriteRows -= rows;
        _writeRows[slot] = 0;
      }
      final builds = _builds[slot];
      if (builds != 0) {
        _windowBuilds -= builds;
        _builds[slot] = 0;
      }
    }
    _lastSec = nowSec;
  }

  void recordWrite(int nowSec, {required int rows}) {
    // Fast quiet-period reset: if the table had no writes for at least
    // quietRecoverySec before this new write, treat prior burst history as
    // settled so subsequent low-frequency writes regain immediate visibility
    // without waiting a full 65s window.
    if (_lastWriteSec >= 0 &&
        (nowSec - _lastWriteSec) >= VectorIndexManager._autoQuietRecoverySec) {
      _resetAll(nowSec);
    } else {
      _advanceTo(nowSec);
    }
    final slot = nowSec & _bucketMask;
    if (_writeOps[slot] == 0) {
      _activeWriteSeconds++;
    }
    _writeOps[slot] += 1;
    _windowWriteOps += 1;
    final safeRows = rows > 0 ? rows : 1;
    _writeRows[slot] += safeRows;
    _windowWriteRows += safeRows;
    _lastWriteSec = nowSec;
  }

  @pragma('vm:prefer-inline')
  void recordBuild(int nowSec) {
    _advanceTo(nowSec);
    final slot = nowSec & _bucketMask;
    _builds[slot] += 1;
    _windowBuilds += 1;
  }

  bool isSustainedWritePressure({
    required int nowSec,
    required int quietRecoverySec,
    required int maxBuilds,
    required int maxActiveSeconds,
    required int maxWriteOps,
    required int maxWriteRows,
  }) {
    _advanceTo(nowSec);
    if (_lastWriteSec >= 0 && (nowSec - _lastWriteSec) >= quietRecoverySec) {
      return false;
    }
    return _windowBuilds >= maxBuilds ||
        _activeWriteSeconds >= maxActiveSeconds ||
        _windowWriteOps >= maxWriteOps ||
        _windowWriteRows >= maxWriteRows;
  }
}

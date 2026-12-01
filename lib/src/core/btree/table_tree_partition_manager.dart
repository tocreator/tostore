import 'dart:math';
import 'dart:typed_data';

import '../../handler/encryption.dart';
import '../../handler/logger.dart';
import '../../handler/memcomparable.dart';
import '../../handler/platform_byte_data.dart';
import '../../model/db_exception.dart';
import '../../model/global_config.dart';
import '../../model/meta_info.dart';
import '../../model/parallel_journal_entry.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/stored_value.dart';
import '../../model/table_context.dart';
import '../../model/table_schema.dart';
import '../../model/value_ref.dart';
import '../codec/binary_schema_codec.dart';
import '../codec/meta_binary_codec.dart';
import '../compute/compute_batch_planner.dart';
import '../compute/compute_manager.dart';
import '../compute/cpu_work_chunk.dart';
import '../compute/table_record_encode_compute.dart';
import '../compute/yield_controller.dart';
import '../engine/data_store_impl.dart';
import '../storage/storage_adapter.dart';
import '../storage/store_page.dart';
import '../txn/page_redo_log_codec.dart';
import 'btree_partition_engine.dart';
import 'overflow_manager.dart';
import 'overflow_pack_session.dart';
import 'toast_planner.dart';
import 'tree_cache.dart';

/// New baseline implementation: paged global leaf-chain B+Tree per table.
///
/// - Cross-file global leaf chain: leaf next/prev uses (partitionNo,pageNo) and can cross files.
/// - Partition files are purely physical sharding by size threshold (NOT range split).
/// - Records are encoded by schema (values only) using [BinarySchemaCodec], then encrypted by [EncryptionManager].
///
/// NOTE: This is an initial implementation focused on correctness + batch-friendly IO.
final class TableTreePartitionManager {
  final DataStoreImpl _dataStore;
  StorageAdapter get _storage => _dataStore.storage;
  static const int _recordEncodeMinUsefulTaskItems = 256;

  String keyOfPtr(TreePagePtr p) => '${p.partitionNo}:${p.pageNo}';

  /// Fast synchronous inline decode for normal (non-overflow) records.
  ///
  /// Returns null when the spine contains field-level overflow refs (must go
  /// async) or when the leaf cell itself is a record-level overflow ref.
  Map<String, dynamic>? _tryDecodeStoredRecordSync(
    Uint8List storedValue,
    List<FieldStructure> fieldStruct,
  ) {
    final sv = StoredValue.decode(storedValue);
    if (sv.tag == StoredValue.tagOverflowRef) return null;
    final bytes = sv.inlineBytes;
    if (bytes.length >= 2 &&
        ((bytes[0] << 8) | bytes[1]) == fieldStruct.length) {
      final refs =
          BinarySchemaCodec.collectFieldOverflowRefs(bytes, fieldStruct);
      if (refs.isNotEmpty) return null;
      return BinarySchemaCodec.decodeRecord(bytes, fieldStruct);
    }
    return null;
  }

  /// Collect overflow partition file paths referenced by a leaf StoredValue.
  void _collectOverflowPathsFromStored({
    required TableContext table,
    required Uint8List storedValue,
    required List<FieldStructure> fieldStruct,
    required Set<String> into,
  }) {
    try {
      final sv = StoredValue.decode(storedValue);
      if (sv.tag == StoredValue.tagOverflowRef && sv.ref != null) {
        into.add(
          _dataStore.pathManager.getOverflowPartitionFilePathByContext(
            table,
            sv.ref!.overflowPartitionNo,
          ),
        );
        return;
      }
      for (final r in BinarySchemaCodec.collectFieldOverflowRefs(
        sv.inlineBytes,
        fieldStruct,
      )) {
        into.add(
          _dataStore.pathManager.getOverflowPartitionFilePathByContext(
            table,
            r.overflowPartitionNo,
          ),
        );
      }
    } catch (_) {}
  }

  Future<void> _deleteStoredOverflowTree({
    required TableContext table,
    required Uint8List storedValue,
    required List<FieldStructure> fieldStruct,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    BatchContext? batchContext,
  }) async {
    try {
      final sv = StoredValue.decode(storedValue);
      Uint8List? spine;
      if (sv.tag == StoredValue.tagOverflowRef && sv.ref != null) {
        spine = await _dataStore.overflowManager.getLargeValue(
          table: table,
          ref: sv.ref!,
          pageSize: _dataStore.configuredPageSize,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
        );
        await _dataStore.overflowManager.deleteLargeValue(
          table: table,
          ref: sv.ref!,
          pageSize: _dataStore.configuredPageSize,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          batchContext: batchContext,
        );
      } else {
        spine = sv.inlineBytes;
      }
      if (spine.isEmpty) return;
      final fieldRefs =
          BinarySchemaCodec.collectFieldOverflowRefs(spine, fieldStruct);
      for (final fr in fieldRefs) {
        try {
          await _dataStore.overflowManager.deleteLargeValue(
            table: table,
            ref: fr,
            pageSize: _dataStore.configuredPageSize,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
            batchContext: batchContext,
          );
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> _decodeStoredRecord({
    required TableContext table,
    required TableDataMeta meta,
    required Uint8List storedValue,
    required List<FieldStructure> fieldStruct,
    bool allowLegacyMigrationFallback = true,
    Uint8List? primaryKeyBytes,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    Set<String>? neededFields,
  }) async {
    // Projection with field-overflow still needs the async path.
    if (neededFields == null) {
      final syncDecoded = _tryDecodeStoredRecordSync(storedValue, fieldStruct);
      if (syncDecoded != null) return syncDecoded;
    }

    final tableUid = table.tableUid;
    final sv = StoredValue.decode(storedValue);
    Uint8List bytes;
    if (sv.tag == StoredValue.tagOverflowRef) {
      // v1 whole-row overflow: must load full blob (no field skip).
      // v2 spine overflow: load spine then resolve field refs selectively.
      bytes = await _dataStore.overflowManager.getLargeValue(
        table: table,
        ref: sv.ref!,
        pageSize: _dataStore.configuredPageSize,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
      );
    } else {
      bytes = sv.inlineBytes;
    }

    int? storedFieldCount;
    if (bytes.length >= 2) {
      storedFieldCount = (bytes[0] << 8) | bytes[1];
    }

    final migrationManager = _dataStore.migrationManager;
    final hasRuntimeMigration = migrationManager != null &&
        migrationManager.hasRuntimeMigrationForTable(table);

    Future<Uint8List?> resolveFieldOverflow(ValueRef ref) async {
      try {
        return await _dataStore.overflowManager.getLargeValue(
          table: table,
          ref: ref,
          pageSize: _dataStore.configuredPageSize,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
        );
      } catch (_) {
        return null;
      }
    }

    // Tier 1: Direct decoding if slot counts match
    if (storedFieldCount != null && storedFieldCount == fieldStruct.length) {
      final decoded = await BinarySchemaCodec.decodeRecordAsync(
        bytes,
        fieldStruct,
        neededFields: neededFields,
        resolveOverflow: resolveFieldOverflow,
      );
      if (decoded != null) {
        return decoded;
      }
    }

    // Tier 2: Match layout dynamically by slot count if they differ (independent of fallback flag)
    if (hasRuntimeMigration && storedFieldCount != null) {
      final resolved = await migrationManager.resolveFieldLayoutBySlotCount(
        table,
        storedFieldCount,
      );
      if (resolved != null) {
        final historicFieldStruct =
            await _dataStore.tableMetaManager?.getStorageFieldStructure(
          tableUid,
          layoutOverride: resolved.layout,
        );
        if (historicFieldStruct != null && historicFieldStruct.isNotEmpty) {
          final decoded = await BinarySchemaCodec.decodeRecordAsync(
            bytes,
            historicFieldStruct,
            neededFields: neededFields,
            resolveOverflow: resolveFieldOverflow,
          );
          if (decoded != null) {
            return migrationManager.normalizeRecordToLatestSync(
              table,
              decoded,
              fromVersion: resolved.schema?.schemaVersion ?? '',
            );
          }
        }
      }
    }

    // Tier 3: Legacy migration fallback pathway
    if (allowLegacyMigrationFallback && hasRuntimeMigration) {
      final legacyDecoded =
          migrationManager.decodeLegacyRecordForReadSync(table, bytes);
      if (legacyDecoded != null) {
        return legacyDecoded;
      }
    }

    // Tier 3.5: Payload encoded without deleted slots (fieldCount == active
    // slots) while current structure still includes deleted markers -- e.g.
    // promote shadow records after an evolve layout was incorrectly applied.
    // Synthetic names match TableMetaManager deleted-slot encode convention.
    // Must run BEFORE append-only prefix fallback so leading deleted slots
    // are never silently filled from a compacted payload.
    if (storedFieldCount != null && storedFieldCount < fieldStruct.length) {
      final activeStruct = <FieldStructure>[
        for (final f in fieldStruct)
          if (!f.deleted) f,
      ];
      if (activeStruct.length == storedFieldCount) {
        final activeDecoded = await BinarySchemaCodec.decodeRecordAsync(
          bytes,
          activeStruct,
          neededFields: neededFields,
          resolveOverflow: resolveFieldOverflow,
        );
        if (activeDecoded != null) {
          return activeDecoded;
        }
      }

      // Tier 4a: Append-only evolution (addField). New slots are always
      // appended by evolveFieldStorageLayout; shorter on-disk payloads map
      // onto the structure prefix. Refuse if the prefix contains deleted
      // markers (would shift values -- promote/compaction must use 3.5).
      final prefix = fieldStruct.sublist(0, storedFieldCount);
      var deletedInPrefix = false;
      for (final f in prefix) {
        if (f.deleted) {
          deletedInPrefix = true;
          break;
        }
      }
      if (!deletedInPrefix) {
        final prefixDecoded = await BinarySchemaCodec.decodeRecordAsync(
          bytes,
          prefix,
          neededFields: neededFields,
          resolveOverflow: resolveFieldOverflow,
        );
        if (prefixDecoded != null) {
          return prefixDecoded;
        }
      }
    }

    // Tier 4b: Exact-match fallback with the provided layout
    final fallbackDecoded = await BinarySchemaCodec.decodeRecordAsync(
      bytes,
      fieldStruct,
      neededFields: neededFields,
      resolveOverflow: resolveFieldOverflow,
    );
    if (fallbackDecoded != null) {
      return fallbackDecoded;
    }

    return null;
  }

  Future<List<FieldStructure>> _resolveStorageFieldStructure({
    required TableContext table,
    required TableSchema schema,
    List<FieldStructure>? override,
  }) async {
    final tableUid = table.tableUid;
    if (override != null) {
      return override;
    }

    final resolved =
        await _dataStore.tableMetaManager?.getStorageFieldStructure(
      tableUid,
      schema: schema,
    );
    if (resolved != null && resolved.isNotEmpty) {
      return resolved;
    }

    return schema.fields
        .map((f) => FieldStructure(name: f.name, typeIndex: f.type.index))
        .toList(growable: false);
  }

  // Instance-level page cache for read operations (cross-method calls)
  // Key format: [tableName, partitionNo, pageNo]
  // This cache significantly reduces IO reads for frequently accessed pages,
  // especially internal nodes which are shared across many queries.
  late final TreeCache<BTreeLeafPage> _leafPageCache;
  late final TreeCache<BTreeInternalPage> _internalPageCache;
  final Map<String, Uint8List?> _physicalMaxPkBytesCache = {};

  TableTreePartitionManager(this._dataStore) {
    // Initialize page caches using memory manager quota
    final resourceManager = _dataStore.resourceManager;
    final recordCacheSize =
        resourceManager?.getTableDataCacheSize() ?? (128 * 1024 * 1024);
    // Allocate 30% of table cache for B+Tree pages (15% for leaf, 15% for internal)
    final int pageCacheSize = (recordCacheSize * 0.30).toInt();
    final int leafCacheSize = (pageCacheSize * 0.50).toInt();
    final int internalCacheSize = pageCacheSize - leafCacheSize;

    _leafPageCache = TreeCache<BTreeLeafPage>(
      sizeCalculator: _estimateLeafPageSize,
      maxByteThreshold: leafCacheSize,
      minByteThreshold: 50 * 1024 * 1024, // 50MB minimum
      groupDepth: 1, // Group by tableUid
      debugLabel: 'TableLeafPageCache',
    );

    _internalPageCache = TreeCache<BTreeInternalPage>(
      sizeCalculator: _estimateInternalPageSize,
      maxByteThreshold: internalCacheSize,
      minByteThreshold: 50 * 1024 * 1024, // 50MB minimum
      groupDepth: 1, // Group by tableUid
      debugLabel: 'TableInternalPageCache',
    );
  }

  Future<List<Uint8List>> _encodeRecordPayloadsForWrite({
    required List<Map<String, dynamic>> records,
    required String primaryKeyField,
    required List<FieldStructure> fieldStruct,
  }) async {
    if (records.isEmpty) return const <Uint8List>[];

    final dispatchPlan = ComputeBatchPlanner.planTaskExecution(
      itemCount: records.length,
      minUsefulTaskItems: _recordEncodeMinUsefulTaskItems,
      estimateAverageItemBytes: () => _dataStore.tableDataManager
          .estimateAverageRecordBytesForBatch(records),
    );

    final actualTaskCount = dispatchPlan.actualTaskCount;
    final useIsolate = dispatchPlan.useIsolate;
    final tasks =
        <ComputeTask<TableRecordEncodeRequest, TableRecordEncodeResult>>[];

    for (final range
        in ComputeBatchPlanner.splitRange(records.length, actualTaskCount)) {
      tasks.add(
        ComputeTask(
          function: encodeTableRecordChunk,
          message: TableRecordEncodeRequest(
            primaryKeyField: primaryKeyField,
            fieldStructure: fieldStruct,
            records: records.sublist(range.start, range.end),
          ),
        ),
      );
    }

    final results =
        await ComputeManager.computeBatch(tasks, enableIsolate: useIsolate);
    final merged = <Uint8List>[];
    final mergeYield = YieldController(
      'TableTreePartitionManager._encodeRecordPayloadsForWrite',
    );

    for (final result in results) {
      for (final encoded in result.encodedRecords) {
        final y1 = mergeYield.maybeYield();
        if (y1 != null) await y1;
        merged.add(encoded);
      }
    }

    if (merged.length != records.length) {
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message:
              'Encoded record count mismatch: expected=${records.length}, actual=${merged.length}',
        ),
      ]);
    }
    return merged;
  }

  /// Estimate size in bytes for a BTreeLeafPage
  int _estimateLeafPageSize(BTreeLeafPage page) {
    int size = 64; // Object overhead
    size += page.highKey.length;
    for (final k in page.keys) {
      size += k.length;
    }
    for (final v in page.values) {
      size += v.length;
    }
    return size;
  }

  /// Estimate size in bytes for an BTreeInternalPage
  int _estimateInternalPageSize(BTreeInternalPage page) {
    int size = 64; // Object overhead
    for (final k in page.maxKeys) {
      size += k.length;
    }
    size += page.children.length * 8; // TreePagePtr = 8 bytes (2 ints)
    return size;
  }

  /// Get current page cache size in bytes (leaf + internal)
  int getCurrentPageCacheSize() {
    return _leafPageCache.estimatedTotalSizeBytes +
        _internalPageCache.estimatedTotalSizeBytes;
  }

  /// Evict a ratio of page cache entries under memory pressure
  Future<void> evictPageCache({double ratio = 0.3}) async {
    try {
      await _leafPageCache.cleanup(removeRatio: ratio);
      await _internalPageCache.cleanup(removeRatio: ratio);
    } catch (e) {
      Logger.warn('Evict page cache failed', rawError: e);
    }
  }

  /// Clear all page caches synchronously
  void clearPageCacheSync() {
    try {
      _leafPageCache.clear();
      _internalPageCache.clear();
      _physicalMaxPkBytesCache.clear();
    } catch (e) {
      Logger.warn('Clear page cache failed', rawError: e);
    }
  }

  /// Clear page cache for a specific table
  void clearPageCacheForTable(TableContext table) {
    try {
      _leafPageCache.remove([table.tableUid]);
      _internalPageCache.remove([table.tableUid]);
      _physicalMaxPkBytesCache.remove(table.tableUid);
    } catch (e) {
      Logger.warn('Clear page cache for table failed', rawError: e);
    }
  }

  /// Authoritative publish after writeChanges mutates a page.
  /// Force-overwrite so concurrent file reads cannot keep a stale page.
  void _publishLeafPage(String tableUid, TreePagePtr ptr, BTreeLeafPage leaf) {
    if (ptr.isNull) return;
    _leafPageCache.putPoint3(tableUid, ptr.partitionNo, ptr.pageNo, leaf);
    _physicalMaxPkBytesCache.remove(tableUid);
  }

  void _publishInternalPage(
      String tableUid, TreePagePtr ptr, BTreeInternalPage page) {
    if (ptr.isNull) return;
    _internalPageCache.putPoint3(tableUid, ptr.partitionNo, ptr.pageNo, page);
  }

  /// Drop both leaf/internal slots for a freed page pointer.
  void _evictCachedPage(String tableUid, TreePagePtr ptr) {
    if (ptr.isNull) return;
    _leafPageCache.removePoint3(tableUid, ptr.partitionNo, ptr.pageNo);
    _internalPageCache.removePoint3(tableUid, ptr.partitionNo, ptr.pageNo);
  }

  /// File-read populate: never overwrite a page published by writeChanges.
  void _offerLeafPageFromFile(
      String tableUid, TreePagePtr ptr, BTreeLeafPage leaf) {
    if (ptr.isNull || leaf.keys.isEmpty) return;
    _leafPageCache.putIfAbsentPoint3(
        tableUid, ptr.partitionNo, ptr.pageNo, leaf);
  }

  void _offerInternalPageFromFile(
      String tableUid, TreePagePtr ptr, BTreeInternalPage page) {
    if (ptr.isNull || page.children.isEmpty) return;
    _internalPageCache.putIfAbsentPoint3(
        tableUid, ptr.partitionNo, ptr.pageNo, page);
  }

  /// Prewarm boundary leaf pages (first/last) for a table B+Tree.
  ///
  /// Returns an approximate number of bytes loaded into the page cache.
  Future<int> prewarmBoundaryPages(
    TableContext table, {
    TableDataMeta? meta,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final tableUid = table.tableUid;
    final resolvedMeta = meta ??
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (resolvedMeta == null || resolvedMeta.btreeFirstLeaf.isNull) {
      return 0;
    }

    int loadedBytes = 0;
    final pageSize = _dataStore.configuredPageSize;
    final firstLeaf = resolvedMeta.btreeFirstLeaf;
    final lastLeaf = resolvedMeta.btreeLastLeaf;

    Future<void> prewarmLeaf(TreePagePtr ptr) async {
      if (ptr.isNull) return;
      final alreadyCached =
          _leafPageCache.containsPoint3(tableUid, ptr.partitionNo, ptr.pageNo);
      await _readLeafPage(
        table,
        resolvedMeta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
      );
      if (!alreadyCached) {
        loadedBytes += pageSize;
      }
    }

    await prewarmLeaf(firstLeaf);
    if (lastLeaf != firstLeaf) {
      await prewarmLeaf(lastLeaf);
    }

    return loadedBytes;
  }

  Future<TableDataMeta> _createInitialTableDataMeta(TableContext table) async {
    return TableDataMeta.createEmpty(
      tableUid: table.tableUid,
    );
  }

  /// Get partition file path using the dirIndex from [TableContext].
  String _partitionFilePath(
    TableContext table,
    TableDataMeta meta,
    int partitionNo, {
    int? partitionCountOverride,
  }) {
    final count = partitionCountOverride ?? meta.btreePartitionCount;
    if (partitionNo < 0 || partitionNo >= count) {
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message: 'Invalid partitionNo: $partitionNo (count=$count)',
        ),
      ]);
    }
    return _dataStore.pathManager
        .getPartitionFilePathByContext(table, partitionNo);
  }

  Future<BTreeLeafPage> _readLeafPage(
    TableContext table,
    TableDataMeta meta,
    TreePagePtr ptr, {
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    Map<String, BTreeLeafPage>? localCache,
    bool readFromFileOnly = false,
    int? partitionCountOverride,
  }) {
    if (ptr.isNull) {
      return Future<BTreeLeafPage>.value(BTreeLeafPage.empty());
    }
    String? localKey;
    if (localCache != null) {
      localKey = BTreePartitionOps.keyOfPtr(ptr);
      final local = localCache[localKey];
      if (local != null) return Future<BTreeLeafPage>.value(local);
    }
    if (!readFromFileOnly) {
      final cached =
          _leafPageCache.getPoint3(table.tableUid, ptr.partitionNo, ptr.pageNo);
      if (cached != null) {
        if (localCache != null) localCache[localKey!] = cached;
        return Future<BTreeLeafPage>.value(cached);
      }
    }
    return BTreePartitionOps.readLeafPage(
      dataStore: _dataStore,
      storage: _storage,
      partitionCount: partitionCountOverride ?? meta.btreePartitionCount,
      ptr: ptr,
      resolvePath: (pNo) => _partitionFilePath(
        table,
        meta,
        pNo,
        partitionCountOverride: partitionCountOverride,
      ),
      lookupInstanceCache: (p) =>
          _leafPageCache.getPoint3(table.tableUid, p.partitionNo, p.pageNo),
      offerFromFile: (p, leaf) =>
          _offerLeafPageFromFile(table.tableUid, p, leaf),
      errorContext: () => 'table=${table.tableName}',
      corruptResultType: ResultType.sysIoDataCorrupted,
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
      localCache: localCache,
      readFromFileOnly: readFromFileOnly,
    );
  }

  Future<BTreeInternalPage> _readInternalPage(
    TableContext table,
    TableDataMeta meta,
    TreePagePtr ptr, {
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    Map<String, BTreeInternalPage>? localCache,
    bool readFromFileOnly = false,
    int? partitionCountOverride,
  }) {
    if (ptr.isNull) {
      return Future<BTreeInternalPage>.value(BTreeInternalPage.empty());
    }
    String? localKey;
    if (localCache != null) {
      localKey = BTreePartitionOps.keyOfPtr(ptr);
      final local = localCache[localKey];
      if (local != null) return Future<BTreeInternalPage>.value(local);
    }
    if (!readFromFileOnly) {
      final cached = _internalPageCache.getPoint3(
          table.tableUid, ptr.partitionNo, ptr.pageNo);
      if (cached != null) {
        if (localCache != null) localCache[localKey!] = cached;
        return Future<BTreeInternalPage>.value(cached);
      }
    }
    return BTreePartitionOps.readInternalPage(
      dataStore: _dataStore,
      storage: _storage,
      partitionCount: partitionCountOverride ?? meta.btreePartitionCount,
      ptr: ptr,
      resolvePath: (pNo) => _partitionFilePath(
        table,
        meta,
        pNo,
        partitionCountOverride: partitionCountOverride,
      ),
      lookupInstanceCache: (p) =>
          _internalPageCache.getPoint3(table.tableUid, p.partitionNo, p.pageNo),
      offerFromFile: (p, page) =>
          _offerInternalPageFromFile(table.tableUid, p, page),
      errorContext: () => 'table=${table.tableName}',
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
      localCache: localCache,
      readFromFileOnly: readFromFileOnly,
    );
  }

  TreePagePtr? _locateLeafForKeySync(
    TableContext table,
    TableDataMeta meta,
    Uint8List keyBytes,
  ) {
    if (meta.btreeRoot.isNull) return meta.btreeFirstLeaf;
    final height = meta.btreeHeight;
    if (height <= 0) return meta.btreeRoot;
    TreePagePtr cur = meta.btreeRoot;
    final tableUid = table.tableUid;
    for (int depth = height; depth > 0; depth--) {
      final node = _internalPageCache.getPoint3(
        tableUid,
        cur.partitionNo,
        cur.pageNo,
      );
      if (node == null) return null; // Cache miss, fallback to async
      if (node.children.isEmpty) return meta.btreeFirstLeaf;
      final idx = node.childIndexForKey(keyBytes);
      if (idx < 0 || idx >= node.children.length) return meta.btreeFirstLeaf;
      cur = node.children[idx];
    }
    return cur;
  }

  /// Retrieve the true physical maximum primary key bytes on disk from the rightmost leaf.
  Future<Uint8List?> getPhysicalMaxPrimaryKeyBytes(
    TableContext table, {
    TableDataMeta? metaSnapshot,
  }) async {
    final cached = _physicalMaxPkBytesCache[table.tableUid];
    if (cached != null) return cached;

    final meta = metaSnapshot ??
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null ||
        meta.totalRecordCount <= 0 ||
        meta.btreeFirstLeaf.isNull) {
      return null;
    }

    final lastLeafPtr = meta.btreeLastLeaf.isNull
        ? (meta.btreeHeight <= 0 ? meta.btreeRoot : meta.btreeFirstLeaf)
        : meta.btreeLastLeaf;
    if (lastLeafPtr.isNull) return null;

    final tableUid = table.tableUid;
    final cachedLeaf = _leafPageCache.getPoint3(
      tableUid,
      lastLeafPtr.partitionNo,
      lastLeafPtr.pageNo,
    );
    BTreeLeafPage leaf;
    try {
      leaf = cachedLeaf ?? await _readLeafPage(table, meta, lastLeafPtr);
    } catch (_) {
      // Fallback: If lastLeafPtr is corrupted or dangling, descend from B-tree root
      final fallbackPtr = await _locateRightmostLeaf(table, meta);
      if (fallbackPtr.isNull || fallbackPtr == lastLeafPtr) return null;
      try {
        leaf = await _readLeafPage(table, meta, fallbackPtr);
      } catch (_) {
        return null;
      }
    }

    final visited = <int>{};
    int toKey(TreePagePtr p) =>
        PlatformByteData.packUint32Pair(p.partitionNo, p.pageNo);
    visited.add(toKey(lastLeafPtr));
    int steps = 0;
    const int maxSteps = 4096;

    while (!leaf.next.isNull && steps < maxSteps) {
      final nextPtr = leaf.next;
      final k = toKey(nextPtr);
      if (nextPtr == lastLeafPtr || visited.contains(k)) {
        Logger.warn(
          'B+Tree cycle detected in leaf chain for table ${table.tableName} at $nextPtr; breaking traversal.',
        );
        break;
      }
      visited.add(k);
      steps++;

      final cachedNext = _leafPageCache.getPoint3(
        tableUid,
        nextPtr.partitionNo,
        nextPtr.pageNo,
      );
      try {
        final nextLeaf =
            cachedNext ?? await _readLeafPage(table, meta, nextPtr);
        if (nextLeaf.keys.isEmpty && nextLeaf.next.isNull) {
          break;
        }
        leaf = nextLeaf;
      } catch (e) {
        // Self-healing: if the next pointer is broken, locate true rightmost leaf via tree descent
        try {
          final fallbackPtr = await _locateRightmostLeaf(table, meta);
          if (!fallbackPtr.isNull &&
              fallbackPtr != nextPtr &&
              !visited.contains(toKey(fallbackPtr))) {
            final fallbackLeaf = await _readLeafPage(table, meta, fallbackPtr);
            if (fallbackLeaf.keys.isNotEmpty) {
              final fallbackMax = fallbackLeaf.keys.last;
              if (leaf.keys.isEmpty ||
                  MemComparableKey.compare(fallbackMax, leaf.keys.last) > 0) {
                leaf = fallbackLeaf;
              }
            }
          }
        } catch (_) {}
        Logger.warn(
          'Broken leaf pointer in chain for table ${table.tableName} at $nextPtr: $e; stopping at current leaf.',
        );
        break;
      }
    }

    if (leaf.keys.isNotEmpty) {
      final maxKey = leaf.keys.last;
      _physicalMaxPkBytesCache[tableUid] = maxKey;
      return maxKey;
    }
    return null;
  }

  Future<TreePagePtr> _locateLeafForKey(
    TableContext table,
    TableDataMeta meta,
    Uint8List keyBytes, {
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    bool readFromFileOnly = false,
  }) =>
      BTreePartitionOps.locateLeafForKey(
        root: meta.btreeRoot,
        firstLeaf: meta.btreeFirstLeaf,
        height: meta.btreeHeight,
        keyBytes: keyBytes,
        readInternal: (cur) => _readInternalPage(
          table,
          meta,
          cur,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        ),
        logContext: 'table ${table.tableName}',
      );

  Future<TreePagePtr> _locateRightmostLeaf(
    TableContext table,
    TableDataMeta meta, {
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    bool readFromFileOnly = false,
  }) =>
      BTreePartitionOps.locateRightmostLeaf(
        root: meta.btreeRoot,
        firstLeaf: meta.btreeFirstLeaf,
        lastLeaf: meta.btreeLastLeaf,
        height: meta.btreeHeight,
        readInternal: (cur) => _readInternalPage(
          table,
          meta,
          cur,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        ),
        logContext: 'table ${table.tableName}',
      );

  Future<TreePagePtr> _locateRightmostLeafFast(
    TableContext table,
    TableDataMeta meta, {
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    bool readFromFileOnly = false,
  }) =>
      BTreePartitionOps.locateRightmostLeafFast(
        root: meta.btreeRoot,
        firstLeaf: meta.btreeFirstLeaf,
        lastLeaf: meta.btreeLastLeaf,
        height: meta.btreeHeight,
        totalCount: meta.totalRecordCount,
        readLeaf: (cur) => _readLeafPage(
          table,
          meta,
          cur,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        ),
        readInternal: (cur) => _readInternalPage(
          table,
          meta,
          cur,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        ),
        logContext: 'table ${table.tableName}',
      );

  /// Batch write changes for a table.
  Future<void> writeChanges({
    required TableContext table,
    List<Map<String, dynamic>> inserts = const [],
    List<Map<String, dynamic>> updates = const [],
    List<Map<String, dynamic>> deletes = const [],
    BatchContext? batchContext,
    int? concurrency,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    List<FieldStructure>? fieldStructureOverride,
    TableSchema? schemaOverride,
  }) async {
    final tableName = table.tableName;
    final tableUid = table.tableUid;
    final sw = Stopwatch()..start();
    final totalRecordCount = inserts.length + updates.length + deletes.length;

    if (totalRecordCount == 0) {
      return;
    }

    final schema = schemaOverride ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.engError,
          message: 'Table schema not found: $tableName',
          tableName: tableName,
        ),
      ]);
    }

    // Values-only encoding structure.
    final fieldStruct = await _resolveStorageFieldStructure(
      table: table,
      schema: schema,
      override: fieldStructureOverride,
    );

    var meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid) ??
            await _createInitialTableDataMeta(table);

    // ---- Batch op coalescing (PK last-write-wins) ----
    final ops = <String, _TableOp>{};
    void addOp(Map<String, dynamic> r, _OpType t, {bool isInsert = false}) {
      final pk = r[schema.primaryKey]?.toString();
      if (pk == null || pk.isEmpty) return;
      ops[pk] = _TableOp(
        pk: pk,
        pkBytes: schema.encodePrimaryKeyComponent(pk),
        type: t,
        record: r,
        isInsert: isInsert,
      );
    }

    final yc = YieldController('TableTreePartitionManager.writeChanges',
        checkInterval: 200);
    for (final r in inserts) {
      final y2 = yc.maybeYield();
      if (y2 != null) await y2;
      addOp(r, _OpType.put, isInsert: true);
    }
    for (final r in updates) {
      final y3 = yc.maybeYield();
      if (y3 != null) await y3;
      addOp(r, _OpType.put, isInsert: false);
    }
    for (final r in deletes) {
      final y4 = yc.maybeYield();
      if (y4 != null) await y4;
      addOp(r, _OpType.del);
    }
    if (ops.isEmpty) return;

    // Sort by key to minimize page churn (chunked: 100k compares must not stall UI).
    final opList = ops.values.toList(growable: false);
    await EngineCpuChunk.sortWithYield(
      opList,
      (a, b) => MemComparableKey.compare(a.pkBytes, b.pkBytes),
      kind: CpuChunkKind.medium,
    );

    final header = BTreeHeaderState(
      root: meta.btreeRoot,
      firstLeaf: meta.btreeFirstLeaf,
      lastLeaf: meta.btreeLastLeaf,
      height: meta.btreeHeight,
      partitionCount: meta.btreePartitionCount,
      nextPageNo: meta.btreeNextPageNo,
    );
    final session = BTreeWriteSession(
      dataStore: _dataStore,
      storage: _storage,
      header: header,
      resolvePath: (pNo) => _partitionFilePath(
        table,
        meta,
        pNo,
        partitionCountOverride: header.partitionCount,
      ),
      loadLeaf: (ptr, localCache) => _readLeafPage(
        table,
        meta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        localCache: localCache,
        partitionCountOverride: header.partitionCount,
      ),
      loadInternal: (ptr, localCache) => _readInternalPage(
        table,
        meta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        localCache: localCache,
        partitionCountOverride: header.partitionCount,
      ),
      publishLeaf: (ptr, leaf) => _publishLeafPage(tableUid, ptr, leaf),
      publishInternal: (ptr, page) => _publishInternalPage(tableUid, ptr, page),
      evictCachedPage: (ptr) => _evictCachedPage(tableUid, ptr),
      overflowLabel: 'Table $tableName',
      batchContext: batchContext,
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
    );

    // ---- Apply ops ----
    TreePagePtr? lastDeleteLeafPtr;

    // Bulk cursor: for sorted keys, avoid descending the tree for every record.
    TreePagePtr? curLeafPtr;
    BTreeLeafPage? curLeaf;

    /// Overflow files written by toast pack — must fsync before leaf publish.
    final dirtyOverflowPaths = <String>{};

    /// Old leaf cells whose overflow must be reclaimed only after leaf pages
    /// that drop those ValueRefs are durable (avoids dangling refs on crash).
    final pendingOverflowReclaims = <Uint8List>[];

    // Pre-encode / toast-plan put ops into leaf StoredValue bytes.
    final Map<String, Uint8List> preStored = {};
    var overflowSizeDeltaSum = 0;

    final putOps = <_TableOp>[];
    final putRecords = <Map<String, dynamic>>[];
    for (final op in opList) {
      final y5 = yc.maybeYield();
      if (y5 != null) await y5;
      if (op.type == _OpType.put) {
        putOps.add(op);
        putRecords.add(op.record);
      }
    }

    final overflowPartitionCountBefore = meta.overflowPartitionCount;
    OverflowPackSession? packSession;
    Future<void> rollbackOverflowReservation() async {
      final session = packSession;
      if (session == null) return;
      try {
        await session.rollback();
      } catch (_) {}
      if (meta.overflowPartitionCount > overflowPartitionCountBefore) {
        meta = meta.copyWith(
          overflowPartitionCount: overflowPartitionCountBefore,
        );
      }
      packSession = null;
    }

    /// Full pre-toast encode lengths — capacity logical avg (not file HWM).
    var capacityLogicalBytesSum = 0;
    var capacityLogicalRecordCount = 0;

    if (putOps.isNotEmpty) {
      // Cheap size probe: full encode without toast to see if any row needs it.
      final probeEncoded = await _encodeRecordPayloadsForWrite(
        records: putRecords,
        primaryKeyField: schema.primaryKey,
        fieldStruct: fieldStruct,
      );
      var anyToast = false;
      // Must walk all encodes: capacity logical avg needs the full sum.
      // Do not break on first toast hit (that would undercount the sum).
      for (final encoded in probeEncoded) {
        capacityLogicalBytesSum += encoded.length;
        if (!anyToast &&
            _dataStore.overflowManager.shouldExternalize(
                _dataStore.configuredPageSize, encoded.length)) {
          anyToast = true;
        }
      }
      capacityLogicalRecordCount = probeEncoded.length;

      if (!anyToast) {
        for (int i = 0; i < putOps.length; i++) {
          preStored[putOps[i].pk] =
              StoredValue.inline(probeEncoded[i]).encode();
        }
      } else {
        final batchWriteBuffer = OverflowWriteBuffer();
        packSession = await _dataStore.overflowManager.beginPackSession(
          table: table,
          pageSize: _dataStore.configuredPageSize,
          overflowPartitionCount: meta.overflowPartitionCount,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          writeBuffer: batchWriteBuffer,
          flush: false,
          // Recovery reflush skips page redo — never overwrite live mixed pages.
          allowSharedPageOverwrite:
              batchContext == null || batchContext.recordsPageRedo,
        );
        try {
          for (int i = 0; i < putOps.length; i++) {
            final yPre = yc.maybeYield();
            if (yPre != null) await yPre;
            final op = putOps[i];
            final toast = ToastPlanner.encodeWithSession(
              record: op.record,
              fieldStructure: fieldStruct,
              nullifyField: schema.primaryKey,
              pageSize: _dataStore.configuredPageSize,
              overflowManager: _dataStore.overflowManager,
              session: packSession!,
              encodeStoredOverflow: (ref) => StoredValue.overflow(ref).encode(),
              encodeStoredInline: (bytes) => StoredValue.inline(bytes).encode(),
            );
            preStored[op.pk] = toast.storedValueBytes;
            if (batchWriteBuffer.pendingBytes >=
                OverflowWriteBuffer.maxStagedBytes) {
              await packSession!.flushPersist(
                batchContext: batchContext,
                flush: false,
              );
            }
          }
          final fin = await packSession!.finish(
            flush: false,
            batchContext: batchContext,
          );
          overflowSizeDeltaSum += fin.sizeDeltaBytes;
          if (fin.overflowPartitionCount > meta.overflowPartitionCount) {
            meta = meta.copyWith(
              overflowPartitionCount: fin.overflowPartitionCount,
            );
          }
          dirtyOverflowPaths.add(
            _dataStore.pathManager.getOverflowPartitionFilePathByContext(
              table,
              packSession!.partitionNo,
            ),
          );
          packSession = null;
        } catch (_) {
          await rollbackOverflowReservation();
          rethrow;
        }
      }
    }
    for (final op in opList) {
      final y8 = yc.maybeYield();
      if (y8 != null) await y8;
      final keyBytes = op.pkBytes;

      TreePagePtr leafPtr;
      BTreeLeafPage leaf;
      final lp = curLeafPtr;
      final lf = curLeaf;
      if (lp != null &&
          lf != null &&
          (lf.highKey.isEmpty ||
              MemComparableKey.compare(lf.highKey, keyBytes) >= 0)) {
        leafPtr = lp;
        leaf = lf;
      } else {
        leafPtr = await session.descendToLeafPtrOnly(keyBytes);
        leaf = await session.getLeaf(leafPtr);
        curLeafPtr = leafPtr;
        curLeaf = leaf;
      }

      if (op.type == _OpType.del) {
        final i = leaf.find(keyBytes);
        if (i == null) continue;

        final oldStoredBytes = leaf.values[i];
        pendingOverflowReclaims.add(oldStoredBytes);

        leaf.delete(keyBytes);
        session.getStats(leafPtr.partitionNo).entriesDelta -= 1;
        session.markLeafDirty(leafPtr, leaf);
        if (header.height > 0 &&
            session.isLeafUnderfull(leaf) &&
            leaf.keys.isNotEmpty) {
          final frames = <BTreeParentFrame>[];
          await session.descendToLeaf(leaf.keys.first, frames);
          await session.tryMergeLeafWithRightSibling(leafPtr, leaf, frames);
        }
        lastDeleteLeafPtr = leafPtr;
        continue;
      } else {
        final stored = preStored[op.pk];
        if (stored == null) continue;

        final oldIdx = leaf.find(keyBytes);
        final existed = oldIdx != null;

        if (existed) {
          pendingOverflowReclaims.add(leaf.values[oldIdx]);
        }

        leaf.upsert(keyBytes, stored);
        if (op.isInsert && !existed) {
          session.getStats(leafPtr.partitionNo).entriesDelta += 1;
        }
      }

      if (session.leafFits(leaf)) {
        session.markLeafDirty(leafPtr, leaf);
        continue;
      }

      final frames = <BTreeParentFrame>[];
      final locatedPtr = await session.descendToLeaf(keyBytes, frames);
      if (locatedPtr != leafPtr) {
        leafPtr = locatedPtr;
        leaf = await session.getLeaf(leafPtr);
        curLeafPtr = leafPtr;
        curLeaf = leaf;
      }

      final right = leaf.split().right;
      final rightPtr = await session.allocatePage();

      right.prev = leafPtr;
      right.next = leaf.next;
      final oldNext = leaf.next;
      leaf.next = rightPtr;
      if (!oldNext.isNull) {
        final nextLeaf = await session.getLeaf(oldNext);
        nextLeaf.prev = rightPtr;
        session.markLeafDirty(oldNext, nextLeaf);
      } else {
        header.lastLeaf = rightPtr;
      }

      session.markLeafDirty(leafPtr, leaf);
      session.markLeafDirty(rightPtr, right);

      await session.insertSplitIntoParents(
        frames,
        leftHighKey: leaf.highKey,
        leftPtr: leafPtr,
        rightHighKey: right.highKey,
        rightPtr: rightPtr,
      );

      if (MemComparableKey.compare(leaf.highKey, keyBytes) < 0) {
        curLeafPtr = rightPtr;
        curLeaf = right;
      } else {
        curLeafPtr = leafPtr;
        curLeaf = leaf;
      }
    }

    if (lastDeleteLeafPtr != null && !lastDeleteLeafPtr.isNull) {
      try {
        _dataStore.compactionManager
            .enqueueTable(table, hint: lastDeleteLeafPtr);
      } catch (_) {}
    }

    if (dirtyOverflowPaths.isNotEmpty) {
      for (final path in dirtyOverflowPaths) {
        await _storage.flushFile(path);
      }
    }

    final accumulatedRedoBytes = <Uint8List>[];
    final recordPageRedo = batchContext != null && batchContext.recordsPageRedo;

    final encodeRes = await session.encodeDirtyPagesAndStage(
      recordPageRedo: recordPageRedo,
      redoTreeKind: PageRedoTreeKind.table,
      tableUid: tableUid,
      accumulatedRedoBytes: accumulatedRedoBytes,
      ycLabel: 'TableTreePartitionManager.writeChanges.stagePages',
    );
    final touchedLeafPartitions = encodeRes.touchedLeafPartitions;

    final deltasSum = await session.stageNonZeroPartitionMetas(yc);
    int recordsDeltaSum = deltasSum.entriesDeltaSum;
    int sizeDeltaSum = deltasSum.sizeDeltaSum;

    if (batchContext?.skipPageRedoRecord == true) {
      var plannedRecords = 0;
      for (final op in ops.values) {
        if (op.type == _OpType.del) {
          plannedRecords -= 1;
        } else if (op.isInsert) {
          plannedRecords += 1;
        }
      }
      recordsDeltaSum = plannedRecords;
      if (sizeDeltaSum == 0 && session.partitionStats.isNotEmpty) {
        var partsSize = 0;
        for (final s in session.partitionStats.values) {
          partsSize += s.oldFileSizeInBytes;
        }
        if (partsSize > meta.totalSizeBytes) {
          sizeDeltaSum = partsSize - meta.totalSizeBytes;
        }
      }
    }

    final now = DateTime.now();
    final updatedMeta = meta.copyWith(
      btreeRoot: header.root,
      btreeFirstLeaf: header.firstLeaf,
      btreeLastLeaf: header.lastLeaf,
      btreeHeight: header.height,
      btreePartitionCount: header.partitionCount,
      btreeNextPageNo: header.nextPageNo,
      totalRecordCount: max(0, meta.totalRecordCount + recordsDeltaSum),
      totalSizeBytes: max(0, meta.totalSizeBytes + sizeDeltaSum),
      overflowTotalSizeBytes:
          max(0, meta.overflowTotalSizeBytes + overflowSizeDeltaSum),
      timestamps: Timestamps(created: meta.timestamps.created, modified: now),
    );
    _dataStore.tableDataManager.applyTableOccupancyDelta(
      table,
      sizeDelta: sizeDeltaSum + overflowSizeDeltaSum,
      recordDelta: recordsDeltaSum,
    );
    if (capacityLogicalRecordCount > 0 && capacityLogicalBytesSum > 0) {
      _dataStore.tableDataManager.recordCapacityLogicalSizeSample(
        table,
        totalLogicalBytes: capacityLogicalBytesSum,
        recordCount: capacityLogicalRecordCount,
      );
    }

    await session.stagePartition0Meta(
      globalBlob: TreeGlobalMetaBlobCodec.encode(
        TreeGlobalMetaKind.table,
        TableDataMetaCodec.encode(updatedMeta),
      ),
      recordPageRedo: recordPageRedo,
      redoTreeKind: PageRedoTreeKind.table,
      tableUid: tableUid,
      accumulatedRedoBytes: accumulatedRedoBytes,
    );

    await BTreePartitionOps.appendPageRedoChunks(
      dataStore: _dataStore,
      storage: _storage,
      batchContext: batchContext,
      chunks: accumulatedRedoBytes,
    );

    await BTreePartitionOps.flushStagedFiles(
      dataStore: _dataStore,
      storage: _storage,
      staged: session.staged,
      partitionStats: session.partitionStats,
      batchContext: batchContext,
      concurrency: concurrency,
      label: 'TableTreePartitionManager.writeChanges($tableName)',
    );

    final leafAlreadyDurable = touchedLeafPartitions.any(
      (pNo) => session.getStats(pNo).alreadyDurableForBatch,
    );
    final canReclaimOverflow = pendingOverflowReclaims.isNotEmpty &&
        recordPageRedo &&
        !leafAlreadyDurable;
    if (canReclaimOverflow) {
      final reclaimPaths = <String>{};
      for (final stored in pendingOverflowReclaims) {
        final yReclaim = yc.maybeYield();
        if (yReclaim != null) await yReclaim;
        _collectOverflowPathsFromStored(
          table: table,
          storedValue: stored,
          fieldStruct: fieldStruct,
          into: reclaimPaths,
        );
        await _deleteStoredOverflowTree(
          table: table,
          storedValue: stored,
          fieldStruct: fieldStruct,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          batchContext: batchContext,
        );
      }
      for (final path in reclaimPaths) {
        await _storage.flushFile(path);
      }
    }

    await _dataStore.tableDataManager.mutateTableDataMeta(
      table,
      (current) {
        if (current == null) return updatedMeta;
        return updatedMeta.copyWith(
          maxAutoIncrementId: current.maxAutoIncrementId,
        );
      },
      flush: false,
      persistToDisk: false,
      batchContext: batchContext,
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
    );

    // Log persistence statistics
    if (InternalConfig.showInternalLogs && totalRecordCount > 0) {
      final now = DateTime.now();
      final at =
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}.${now.millisecond.toString().padLeft(3, '0')}';
      final totalRecordsAfter = updatedMeta.totalRecordCount;
      final totalSizeAfter = updatedMeta.totalSizeBytes;
      Logger.debug(
          'Table persistence: table=$tableName, partitions=${updatedMeta.btreePartitionCount}, batchRecords=$totalRecordCount, totalRecordCount=$totalRecordsAfter, totalSize=${(totalSizeAfter / 1024 / 1024).toStringAsFixed(2)}MB, concurrency=${concurrency ?? 1}, cost=${sw.elapsedMilliseconds}ms, at: $at');
    }
  }

  /// Background compaction: scan leaf chain and merge underfull adjacent siblings.
  ///
  /// - This method is **budgeted** (limits visited leaves and merges).
  /// - It does **not** scan all partitions; callers provide a cursor [startFrom] and
  ///   re-enqueue until completion.
  ///
  /// Returns the next leaf pointer cursor, or null when finished for now.
  Future<TreePagePtr?> compactLeafChain({
    required TableContext table,
    TreePagePtr? startFrom,
    required int maxVisitedLeaves,
    required int maxMerges,
    BatchContext? batchContext,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null || meta.btreeFirstLeaf.isNull) return null;
    if (maxVisitedLeaves <= 0 || maxMerges <= 0) return startFrom;
    final startPtr = startFrom ?? meta.btreeFirstLeaf;
    if (startPtr.isNull) return null;

    final header = BTreeHeaderState(
      root: meta.btreeRoot,
      firstLeaf: meta.btreeFirstLeaf,
      lastLeaf: meta.btreeLastLeaf,
      height: meta.btreeHeight,
      partitionCount: meta.btreePartitionCount,
      nextPageNo: meta.btreeNextPageNo,
    );

    final res = await BTreePartitionOps.compactLeafChainCore(
      dataStore: _dataStore,
      storage: _storage,
      header: header,
      startPtr: startPtr,
      maxVisitedLeaves: maxVisitedLeaves,
      maxMerges: maxMerges,
      resolvePath: (pNo) => _partitionFilePath(table, meta, pNo),
      readLeaf: (p) => _readLeafPage(table, meta, p,
          encryptionKey: encryptionKey, encryptionKeyId: encryptionKeyId),
      readInternal: (p) => _readInternalPage(table, meta, p,
          encryptionKey: encryptionKey, encryptionKeyId: encryptionKeyId),
      publishLeaf: (p, leaf) => _publishLeafPage(table.tableUid, p, leaf),
      publishInternal: (p, node) =>
          _publishInternalPage(table.tableUid, p, node),
      evictCachedPage: (p) => _evictCachedPage(table.tableUid, p),
      encodeGlobalMetaBlob: () => TreeGlobalMetaBlobCodec.encode(
        TreeGlobalMetaKind.table,
        TableDataMetaCodec.encode(meta.copyWith(
          btreeRoot: header.root,
          btreeFirstLeaf: header.firstLeaf,
          btreeLastLeaf: header.lastLeaf,
          btreeHeight: header.height,
        )),
      ),
      ycLabel: 'TableTreePartitionManager.compactLeafChain',
      batchContext: batchContext,
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
    );

    final compactedMeta = meta.copyWith(
      btreeRoot: header.root,
      btreeFirstLeaf: header.firstLeaf,
      btreeLastLeaf: header.lastLeaf,
      btreeHeight: header.height,
      timestamps: Timestamps(
          created: meta.timestamps.created, modified: DateTime.now()),
    );
    await _dataStore.tableDataManager.mutateTableDataMeta(
      table,
      (current) {
        if (current == null) return compactedMeta;
        return compactedMeta.copyWith(
          maxAutoIncrementId: current.maxAutoIncrementId,
        );
      },
      flush: false,
      persistToDisk: false,
    );

    return res.nextCursor;
  }

  /// Synchronous primary-key point lookup from resident B+Tree page cache only.
  ///
  /// Requires [TableDataMeta], internal nodes, leaf page, and field structure
  /// to all be present in memory caches. Returns null on any cache miss or when
  /// the row uses overflow/legacy encoding that needs async decode.
  Map<String, dynamic>? queryRecordByPrimaryKeyFromPageCacheSync({
    required TableContext table,
    required String pk,
    TableSchema? schemaOverride,
  }) {
    if (pk.isEmpty) return null;
    final schema = schemaOverride ?? table.schema;
    if (schema.name.isEmpty) return null;

    final meta = _dataStore.tableDataManager.peekTableDataMeta(table.tableUid);
    if (meta == null || meta.btreeFirstLeaf.isNull) return null;

    final fieldStruct =
        _dataStore.tableMetaManager?.peekStorageFieldStructure(table.tableUid);
    if (fieldStruct == null || fieldStruct.isEmpty) return null;

    final keyBytes = schema.encodePrimaryKeyComponent(pk);
    final leafPtr = _locateLeafForKeySync(table, meta, keyBytes);
    if (leafPtr == null || leafPtr.isNull) return null;

    final leaf = _leafPageCache.getPoint3(
      table.tableUid,
      leafPtr.partitionNo,
      leafPtr.pageNo,
    );
    if (leaf == null) return null;

    final pos = leaf.find(keyBytes);
    if (pos == null) return null;

    final decoded = _tryDecodeStoredRecordSync(leaf.values[pos], fieldStruct);
    if (decoded == null) return null;

    // Avoid a second map copy: decode yields a fresh mutable map without PK.
    decoded[schema.primaryKey] = pk;
    return decoded;
  }

  /// Batch point lookup by primary keys.
  ///
  /// API shape matches existing caller expectations in `TableDataManager`.
  Future<List<Map<String, dynamic>>> queryRecordsBatch({
    required TableContext table,
    required String primaryKey,
    required Comparator<dynamic> keyComparator,
    required List<dynamic> keys,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    TableSchema? schemaOverride,
    List<FieldStructure>? decodeFieldStructureOverride,
    bool readFromFileOnly = false,
    Set<String>? neededFields,
  }) async {
    if (keys.isEmpty) return const <Map<String, dynamic>>[];
    final schema = schemaOverride ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return const <Map<String, dynamic>>[];

    final fieldStruct = await _resolveStorageFieldStructure(
      table: table,
      schema: schema,
      override: decodeFieldStructureOverride,
    );

    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null || (meta.btreeFirstLeaf).isNull) {
      return const <Map<String, dynamic>>[];
    }

    // Group PKs by leaf to reduce IO.
    final leafToIndexes = <TreePagePtr, List<int>>{};
    final pkStrings = List<String?>.filled(keys.length, null, growable: false);
    final keyBytesList =
        List<Uint8List?>.filled(keys.length, null, growable: false);
    final tableUid = table.tableUid;

    for (int i = 0; i < keys.length; i++) {
      final pk = keys[i]?.toString();
      if (pk == null || pk.isEmpty) continue;
      pkStrings[i] = pk;
      final keyBytes = schema.encodePrimaryKeyComponent(pk);
      keyBytesList[i] = keyBytes;

      var ptr = readFromFileOnly
          ? null
          : _locateLeafForKeySync(table, meta, keyBytes);
      ptr ??= await _locateLeafForKey(table, meta, keyBytes,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly);
      if (ptr.isNull) ptr = meta.btreeFirstLeaf;
      leafToIndexes.putIfAbsent(ptr, () => <int>[]).add(i);
    }

    final out = <Map<String, dynamic>>[];
    final YieldController? yc = keys.length > 32
        ? YieldController('TableTreePartitionManager.queryRecordsBatch',
            checkInterval: 100)
        : null;
    for (final e in leafToIndexes.entries) {
      final y16 = yc?.maybeYield();
      if (y16 != null) await y16;
      final ptr = e.key;
      BTreeLeafPage? leaf = readFromFileOnly
          ? null
          : _leafPageCache.getPoint3(tableUid, ptr.partitionNo, ptr.pageNo);
      leaf ??= await _readLeafPage(table, meta, ptr,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly);
      for (final idx in e.value) {
        final pk = pkStrings[idx];
        final keyBytes = keyBytesList[idx];
        if (pk == null || keyBytes == null) continue;
        final pos = leaf.find(keyBytes);
        if (pos == null) continue;

        // Fast pure synchronous inline decoding (0 await for normal inline records)
        final rawStored = leaf.values[pos];
        Map<String, dynamic>? decoded = neededFields == null
            ? _tryDecodeStoredRecordSync(rawStored, fieldStruct)
            : null;
        decoded ??= await _decodeStoredRecord(
          table: table,
          meta: meta,
          storedValue: rawStored,
          fieldStruct: fieldStruct,
          allowLegacyMigrationFallback: schemaOverride == null,
          primaryKeyBytes: keyBytes,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          neededFields: neededFields,
        );
        if (decoded == null) continue;
        out.add(TableSchema.recordWithPrimaryKeyFirst(primaryKey, pk, decoded));
      }
    }
    return out;
  }

  /// Disk existence check for primary key.
  Future<bool> existsPrimaryKey(TableContext table, String primaryKeyValue,
      {TableSchema? schemaOverride}) async {
    if (primaryKeyValue.isEmpty) return false;
    final schema = schemaOverride ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return false;
    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null ||
        meta.totalRecordCount <= 0 ||
        (meta.btreeFirstLeaf).isNull) {
      return false;
    }
    final keyBytes = schema.encodePrimaryKeyComponent(primaryKeyValue);

    // Fast synchronous descent from cached internal nodes (0 await on hit)
    var ptr = _locateLeafForKeySync(table, meta, keyBytes);
    ptr ??= await _locateLeafForKey(table, meta, keyBytes);
    if (ptr.isNull) ptr = (meta.btreeFirstLeaf);

    // Cache-first leaf retrieval: if in memory, 0 await and purely synchronous binary search
    BTreeLeafPage? leaf =
        _leafPageCache.getPoint3(table.tableUid, ptr.partitionNo, ptr.pageNo);
    leaf ??= await _readLeafPage(table, meta, ptr);
    return leaf.find(keyBytes) != null;
  }

  /// For custom PK inserts (PrimaryKeyType.none) or non-monotonic inserts:
  /// check which PKs already exist on disk.
  Future<Set<String>> existingPrimaryKeysBatch(
    TableContext table,
    List<String> primaryKeys, {
    TableSchema? schemaOverride,
  }) async {
    if (primaryKeys.isEmpty) return const <String>{};
    final schema = schemaOverride ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return const <String>{};
    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null ||
        meta.totalRecordCount <= 0 ||
        (meta.btreeFirstLeaf).isNull) {
      return const <String>{};
    }

    final tableUid = table.tableUid;
    final yc = YieldController(
      'TableTreePartitionManager.existingPrimaryKeysBatch',
      checkInterval: 200,
    );

    // Pre-encode primary keys
    final encodedKeys = <Uint8List>[];
    for (int i = 0; i < primaryKeys.length; i++) {
      final y = yc.maybeYield();
      if (y != null) await y;
      encodedKeys.add(schema.encodePrimaryKeyComponent(primaryKeys[i]));
    }

    // Step 1: Physical Right-Edge Pruning (B+Tree mathematical ordering)
    // If the minimum key in this batch is strictly greater than the physical maximum key on disk,
    // it is mathematically impossible for any key in this batch to collide with existing disk records.
    try {
      final maxDiskKeyBytes =
          await getPhysicalMaxPrimaryKeyBytes(table, metaSnapshot: meta);
      if (maxDiskKeyBytes != null && maxDiskKeyBytes.isNotEmpty) {
        Uint8List? minBatchKey;
        for (final k in encodedKeys) {
          if (minBatchKey == null ||
              MemComparableKey.compare(k, minBatchKey) < 0) {
            minBatchKey = k;
          }
        }
        if (minBatchKey != null &&
            MemComparableKey.compare(minBatchKey, maxDiskKeyBytes) > 0) {
          // 100% physically proven: no collisions on disk!
          return const <String>{};
        }
      }
    } catch (_) {}

    // Step 2: Full rigorous verification using Sync Tree Descent + Leaf Grouping + Cache-first binary search
    final out = <String>{};
    final leafToKeyIndices = <TreePagePtr, List<int>>{};

    for (int i = 0; i < encodedKeys.length; i++) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final keyBytes = encodedKeys[i];

      // Fast synchronous descent from cached internal nodes (0 await on cache hit)
      var leafPtr = _locateLeafForKeySync(table, meta, keyBytes);
      leafPtr ??= await _locateLeafForKey(table, meta, keyBytes);
      if (leafPtr.isNull) leafPtr = meta.btreeFirstLeaf;

      leafToKeyIndices.putIfAbsent(leafPtr, () => <int>[]).add(i);
    }

    for (final entry in leafToKeyIndices.entries) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final ptr = entry.key;

      // Cache-first leaf retrieval: if leaf page is in memory, 0 await and purely synchronous binary search!
      BTreeLeafPage? leaf =
          _leafPageCache.getPoint3(tableUid, ptr.partitionNo, ptr.pageNo);
      leaf ??= await _readLeafPage(table, meta, ptr);

      for (final idx in entry.value) {
        final keyBytes = encodedKeys[idx];
        if (leaf.find(keyBytes) != null) {
          out.add(primaryKeys[idx]);
        }
      }
    }

    return out;
  }

  /// Return the current physical partition file size, or zero if it is missing.
  Future<int> getPartitionFileSizeByNo({
    required TableContext table,
    required int partitionNo,
    TableDataMeta? metaOverride,
  }) async {
    final meta = metaOverride ??
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null) return 0;
    if (partitionNo < 0 || partitionNo >= meta.btreePartitionCount) {
      return 0;
    }
    final path = _partitionFilePath(table, meta, partitionNo);
    if (!await _storage.existsFile(path)) return 0;
    return _storage.getFileSize(path);
  }

  Future<({List<Map<String, dynamic>> records, bool reachedEnd})>
      _loadPartitionDataPageRangeByNo({
    required TableContext table,
    required int partitionNo,
    required int startPageNo,
    required int pageLimit,
    TableDataMeta? metaSnapshot,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    TableSchema? decodeSchema,
    List<FieldStructure>? decodeFieldStructureOverride,
  }) async {
    final tableName = table.tableName;
    if (pageLimit <= 0) {
      return (records: const <Map<String, dynamic>>[], reachedEnd: false);
    }

    final schema = decodeSchema ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) {
      return (records: const <Map<String, dynamic>>[], reachedEnd: true);
    }
    final meta = metaSnapshot ??
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null) {
      return (records: const <Map<String, dynamic>>[], reachedEnd: true);
    }
    if (partitionNo < 0 || partitionNo >= meta.btreePartitionCount) {
      return (records: const <Map<String, dynamic>>[], reachedEnd: true);
    }

    final path = _partitionFilePath(table, meta, partitionNo);

    final fieldStruct = await _resolveStorageFieldStructure(
      table: table,
      schema: schema,
      override: decodeFieldStructureOverride,
    );

    final pageSize = _dataStore.configuredPageSize;
    final fromPage = max(TableDataMeta.firstDataPageNo, startPageNo);
    final toPage = fromPage + pageLimit;

    final out = <Map<String, dynamic>>[];
    final yc = YieldController(
        'TableTreePartitionManager.loadPartitionDataPageRangeByNo',
        checkInterval: 1);
    final startOffset = fromPage * pageSize;
    final readLength = (toPage - fromPage) * pageSize;
    final rawRange = await _storage.readAsBytesAt(
      path,
      startOffset,
      length: readLength,
    );
    if (rawRange.isEmpty) {
      return (records: out, reachedEnd: true);
    }

    for (int pageNo = fromPage; pageNo < toPage; pageNo++) {
      final y18 = yc.maybeYield();
      if (y18 != null) await y18;
      final ptr = TreePagePtr(partitionNo, pageNo);
      final pageOffsetInRange = (pageNo - fromPage) * pageSize;
      if (pageOffsetInRange >= rawRange.length) {
        return (records: out, reachedEnd: true);
      }
      final available = rawRange.length - pageOffsetInRange;
      if (available < pageSize) {
        return (records: out, reachedEnd: true);
      }
      final raw = Uint8List.sublistView(
        rawRange,
        pageOffsetInRange,
        pageOffsetInRange + pageSize,
      );

      BTreeLeafPage leaf;
      try {
        final parsed = StorePageIO.parsePageBytes(raw);
        if (parsed.type == StorePageType.free ||
            parsed.type == StorePageType.internal ||
            parsed.type == StorePageType.meta) {
          continue;
        }
        if (parsed.type != StorePageType.leaf) {
          continue;
        }
        final payload = StorePageCodec.decodePayload(
          parsed.encodedPayload,
          encryptionManager: _dataStore.encryptionManager,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          aad: BTreePartitionOps.aad(ptr, parsed.type),
        );
        leaf = BTreeLeafPage.tryDecodePayload(payload) ?? BTreeLeafPage.empty();
      } catch (e) {
        final offset = pageNo * pageSize;
        throw DbException.forceWrap(
          e,
          forceType: ResultType.engError,
          message:
              'Corrupted B+Tree page while streaming partition: table=$tableName ptr=$ptr path=$path offset=$offset err=$e',
        );
      }

      if (leaf.keys.isEmpty) continue;
      for (int i = 0; i < leaf.keys.length; i++) {
        var decoded = _tryDecodeStoredRecordSync(
          leaf.values[i],
          fieldStruct,
        );
        decoded ??= await _decodeStoredRecord(
          table: table,
          meta: meta,
          storedValue: leaf.values[i],
          fieldStruct: fieldStruct,
          allowLegacyMigrationFallback: decodeSchema == null,
          primaryKeyBytes: leaf.keys[i],
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
        );
        if (decoded == null) continue;
        final pk = MemComparableKey.decodeLastText(leaf.keys[i]);
        out.add(pk != null
            ? TableSchema.recordWithPrimaryKeyFirst(
                schema.primaryKey, pk, decoded)
            : decoded);
      }
    }
    return (records: out, reachedEnd: false);
  }

  /// Stream records from a physical partition in fixed page batches.
  ///
  /// This keeps maintenance callers from materializing a very large partition
  /// file as one in-memory list.
  Stream<List<Map<String, dynamic>>> streamPartitionDataPageBatchesByNo({
    required TableContext table,
    required int partitionNo,
    int pagesPerBatch = 500,
    bool prefetchNextPageBatch = false,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    TableSchema? decodeSchema,
    List<FieldStructure>? decodeFieldStructureOverride,
  }) async* {
    if (pagesPerBatch <= 0) pagesPerBatch = 500;

    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null) return;
    if (partitionNo < 0 || partitionNo >= meta.btreePartitionCount) {
      return;
    }
    final path = _partitionFilePath(table, meta, partitionNo);
    if (!await _storage.existsFile(path)) return;
    final size = await _storage.getFileSize(path);
    final snapshotPageCount = (size + _dataStore.configuredPageSize - 1) ~/
        _dataStore.configuredPageSize;
    if (snapshotPageCount <= TableDataMeta.firstDataPageNo) {
      return;
    }

    final yc = YieldController(
        'TableTreePartitionManager.streamPartitionDataPageBatchesByNo',
        checkInterval: 1);

    Future<({List<Map<String, dynamic>> records, bool reachedEnd})> loadBatch(
      int pageNo,
    ) {
      final pageLimit = min(pagesPerBatch, snapshotPageCount - pageNo);
      return _loadPartitionDataPageRangeByNo(
        table: table,
        partitionNo: partitionNo,
        startPageNo: pageNo,
        pageLimit: pageLimit,
        metaSnapshot: meta,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        decodeSchema: decodeSchema,
        decodeFieldStructureOverride: decodeFieldStructureOverride,
      );
    }

    Future<({List<Map<String, dynamic>> records, bool reachedEnd})>? pending;

    for (int pageNo = TableDataMeta.firstDataPageNo;
        pageNo < snapshotPageCount;) {
      final y19 = yc.maybeYield();
      if (y19 != null) await y19;
      final pageLimit = min(pagesPerBatch, snapshotPageCount - pageNo);
      final batchFuture = pending ?? loadBatch(pageNo);
      pending = null;
      final batch = await batchFuture;
      final nextPageNo = pageNo + pageLimit;

      if (prefetchNextPageBatch &&
          !batch.reachedEnd &&
          nextPageNo < snapshotPageCount) {
        pending = loadBatch(nextPageNo);
      }

      final records = batch.records;
      if (records.isNotEmpty) {
        yield records;
      }
      if (batch.reachedEnd) {
        break;
      }
      pageNo = nextPageNo;
    }
  }

  /// Load all records from a *physical* partition file (partitionNo).
  ///
  /// This is a v2+ maintenance helper for APIs that historically operated on a
  /// "partition-at-a-time" basis (e.g. key rotation / offline rewrite).
  ///
  /// [decodeSchema] - Optional schema to use for decoding records.
  /// If provided, uses this schema instead of current table schema.
  /// This is critical for migration scenarios where old data must be decoded
  /// using the old schema before applying schema changes.
  Future<List<Map<String, dynamic>>> loadPartitionDataByNo({
    required TableContext table,
    required int partitionNo,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    TableSchema? decodeSchema,
    List<FieldStructure>? decodeFieldStructureOverride,
  }) async {
    // Use provided decodeSchema for migration, or current schema for normal operations
    final schema = decodeSchema ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return const <Map<String, dynamic>>[];
    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null) return const <Map<String, dynamic>>[];
    if (partitionNo < 0 || partitionNo >= meta.btreePartitionCount) {
      return const <Map<String, dynamic>>[];
    }

    final path = _partitionFilePath(table, meta, partitionNo);
    if (!await _storage.existsFile(path)) return const <Map<String, dynamic>>[];
    final size = await _storage.getFileSize(path);
    if (size <= _dataStore.configuredPageSize) {
      return const <Map<String, dynamic>>[];
    }

    final fieldStruct = await _resolveStorageFieldStructure(
      table: table,
      schema: schema,
      override: decodeFieldStructureOverride,
    );

    final pageSize = _dataStore.configuredPageSize;
    final pageCount = (size + pageSize - 1) ~/ pageSize;

    final out = <Map<String, dynamic>>[];
    final yc = YieldController(
        'TableTreePartitionManager.loadPartitionDataByNo',
        checkInterval: 50);
    for (int pageNo = 1; pageNo < pageCount; pageNo++) {
      final y20 = yc.maybeYield();
      if (y20 != null) await y20;
      final ptr = TreePagePtr(partitionNo, pageNo);
      final leaf = await _readLeafPage(
        table,
        meta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
      );
      if (leaf.keys.isEmpty) continue;
      for (int i = 0; i < leaf.keys.length; i++) {
        var decoded = _tryDecodeStoredRecordSync(
          leaf.values[i],
          fieldStruct,
        );
        decoded ??= await _decodeStoredRecord(
          table: table,
          meta: meta,
          storedValue: leaf.values[i],
          fieldStruct: fieldStruct,
          allowLegacyMigrationFallback: decodeSchema == null,
          primaryKeyBytes: leaf.keys[i],
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
        );
        if (decoded == null) continue;
        final pk = MemComparableKey.decodeLastText(leaf.keys[i]);
        out.add(pk != null
            ? TableSchema.recordWithPrimaryKeyFirst(
                schema.primaryKey, pk, decoded)
            : decoded);
      }
    }
    return out;
  }

  /// Global PK-ordered scan over the paged leaf chain (preferred API).
  ///
  /// [decodeSchema] - Optional schema to use for decoding records.
  /// If provided, uses this schema instead of current table schema.
  /// This is critical for migration scenarios where old data must be decoded
  /// using the old schema before applying schema changes.
  Stream<Map<String, dynamic>> streamRecordsByPrimaryKeyRange({
    required TableContext table,
    required Uint8List startKeyInclusive,
    required Uint8List endKeyExclusive,
    required bool reverse,
    required int? limit,
    bool Function(Map<String, dynamic>)? recordPredicate,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    TableSchema? decodeSchema,
    List<FieldStructure>? decodeFieldStructureOverride,
    bool readFromFileOnly = false,
  }) async* {
    // Use provided decodeSchema for migration, or current schema for normal operations
    final schema = decodeSchema ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return;

    final fieldStruct = await _resolveStorageFieldStructure(
      table: table,
      schema: schema,
      override: decodeFieldStructureOverride,
    );

    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null || meta.btreeFirstLeaf.isNull) return;

    int remaining = (limit == null || limit <= 0) ? (1 << 30) : limit;

    TreePagePtr ptr;
    int startIndexInLeaf = -1;
    if (!reverse) {
      ptr = await _locateLeafForKey(table, meta, startKeyInclusive,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly);
      if (ptr.isNull) ptr = meta.btreeFirstLeaf;
    } else {
      if (endKeyExclusive.isNotEmpty) {
        ptr = await _locateLeafForKey(table, meta, endKeyExclusive,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
            readFromFileOnly: readFromFileOnly);
        if (ptr.isNull) ptr = meta.btreeLastLeaf;
      } else {
        // Fast path: trust meta.btreeLastLeaf when it still points to the
        // boundary leaf, and fall back to a full right-edge descent otherwise.
        ptr = await _locateRightmostLeafFast(table, meta,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
            readFromFileOnly: readFromFileOnly);
      }
    }

    final yc = YieldController(
        'TableTreePartitionManager.streamRecordsByPrimaryKeyRange',
        checkInterval: 50);

    // One-step prefetch for the next leaf page in the chain.
    // This pipelines IO with per-record decoding work and improves large range scans
    // without changing storage interfaces or materializing large lists.
    final Map<String, Future<BTreeLeafPage>> prefetched =
        <String, Future<BTreeLeafPage>>{};
    Future<BTreeLeafPage> getLeaf(TreePagePtr p) {
      final k = keyOfPtr(p);
      final f = prefetched.remove(k);
      if (f != null) return f;
      return _readLeafPage(
        table,
        meta,
        p,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly,
      );
    }

    void schedulePrefetch(TreePagePtr p) {
      if (p.isNull) return;
      if (_dataStore.shouldAbortBackgroundScan) return;
      // Keep at most one prefetched page to avoid memory/IO bursts.
      if (prefetched.isNotEmpty) return;
      final k = keyOfPtr(p);
      prefetched[k] = _readLeafPage(
        table,
        meta,
        p,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly,
      );
    }

    Future<void> drainPrefetch() async {
      if (prefetched.isEmpty) return;
      final pending = prefetched.values.toList(growable: false);
      prefetched.clear();
      for (final f in pending) {
        try {
          await f;
        } catch (_) {}
      }
    }

    final visited = <int>{};
    int toKey(TreePagePtr p) =>
        PlatformByteData.packUint32Pair(p.partitionNo, p.pageNo);

    BTreeLeafPage? lastValidLeaf;
    TreePagePtr lastValidPtr = TreePagePtr.nullPtr;

    while (!ptr.isNull && remaining > 0) {
      if (_dataStore.shouldAbortBackgroundScan) {
        await drainPrefetch();
        return;
      }
      final k = toKey(ptr);
      if (visited.contains(k)) {
        Logger.warn(
          'B+Tree cycle detected during range scan for table ${table.tableName} at $ptr; terminating scan.',
        );
        await drainPrefetch();
        return;
      }
      visited.add(k);

      final y21 = yc.maybeYield();
      if (y21 != null) await y21;
      BTreeLeafPage leaf;
      try {
        leaf = await getLeaf(ptr);
      } catch (e) {
        // --- Self-Healing: Attempt to bypass broken/missing leaf via B-tree internal index ---
        if (!reverse &&
            lastValidLeaf != null &&
            lastValidLeaf.keys.isNotEmpty) {
          final probeKey = lastValidLeaf.highKey.isNotEmpty
              ? lastValidLeaf.highKey
              : Uint8List.fromList([...lastValidLeaf.keys.last, 0x00]);
          try {
            final healedPtr = await _locateLeafForKey(
              table,
              meta,
              probeKey,
              encryptionKey: encryptionKey,
              encryptionKeyId: encryptionKeyId,
              readFromFileOnly: readFromFileOnly,
            );
            if (!healedPtr.isNull &&
                healedPtr != ptr &&
                healedPtr != lastValidPtr &&
                !visited.contains(toKey(healedPtr))) {
              Logger.warn(
                'B+Tree self-healed leaf chain for table ${table.tableName}: bypassed broken leaf $ptr to $healedPtr.',
              );
              ptr = healedPtr;
              continue;
            }
          } catch (_) {}
        }
        Logger.warn(
          'Corrupted leaf page encountered during range scan for table ${table.tableName} at $ptr: $e; stopping scan.',
        );
        await drainPrefetch();
        return;
      }

      if (leaf.keys.isEmpty) {
        final nextTarget = reverse ? leaf.prev : leaf.next;
        if (nextTarget.isNull) break;
        ptr = nextTarget;
        continue;
      }

      lastValidLeaf = leaf;
      lastValidPtr = ptr;

      // Prefetch the next leaf page while decoding records in the current leaf.
      schedulePrefetch(reverse ? leaf.prev : leaf.next);

      if (!reverse) {
        // Find lowerBound for startKeyInclusive in first leaf only.
        int i = 0;
        if (startIndexInLeaf < 0) {
          int lo = 0, hi = leaf.keys.length;
          while (lo < hi) {
            final mid = (lo + hi) >> 1;
            if (MemComparableKey.compare(leaf.keys[mid], startKeyInclusive) <
                0) {
              lo = mid + 1;
            } else {
              hi = mid;
            }
          }
          i = lo;
          startIndexInLeaf = 0; // mark initialized
        }
        for (; i < leaf.keys.length && remaining > 0; i++) {
          final k = leaf.keys[i];
          if (endKeyExclusive.isNotEmpty &&
              MemComparableKey.compare(k, endKeyExclusive) >= 0) {
            return;
          }
          var decoded = _tryDecodeStoredRecordSync(
            leaf.values[i],
            fieldStruct,
          );
          decoded ??= await _decodeStoredRecord(
            table: table,
            meta: meta,
            storedValue: leaf.values[i],
            fieldStruct: fieldStruct,
            allowLegacyMigrationFallback: decodeSchema == null,
            primaryKeyBytes: k,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
          );
          if (decoded == null) continue;
          final pk = MemComparableKey.decodeLastText(k);
          final row = pk != null
              ? TableSchema.recordWithPrimaryKeyFirst(
                  schema.primaryKey, pk, decoded)
              : decoded;
          if (recordPredicate != null && !recordPredicate(row)) continue;
          yield row;
          remaining--;
        }
        ptr = leaf.next;
      } else {
        // Reverse: start from endKeyExclusive upper bound in first leaf.
        int i = leaf.keys.length - 1;
        if (startIndexInLeaf < 0 && endKeyExclusive.isNotEmpty) {
          int lo = 0, hi = leaf.keys.length;
          while (lo < hi) {
            final mid = (lo + hi) >> 1;
            if (MemComparableKey.compare(leaf.keys[mid], endKeyExclusive) < 0) {
              lo = mid + 1;
            } else {
              hi = mid;
            }
          }
          i = lo - 1;
          startIndexInLeaf = 0;
        }
        for (; i >= 0 && remaining > 0; i--) {
          final k = leaf.keys[i];
          if (MemComparableKey.compare(k, startKeyInclusive) < 0) return;
          if (endKeyExclusive.isNotEmpty &&
              MemComparableKey.compare(k, endKeyExclusive) >= 0) {
            continue;
          }
          var decoded = _tryDecodeStoredRecordSync(
            leaf.values[i],
            fieldStruct,
          );
          decoded ??= await _decodeStoredRecord(
            table: table,
            meta: meta,
            storedValue: leaf.values[i],
            fieldStruct: fieldStruct,
            allowLegacyMigrationFallback: decodeSchema == null,
            primaryKeyBytes: k,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
          );
          if (decoded == null) continue;
          final pk = MemComparableKey.decodeLastText(k);
          final row = pk != null
              ? TableSchema.recordWithPrimaryKeyFirst(
                  schema.primaryKey, pk, decoded)
              : decoded;
          if (recordPredicate != null && !recordPredicate(row)) continue;
          yield row;
          remaining--;
        }
        ptr = leaf.prev;
      }
    }
  }

  Future<List<Map<String, dynamic>>> scanRecordsByPrimaryKeyRange({
    required TableContext table,
    required Uint8List startKeyInclusive,
    required Uint8List endKeyExclusive,
    required bool reverse,
    required int? limit,
    bool Function(Map<String, dynamic>)? recordPredicate,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    TableSchema? decodeSchema,
    List<FieldStructure>? decodeFieldStructureOverride,
    bool readFromFileOnly = false,
    Set<String>? neededFields,
  }) async {
    final out = <Map<String, dynamic>>[];
    await forEachRecordByPrimaryKeyRange(
      table: table,
      startKeyInclusive: startKeyInclusive,
      endKeyExclusive: endKeyExclusive,
      reverse: reverse,
      limit: limit,
      recordPredicate: recordPredicate,
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
      decodeSchema: decodeSchema,
      decodeFieldStructureOverride: decodeFieldStructureOverride,
      readFromFileOnly: readFromFileOnly,
      neededFields: neededFields,
      onRecord: (r) {
        out.add(r);
        return true;
      },
    );
    return out;
  }

  Future<void> forEachRecordByPrimaryKeyRange({
    required TableContext table,
    required Uint8List startKeyInclusive,
    required Uint8List endKeyExclusive,
    required bool reverse,
    required int? limit,
    bool Function(Map<String, dynamic>)? recordPredicate,
    required bool Function(Map<String, dynamic> record) onRecord,
    bool decodeRecord = true,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    TableSchema? decodeSchema,
    List<FieldStructure>? decodeFieldStructureOverride,
    bool readFromFileOnly = false,
    Set<String>? neededFields,
  }) async {
    final schema = decodeSchema ??
        await _dataStore.tableMetaManager?.getTableSchema(table.tableUid);
    if (schema == null) return;
    final fieldStruct = await _resolveStorageFieldStructure(
      table: table,
      schema: schema,
      override: decodeFieldStructureOverride,
    );
    final meta =
        await _dataStore.tableDataManager.getTableDataMeta(table.tableUid);
    if (meta == null || (meta.btreeFirstLeaf).isNull) return;

    int remaining = (limit == null || limit <= 0) ? (1 << 30) : limit;

    TreePagePtr ptr;
    int startIndexInLeaf = -1;
    if (!reverse) {
      ptr = await _locateLeafForKey(table, meta, startKeyInclusive,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly);
      if (ptr.isNull) ptr = (meta.btreeFirstLeaf);
    } else {
      if (endKeyExclusive.isNotEmpty) {
        ptr = await _locateLeafForKey(table, meta, endKeyExclusive,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
            readFromFileOnly: readFromFileOnly);
        if (ptr.isNull) ptr = (meta.btreeLastLeaf);
      } else {
        ptr = await _locateRightmostLeafFast(table, meta,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
            readFromFileOnly: readFromFileOnly);
      }
    }

    final yc = YieldController(
        'TableTreePartitionManager.forEachRecordByPrimaryKeyRange',
        checkInterval: 50);

    // One-step prefetch for the next leaf page in the chain.
    final Map<String, Future<BTreeLeafPage>> prefetched =
        <String, Future<BTreeLeafPage>>{};
    Future<BTreeLeafPage> getLeaf(TreePagePtr p) {
      final k = keyOfPtr(p);
      final f = prefetched.remove(k);
      if (f != null) return f;
      return _readLeafPage(
        table,
        meta,
        p,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly,
      );
    }

    void schedulePrefetch(TreePagePtr p) {
      if (p.isNull) return;
      if (_dataStore.shouldAbortBackgroundScan) return;
      if (prefetched.isNotEmpty) return;
      final k = keyOfPtr(p);
      prefetched[k] = _readLeafPage(
        table,
        meta,
        p,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly,
      );
    }

    Future<void> drainPrefetch() async {
      if (prefetched.isEmpty) return;
      final pending = prefetched.values.toList(growable: false);
      prefetched.clear();
      for (final f in pending) {
        try {
          await f;
        } catch (_) {}
      }
    }

    final visited = <int>{};
    int toKey(TreePagePtr p) =>
        PlatformByteData.packUint32Pair(p.partitionNo, p.pageNo);

    BTreeLeafPage? lastValidLeaf;
    TreePagePtr lastValidPtr = TreePagePtr.nullPtr;

    while (!ptr.isNull && remaining > 0) {
      if (_dataStore.shouldAbortBackgroundScan) {
        await drainPrefetch();
        return;
      }
      final k = toKey(ptr);
      if (visited.contains(k)) {
        Logger.warn(
          'B+Tree cycle detected during range scan for table ${table.tableName} at $ptr; terminating scan.',
        );
        await drainPrefetch();
        return;
      }
      visited.add(k);

      final y22 = yc.maybeYield();
      if (y22 != null) await y22;
      BTreeLeafPage leaf;
      try {
        leaf = await getLeaf(ptr);
      } catch (e) {
        // --- Self-Healing: Attempt to bypass broken/missing leaf via B-tree internal index ---
        if (!reverse &&
            lastValidLeaf != null &&
            lastValidLeaf.keys.isNotEmpty) {
          final probeKey = lastValidLeaf.highKey.isNotEmpty
              ? lastValidLeaf.highKey
              : Uint8List.fromList([...lastValidLeaf.keys.last, 0x00]);
          try {
            final healedPtr = await _locateLeafForKey(
              table,
              meta,
              probeKey,
              encryptionKey: encryptionKey,
              encryptionKeyId: encryptionKeyId,
              readFromFileOnly: readFromFileOnly,
            );
            if (!healedPtr.isNull &&
                healedPtr != ptr &&
                healedPtr != lastValidPtr &&
                !visited.contains(toKey(healedPtr))) {
              Logger.warn(
                'B+Tree self-healed leaf chain for table ${table.tableName}: bypassed broken leaf $ptr to $healedPtr.',
              );
              ptr = healedPtr;
              continue;
            }
          } catch (_) {}
        }
        Logger.warn(
          'Corrupted leaf page encountered during range scan for table ${table.tableName} at $ptr: $e; stopping scan.',
        );
        await drainPrefetch();
        return;
      }

      if (leaf.keys.isEmpty) {
        final nextTarget = reverse ? leaf.prev : leaf.next;
        if (nextTarget.isNull) break;
        ptr = nextTarget;
        continue;
      }

      lastValidLeaf = leaf;
      lastValidPtr = ptr;

      schedulePrefetch(reverse ? leaf.prev : leaf.next);

      if (!reverse) {
        // Find lowerBound for startKeyInclusive in first leaf only.
        int i = 0;
        if (startIndexInLeaf < 0) {
          int lo = 0, hi = leaf.keys.length;
          while (lo < hi) {
            final mid = (lo + hi) >> 1;
            if (MemComparableKey.compare(leaf.keys[mid], startKeyInclusive) <
                0) {
              lo = mid + 1;
            } else {
              hi = mid;
            }
          }
          i = lo;
          startIndexInLeaf = 0; // mark initialized
        }
        for (; i < leaf.keys.length && remaining > 0; i++) {
          final y = yc.maybeYield();
          if (y != null) await y;

          final k = leaf.keys[i];
          if (endKeyExclusive.isNotEmpty &&
              MemComparableKey.compare(k, endKeyExclusive) >= 0) {
            return;
          }
          final pk = MemComparableKey.decodeLastText(k);
          Map<String, dynamic> row;
          if (decodeRecord) {
            var decoded = neededFields == null
                ? _tryDecodeStoredRecordSync(leaf.values[i], fieldStruct)
                : null;
            decoded ??= await _decodeStoredRecord(
              table: table,
              meta: meta,
              storedValue: leaf.values[i],
              fieldStruct: fieldStruct,
              allowLegacyMigrationFallback: decodeSchema == null,
              primaryKeyBytes: k,
              encryptionKey: encryptionKey,
              encryptionKeyId: encryptionKeyId,
              neededFields: neededFields,
            );
            if (decoded == null) continue;
            row = pk != null
                ? TableSchema.recordWithPrimaryKeyFirst(
                    schema.primaryKey, pk, decoded)
                : decoded;
          } else {
            if (pk == null) continue;
            row = {schema.primaryKey: pk};
          }
          if (recordPredicate != null && !recordPredicate(row)) continue;
          if (!onRecord(row)) return;
          remaining--;
        }
        ptr = leaf.next;
      } else {
        // Reverse: start from endKeyExclusive upper bound in first leaf.
        int i = leaf.keys.length - 1;
        if (startIndexInLeaf < 0 && endKeyExclusive.isNotEmpty) {
          int lo = 0, hi = leaf.keys.length;
          while (lo < hi) {
            final mid = (lo + hi) >> 1;
            if (MemComparableKey.compare(leaf.keys[mid], endKeyExclusive) < 0) {
              lo = mid + 1;
            } else {
              hi = mid;
            }
          }
          i = lo - 1;
          startIndexInLeaf = 0;
        }
        for (; i >= 0 && remaining > 0; i--) {
          final y = yc.maybeYield();
          if (y != null) await y;

          final k = leaf.keys[i];
          if (MemComparableKey.compare(k, startKeyInclusive) < 0) return;
          if (endKeyExclusive.isNotEmpty &&
              MemComparableKey.compare(k, endKeyExclusive) >= 0) {
            continue;
          }
          final pk = MemComparableKey.decodeLastText(k);
          Map<String, dynamic> row;
          if (decodeRecord) {
            var decoded = neededFields == null
                ? _tryDecodeStoredRecordSync(leaf.values[i], fieldStruct)
                : null;
            decoded ??= await _decodeStoredRecord(
              table: table,
              meta: meta,
              storedValue: leaf.values[i],
              fieldStruct: fieldStruct,
              allowLegacyMigrationFallback: decodeSchema == null,
              primaryKeyBytes: k,
              encryptionKey: encryptionKey,
              encryptionKeyId: encryptionKeyId,
              neededFields: neededFields,
            );
            if (decoded == null) continue;
            row = pk != null
                ? TableSchema.recordWithPrimaryKeyFirst(
                    schema.primaryKey, pk, decoded)
                : decoded;
          } else {
            if (pk == null) continue;
            row = {schema.primaryKey: pk};
          }
          if (recordPredicate != null && !recordPredicate(row)) continue;
          if (!onRecord(row)) return;
          remaining--;
        }
        ptr = leaf.prev;
      }
    }
  }
}

enum _OpType { put, del }

final class _TableOp {
  final String pk;
  final Uint8List pkBytes;
  final _OpType type;
  final Map<String, dynamic> record;

  /// True if this is a new insert (affects record count delta).
  final bool isInsert;
  _TableOp({
    required this.pk,
    required this.pkBytes,
    required this.type,
    required this.record,
    this.isInsert = false,
  });
}

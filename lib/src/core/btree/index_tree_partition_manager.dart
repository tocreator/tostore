import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../../handler/logger.dart';
import '../../handler/memcomparable.dart';
import '../../handler/platform_byte_data.dart';
import '../../model/data_block_entry.dart';
import '../../model/db_exception.dart';
import '../../model/global_config.dart';
import '../../model/index_search.dart';
import '../../model/meta_info.dart';
import '../../model/parallel_journal_entry.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/table_context.dart';
import '../../model/table_identity.dart';
import '../codec/meta_binary_codec.dart';
import '../compute/cpu_work_chunk.dart';
import '../compute/yield_controller.dart';
import '../engine/data_store_impl.dart';
import '../storage/storage_adapter.dart';
import '../storage/store_page.dart';
import '../txn/page_redo_log_codec.dart';
import 'btree_partition_engine.dart';
import 'tree_cache.dart';

/// New baseline implementation: paged global leaf-chain B+Tree per index.
///
/// Key/value format is defined by [IndexManager]:
/// - Unique index: key=tuple(fields...), value=[0][utf8(pk)]
/// - Non-unique index: key=tuple(fields..., pk), value=[0]
/// - Delete: value=[1] indicates removing that key
final class IndexTreePartitionManager {
  final DataStoreImpl _dataStore;
  StorageAdapter get _storage => _dataStore.storage;

  String keyOfPtr(TreePagePtr p) => '${p.partitionNo}:${p.pageNo}';

  // Instance-level page cache for read operations (cross-method calls)
  // Key format: [tableUid, indexUid, partitionNo, pageNo]
  // This cache significantly reduces IO reads for frequently accessed pages,
  // especially internal nodes which are shared across many queries.
  late final TreeCache<BTreeLeafPage> _leafPageCache;
  late final TreeCache<BTreeInternalPage> _internalPageCache;

  IndexTreePartitionManager(this._dataStore) {
    // Initialize page caches using memory manager quota
    final resourceManager = _dataStore.resourceManager;
    final indexCacheSize =
        resourceManager?.getIndexCacheSize() ?? (128 * 1024 * 1024);
    // Allocate 30% of index cache for B+Tree pages (15% for leaf, 15% for internal)
    final int pageCacheSize = (indexCacheSize * 0.30).toInt();
    final int leafCacheSize = (pageCacheSize * 0.50).toInt();
    final int internalCacheSize = pageCacheSize - leafCacheSize;

    _leafPageCache = TreeCache<BTreeLeafPage>(
      sizeCalculator: _estimateLeafPageSize,
      maxByteThreshold: leafCacheSize,
      minByteThreshold: 50 * 1024 * 1024, // 50MB minimum
      groupDepth: 2, // Group by [table.tableUid, indexUid]
      debugLabel: 'IndexLeafPageCache',
    );

    _internalPageCache = TreeCache<BTreeInternalPage>(
      sizeCalculator: _estimateInternalPageSize,
      maxByteThreshold: internalCacheSize,
      minByteThreshold: 50 * 1024 * 1024, // 50MB minimum
      groupDepth: 2, // Group by [table.tableUid, indexUid]
      debugLabel: 'IndexInternalPageCache',
    );
  }

  String _indexDisplayName(TableContext table, IndexUid indexUid) {
    final idx = _dataStore.tableMetaManager
        ?.findIndexSchemaByUid(table.schema, indexUid);
    return idx?.actualIndexName ?? 'index';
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
    } catch (e) {
      Logger.warn('Clear page cache failed', rawError: e);
    }
  }

  /// Clear page cache for a specific table
  void clearPageCacheForTable(TableContext table) {
    try {
      _leafPageCache.remove([table.tableUid]);
      _internalPageCache.remove([table.tableUid]);
    } catch (e) {
      Logger.warn('Clear page cache for table failed', rawError: e);
    }
  }

  /// Clear page cache for a specific index
  void clearPageCacheForIndex(TableContext table, IndexUid indexUid) {
    try {
      _leafPageCache.remove([table.tableUid, indexUid]);
      _internalPageCache.remove([table.tableUid, indexUid]);
    } catch (e) {
      Logger.warn('Clear page cache for index failed', rawError: e);
    }
  }

  /// Authoritative publish after writeChanges mutates a page.
  void _publishLeafPage(
    String tableUid,
    IndexUid indexUid,
    TreePagePtr ptr,
    BTreeLeafPage leaf,
  ) {
    if (ptr.isNull) return;
    _leafPageCache.putPoint4(
        tableUid, indexUid, ptr.partitionNo, ptr.pageNo, leaf);
  }

  void _publishInternalPage(
    String tableUid,
    IndexUid indexUid,
    TreePagePtr ptr,
    BTreeInternalPage page,
  ) {
    if (ptr.isNull) return;
    _internalPageCache.putPoint4(
        tableUid, indexUid, ptr.partitionNo, ptr.pageNo, page);
  }

  void _evictCachedPage(String tableUid, IndexUid indexUid, TreePagePtr ptr) {
    if (ptr.isNull) return;
    _leafPageCache.removePoint4(
        tableUid, indexUid, ptr.partitionNo, ptr.pageNo);
    _internalPageCache.removePoint4(
        tableUid, indexUid, ptr.partitionNo, ptr.pageNo);
  }

  /// File-read populate: never overwrite a page published by writeChanges.
  void _offerLeafPageFromFile(
    String tableUid,
    IndexUid indexUid,
    TreePagePtr ptr,
    BTreeLeafPage leaf,
  ) {
    if (ptr.isNull || leaf.keys.isEmpty) return;
    _leafPageCache.putIfAbsentPoint4(
        tableUid, indexUid, ptr.partitionNo, ptr.pageNo, leaf);
  }

  void _offerInternalPageFromFile(
    String tableUid,
    IndexUid indexUid,
    TreePagePtr ptr,
    BTreeInternalPage page,
  ) {
    if (ptr.isNull || page.children.isEmpty) return;
    _internalPageCache.putIfAbsentPoint4(
        tableUid, indexUid, ptr.partitionNo, ptr.pageNo, page);
  }

  /// Prewarm boundary leaf pages (first/last) for a B+Tree index.
  ///
  /// Returns an approximate number of bytes loaded into the page cache.
  Future<int> prewarmBoundaryPages(
    TableContext table,
    IndexUid indexUid, {
    IndexMeta? meta,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final tableUid = table.tableUid;
    final resolvedMeta = meta ??
        await _dataStore.indexManager?.getIndexMeta(table.tableUid, indexUid);
    if (resolvedMeta == null || resolvedMeta.btreeFirstLeaf.isNull) {
      return 0;
    }

    int loadedBytes = 0;
    final pageSize = _dataStore.configuredPageSize;
    final firstLeaf = resolvedMeta.btreeFirstLeaf;
    final lastLeaf = resolvedMeta.btreeLastLeaf;

    Future<void> prewarmLeaf(TreePagePtr ptr) async {
      if (ptr.isNull) return;
      final alreadyCached = _leafPageCache.containsPoint4(
          tableUid, indexUid, ptr.partitionNo, ptr.pageNo);
      await _readLeaf(
        table,
        indexUid,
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

  /// Get partition file path using the dirIndex from [TableContext].
  String _partitionFilePath(
    TableContext table,
    IndexUid indexUid,
    IndexMeta meta,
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
        .getIndexPartitionPathByContext(table, indexUid, partitionNo);
  }

  Future<BTreeLeafPage> _readLeaf(
    TableContext table,
    IndexUid indexUid,
    IndexMeta meta,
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
      final cached = _leafPageCache.getPoint4(
          table.tableUid, indexUid, ptr.partitionNo, ptr.pageNo);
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
        indexUid,
        meta,
        pNo,
        partitionCountOverride: partitionCountOverride,
      ),
      lookupInstanceCache: (p) => _leafPageCache.getPoint4(
          table.tableUid, indexUid, p.partitionNo, p.pageNo),
      offerFromFile: (p, leaf) =>
          _offerLeafPageFromFile(table.tableUid, indexUid, p, leaf),
      errorContext: () =>
          'index=${table.tableName}.${_indexDisplayName(table, indexUid)}',
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
      localCache: localCache,
      readFromFileOnly: readFromFileOnly,
    );
  }

  Future<BTreeInternalPage> _readInternal(
    TableContext table,
    IndexUid indexUid,
    IndexMeta meta,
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
      final cached = _internalPageCache.getPoint4(
          table.tableUid, indexUid, ptr.partitionNo, ptr.pageNo);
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
        indexUid,
        meta,
        pNo,
        partitionCountOverride: partitionCountOverride,
      ),
      lookupInstanceCache: (p) => _internalPageCache.getPoint4(
          table.tableUid, indexUid, p.partitionNo, p.pageNo),
      offerFromFile: (p, page) =>
          _offerInternalPageFromFile(table.tableUid, indexUid, p, page),
      errorContext: () =>
          'index=${table.tableName}.${_indexDisplayName(table, indexUid)}',
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
      localCache: localCache,
      readFromFileOnly: readFromFileOnly,
    );
  }

  TreePagePtr? _locateLeafForKeySync(
    TableContext table,
    IndexUid indexUid,
    IndexMeta meta,
    Uint8List keyBytes,
  ) {
    final root = meta.btreeRoot;
    if (root.isNull) return meta.btreeFirstLeaf;
    final height = meta.btreeHeight;
    if (height <= 0) return root;
    TreePagePtr cur = root;
    final tableUid = table.tableUid;
    for (int depth = height; depth > 0; depth--) {
      final node = _internalPageCache.getPoint4(
        tableUid,
        indexUid,
        cur.partitionNo,
        cur.pageNo,
      );
      if (node == null) return null; // Cache miss
      if (node.children.isEmpty) return meta.btreeFirstLeaf;
      final idx = node.childIndexForKey(keyBytes);
      if (idx < 0 || idx >= node.children.length) return meta.btreeFirstLeaf;
      cur = node.children[idx];
    }
    return cur;
  }

  Future<TreePagePtr> _locateLeafForKey(
    TableContext table,
    IndexUid indexUid,
    IndexMeta meta,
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
        readInternal: (cur) => _readInternal(
          table,
          indexUid,
          meta,
          cur,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        ),
        logContext: 'index ${indexUid.value} on ${table.tableName}',
      );

  Future<TreePagePtr> _locateRightmostLeafFast(
    TableContext table,
    IndexUid indexUid,
    IndexMeta meta, {
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    bool readFromFileOnly = false,
  }) =>
      BTreePartitionOps.locateRightmostLeafFast(
        root: meta.btreeRoot,
        firstLeaf: meta.btreeFirstLeaf,
        lastLeaf: meta.btreeLastLeaf,
        height: meta.btreeHeight,
        totalCount: meta.totalEntryCount,
        readLeaf: (cur) => _readLeaf(
          table,
          indexUid,
          meta,
          cur,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        ),
        readInternal: (cur) => _readInternal(
          table,
          indexUid,
          meta,
          cur,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        ),
        logContext: 'index ${indexUid.value} on ${table.tableName}',
      );

  /// Apply index deltas (put/delete) to paged tree.
  Future<void> writeChanges({
    required TableContext table,
    required IndexUid indexUid,
    required IndexMeta indexMeta,
    required List<DataBlockEntry> deltas,
    BatchContext? batchContext,
    int? concurrency,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final tableName = table.tableName;
    final tableUid = table.tableUid;
    final indexLogName = _indexDisplayName(table, indexUid);
    final sw = Stopwatch()..start();
    final totalDeltas = deltas.length;

    if (totalDeltas == 0) {
      return;
    }

    // Initialize meta with B+Tree fields if not present
    var meta = indexMeta;
    // Coalesce by key bytes (last-write-wins), then sort by key.
    final ops = <ByteKey, Uint8List>{};
    final yc = YieldController('IndexTreePartitionManager.writeChanges',
        checkInterval: 300);
    for (final d in deltas) {
      final y1 = yc.maybeYield();
      if (y1 != null) await y1;
      final key = ByteKey(d.key);
      final existing = ops[key];
      if (existing == null) {
        ops[key] = d.value;
        continue;
      }

      if (meta.isUnique) {
        final existingIsDelete = existing.isNotEmpty && existing[0] == 1;
        final incomingIsDelete = d.value.isNotEmpty && d.value[0] == 1;

        // Unique replacement in one flush batch is often encoded as:
        // put(newOwner) -> delete(oldOwner) on the same logical key.
        // The final state must keep the key present rather than deleted.
        if (!existingIsDelete && incomingIsDelete) {
          continue;
        }
      }

      ops[key] = d.value;
    }
    if (ops.isEmpty) return;

    final entries = ops.entries.toList(growable: false);
    await EngineCpuChunk.sortWithYield(
      entries,
      (a, b) => MemComparableKey.compare(a.key.bytes, b.key.bytes),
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
        indexUid,
        meta,
        pNo,
        partitionCountOverride: header.partitionCount,
      ),
      loadLeaf: (ptr, localCache) => _readLeaf(
        table,
        indexUid,
        meta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        localCache: localCache,
        partitionCountOverride: header.partitionCount,
      ),
      loadInternal: (ptr, localCache) => _readInternal(
        table,
        indexUid,
        meta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        localCache: localCache,
        partitionCountOverride: header.partitionCount,
      ),
      publishLeaf: (ptr, leaf) =>
          _publishLeafPage(tableUid, indexUid, ptr, leaf),
      publishInternal: (ptr, node) =>
          _publishInternalPage(tableUid, indexUid, ptr, node),
      evictCachedPage: (ptr) => _evictCachedPage(tableUid, indexUid, ptr),
      overflowLabel: 'Index $tableName.$indexLogName',
      batchContext: batchContext,
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
    );

    bool sawDelete = false;
    TreePagePtr? lastDeleteLeafPtr;
    TreePagePtr? curLeafPtr;
    BTreeLeafPage? curLeaf;

    for (final e in entries) {
      final y2 = yc.maybeYield();
      if (y2 != null) await y2;
      final keyBytes = e.key.bytes;
      final val = e.value;
      final isDelete = val.isNotEmpty && val[0] == 1;
      if (isDelete) sawDelete = true;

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

      if (isDelete) {
        final deleted = leaf.delete(keyBytes);
        if (!deleted) continue;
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
        final exists = leaf.find(keyBytes) != null;
        leaf.upsert(keyBytes, val);
        if (!exists) {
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

      final rightLeaf = leaf.split().right;
      final rightLeafPtr = await session.allocatePage();
      rightLeaf.prev = leafPtr;
      rightLeaf.next = leaf.next;
      final oldNext = leaf.next;
      leaf.next = rightLeafPtr;
      if (!oldNext.isNull) {
        final nextLeaf = await session.getLeaf(oldNext);
        nextLeaf.prev = rightLeafPtr;
        session.markLeafDirty(oldNext, nextLeaf);
      } else {
        header.lastLeaf = rightLeafPtr;
      }

      session.markLeafDirty(leafPtr, leaf);
      session.markLeafDirty(rightLeafPtr, rightLeaf);

      await session.insertSplitIntoParents(
        frames,
        leftHighKey: leaf.highKey,
        leftPtr: leafPtr,
        rightHighKey: rightLeaf.highKey,
        rightPtr: rightLeafPtr,
      );

      if (MemComparableKey.compare(leaf.highKey, keyBytes) < 0) {
        curLeafPtr = rightLeafPtr;
        curLeaf = rightLeaf;
      } else {
        curLeafPtr = leafPtr;
        curLeaf = leaf;
      }
    }

    if (sawDelete && lastDeleteLeafPtr != null && !lastDeleteLeafPtr.isNull) {
      try {
        _dataStore.compactionManager
            .enqueueIndex(table, indexUid, hint: lastDeleteLeafPtr);
      } catch (_) {}
    }

    final accumulatedRedoBytes = <Uint8List>[];
    final recordPageRedo = batchContext != null && batchContext.recordsPageRedo;

    final encodedCounts = await session.encodeDirtyPagesAndStage(
      recordPageRedo: recordPageRedo,
      redoTreeKind: PageRedoTreeKind.indexTree,
      tableUid: tableUid,
      indexUid: indexUid,
      accumulatedRedoBytes: accumulatedRedoBytes,
      ycLabel: 'IndexTreePartitionManager.writeChanges.stagePages',
    );

    final deltasSum = await session.stageNonZeroPartitionMetas(yc);
    final entriesDeltaSum = deltasSum.entriesDeltaSum;
    final sizeDeltaSum = deltasSum.sizeDeltaSum;

    final now = DateTime.now();
    final updatedMeta = meta.copyWith(
      btreeRoot: header.root,
      btreeFirstLeaf: header.firstLeaf,
      btreeLastLeaf: header.lastLeaf,
      btreeHeight: header.height,
      btreePartitionCount: header.partitionCount,
      btreeNextPageNo: header.nextPageNo,
      totalEntryCount: max(0, meta.totalEntryCount + entriesDeltaSum),
      totalSizeBytes: max(0, meta.totalSizeBytes + sizeDeltaSum),
      timestamps: Timestamps(created: meta.timestamps.created, modified: now),
    );
    _dataStore.tableDataManager.applyIndexOccupancyDelta(
      table,
      sizeDelta: sizeDeltaSum,
      entryDelta: entriesDeltaSum,
      indexUid: indexUid,
    );

    await session.stagePartition0Meta(
      globalBlob: TreeGlobalMetaBlobCodec.encode(
        TreeGlobalMetaKind.indexTree,
        IndexMetaCodec.encode(updatedMeta),
      ),
      recordPageRedo: recordPageRedo,
      redoTreeKind: PageRedoTreeKind.indexTree,
      tableUid: tableUid,
      indexUid: indexUid,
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
      label: 'IndexTreePartitionManager.writeChanges($tableName.$indexLogName)',
    );

    final indexManager = _dataStore.indexManager;
    if (indexManager != null) {
      await indexManager.mutateIndexMeta(
        table,
        indexUid,
        (_) => updatedMeta,
        flush: false,
        persistToDisk: false,
        batchContext: batchContext,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
      );
    }

    if (InternalConfig.showInternalLogs && totalDeltas > 0) {
      final targetPages = encodedCounts.leafPages + encodedCounts.internalPages;
      Logger.debug(
          'Index persistence: table=$tableName, partitions=${updatedMeta.btreePartitionCount}, index=$indexLogName, batchEntries=$totalDeltas, targetPages=$targetPages, totalEntryCount=${updatedMeta.totalEntryCount}, totalSize=${(updatedMeta.totalSizeBytes / 1024 / 1024).toStringAsFixed(2)}MB, cost=${sw.elapsedMilliseconds}ms');
    }
  }

  /// Background compaction: scan leaf chain and merge underfull adjacent siblings.
  /// Returns next cursor, or null when finished for now.
  Future<TreePagePtr?> compactLeafChain({
    required TableContext table,
    required IndexUid indexUid,
    TreePagePtr? startFrom,
    required int maxVisitedLeaves,
    required int maxMerges,
    BatchContext? batchContext,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final meta =
        await _dataStore.indexManager?.getIndexMeta(table.tableUid, indexUid);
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
      resolvePath: (pNo) => _partitionFilePath(table, indexUid, meta, pNo),
      readLeaf: (p) => _readLeaf(table, indexUid, meta, p,
          encryptionKey: encryptionKey, encryptionKeyId: encryptionKeyId),
      readInternal: (p) => _readInternal(table, indexUid, meta, p,
          encryptionKey: encryptionKey, encryptionKeyId: encryptionKeyId),
      publishLeaf: (p, leaf) =>
          _publishLeafPage(table.tableUid, indexUid, p, leaf),
      publishInternal: (p, node) =>
          _publishInternalPage(table.tableUid, indexUid, p, node),
      evictCachedPage: (p) => _evictCachedPage(table.tableUid, indexUid, p),
      encodeGlobalMetaBlob: () => TreeGlobalMetaBlobCodec.encode(
        TreeGlobalMetaKind.indexTree,
        IndexMetaCodec.encode(meta.copyWith(
          btreeRoot: header.root,
          btreeFirstLeaf: header.firstLeaf,
          btreeLastLeaf: header.lastLeaf,
          btreeHeight: header.height,
        )),
      ),
      ycLabel: 'IndexTreePartitionManager.compactLeafChain',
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
    await _dataStore.indexManager?.mutateIndexMeta(
      table,
      indexUid,
      (_) => compactedMeta,
      flush: false,
      persistToDisk: false,
    );

    return res.nextCursor;
  }

  IndexUid _effectiveIndexUid(IndexUid indexUid, IndexMeta meta) {
    return meta.indexUid.isNotEmpty ? meta.indexUid : indexUid;
  }

  /// Synchronous unique-index point lookup from resident B+Tree page cache only.
  ///
  /// Returns PK string on full cache hit; null on any cache miss.
  String? lookupUniquePrimaryKeyFromPageCacheSync({
    required TableContext table,
    required IndexUid indexUid,
    required Uint8List uniqueKey,
  }) {
    final meta =
        _dataStore.indexManager?.peekIndexMeta(table.tableUid, indexUid);
    if (meta == null || meta.btreeFirstLeaf.isNull) return null;

    final resolvedUid = _effectiveIndexUid(indexUid, meta);
    final leafPtr = _locateLeafForKeySync(table, resolvedUid, meta, uniqueKey);
    if (leafPtr == null || leafPtr.isNull) return null;

    final leaf = _leafPageCache.getPoint4(
      table.tableUid,
      resolvedUid,
      leafPtr.partitionNo,
      leafPtr.pageNo,
    );
    if (leaf == null) return null;

    final idx = leaf.find(uniqueKey);
    if (idx == null) return null;
    final v = leaf.values[idx];
    if (v.isEmpty || v[0] != 0 || v.length <= 1) return null;
    try {
      return utf8.decode(v.sublist(1), allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  /// Point lookup for unique index key. Returns PK string if exists.
  Future<String?> lookupUniquePrimaryKey({
    required TableContext table,
    required IndexUid indexUid,
    required IndexMeta meta,
    required Uint8List uniqueKey,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    bool readFromFileOnly = false,
  }) async {
    final resolvedUid = _effectiveIndexUid(indexUid, meta);
    final firstLeaf = meta.btreeFirstLeaf;
    if (firstLeaf.isNull) return null;
    var leafPtr = readFromFileOnly
        ? null
        : _locateLeafForKeySync(table, resolvedUid, meta, uniqueKey);
    leafPtr ??= await _locateLeafForKey(
      table,
      resolvedUid,
      meta,
      uniqueKey,
      encryptionKey: encryptionKey,
      encryptionKeyId: encryptionKeyId,
      readFromFileOnly: readFromFileOnly,
    );
    if (leafPtr.isNull) leafPtr = firstLeaf;
    final leaf = await _readLeaf(table, resolvedUid, meta, leafPtr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly);
    final idx = leaf.find(uniqueKey);
    if (idx == null) return null;
    final v = leaf.values[idx];
    if (v.isEmpty || v[0] != 0) return null;
    if (v.length <= 1) return null;
    try {
      final pk = utf8.decode(v.sublist(1), allowMalformed: true);
      return pk;
    } catch (_) {
      return null;
    }
  }

  /// Batch lookup PKs for unique index keys. Returns one PK per key (null if not found).
  /// Groups by leaf to minimize leaf reads; tree descent is still per-key.
  Future<List<String?>> lookupUniquePrimaryKeysBatch({
    required TableContext table,
    required IndexUid indexUid,
    required IndexMeta meta,
    required List<Uint8List> uniqueKeys,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    bool readFromFileOnly = false,
  }) async {
    final resolvedUid = _effectiveIndexUid(indexUid, meta);
    if (uniqueKeys.isEmpty) return const [];
    final firstLeaf = meta.btreeFirstLeaf;
    if (firstLeaf.isNull) {
      return List<String?>.filled(uniqueKeys.length, null, growable: false);
    }

    final tableUid = table.tableUid;
    final leafPtrToKeyIndices = <TreePagePtr, List<int>>{};
    final yc = YieldController(
      'IndexTreePartitionManager.lookupUniquePrimaryKeysBatch',
      checkInterval: 200,
    );

    for (int i = 0; i < uniqueKeys.length; i++) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final k = uniqueKeys[i];

      var leafPtr = readFromFileOnly
          ? null
          : _locateLeafForKeySync(table, resolvedUid, meta, k);
      leafPtr ??= await _locateLeafForKey(
        table,
        resolvedUid,
        meta,
        k,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly,
      );
      if (leafPtr.isNull) leafPtr = firstLeaf;
      leafPtrToKeyIndices.putIfAbsent(leafPtr, () => <int>[]).add(i);
    }

    final result =
        List<String?>.filled(uniqueKeys.length, null, growable: false);
    for (final entry in leafPtrToKeyIndices.entries) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final ptr = entry.key;

      BTreeLeafPage? leaf;
      if (!readFromFileOnly) {
        leaf = _leafPageCache.getPoint4(
          tableUid,
          resolvedUid,
          ptr.partitionNo,
          ptr.pageNo,
        );
      }
      leaf ??= await _readLeaf(
        table,
        resolvedUid,
        meta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly,
      );

      for (final idx in entry.value) {
        final key = uniqueKeys[idx];
        final slot = leaf.find(key);
        if (slot == null) continue;
        final v = leaf.values[slot];
        if (v.isEmpty || v[0] != 0 || v.length <= 1) continue;
        try {
          result[idx] = utf8.decode(v.sublist(1), allowMalformed: true);
        } catch (_) {}
      }
    }
    return result;
  }

  /// Batch existence check for unique keys (bool per key).
  Future<List<bool>> existsUniqueKeysBatch({
    required TableContext table,
    required IndexUid indexUid,
    required IndexMeta meta,
    required List<Uint8List> uniqueKeys,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final resolvedUid = _effectiveIndexUid(indexUid, meta);
    if (uniqueKeys.isEmpty) return const <bool>[];
    final firstLeaf = meta.btreeFirstLeaf;
    if (firstLeaf.isNull) {
      return List<bool>.filled(uniqueKeys.length, false, growable: false);
    }

    final tableUid = table.tableUid;
    final leafToKeys = <TreePagePtr, List<int>>{};
    final yc = YieldController(
      'IndexTreePartitionManager.existsUniqueKeysBatch',
      checkInterval: 200,
    );

    for (int i = 0; i < uniqueKeys.length; i++) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final k = uniqueKeys[i];

      var ptr = _locateLeafForKeySync(table, resolvedUid, meta, k);
      ptr ??= await _locateLeafForKey(
        table,
        resolvedUid,
        meta,
        k,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
      );
      final use = ptr.isNull ? firstLeaf : ptr;
      leafToKeys.putIfAbsent(use, () => <int>[]).add(i);
    }

    final out = List<bool>.filled(uniqueKeys.length, false, growable: false);
    for (final e in leafToKeys.entries) {
      final y10 = yc.maybeYield();
      if (y10 != null) await y10;
      final ptr = e.key;

      BTreeLeafPage? leaf = _leafPageCache.getPoint4(
        tableUid,
        resolvedUid,
        ptr.partitionNo,
        ptr.pageNo,
      );
      leaf ??= await _readLeaf(
        table,
        resolvedUid,
        meta,
        ptr,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
      );

      for (final idx in e.value) {
        final key = uniqueKeys[idx];
        out[idx] = leaf.find(key) != null;
      }
    }
    return out;
  }

  /// Range scan over index keys; returns primary keys.
  ///
  /// For non-unique indexes, PK is encoded as last component of key bytes.
  /// For unique indexes, PK is stored in value bytes.
  Future<IndexSearchResult> searchByKeyRange({
    required TableContext table,
    required IndexUid indexUid,
    required IndexMeta meta,
    required Uint8List startKeyInclusive,
    required Uint8List endKeyExclusive,
    bool reverse = false,
    int? limit,
    int? offset,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    bool readFromFileOnly = false,
  }) async {
    final resolvedUid = _effectiveIndexUid(indexUid, meta);
    final firstLeaf = meta.btreeFirstLeaf;
    if (firstLeaf.isNull) return IndexSearchResult.empty();

    int effectiveOffset = offset ?? 0;
    int remaining = (limit == null || limit <= 0) ? 1 << 30 : limit;
    final out = <String>[];
    final entriesOut = <IndexSearchEntry>[];
    Uint8List? lastKey;

    TreePagePtr leafPtr;
    if (reverse) {
      if (endKeyExclusive.isNotEmpty) {
        // Reverse scan with upper bound (or cursor): start near the upper bound.
        leafPtr = await _locateLeafForKey(
          table,
          resolvedUid,
          meta,
          endKeyExclusive,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        );
      } else {
        // Reverse scan from end (Infinity).
        // Fast path: trust meta.btreeLastLeaf when it still points to the
        // boundary leaf, and fall back to a full right-edge descent otherwise.
        leafPtr = await _locateRightmostLeafFast(
          table,
          resolvedUid,
          meta,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
          readFromFileOnly: readFromFileOnly,
        );
      }
    } else {
      // Forward scan: start at lower bound.
      leafPtr = await _locateLeafForKey(
        table,
        resolvedUid,
        meta,
        startKeyInclusive,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        readFromFileOnly: readFromFileOnly,
      );
    }

    if (leafPtr.isNull) leafPtr = firstLeaf;

    final yc = YieldController('IndexTreePartitionManager.searchByKeyRange',
        checkInterval: 50);

    // One-step prefetch for the next leaf page in the chain to pipeline IO.
    final Map<String, Future<BTreeLeafPage>> prefetched =
        <String, Future<BTreeLeafPage>>{};
    Future<BTreeLeafPage> getLeaf(TreePagePtr p) {
      final k = keyOfPtr(p);
      final f = prefetched.remove(k);
      if (f != null) return f;
      return _readLeaf(
        table,
        resolvedUid,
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
      prefetched[k] = _readLeaf(
        table,
        resolvedUid,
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

    while (!leafPtr.isNull && remaining > 0) {
      if (_dataStore.shouldAbortBackgroundScan) {
        await drainPrefetch();
        return IndexSearchResult(
          primaryKeys: out,
          entries: entriesOut.isEmpty ? null : entriesOut,
          lastKey: lastKey,
        );
      }
      final k = toKey(leafPtr);
      if (visited.contains(k)) {
        Logger.warn(
          'B+Tree cycle detected during index range scan for table ${table.tableName} index $indexUid at $leafPtr; terminating scan.',
        );
        await drainPrefetch();
        return IndexSearchResult(
          primaryKeys: out,
          entries: entriesOut.isEmpty ? null : entriesOut,
          lastKey: lastKey,
        );
      }
      visited.add(k);

      final y11 = yc.maybeYield();
      if (y11 != null) await y11;
      BTreeLeafPage leaf;
      try {
        leaf = await getLeaf(leafPtr);
      } catch (e) {
        // --- Self-Healing: Attempt to bypass broken/missing leaf via index internal tree ---
        if (!reverse &&
            lastValidLeaf != null &&
            lastValidLeaf.keys.isNotEmpty) {
          final probeKey = lastValidLeaf.highKey.isNotEmpty
              ? lastValidLeaf.highKey
              : Uint8List.fromList([...lastValidLeaf.keys.last, 0x00]);
          try {
            final healedPtr = await _locateLeafForKey(
              table,
              resolvedUid,
              meta,
              probeKey,
              encryptionKey: encryptionKey,
              encryptionKeyId: encryptionKeyId,
              readFromFileOnly: readFromFileOnly,
            );
            if (!healedPtr.isNull &&
                healedPtr != leafPtr &&
                healedPtr != lastValidPtr &&
                !visited.contains(toKey(healedPtr))) {
              Logger.warn(
                'B+Tree self-healed index leaf chain for table ${table.tableName} index $indexUid: bypassed broken leaf $leafPtr to $healedPtr.',
              );
              leafPtr = healedPtr;
              continue;
            }
          } catch (_) {}
        }
        Logger.warn(
          'Corrupted leaf page encountered during index range scan for table ${table.tableName} index $indexUid at $leafPtr: $e; stopping scan.',
        );
        await drainPrefetch();
        return IndexSearchResult(
          primaryKeys: out,
          entries: entriesOut.isEmpty ? null : entriesOut,
          lastKey: lastKey,
        );
      }

      if (leaf.keys.isEmpty) {
        final nextTarget = reverse ? leaf.prev : leaf.next;
        if (nextTarget.isNull) break;
        leafPtr = nextTarget;
        continue;
      }

      lastValidLeaf = leaf;
      lastValidPtr = leafPtr;

      schedulePrefetch(reverse ? leaf.prev : leaf.next);

      // Determine scan direction and starting position in leaf.
      int i;
      if (!reverse) {
        i = 0;
        // lowerBound for startKeyInclusive
        int lo = 0, hi = leaf.keys.length;
        while (lo < hi) {
          final mid = (lo + hi) >> 1;
          if (MemComparableKey.compare(leaf.keys[mid], startKeyInclusive) < 0) {
            lo = mid + 1;
          } else {
            hi = mid;
          }
        }
        i = lo;
        for (; i < leaf.keys.length && remaining > 0; i++) {
          final k = leaf.keys[i];
          if (endKeyExclusive.isNotEmpty &&
              MemComparableKey.compare(k, endKeyExclusive) >= 0) {
            return IndexSearchResult(primaryKeys: out, lastKey: lastKey);
          }
          if (effectiveOffset > 0) {
            effectiveOffset--;
            continue;
          }
          final pk = _extractPk(meta, k, leaf.values[i]);
          if (pk != null) {
            final keyCopy = Uint8List.fromList(k);
            out.add(pk);
            entriesOut.add(IndexSearchEntry(primaryKey: pk, keyBytes: keyCopy));
            lastKey = keyCopy;
            remaining--;
          }
        }
        leafPtr = leaf.next;
      } else {
        i = leaf.keys.length - 1;
        for (; i >= 0 && remaining > 0; i--) {
          final k = leaf.keys[i];
          if (MemComparableKey.compare(k, startKeyInclusive) < 0) {
            return IndexSearchResult(primaryKeys: out, lastKey: lastKey);
          }
          if (endKeyExclusive.isNotEmpty &&
              MemComparableKey.compare(k, endKeyExclusive) >= 0) {
            continue;
          }
          if (effectiveOffset > 0) {
            effectiveOffset--;
            continue;
          }
          final pk = _extractPk(meta, k, leaf.values[i]);
          if (pk != null) {
            final keyCopy = Uint8List.fromList(k);
            out.add(pk);
            entriesOut.add(IndexSearchEntry(primaryKey: pk, keyBytes: keyCopy));
            lastKey = keyCopy;
            remaining--;
          }
        }
        leafPtr = leaf.prev;
      }
    }

    return IndexSearchResult(
      primaryKeys: out,
      entries: entriesOut.isEmpty ? null : entriesOut,
      lastKey: lastKey,
    );
  }

  String? _extractPk(IndexMeta meta, Uint8List key, Uint8List value) {
    if (meta.isUnique) {
      if (value.isEmpty || value[0] != 0) return null;
      if (value.length <= 1) return null;
      try {
        return utf8.decode(value.sublist(1), allowMalformed: true);
      } catch (_) {
        return null;
      }
    }
    final res = MemComparableKey.splitLastComponent(key);
    return res.lastText;
  }

  /// Decode all index entries in key order for full-cache prewarming.
  ///
  /// WARNING: This is inherently a full scan; only used when user explicitly
  /// calls `IndexManager.prewarmIndexDataCache`.
  Future<List<DecodedIndexEntry>> getAllDecodedEntries({
    required TableContext table,
    required IndexUid indexUid,
    required IndexMeta meta,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final resolvedUid = _effectiveIndexUid(indexUid, meta);
    final firstLeaf = meta.btreeFirstLeaf;
    if (firstLeaf.isNull) return const <DecodedIndexEntry>[];

    final out = <DecodedIndexEntry>[];
    var ptr = firstLeaf;
    final yc = YieldController('IndexTreePartitionManager.getAllDecodedEntries',
        checkInterval: 50);
    final visited = <int>{};
    int toKey(TreePagePtr p) =>
        PlatformByteData.packUint32Pair(p.partitionNo, p.pageNo);

    while (!ptr.isNull) {
      final k = toKey(ptr);
      if (visited.contains(k)) {
        Logger.warn(
          'Index B+Tree cycle detected in leaf chain for index ${indexUid.value} on table ${table.tableName} at $ptr; terminating traversal.',
        );
        break;
      }
      visited.add(k);

      final y12 = yc.maybeYield();
      if (y12 != null) await y12;
      BTreeLeafPage leaf;
      try {
        leaf = await _readLeaf(table, resolvedUid, meta, ptr,
            encryptionKey: encryptionKey, encryptionKeyId: encryptionKeyId);
      } catch (e) {
        Logger.warn(
          'Corrupted index leaf page encountered for index ${indexUid.value} on table ${table.tableName} at $ptr: $e; stopping traversal.',
        );
        break;
      }

      for (int i = 0; i < leaf.keys.length; i++) {
        final y13 = yc.maybeYield();
        if (y13 != null) await y13;
        final key = leaf.keys[i];
        final v = leaf.values[i];
        final pk = _extractPk(meta, key, v);
        if (pk == null || pk.isEmpty) continue;
        final comps = MemComparableKey.decodeTuple(key);
        if (comps.isEmpty) continue;
        // Non-unique: last component is PK; strip it from key components.
        final keyComps =
            meta.isUnique ? comps : comps.sublist(0, comps.length - 1);
        out.add(DecodedIndexEntry(keyComponents: keyComps, pk: pk));
      }
      ptr = leaf.next;
    }
    return out;
  }
}

final class DecodedIndexEntry {
  final List<Object?> keyComponents;
  final String pk;
  const DecodedIndexEntry({required this.keyComponents, required this.pk});
}

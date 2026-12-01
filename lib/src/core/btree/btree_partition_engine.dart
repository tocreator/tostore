import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../handler/logger.dart';
import '../../handler/parallel_processor.dart';
import '../../interface/storage_interface.dart';
import '../../model/data_store_config.dart';
import '../../model/db_exception.dart';
import '../../model/encoder_config.dart';
import '../../model/meta_info.dart';
import '../../model/parallel_journal_entry.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/table_identity.dart';
import '../codec/meta_binary_codec.dart';
import '../compute/btree_page_encode_batch_runner.dart';
import '../compute/compute_tasks.dart';
import '../compute/workload_scheduler.dart';
import '../compute/yield_controller.dart';
import '../engine/data_store_impl.dart';
import '../storage/storage_adapter.dart';
import '../storage/store_page.dart';
import '../txn/page_redo_log_codec.dart';

/// Shared mutable per-partition write statistics used by both table and index
/// B+Tree partition managers during [BTreeWriteSession] and leaf compaction.
final class BTreePartitionStats {
  String? path;
  bool dirEnsured = false;
  bool headerLoaded = false;
  bool alreadyDurableForBatch = false;
  int oldTotalEntries = 0;
  int oldFileSizeInBytes = 0;
  int oldFreeListHeadPageNo = -1;
  int oldFreePageCount = 0;
  BatchKey64 oldFlushBatchKey = BatchKey64.zero;
  BatchKey64 oldMaintBatchKey = BatchKey64.zero;
  int freeListHeadPageNo = -1;
  int freePageCount = 0;
  int entriesDelta = 0;
  int maxPageNoWritten = 0;
}

/// Parent descent frame used during B+Tree splits and sibling merges.
final class BTreeParentFrame {
  final TreePagePtr ptr;
  final BTreeInternalPage node;
  final int childIndex;

  BTreeParentFrame({
    required this.ptr,
    required this.node,
    required this.childIndex,
  });
}

/// Mutable tree header pointers manipulated inside one write/compaction session
/// to avoid per-page-allocation metadata copyWith churn.
final class BTreeHeaderState {
  TreePagePtr root;
  TreePagePtr firstLeaf;
  TreePagePtr lastLeaf;
  int height;
  int partitionCount;
  int nextPageNo;

  BTreeHeaderState({
    required this.root,
    required this.firstLeaf,
    required this.lastLeaf,
    required this.height,
    required this.partitionCount,
    required this.nextPageNo,
  });
}

/// Shared stateless B+Tree page I/O, descent, redo-log and compaction utilities
/// reused by both `TableTreePartitionManager` and `IndexTreePartitionManager`.
abstract final class BTreePartitionOps {
  static const int firstDataPageNo = 1;

  static String keyOfPtr(TreePagePtr ptr) => '${ptr.partitionNo}:${ptr.pageNo}';

  static Uint8List aad(TreePagePtr ptr, StorePageType type) {
    final bd = ByteData(9);
    bd.setInt32(0, ptr.partitionNo, Endian.little);
    bd.setInt32(4, ptr.pageNo, Endian.little);
    bd.setUint8(8, type.index);
    return bd.buffer.asUint8List();
  }

  static Future<BTreeLeafPage> readLeafPage({
    required DataStoreImpl dataStore,
    required StorageAdapter storage,
    required int partitionCount,
    required TreePagePtr ptr,
    required String Function(int partitionNo) resolvePath,
    required BTreeLeafPage? Function(TreePagePtr ptr) lookupInstanceCache,
    required void Function(TreePagePtr ptr, BTreeLeafPage page) offerFromFile,
    required String Function() errorContext,
    ResultType corruptResultType = ResultType.engError,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    Map<String, BTreeLeafPage>? localCache,
    bool readFromFileOnly = false,
  }) async {
    if (ptr.isNull) return BTreeLeafPage.empty();

    if (localCache != null) {
      final cached = localCache[keyOfPtr(ptr)];
      if (cached != null) return cached;
    }

    final instanceCached = lookupInstanceCache(ptr);
    if (instanceCached != null) {
      if (localCache != null) {
        localCache[keyOfPtr(ptr)] = instanceCached;
      }
      return instanceCached;
    }

    if (ptr.partitionNo < 0 || ptr.partitionNo >= partitionCount) {
      return BTreeLeafPage.empty();
    }
    final pageSize = dataStore.configuredPageSize;
    final filePath = resolvePath(ptr.partitionNo);
    final offset = ptr.pageNo * pageSize;
    final raw = await storage.readAsBytesAt(filePath, offset, length: pageSize);
    if (raw.isEmpty) return BTreeLeafPage.empty();

    try {
      final parsed = StorePageIO.parsePageBytes(raw);
      if (parsed.type == StorePageType.free ||
          parsed.type != StorePageType.leaf) {
        return BTreeLeafPage.empty();
      }
      final payload = StorePageCodec.decodePayload(
        parsed.encodedPayload,
        encryptionManager: dataStore.encryptionManager,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        aad: aad(ptr, parsed.type),
      );
      final leaf =
          BTreeLeafPage.tryDecodePayload(payload) ?? BTreeLeafPage.empty();
      if (leaf.keys.isNotEmpty) {
        if (localCache != null) {
          localCache[keyOfPtr(ptr)] = leaf;
        }
        if (!readFromFileOnly) {
          offerFromFile(ptr, leaf);
        }
      }
      return leaf;
    } catch (e) {
      throw DbException.forceWrap(
        e,
        forceType: corruptResultType,
        message:
            'Corrupted B+Tree leaf page: ${errorContext()} ptr=$ptr path=$filePath offset=$offset err=$e',
      );
    }
  }

  static Future<BTreeInternalPage> readInternalPage({
    required DataStoreImpl dataStore,
    required StorageAdapter storage,
    required int partitionCount,
    required TreePagePtr ptr,
    required String Function(int partitionNo) resolvePath,
    required BTreeInternalPage? Function(TreePagePtr ptr) lookupInstanceCache,
    required void Function(TreePagePtr ptr, BTreeInternalPage page)
        offerFromFile,
    required String Function() errorContext,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
    Map<String, BTreeInternalPage>? localCache,
    bool readFromFileOnly = false,
  }) async {
    if (ptr.isNull) return BTreeInternalPage.empty();

    if (localCache != null) {
      final cached = localCache[keyOfPtr(ptr)];
      if (cached != null) return cached;
    }

    final instanceCached = lookupInstanceCache(ptr);
    if (instanceCached != null) {
      if (localCache != null) {
        localCache[keyOfPtr(ptr)] = instanceCached;
      }
      return instanceCached;
    }

    if (ptr.partitionNo < 0 || ptr.partitionNo >= partitionCount) {
      return BTreeInternalPage.empty();
    }
    final pageSize = dataStore.configuredPageSize;
    final filePath = resolvePath(ptr.partitionNo);
    final offset = ptr.pageNo * pageSize;
    final raw = await storage.readAsBytesAt(filePath, offset, length: pageSize);
    if (raw.isEmpty) return BTreeInternalPage.empty();

    try {
      final parsed = StorePageIO.parsePageBytes(raw);
      if (parsed.type == StorePageType.free ||
          parsed.type != StorePageType.internal) {
        return BTreeInternalPage.empty();
      }
      final payload = StorePageCodec.decodePayload(
        parsed.encodedPayload,
        encryptionManager: dataStore.encryptionManager,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        aad: aad(ptr, parsed.type),
      );
      final page = BTreeInternalPage.tryDecodePayload(payload) ??
          BTreeInternalPage.empty();
      if (page.children.isNotEmpty) {
        if (localCache != null) {
          localCache[keyOfPtr(ptr)] = page;
        }
        if (!readFromFileOnly) {
          offerFromFile(ptr, page);
        }
      }
      return page;
    } catch (e) {
      throw DbException.forceWrap(
        e,
        forceType: ResultType.engError,
        message:
            'Corrupted B+Tree internal page: ${errorContext()} ptr=$ptr path=$filePath offset=$offset err=$e',
      );
    }
  }

  static Future<TreePagePtr> locateLeafForKey({
    required TreePagePtr root,
    required TreePagePtr firstLeaf,
    required int height,
    required Uint8List keyBytes,
    required Future<BTreeInternalPage> Function(TreePagePtr ptr) readInternal,
    required String logContext,
  }) async {
    if (root.isNull) return firstLeaf;
    if (height <= 0) return root;
    TreePagePtr cur = root;
    for (int depth = height; depth > 0; depth--) {
      try {
        final node = await readInternal(cur);
        if (node.children.isEmpty) return firstLeaf;
        final idx = node.childIndexForKey(keyBytes);
        if (idx < 0 || idx >= node.children.length) return firstLeaf;
        cur = node.children[idx];
      } catch (e) {
        Logger.warn(
          'Failed to descend internal node ($logContext) at $cur: $e; falling back to first leaf.',
        );
        return firstLeaf;
      }
    }
    return cur;
  }

  static Future<TreePagePtr> locateRightmostLeaf({
    required TreePagePtr root,
    required TreePagePtr firstLeaf,
    required TreePagePtr lastLeaf,
    required int height,
    required Future<BTreeInternalPage> Function(TreePagePtr ptr) readInternal,
    required String logContext,
  }) async {
    if (root.isNull) return lastLeaf;
    if (height <= 0) return root;
    TreePagePtr cur = root;
    for (int depth = height; depth > 0; depth--) {
      try {
        final node = await readInternal(cur);
        if (node.children.isEmpty) return lastLeaf;
        cur = node.children.last;
      } catch (e) {
        Logger.warn(
          'Failed to descend rightmost internal node ($logContext) at $cur: $e; falling back to last leaf.',
        );
        return lastLeaf.isNull ? firstLeaf : lastLeaf;
      }
    }
    return cur;
  }

  static Future<TreePagePtr> locateRightmostLeafFast({
    required TreePagePtr root,
    required TreePagePtr firstLeaf,
    required TreePagePtr lastLeaf,
    required int height,
    required int totalCount,
    required Future<BTreeLeafPage> Function(TreePagePtr ptr) readLeaf,
    required Future<BTreeInternalPage> Function(TreePagePtr ptr) readInternal,
    required String logContext,
  }) async {
    if (root.isNull) return lastLeaf;
    if (height <= 0) return root;
    if (!lastLeaf.isNull) {
      try {
        final leaf = await readLeaf(lastLeaf);
        final looksValid = leaf.next.isNull &&
            (leaf.keys.isNotEmpty || !leaf.prev.isNull || totalCount <= 0);
        if (looksValid) return lastLeaf;
      } catch (_) {}
    }
    return locateRightmostLeaf(
      root: root,
      firstLeaf: firstLeaf,
      lastLeaf: lastLeaf,
      height: height,
      readInternal: readInternal,
      logContext: logContext,
    );
  }

  static Future<void> appendPageRedoChunks({
    required DataStoreImpl dataStore,
    required StorageAdapter storage,
    required BatchContext? batchContext,
    required List<Uint8List> chunks,
  }) async {
    if (chunks.isEmpty ||
        batchContext == null ||
        !batchContext.recordsPageRedo) {
      return;
    }
    final redoPath = dataStore.pathManager.getPageRedoLogPath(
      batchContext.batchId,
      spaceName: dataStore.currentSpaceName,
    );
    await storage.ensureDirectoryExists(p.dirname(redoPath));
    final Uint8List merged;
    if (chunks.length == 1) {
      merged = chunks.first;
    } else {
      int totalLen = 0;
      for (int i = 0; i < chunks.length; i++) {
        totalLen += chunks[i].length;
      }
      merged = Uint8List(totalLen);
      int offset = 0;
      for (int i = 0; i < chunks.length; i++) {
        final b = chunks[i];
        merged.setRange(offset, offset + b.length, b);
        offset += b.length;
      }
    }
    await storage.appendBytes(
      redoPath,
      PageRedoLogCodec.wrapChunk(merged),
      flush: true,
    );
  }

  static Future<void> flushStagedFiles({
    required DataStoreImpl dataStore,
    required StorageAdapter storage,
    required Map<String, Map<int, Uint8List>> staged,
    required Map<int, BTreePartitionStats> partitionStats,
    required BatchContext? batchContext,
    required int? concurrency,
    required String label,
  }) async {
    if (staged.isEmpty) return;
    final flushYc = YieldController('$label.flushFiles', checkInterval: 20);
    final scheduler = dataStore.workloadScheduler;
    final workloadType = (batchContext?.batchType == BatchType.maintenance)
        ? WorkloadType.maintenance
        : WorkloadType.flush;

    final tasks = <Future<void> Function()>[];
    for (final e in staged.entries) {
      final y = flushYc.maybeYield();
      if (y != null) await y;
      final filePath = e.key;
      bool durable = false;
      for (final s in partitionStats.values) {
        if (s.path == filePath && s.alreadyDurableForBatch) {
          durable = true;
          break;
        }
      }
      if (durable) continue;

      final offsets = e.value.keys.toList(growable: false)..sort();
      if (offsets.isEmpty) continue;
      final writes = <ByteWrite>[
        for (int i = 0; i < offsets.length; i++)
          ByteWrite(offset: offsets[i], bytes: e.value[offsets[i]]!),
      ];
      tasks.add(() async {
        await storage.writeManyAsBytesAt(filePath, writes, flush: false);
        await storage.flushFile(filePath);
      });
    }

    if (tasks.isEmpty) return;
    if (scheduler.globalMax <= 0 || tasks.length <= 1) {
      for (int i = 0; i < tasks.length; i++) {
        final y = flushYc.maybeYield();
        if (y != null) await y;
        await tasks[i]();
      }
      return;
    }

    final int requested = (concurrency != null && concurrency > 0)
        ? min(concurrency, tasks.length)
        : min(scheduler.capacityTokens(workloadType), tasks.length);
    WorkloadLease? lease;
    try {
      lease = await scheduler.acquire(
        workloadType,
        requestedTokens: requested,
        minTokens: 1,
        label: '$label.flushFiles',
      );
      final int ioConcurrency = min(tasks.length, max(1, lease.tokens));
      await ParallelProcessor.execute<void>(
        tasks,
        concurrency: ioConcurrency,
        label: '$label.flushFiles',
        continueOnError: false,
      );
    } finally {
      lease?.release();
    }
  }

  /// Shared background leaf-chain compaction core for both table and index B+Trees.
  /// Returns `(mergedCount, nextCursor)`.
  static Future<({int merged, TreePagePtr? nextCursor})> compactLeafChainCore({
    required DataStoreImpl dataStore,
    required StorageAdapter storage,
    required BTreeHeaderState header,
    required TreePagePtr startPtr,
    required int maxVisitedLeaves,
    required int maxMerges,
    required String Function(int partitionNo) resolvePath,
    required Future<BTreeLeafPage> Function(TreePagePtr ptr) readLeaf,
    required Future<BTreeInternalPage> Function(TreePagePtr ptr) readInternal,
    required void Function(TreePagePtr ptr, BTreeLeafPage page) publishLeaf,
    required void Function(TreePagePtr ptr, BTreeInternalPage page)
        publishInternal,
    required void Function(TreePagePtr ptr) evictCachedPage,
    required Uint8List Function() encodeGlobalMetaBlob,
    required String ycLabel,
    BatchContext? batchContext,
    Uint8List? encryptionKey,
    int? encryptionKeyId,
  }) async {
    final pageSize = dataStore.configuredPageSize;
    final staged = <String, Map<int, Uint8List>>{};
    final partitionStats = <int, BTreePartitionStats>{};

    BTreePartitionStats getStats(int pNo) =>
        partitionStats.putIfAbsent(pNo, BTreePartitionStats.new);

    void stageWrite(String filePath, int offset, Uint8List bytes) {
      staged.putIfAbsent(filePath, () => <int, Uint8List>{})[offset] = bytes;
    }

    Future<void> ensureHeaderLoaded(int pNo) async {
      final s = getStats(pNo);
      if (s.headerLoaded) return;
      s.path ??= resolvePath(pNo);
      try {
        final raw0 = await storage.readAsBytesAt(s.path!, 0, length: pageSize);
        if (raw0.isNotEmpty) {
          final local =
              dataStore.treeMetaPageService.parsePartitionLocalFromPageBytes(
            raw0,
            partitionNo: pNo,
            pageType: StorePageType.meta,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
          );
          if (local != null) {
            s.oldFileSizeInBytes = local.totalSizeBytes;
            s.oldTotalEntries = local.totalEntryCount;
            s.oldFlushBatchKey = local.flushBatchKey;
            s.oldMaintBatchKey = local.maintenanceBatchKey;
            s.freeListHeadPageNo = local.freeListHeadPageNo;
            s.freePageCount = local.freePageCount;
          }
        }
      } catch (_) {
      } finally {
        s.headerLoaded = true;
      }
    }

    Future<void> pushFree(TreePagePtr pagePtr) async {
      if (pagePtr.pageNo <= 0) return;
      evictCachedPage(pagePtr);
      await ensureHeaderLoaded(pagePtr.partitionNo);
      final s = getStats(pagePtr.partitionNo);
      s.path ??= resolvePath(pagePtr.partitionNo);
      if (!s.dirEnsured) {
        await storage.ensureDirectoryExists(p.dirname(s.path!));
        s.dirEnsured = true;
      }
      final freeBytes = StorePageIO.buildPageBytes(
        type: StorePageType.free,
        encodedPayload:
            FreePage(nextFreePageNo: s.freeListHeadPageNo).encodePayload(),
        pageSize: pageSize,
      );
      stageWrite(s.path!, pagePtr.pageNo * pageSize, freeBytes);
      s.freeListHeadPageNo = pagePtr.pageNo;
      s.freePageCount += 1;
      s.maxPageNoWritten = max(s.maxPageNoWritten, pagePtr.pageNo);
    }

    Uint8List encodePageBytes(
        TreePagePtr ptr, StorePageType type, Uint8List plain) {
      final enc = StorePageCodec.encodePayload(
        plain,
        config: dataStore.config,
        encryptionManager: dataStore.encryptionManager,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
        aad: aad(ptr, type),
      );
      return StorePageIO.buildPageBytes(
        type: type,
        encodedPayload: enc,
        pageSize: pageSize,
      );
    }

    final int underfullThreshold = (pageSize * 0.25).floor();
    int visited = 0;
    int merged = 0;
    TreePagePtr ptr = startPtr;
    final yc = YieldController(ycLabel, checkInterval: 30);

    while (!ptr.isNull && visited < maxVisitedLeaves && merged < maxMerges) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final leaf = await readLeaf(ptr);
      visited++;
      if (leaf.keys.isEmpty) {
        ptr = leaf.next;
        continue;
      }
      final used = leaf.estimatePayloadSize();
      if (used <= 0 || used >= underfullThreshold) {
        ptr = leaf.next;
        continue;
      }

      // Descend to locate parent frame
      final frames = <BTreeParentFrame>[];
      TreePagePtr located = header.root;
      if (header.height > 0) {
        for (int depth = header.height; depth > 0; depth--) {
          final node = await readInternal(located);
          if (node.children.isEmpty) {
            frames.clear();
            located = header.firstLeaf;
            break;
          }
          final idx = node.childIndexForKey(leaf.keys.first);
          if (idx < 0 || idx >= node.children.length) {
            frames.clear();
            located = header.firstLeaf;
            break;
          }
          frames
              .add(BTreeParentFrame(ptr: located, node: node, childIndex: idx));
          located = node.children[idx];
        }
      }
      if (located != ptr || frames.isEmpty) {
        ptr = leaf.next;
        continue;
      }

      final parentFrame = frames.last;
      final parent = parentFrame.node;
      final i = parentFrame.childIndex;
      if (i + 1 >= parent.children.length) {
        ptr = leaf.next;
        continue;
      }
      final rightPtr = parent.children[i + 1];
      if (rightPtr.isNull) {
        ptr = leaf.next;
        continue;
      }
      final right = await readLeaf(rightPtr);
      if (right.keys.isEmpty) {
        ptr = leaf.next;
        continue;
      }

      final mergedLeaf = BTreeLeafPage(
        prev: leaf.prev,
        next: right.next,
        highKey: right.highKey,
        keys: <Uint8List>[...leaf.keys, ...right.keys],
        values: <Uint8List>[...leaf.values, ...right.values],
      );
      if (!StorePageSizer.fitsInPage(
        pageSize: pageSize,
        plainPayloadLen: mergedLeaf.estimatePayloadSize(),
        config: dataStore.config,
        encryptionManager: dataStore.encryptionManager,
        encryptionKeyId: encryptionKeyId,
      )) {
        ptr = leaf.next;
        continue;
      }

      leaf.keys.addAll(right.keys);
      leaf.values.addAll(right.values);
      leaf.highKey = right.highKey;
      final oldRightNext = right.next;
      leaf.next = oldRightNext;

      if (!oldRightNext.isNull) {
        final nextLeaf = await readLeaf(oldRightNext);
        nextLeaf.prev = ptr;
        stageWrite(
          resolvePath(oldRightNext.partitionNo),
          oldRightNext.pageNo * pageSize,
          encodePageBytes(
              oldRightNext, StorePageType.leaf, nextLeaf.encodePayload()),
        );
        publishLeaf(oldRightNext, nextLeaf);
      }

      parent.setEntry(i, leaf.highKey, ptr);
      parent.maxKeys.removeAt(i + 1);
      parent.children.removeAt(i + 1);

      if (parentFrame.ptr == header.root &&
          header.height == 1 &&
          parent.children.length == 1) {
        header.root = parent.children.first;
        header.height = 0;
        await pushFree(parentFrame.ptr);
      } else {
        stageWrite(
          resolvePath(parentFrame.ptr.partitionNo),
          parentFrame.ptr.pageNo * pageSize,
          encodePageBytes(
              parentFrame.ptr, StorePageType.internal, parent.encodePayload()),
        );
        publishInternal(parentFrame.ptr, parent);
      }

      stageWrite(
        resolvePath(ptr.partitionNo),
        ptr.pageNo * pageSize,
        encodePageBytes(ptr, StorePageType.leaf, leaf.encodePayload()),
      );
      publishLeaf(ptr, leaf);
      await pushFree(rightPtr);

      if (header.lastLeaf == rightPtr) {
        header.lastLeaf = ptr;
      }

      merged++;
      ptr = leaf.next;
    }

    if (partitionStats.isNotEmpty) {
      for (final e in partitionStats.entries) {
        final pNo = e.key;
        final s = e.value;
        s.path ??= resolvePath(pNo);
        if (!s.dirEnsured) {
          await storage.ensureDirectoryExists(p.dirname(s.path!));
          s.dirEnsured = true;
        }
        int actualSize = 0;
        try {
          actualSize = await storage.getFileSize(s.path!);
        } catch (_) {}
        final local = PartitionLocalStats(
          partitionNo: pNo,
          totalEntryCount: s.oldTotalEntries,
          totalSizeBytes: max(s.oldFileSizeInBytes, actualSize),
          freeListHeadPageNo: s.freeListHeadPageNo,
          freePageCount: s.freePageCount,
        ).withBatchMarkers(
          isMaintenance: batchContext?.batchType == BatchType.maintenance,
          batchId: batchContext?.batchId,
          preservedFlushKey: s.oldFlushBatchKey,
          preservedMaintKey: s.oldMaintBatchKey,
        );
        stageWrite(
          s.path!,
          0,
          dataStore.treeMetaPageService.buildPartitionPage0Bytes(
            pageSize: pageSize,
            partitionNo: pNo,
            pageType: StorePageType.meta,
            partitionLocal: local,
            treeGlobalMeta: pNo == 0 ? encodeGlobalMetaBlob() : null,
            encryptionKey: encryptionKey,
            encryptionKeyId: encryptionKeyId,
          ),
        );
      }
    }

    for (final e in staged.entries) {
      final offsets = e.value.keys.toList(growable: false)..sort();
      final writes = <ByteWrite>[
        for (int i = 0; i < offsets.length; i++)
          ByteWrite(offset: offsets[i], bytes: e.value[offsets[i]]!),
      ];
      await storage.writeManyAsBytesAt(e.key, writes, flush: false);
    }

    return (merged: merged, nextCursor: merged == 0 || ptr.isNull ? null : ptr);
  }
}

/// Shared stateful B+Tree write session replacing duplicated local closures
/// in both `TableTreePartitionManager.writeChanges` and
/// `IndexTreePartitionManager.writeChanges`.
final class BTreeWriteSession {
  final DataStoreImpl dataStore;
  final StorageAdapter storage;
  final BTreeHeaderState header;
  final String Function(int partitionNo) resolvePath;
  final Future<BTreeLeafPage> Function(
    TreePagePtr ptr,
    Map<String, BTreeLeafPage> localCache,
  ) loadLeaf;
  final Future<BTreeInternalPage> Function(
    TreePagePtr ptr,
    Map<String, BTreeInternalPage> localCache,
  ) loadInternal;
  final void Function(TreePagePtr ptr, BTreeLeafPage page) publishLeaf;
  final void Function(TreePagePtr ptr, BTreeInternalPage page) publishInternal;
  final void Function(TreePagePtr ptr) evictCachedPage;
  final BatchContext? batchContext;
  final Uint8List? encryptionKey;
  final int? encryptionKeyId;
  final String overflowLabel;

  final Map<String, Map<int, Uint8List>> staged = {};
  final Map<int, BTreePartitionStats> partitionStats = {};
  final Map<String, BTreeLeafPage> leafCache = {};
  final Map<String, BTreeInternalPage> internalCache = {};
  final Map<TreePagePtr, BTreeLeafPage> dirtyLeaves = {};
  final Map<TreePagePtr, BTreeInternalPage> dirtyInternals = {};

  BTreeWriteSession({
    required this.dataStore,
    required this.storage,
    required this.header,
    required this.resolvePath,
    required this.loadLeaf,
    required this.loadInternal,
    required this.publishLeaf,
    required this.publishInternal,
    required this.evictCachedPage,
    required this.overflowLabel,
    this.batchContext,
    this.encryptionKey,
    this.encryptionKeyId,
  });

  int get pageSize => dataStore.configuredPageSize;

  BTreePartitionStats getStats(int pNo) =>
      partitionStats.putIfAbsent(pNo, BTreePartitionStats.new);

  void stageWrite(String filePath, int offset, Uint8List bytes) {
    staged.putIfAbsent(filePath, () => <int, Uint8List>{})[offset] = bytes;
  }

  Uint8List? peekStaged(String filePath, int offset) =>
      staged[filePath]?[offset];

  bool payloadFitsInPage(int plainPayloadLen) => StorePageSizer.fitsInPage(
        pageSize: pageSize,
        plainPayloadLen: plainPayloadLen,
        config: dataStore.config,
        encryptionManager: dataStore.encryptionManager,
        encryptionKeyId: encryptionKeyId,
      );

  bool leafFits(BTreeLeafPage leaf) =>
      payloadFitsInPage(leaf.estimatePayloadSize());

  bool internalFits(BTreeInternalPage page) =>
      payloadFitsInPage(page.estimatePayloadSize());

  bool isLeafUnderfull(BTreeLeafPage leaf) {
    if (leaf.keys.isEmpty) return false;
    final used = leaf.estimatePayloadSize();
    return used > 0 && used < (pageSize * 0.25).floor();
  }

  void markLeafDirty(TreePagePtr ptr, BTreeLeafPage leaf) {
    leafCache[BTreePartitionOps.keyOfPtr(ptr)] = leaf;
    dirtyLeaves[ptr] = leaf;
    publishLeaf(ptr, leaf);
    final stats = getStats(ptr.partitionNo);
    stats.maxPageNoWritten = max(stats.maxPageNoWritten, ptr.pageNo);
  }

  void markInternalDirty(TreePagePtr ptr, BTreeInternalPage node) {
    internalCache[BTreePartitionOps.keyOfPtr(ptr)] = node;
    dirtyInternals[ptr] = node;
    publishInternal(ptr, node);
    final stats = getStats(ptr.partitionNo);
    stats.maxPageNoWritten = max(stats.maxPageNoWritten, ptr.pageNo);
  }

  Future<BTreeLeafPage> getLeaf(TreePagePtr ptr) {
    final cached = leafCache[BTreePartitionOps.keyOfPtr(ptr)];
    if (cached != null) return Future<BTreeLeafPage>.value(cached);
    return loadLeaf(ptr, leafCache);
  }

  Future<BTreeInternalPage> getInternal(TreePagePtr ptr) {
    final cached = internalCache[BTreePartitionOps.keyOfPtr(ptr)];
    if (cached != null) return Future<BTreeInternalPage>.value(cached);
    return loadInternal(ptr, internalCache);
  }

  Future<void> ensurePartitionHeaderLoaded(int pNo) async {
    final stats = getStats(pNo);
    if (stats.headerLoaded) return;
    stats.path ??= resolvePath(pNo);
    try {
      final raw0 =
          await storage.readAsBytesAt(stats.path!, 0, length: pageSize);
      if (raw0.isNotEmpty) {
        final local =
            dataStore.treeMetaPageService.parsePartitionLocalFromPageBytes(
          raw0,
          partitionNo: pNo,
          pageType: StorePageType.meta,
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
        );
        if (local != null) {
          stats.oldTotalEntries = local.totalEntryCount;
          stats.oldFileSizeInBytes = local.totalSizeBytes;
          stats.oldFreeListHeadPageNo = local.freeListHeadPageNo;
          stats.oldFreePageCount = local.freePageCount;
          stats.oldFlushBatchKey = local.flushBatchKey;
          stats.oldMaintBatchKey = local.maintenanceBatchKey;
          stats.freeListHeadPageNo = local.freeListHeadPageNo;
          stats.freePageCount = local.freePageCount;
          if (batchContext != null && batchContext!.batchId.isNotEmpty) {
            stats.alreadyDurableForBatch = local.matchesBatchKey(
              isMaintenance: batchContext!.batchType == BatchType.maintenance,
              batchId: batchContext!.batchId,
            );
          }
        } else {
          stats.oldFileSizeInBytes = await storage.getFileSize(stats.path!);
        }
      }
    } catch (_) {
      try {
        stats.oldFileSizeInBytes = await storage.getFileSize(stats.path!);
      } catch (_) {}
    } finally {
      stats.headerLoaded = true;
    }
  }

  Future<void> pushFreePage(TreePagePtr ptr) async {
    if (ptr.pageNo <= 0) return;
    final k = BTreePartitionOps.keyOfPtr(ptr);
    leafCache.remove(k);
    internalCache.remove(k);
    evictCachedPage(ptr);
    await ensurePartitionHeaderLoaded(ptr.partitionNo);
    final stats = getStats(ptr.partitionNo);
    stats.path ??= resolvePath(ptr.partitionNo);
    if (!stats.dirEnsured) {
      await storage.ensureDirectoryExists(p.dirname(stats.path!));
      stats.dirEnsured = true;
    }
    final freeBytes = StorePageIO.buildPageBytes(
      type: StorePageType.free,
      encodedPayload:
          FreePage(nextFreePageNo: stats.freeListHeadPageNo).encodePayload(),
      pageSize: pageSize,
    );
    stageWrite(stats.path!, ptr.pageNo * pageSize, freeBytes);
    stats.freeListHeadPageNo = ptr.pageNo;
    stats.freePageCount += 1;
    stats.maxPageNoWritten = max(stats.maxPageNoWritten, ptr.pageNo);
  }

  Future<TreePagePtr?> popFreePage(int partitionNo) async {
    await ensurePartitionHeaderLoaded(partitionNo);
    final stats = getStats(partitionNo);
    final head = stats.freeListHeadPageNo;
    if (head < BTreePartitionOps.firstDataPageNo) return null;
    stats.path ??= resolvePath(partitionNo);
    final off = head * pageSize;
    final raw = peekStaged(stats.path!, off) ??
        await storage.readAsBytesAt(stats.path!, off, length: pageSize);
    if (raw.isEmpty) return null;
    try {
      final parsed = StorePageIO.parsePageBytes(raw);
      if (parsed.type != StorePageType.free) {
        stats.freeListHeadPageNo = -1;
        stats.freePageCount = 0;
        return null;
      }
      final fp = FreePage.tryDecodePayload(parsed.encodedPayload);
      if (fp == null || fp.nextFreePageNo == head) {
        stats.freeListHeadPageNo = -1;
        stats.freePageCount = 0;
        return null;
      }
      stats.freeListHeadPageNo = fp.nextFreePageNo;
      stats.freePageCount = max(0, stats.freePageCount - 1);
      return TreePagePtr(partitionNo, head);
    } catch (_) {
      stats.freeListHeadPageNo = -1;
      stats.freePageCount = 0;
      return null;
    }
  }

  Future<TreePagePtr> allocatePage() async {
    final activePartitionNo = header.partitionCount - 1;
    final reused = await popFreePage(activePartitionNo);
    if (reused != null) {
      return reused;
    }
    if (StorePageAllocator.estimateFileSizeBytes(pageSize, header.nextPageNo) >
        dataStore.config.maxPartitionFileSize) {
      header.partitionCount += 1;
      header.nextPageNo = BTreePartitionOps.firstDataPageNo;
    }
    final ptr = TreePagePtr(header.partitionCount - 1, header.nextPageNo);
    header.nextPageNo += 1;
    return ptr;
  }

  Future<TreePagePtr> ensureRootLeaf() async {
    if (!header.root.isNull) return header.root;
    final ptr = await allocatePage();
    final leaf = BTreeLeafPage.empty();
    header.firstLeaf = ptr;
    header.lastLeaf = ptr;
    header.root = ptr;
    header.height = 0;
    markLeafDirty(ptr, leaf);
    return ptr;
  }

  Future<TreePagePtr> descendToLeaf(
    Uint8List key,
    List<BTreeParentFrame> frames,
  ) async {
    await ensureRootLeaf();
    if (header.height <= 0) return header.root;
    TreePagePtr cur = header.root;
    for (int depth = header.height; depth > 0; depth--) {
      final node = await getInternal(cur);
      if (node.children.isEmpty) return header.firstLeaf;
      final idx = node.childIndexForKey(key);
      if (idx < 0 || idx >= node.children.length) return header.firstLeaf;
      frames.add(BTreeParentFrame(ptr: cur, node: node, childIndex: idx));
      cur = node.children[idx];
    }
    return cur;
  }

  Future<TreePagePtr> descendToLeafPtrOnly(Uint8List key) async {
    await ensureRootLeaf();
    if (header.height <= 0) return header.root;
    TreePagePtr cur = header.root;
    for (int depth = header.height; depth > 0; depth--) {
      final node = await getInternal(cur);
      if (node.children.isEmpty) return header.firstLeaf;
      final idx = node.childIndexForKey(key);
      if (idx < 0 || idx >= node.children.length) return header.firstLeaf;
      cur = node.children[idx];
    }
    return cur;
  }

  Future<void> insertSplitIntoParents(
    List<BTreeParentFrame> frames, {
    required Uint8List leftHighKey,
    required TreePagePtr leftPtr,
    required Uint8List rightHighKey,
    required TreePagePtr rightPtr,
  }) async {
    if (frames.isEmpty) {
      final root = BTreeInternalPage(
        maxKeys: <Uint8List>[leftHighKey, rightHighKey],
        children: <TreePagePtr>[leftPtr, rightPtr],
      );
      final rootPtr = await allocatePage();
      header.root = rootPtr;
      header.height += 1;
      markInternalDirty(rootPtr, root);
      return;
    }
    final frame = frames.removeLast();
    final node = frame.node;
    final i = frame.childIndex;
    node.setEntry(i, leftHighKey, leftPtr);
    node.insertEntry(i + 1, rightHighKey, rightPtr);
    if (internalFits(node)) {
      markInternalDirty(frame.ptr, node);
      return;
    }
    final rightNode = node.split().right;
    final rightPtrNode = await allocatePage();
    markInternalDirty(frame.ptr, node);
    markInternalDirty(rightPtrNode, rightNode);
    await insertSplitIntoParents(
      frames,
      leftHighKey: node.maxKey(),
      leftPtr: frame.ptr,
      rightHighKey: rightNode.maxKey(),
      rightPtr: rightPtrNode,
    );
  }

  Future<void> tryMergeLeafWithRightSibling(
    TreePagePtr leafPtr,
    BTreeLeafPage leaf,
    List<BTreeParentFrame> frames,
  ) async {
    if (header.height <= 0 || frames.isEmpty || !isLeafUnderfull(leaf)) return;
    final parentFrame = frames.last;
    final parent = parentFrame.node;
    final i = parentFrame.childIndex;
    if (i < 0 || i + 1 >= parent.children.length) return;

    final rightPtr = parent.children[i + 1];
    if (rightPtr.isNull) return;
    final right = await getLeaf(rightPtr);
    if (right.keys.isEmpty) return;

    final merged = BTreeLeafPage(
      prev: leaf.prev,
      next: right.next,
      highKey: right.highKey,
      keys: <Uint8List>[...leaf.keys, ...right.keys],
      values: <Uint8List>[...leaf.values, ...right.values],
    );
    if (!leafFits(merged)) return;

    leaf.keys.addAll(right.keys);
    leaf.values.addAll(right.values);
    leaf.highKey = right.highKey;
    final oldRightNext = right.next;
    leaf.next = oldRightNext;

    if (!oldRightNext.isNull) {
      final nextLeaf = await getLeaf(oldRightNext);
      nextLeaf.prev = leafPtr;
      markLeafDirty(oldRightNext, nextLeaf);
    } else {
      header.lastLeaf = leafPtr;
    }

    parent.setEntry(i, leaf.highKey, leafPtr);
    parent.maxKeys.removeAt(i + 1);
    parent.children.removeAt(i + 1);

    if (parentFrame.ptr == header.root &&
        header.height == 1 &&
        parent.children.length == 1) {
      header.root = parent.children.first;
      header.height = 0;
      dirtyInternals.remove(parentFrame.ptr);
      await pushFreePage(parentFrame.ptr);
    } else {
      markInternalDirty(parentFrame.ptr, parent);
    }

    dirtyLeaves.remove(rightPtr);
    await pushFreePage(rightPtr);
    markLeafDirty(leafPtr, leaf);
  }

  /// Encode all dirty leaf & internal pages into staged writes (with overflow
  /// emergency split & optional Page Redo Log collection).
  Future<({int leafPages, int internalPages, Set<int> touchedLeafPartitions})>
      encodeDirtyPagesAndStage({
    required bool recordPageRedo,
    required PageRedoTreeKind redoTreeKind,
    required TableUid tableUid,
    required List<Uint8List> accumulatedRedoBytes,
    required String ycLabel,
    IndexUid? indexUid,
  }) async {
    int targetLeafPages = 0;
    int targetInternalPages = 0;
    final touchedLeafPartitions = <int>{};
    if (dirtyLeaves.isEmpty && dirtyInternals.isEmpty) {
      return (
        leafPages: 0,
        internalPages: 0,
        touchedLeafPartitions: touchedLeafPartitions,
      );
    }

    final stageYc = YieldController(ycLabel, checkInterval: 20);
    final EncryptionType? encType =
        dataStore.config.encryptionConfig?.encryptionType;
    final int? encTypeIndex = encType?.index;
    final EncoderConfig encoderConfig =
        dataStore.encryptionManager.getCurrentEncodingState();
    final int totalPages = dirtyLeaves.length + dirtyInternals.length;
    final bool useIsolate = switch (encType) {
      EncryptionType.aes256Gcm ||
      EncryptionType.chacha20Poly1305 =>
        totalPages >= 4,
      EncryptionType.xorObfuscation || EncryptionType.none => totalPages >= 48,
      null => totalPages >= 96,
    };

    const int chunkSize = 32;
    final pending = <BTreePageEncodeItem>[];
    final pendingPtrs = <TreePagePtr>[];

    Future<void> flushEncodeChunk() async {
      if (pending.isEmpty) return;
      final res = await BTreePageEncodeBatchRunner.encode(
        enableIsolate: useIsolate,
        pageSize: pageSize,
        encryptionTypeIndex: encTypeIndex,
        encoderConfig: encoderConfig,
        customKey: encryptionKey,
        customKeyId: encryptionKeyId,
        pages: List<BTreePageEncodeItem>.from(pending, growable: false),
        pageRedoTreeKindIndex: recordPageRedo ? redoTreeKind.index : null,
        pageRedoTableUid: recordPageRedo ? tableUid : null,
        pageRedoIndexUid: recordPageRedo ? indexUid : null,
      );
      if (res.pageRedoBytes != null && recordPageRedo) {
        accumulatedRedoBytes.add(res.pageRedoBytes!);
      }
      final bytesList = res.pageBytes;
      for (int i = 0; i < bytesList.length; i++) {
        final y = stageYc.maybeYield();
        if (y != null) await y;
        final ptr = pendingPtrs[i];
        final stats = getStats(ptr.partitionNo);
        stats.path ??= resolvePath(ptr.partitionNo);
        if (!stats.dirEnsured) {
          await storage.ensureDirectoryExists(p.dirname(stats.path!));
          stats.dirEnsured = true;
        }
        stageWrite(stats.path!, ptr.pageNo * pageSize, bytesList[i]);
      }
      pending.clear();
      pendingPtrs.clear();
    }

    while (dirtyLeaves.isNotEmpty) {
      final batch = Map<TreePagePtr, BTreeLeafPage>.from(dirtyLeaves);
      dirtyLeaves.clear();
      for (final entry in batch.entries) {
        final y = stageYc.maybeYield();
        if (y != null) await y;
        final ptr = entry.key;
        final leaf = entry.value;
        touchedLeafPartitions.add(ptr.partitionNo);
        if (!payloadFitsInPage(leaf.estimatePayloadSize())) {
          final frames = <BTreeParentFrame>[];
          await descendToLeaf(
            leaf.keys.isEmpty ? leaf.highKey : leaf.keys.first,
            frames,
          );
          final rightLeaf = leaf.split().right;
          final rightLeafPtr = await allocatePage();
          rightLeaf.prev = ptr;
          rightLeaf.next = leaf.next;
          final oldNext = leaf.next;
          leaf.next = rightLeafPtr;
          if (!oldNext.isNull) {
            final nextLeaf = await getLeaf(oldNext);
            nextLeaf.prev = rightLeafPtr;
            markLeafDirty(oldNext, nextLeaf);
          } else {
            header.lastLeaf = rightLeafPtr;
          }
          await insertSplitIntoParents(
            frames,
            leftHighKey: leaf.highKey,
            leftPtr: ptr,
            rightHighKey: rightLeaf.highKey,
            rightPtr: rightLeafPtr,
          );
          leafCache[BTreePartitionOps.keyOfPtr(rightLeafPtr)] = rightLeaf;
          publishLeaf(ptr, leaf);
          publishLeaf(rightLeafPtr, rightLeaf);
          final rightStats = getStats(rightLeafPtr.partitionNo);
          if (rightLeafPtr.pageNo > rightStats.maxPageNoWritten) {
            rightStats.maxPageNoWritten = rightLeafPtr.pageNo;
          }
          touchedLeafPartitions.add(rightLeafPtr.partitionNo);
          final leftPayload = leaf.encodePayload();
          final rightPayload = rightLeaf.encodePayload();
          if (!payloadFitsInPage(leftPayload.length) ||
              !payloadFitsInPage(rightPayload.length)) {
            throw DbException([
              GeneralStatus(
                type: ResultType.engError,
                message:
                    '$overflowLabel: leaf page overflow after split (left=${leftPayload.length} right=${rightPayload.length} pageSize=$pageSize)',
              ),
            ]);
          }
          pendingPtrs.add(ptr);
          pending.add(BTreePageEncodeItem(
            typeIndex: StorePageType.leaf.index,
            partitionNo: ptr.partitionNo,
            pageNo: ptr.pageNo,
            payload: leftPayload,
          ));
          pendingPtrs.add(rightLeafPtr);
          pending.add(BTreePageEncodeItem(
            typeIndex: StorePageType.leaf.index,
            partitionNo: rightLeafPtr.partitionNo,
            pageNo: rightLeafPtr.pageNo,
            payload: rightPayload,
          ));
          targetLeafPages += 2;
        } else {
          pendingPtrs.add(ptr);
          pending.add(BTreePageEncodeItem.leaf(
            partitionNo: ptr.partitionNo,
            pageNo: ptr.pageNo,
            page: leaf,
          ));
          targetLeafPages += 1;
        }
        if (pending.length >= chunkSize) await flushEncodeChunk();
      }
    }

    while (dirtyInternals.isNotEmpty) {
      final batch = Map<TreePagePtr, BTreeInternalPage>.from(dirtyInternals);
      dirtyInternals.clear();
      for (final entry in batch.entries) {
        final y = stageYc.maybeYield();
        if (y != null) await y;
        final ptr = entry.key;
        final node = entry.value;
        if (!payloadFitsInPage(node.estimatePayloadSize())) {
          final frames = <BTreeParentFrame>[];
          await descendToLeaf(
            node.maxKeys.isEmpty ? Uint8List(0) : node.maxKeys.first,
            frames,
          );
          int selfFrameIndex = -1;
          for (int i = 0; i < frames.length; i++) {
            if (frames[i].ptr.partitionNo == ptr.partitionNo &&
                frames[i].ptr.pageNo == ptr.pageNo) {
              selfFrameIndex = i;
              break;
            }
          }
          if (selfFrameIndex < 0) {
            throw DbException([
              GeneralStatus(
                type: ResultType.engError,
                message:
                    '$overflowLabel: internal ptr not found in descent frames',
              ),
            ]);
          }
          final parentFrames = selfFrameIndex > 0
              ? frames.sublist(0, selfFrameIndex)
              : <BTreeParentFrame>[];
          final rightNode = node.split().right;
          final rightNodePtr = await allocatePage();
          await insertSplitIntoParents(
            parentFrames,
            leftHighKey: node.maxKey(),
            leftPtr: ptr,
            rightHighKey: rightNode.maxKey(),
            rightPtr: rightNodePtr,
          );
          internalCache[BTreePartitionOps.keyOfPtr(rightNodePtr)] = rightNode;
          publishInternal(ptr, node);
          publishInternal(rightNodePtr, rightNode);
          final rightStats = getStats(rightNodePtr.partitionNo);
          if (rightNodePtr.pageNo > rightStats.maxPageNoWritten) {
            rightStats.maxPageNoWritten = rightNodePtr.pageNo;
          }
          final leftPayload = node.encodePayload();
          final rightPayload = rightNode.encodePayload();
          if (!payloadFitsInPage(leftPayload.length) ||
              !payloadFitsInPage(rightPayload.length)) {
            throw DbException([
              GeneralStatus(
                type: ResultType.engError,
                message:
                    '$overflowLabel: internal page overflow after split (left=${leftPayload.length} right=${rightPayload.length} pageSize=$pageSize)',
              ),
            ]);
          }
          pendingPtrs.add(ptr);
          pending.add(BTreePageEncodeItem(
            typeIndex: StorePageType.internal.index,
            partitionNo: ptr.partitionNo,
            pageNo: ptr.pageNo,
            payload: leftPayload,
          ));
          pendingPtrs.add(rightNodePtr);
          pending.add(BTreePageEncodeItem(
            typeIndex: StorePageType.internal.index,
            partitionNo: rightNodePtr.partitionNo,
            pageNo: rightNodePtr.pageNo,
            payload: rightPayload,
          ));
          targetInternalPages += 2;
        } else {
          pendingPtrs.add(ptr);
          pending.add(BTreePageEncodeItem.internal(
            partitionNo: ptr.partitionNo,
            pageNo: ptr.pageNo,
            page: node,
          ));
          targetInternalPages += 1;
        }
        if (pending.length >= chunkSize) await flushEncodeChunk();
      }
    }

    await flushEncodeChunk();
    return (
      leafPages: targetLeafPages,
      internalPages: targetInternalPages,
      touchedLeafPartitions: touchedLeafPartitions,
    );
  }

  /// Stage non-zero partition Page 0 headers and sum total entries & size deltas.
  Future<({int entriesDeltaSum, int sizeDeltaSum})> stageNonZeroPartitionMetas(
    YieldController yc,
  ) async {
    int entriesDeltaSum = 0;
    int sizeDeltaSum = 0;
    for (final entry in partitionStats.entries) {
      final y = yc.maybeYield();
      if (y != null) await y;
      final pNo = entry.key;
      final stats = entry.value;
      stats.path ??= resolvePath(pNo);
      if (!stats.dirEnsured) {
        await storage.ensureDirectoryExists(p.dirname(stats.path!));
        stats.dirEnsured = true;
      }
      if (!stats.headerLoaded) {
        await ensurePartitionHeaderLoaded(pNo);
      }
      final int oldEntries = stats.oldTotalEntries;
      final int oldSize = stats.oldFileSizeInBytes;
      final int newEntries = max(0, oldEntries + stats.entriesDelta);
      final int computedSize = (pNo == header.partitionCount - 1)
          ? header.nextPageNo * pageSize
          : (stats.maxPageNoWritten + 1) * pageSize;
      final int newSize = max(oldSize, computedSize);

      if (pNo != 0 && !stats.alreadyDurableForBatch) {
        final metaBytes =
            dataStore.treeMetaPageService.buildPartitionPage0Bytes(
          pageSize: pageSize,
          partitionNo: pNo,
          pageType: StorePageType.meta,
          partitionLocal: PartitionLocalStats(
            partitionNo: pNo,
            totalEntryCount: newEntries,
            totalSizeBytes: newSize,
            freeListHeadPageNo: stats.freeListHeadPageNo,
            freePageCount: stats.freePageCount,
          ).withBatchMarkers(
            isMaintenance: batchContext?.batchType == BatchType.maintenance,
            batchId: batchContext?.batchId,
            preservedFlushKey: stats.oldFlushBatchKey,
            preservedMaintKey: stats.oldMaintBatchKey,
          ),
          encryptionKey: encryptionKey,
          encryptionKeyId: encryptionKeyId,
        );
        stageWrite(stats.path!, 0, metaBytes);
      }
      entriesDeltaSum += stats.entriesDelta;
      sizeDeltaSum += (newSize - oldSize);
    }
    return (entriesDeltaSum: entriesDeltaSum, sizeDeltaSum: sizeDeltaSum);
  }

  /// Stage partition 0 Page 0 (tree global meta + p0 local stats) & optional redo.
  Future<void> stagePartition0Meta({
    required Uint8List globalBlob,
    required bool recordPageRedo,
    required PageRedoTreeKind redoTreeKind,
    required TableUid tableUid,
    required List<Uint8List> accumulatedRedoBytes,
    IndexUid? indexUid,
  }) async {
    final p0Stats = getStats(0);
    p0Stats.path ??= resolvePath(0);
    if (!p0Stats.dirEnsured) {
      await storage.ensureDirectoryExists(p.dirname(p0Stats.path!));
      p0Stats.dirEnsured = true;
    }
    if (!p0Stats.headerLoaded) {
      await ensurePartitionHeaderLoaded(0);
    }
    final int p0NewEntries =
        max(0, p0Stats.oldTotalEntries + p0Stats.entriesDelta);
    final int p0ComputedSize = header.partitionCount <= 1
        ? header.nextPageNo * pageSize
        : (p0Stats.maxPageNoWritten > 0
            ? (p0Stats.maxPageNoWritten + 1) * pageSize
            : p0Stats.oldFileSizeInBytes);
    final int p0NewSize = max(p0Stats.oldFileSizeInBytes, p0ComputedSize);

    for (final s in partitionStats.values) {
      if (s.alreadyDurableForBatch) {
        p0Stats.alreadyDurableForBatch = false;
        break;
      }
    }
    if (!p0Stats.alreadyDurableForBatch) {
      final p0Bytes = dataStore.treeMetaPageService.buildPartitionPage0Bytes(
        pageSize: pageSize,
        partitionNo: 0,
        pageType: StorePageType.meta,
        partitionLocal: PartitionLocalStats(
          partitionNo: 0,
          totalEntryCount: p0NewEntries,
          totalSizeBytes: p0NewSize,
          freeListHeadPageNo: p0Stats.freeListHeadPageNo,
          freePageCount: p0Stats.freePageCount,
        ).withBatchMarkers(
          isMaintenance: batchContext?.batchType == BatchType.maintenance,
          batchId: batchContext?.batchId,
          preservedFlushKey: p0Stats.oldFlushBatchKey,
          preservedMaintKey: p0Stats.oldMaintBatchKey,
        ),
        treeGlobalMeta: globalBlob,
        encryptionKey: encryptionKey,
        encryptionKeyId: encryptionKeyId,
      );
      if (recordPageRedo) {
        accumulatedRedoBytes.add(PageRedoLogCodec.encodePageRecord(
          treeKind: redoTreeKind,
          tableUid: tableUid,
          indexUid: indexUid,
          partitionNo: 0,
          pageNo: 0,
          payload: p0Bytes,
        ));
      }
      stageWrite(p0Stats.path!, 0, p0Bytes);
    }
  }
}

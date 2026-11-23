import 'dart:math';
import 'dart:typed_data';

import '../../model/db_exception.dart';
import '../../model/query_result.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/table_schema.dart';
import '../compute/yield_controller.dart';
import 'ngh_graph_engine.dart';
import 'ngh_page.dart';
import 'vector_quantizer.dart';
import 'vector_score_calibrator.dart';

/// Pure in-memory hierarchical Centroid B+Tree overlay for unflushed dense
/// vector records.
///
/// Mirrors the durable [NghGraphEngine] Centroid B+Tree topology and algorithms
/// 1:1 (L0 growable root table up to 128/page-fit roots, per-root fanout-64
/// [NghNavBTreePage] subtrees, calibrated 20–32 slot [NghLeafPage]s,
/// angle-aware L0/Mid/Leaf dual-homing, 50/50 geometric hyperplane leaf splits,
/// 2-pass weight-balanced nav splits, upward centroid summary bubbling,
/// adaptive mid beam [_navBeamTake], and identical
/// [NghGraphEngine.resolveCentroidBTreeProbePlan] probe budgets) with zero disk
/// I/O, O(1) array-indexed page lookup, and reusable per-instance search
/// scratch buffers.
final class NghPendingOverlayIndex {
  static const int _lowDim = 48;

  final int dimensions;
  final VectorDistanceMetric metric;

  /// Calibrated physical leaf page size & slot cap (matches [NghGraphEngine]).
  late final int _leafPageSize =
      NghPageSizer.chooseLeafPageSize(dimensions, 16384);
  late final int _maxSlotsPerPage =
      NghPageSizer.estimateLeafSlotsPerPage(_leafPageSize, dimensions);
  late final int _maxL0Roots = _computeMaxL0Roots(dimensions);

  // L0 root table (never collapses to 2 roots — grows up to _maxL0Roots).
  CentroidBTreeState? _state;

  // 1-based in-memory page tables indexed by NghPageId.pageNo (0 = none).
  final List<NghNavBTreePage?> _navPages = <NghNavBTreePage?>[null];
  final List<NghLeafPage?> _leafPages = <NghLeafPage?>[null];

  static const int _baseScratchBytes = 64 * 1024;

  int _leafCount = 0;
  int _liveCount = 0;
  int _deletedCount = 0;
  int _totalSlotCount = 0;
  int _nextNodeId = 1;

  /// O(1) PK -> all (leafPage, slot) placements under dual-homing.
  final Map<String, List<_PkLeafPlacement>> _pkLocators =
      <String, List<_PkLeafPlacement>>{};

  /// Leaves that crossed the empty/half-dead threshold during [removePk],
  /// avoiding full [_leafPages] scans in [compactIfNeeded].
  final Set<NghLeafPage> _compactPendingLeaves = Set<NghLeafPage>.identity();

  // Reusable per-instance search scratch buffers (zero per-query allocs).
  final Float32List _scratchQLow = Float32List(_lowDim);
  late final Float32x4List _scratchQLowSimd =
      Float32x4List.sublistView(_scratchQLow);
  Float32List? _scratchQFull;
  Float32x4List? _scratchQFullSimd;

  final Float64List _rootScores =
      Float64List(CentroidBTreeState.maxRootCapacity);
  final Int32List _rootIndices = Int32List(CentroidBTreeState.maxRootCapacity);
  final Int32List _probedRoots = Int32List(CentroidBTreeState.maxRootCapacity);
  final List<CentroidBranchEntry?> _pickedLeaves =
      List<CentroidBranchEntry?>.filled(1024, null);
  final List<NghLeafPage?> _pickedLeafPages =
      List<NghLeafPage?>.filled(1024, null);

  final BranchMinHeap _branchHeap = BranchMinHeap(256);
  final SlotCandidateHeap _slotHeap = SlotCandidateHeap(2048);
  final _OverlayTopKHeap _topHeap = _OverlayTopKHeap(64);

  // Dynamic stamp-based visited tag for O(1) dual-home deduplication.
  Int32List _visitedTag = Int32List(256);
  int _currentStamp = 0;

  // Reusable insert scratch buffers.
  final Float32List _insertQLow = Float32List(_lowDim);
  late final Float32x4List _insertQLowSimd =
      Float32x4List.sublistView(_insertQLow);
  Float64List _splitScoresScratch = Float64List(128);
  Int32List _splitIndicesScratch = Int32List(128);
  final Int32List _touchedRootStamp =
      Int32List(CentroidBTreeState.maxRootCapacity);
  final Int32List _touchedRoots = Int32List(CentroidBTreeState.maxRootCapacity);
  int _rootTouchGen = 0;
  int _insertsSinceHeavySplitCheck = 0;

  NghPendingOverlayIndex({
    required this.dimensions,
    required this.metric,
  });

  static int _computeMaxL0Roots(int dimensions) {
    final navPageSize = NghPageSizer.chooseNavPageSize(dimensions, 16384);
    final usable = max(204, navPageSize - 96);
    final fit = usable ~/ 204;
    return min(CentroidBTreeState.maxRootCapacity, max(1, fit));
  }

  int get liveCount => _liveCount;
  int get deletedCount => _deletedCount;
  int get estimatedBytes {
    final scratch = _baseScratchBytes +
        _visitedTag.length * 4 +
        (_scratchQFull?.lengthInBytes ?? 0);
    if (_liveCount == 0 && _totalSlotCount == 0 && _leafPages.length <= 1) {
      return scratch;
    }
    return scratch +
        _totalSlotCount * (dimensions + 256) +
        _leafPages.length * 512 +
        _navPages.length * 2048 +
        _pkLocators.length * 96;
  }

  bool get isEmpty => _liveCount == 0;
  int get rootCount => _state?.numRootCentroids ?? 0;
  int get leafCount => _leafCount;
  int get maxLeafSlots => _maxSlotsPerPage;
  int get maxRoots => _maxL0Roots;

  /// Current tree height (0 = empty, 1 = L0 -> leaf-level nav -> leaves,
  /// >=2 = L0 -> mid nav -> leaf-level nav -> leaves).
  int get treeHeight {
    final state = _state;
    if (state == null || state.numRootCentroids == 0 || _leafCount == 0) {
      return 0;
    }
    var maxDepth = 1;
    for (int r = 0; r < state.numRootCentroids; r++) {
      var curId = state.firstInternalByRoot[r];
      var depth = 1;
      while (!curId.isNone) {
        final page = _resolveNav(curId);
        if (page == null || page.isLeafLevel || page.entries.isEmpty) break;
        depth++;
        curId = page.entries.first.childPageId;
        if (depth > NghNavBTreePage.maxTreeHops) break;
      }
      if (depth > maxDepth) maxDepth = depth;
    }
    return maxDepth;
  }

  /// True once the tree has grown beyond a single leaf (hierarchical routing).
  bool get isHierarchical => _leafCount > 1;

  /// Alias retained for diagnostic/test compatibility.
  bool get isIvfEnabled => _leafCount > 1;

  /// Alias retained for diagnostic/test compatibility.
  int get centroidCount => _leafCount;

  // =====================================================================
  // Public Mutation API (Single & Batch)
  // =====================================================================

  /// Insert or update a single vector for [pk].
  void upsertVector(String pk, Float32List vector) {
    if (pk.isEmpty || dimensions <= 0) return;
    upsertBatch(<String>[pk], <Float32List>[vector]);
  }

  /// Batch insert/update vectors using the exact same Centroid B+Tree
  /// construction, L0 growth (k-means init, catch-up expand, far-spawn,
  /// heavy-root-split), angle-aware L0/Mid/Leaf dual-homing, 50/50 geometric
  /// hyperplane leaf splits, and upward centroid bubbling as [NghGraphEngine].
  void upsertBatch(List<String> primaryKeys, List<Float32List> vectors) {
    final count = min(primaryKeys.length, vectors.length);
    if (count == 0 || dimensions <= 0) return;

    final isCosine = metric == VectorDistanceMetric.cosine;
    final dualRatio = NghGraphEngine.boundaryDualRatioFor(dimensions);
    final l0TwinCosine = NghGraphEngine.l0TwinCosineFor(dimensions);

    final double? l0FarSpawnBoost;
    final double l0FarSpawnCap;
    if (dimensions > 16) {
      l0FarSpawnBoost = null;
      l0FarSpawnCap = 0.0;
    } else if (dimensions > 8) {
      l0FarSpawnBoost = 0.10;
      l0FarSpawnCap = 0.88;
    } else {
      l0FarSpawnBoost = 0.22;
      l0FarSpawnCap = 0.92;
    }

    // Filter valid entries with Last-Write-Wins dedup for duplicate PKs within
    // the same batch, and remove pre-existing placements for updated PKs.
    final validPks = <String>[];
    final normVecs = <Float32List>[];
    if (count == 1) {
      final pk = primaryKeys[0];
      if (pk.isNotEmpty) {
        if (_pkLocators.containsKey(pk)) {
          removePk(pk);
        }
        final raw = vectors[0];
        if (isCosine) {
          final copy = Float32List(dimensions);
          _normalizeInto(raw, copy, dimensions);
          normVecs.add(copy);
        } else {
          normVecs.add(raw);
        }
        validPks.add(pk);
      }
    } else {
      final lastIndexByPk = <String, int>{};
      for (int i = 0; i < count; i++) {
        final pk = primaryKeys[i];
        if (pk.isEmpty) continue;
        lastIndexByPk[pk] = i;
      }
      for (int i = 0; i < count; i++) {
        final pk = primaryKeys[i];
        if (pk.isEmpty || lastIndexByPk[pk] != i) continue;
        if (_pkLocators.containsKey(pk)) {
          removePk(pk);
        }
        final raw = vectors[i];
        if (isCosine) {
          final copy = Float32List(dimensions);
          _normalizeInto(raw, copy, dimensions);
          normVecs.add(copy);
        } else {
          normVecs.add(raw);
        }
        validPks.add(pk);
      }
    }
    if (validPks.isEmpty) return;

    // 1. Cold-start L0 initialization (matches NghGraphEngine).
    var state = _state;
    if (state == null) {
      final numRoots =
          min(_maxL0Roots, NghGraphEngine.initialL0RootCount(validPks.length));
      final sampleCap = min(2048, normVecs.length);
      final step = max(1, normVecs.length ~/ sampleCap);
      final samples = <Float32List>[];
      for (int i = 0;
          i < normVecs.length && samples.length < sampleCap;
          i += step) {
        samples.add(NghGraphEngine.extractLow48(normVecs[i]));
      }
      final k = min(numRoots, samples.length);
      final rootSeeds = NghGraphEngine.kMeansInit48(
        samples: samples,
        k: k,
        iterations: 6,
      );

      state = CentroidBTreeState(
        numRootCentroids: k,
        rootPageId: const NghPageId(0, 1),
        nextCentroidId: k,
        maxRoots: _maxL0Roots,
      );
      for (int r = 0; r < k; r++) {
        final headPage = NghNavBTreePage(
          rootCentroidId: r,
          flags: NghNavBTreePage.flagLeafLevel,
          entries: <CentroidBranchEntry>[],
        );
        final headId = _allocNavPage(headPage);
        state.loadFirstInternal(r, headId);
        final c = rootSeeds[r];
        for (int d = 0; d < _lowDim; d++) {
          state.rootCentroids48Flat[r * _lowDim + d] = c[d];
        }
      }
      _state = state;
    }

    // Deferred ancestor summary bubbling (matches NghGraphEngine).
    // Lazily allocated only when tree depth >= 2 (path.isNotEmpty), saving two
    // HashMap allocations on every small-batch incremental insert.
    Map<NghPageId, _PendingBubble>? pendingBubbles;
    Map<NghPageId, Set<NghPageId>>? pendingByAncestor;

    void unindexPending(NghPageId ownerId, List<_NavPathStep> path) {
      final byAnc = pendingByAncestor;
      if (byAnc == null) return;
      for (final step in path) {
        final set = byAnc[step.pageId];
        if (set == null) continue;
        set.remove(ownerId);
        if (set.isEmpty) byAnc.remove(step.pageId);
      }
    }

    void bubbleSummaryUp({
      required int rootId,
      required NghPageId childId,
      required NghNavBTreePage childPage,
      required List<_NavPathStep> path,
    }) {
      if (path.isEmpty) return;
      var cId = childId;
      var cPage = childPage;
      for (var i = path.length - 1; i >= 0; i--) {
        final parent = path[i];
        var idx = parent.childIdx;
        if (idx < 0 ||
            idx >= parent.page.entries.length ||
            parent.page.entries[idx].childPageId != cId) {
          idx = -1;
          for (var j = 0; j < parent.page.entries.length; j++) {
            if (parent.page.entries[j].childPageId == cId) {
              idx = j;
              break;
            }
          }
          if (idx < 0) break;
        }
        parent.page.entries[idx] = NghGraphEngine.summaryEntryForChild(
          childPageId: cId,
          childPage: cPage,
          fallbackCentroidId: rootId,
        );
        parent.page.invalidateSearch48Pack();
        cId = parent.pageId;
        cPage = parent.page;
      }
    }

    void schedulePendingBubble({
      required NghPageId ownerId,
      required int rootId,
      required NghNavBTreePage ownerPage,
      required List<_NavPathStep> path,
    }) {
      if (path.isEmpty) return;
      final bubbles = pendingBubbles ??= <NghPageId, _PendingBubble>{};
      final byAnc = pendingByAncestor ??= <NghPageId, Set<NghPageId>>{};
      final prev = bubbles[ownerId];
      if (prev != null) unindexPending(ownerId, prev.path);
      bubbles[ownerId] = _PendingBubble(
        rootId: rootId,
        childId: ownerId,
        childPage: ownerPage,
        path: List<_NavPathStep>.of(path),
      );
      for (final step in path) {
        byAnc.putIfAbsent(step.pageId, () => <NghPageId>{}).add(ownerId);
      }
    }

    void flushPendingBubble(NghPageId ownerId) {
      final bubbles = pendingBubbles;
      if (bubbles == null) return;
      final pending = bubbles.remove(ownerId);
      if (pending == null) return;
      unindexPending(ownerId, pending.path);
      bubbleSummaryUp(
        rootId: pending.rootId,
        childId: pending.childId,
        childPage: pending.childPage,
        path: pending.path,
      );
    }

    void flushPendingBubblesUnder(NghPageId navPageId) {
      final byAnc = pendingByAncestor;
      if (byAnc == null) return;
      final owners = byAnc[navPageId];
      if (owners == null || owners.isEmpty) return;
      for (final ownerId in List<NghPageId>.of(owners)) {
        flushPendingBubble(ownerId);
      }
    }

    void flushAllPendingBubbles() {
      final bubbles = pendingBubbles;
      if (bubbles == null || bubbles.isEmpty) return;
      final owners = bubbles.keys.toList(growable: false);
      for (final ownerId in owners) {
        flushPendingBubble(ownerId);
      }
    }

    void promoteBranchEntryUp({
      required int rootId,
      required CentroidBranchEntry newEntry,
      required List<_NavPathStep> path,
      required NghPageId splitChildId,
      required NghNavBTreePage splitChildPage,
    }) {
      flushAllPendingBubbles();

      if (path.isNotEmpty) {
        final parent = path.last;
        var idx = parent.childIdx;
        if (idx < 0 ||
            idx >= parent.page.entries.length ||
            parent.page.entries[idx].childPageId != splitChildId) {
          idx = -1;
          for (var j = 0; j < parent.page.entries.length; j++) {
            if (parent.page.entries[j].childPageId == splitChildId) {
              idx = j;
              break;
            }
          }
        }
        if (idx >= 0) {
          parent.page.entries[idx] = NghGraphEngine.summaryEntryForChild(
            childPageId: splitChildId,
            childPage: splitChildPage,
            fallbackCentroidId: rootId,
          );
          parent.page.invalidateSearch48Pack();
        }
      }

      if (path.isEmpty) {
        final left = NghGraphEngine.summaryEntryForChild(
          childPageId: splitChildId,
          childPage: splitChildPage,
          fallbackCentroidId: rootId,
        );
        final midPage = NghNavBTreePage(
          rootCentroidId: rootId,
          flags: 0,
          entries: <CentroidBranchEntry>[left, newEntry],
        );
        final midId = _allocNavPage(midPage);
        state!.setFirstInternal(rootId, midId);
        return;
      }

      final parent = path.last;
      if (parent.page.entries.length < NghNavBTreePage.maxEntriesPerPage) {
        parent.page.entries.add(newEntry);
        parent.page.invalidateSearch48Pack();
        bubbleSummaryUp(
          rootId: rootId,
          childId: parent.pageId,
          childPage: parent.page,
          path: path.sublist(0, path.length - 1),
        );
        return;
      }

      final all = List<CentroidBranchEntry>.from(parent.page.entries)
        ..add(newEntry);
      final (leftEntries, rightEntries) =
          NghGraphEngine.splitBranchEntriesBalanced(all);
      parent.page.entries
        ..clear()
        ..addAll(leftEntries);
      parent.page.isLeafLevel = false;
      parent.page.invalidateSearch48Pack();

      final rightPage = NghNavBTreePage(
        rootCentroidId: rootId,
        flags: 0,
        entries: rightEntries,
      );
      final rightId = _allocNavPage(rightPage);

      final rightSummary = NghGraphEngine.summaryEntryForChild(
        childPageId: rightId,
        childPage: rightPage,
        fallbackCentroidId: rootId,
      );
      promoteBranchEntryUp(
        rootId: rootId,
        newEntry: rightSummary,
        path: path.sublist(0, path.length - 1),
        splitChildId: parent.pageId,
        splitChildPage: parent.page,
      );
    }

    void appendLeafLevelEntry({
      required int rootId,
      required NghPageId ownerId,
      required NghNavBTreePage ownerPage,
      required CentroidBranchEntry newBranchEntry,
      required List<_NavPathStep> path,
    }) {
      flushAllPendingBubbles();
      if (ownerPage.entries.length < NghNavBTreePage.maxEntriesPerPage) {
        ownerPage.entries.add(newBranchEntry);
        ownerPage.invalidateSearch48Pack();
        bubbleSummaryUp(
          rootId: rootId,
          childId: ownerId,
          childPage: ownerPage,
          path: path,
        );
        return;
      }

      final all = List<CentroidBranchEntry>.from(ownerPage.entries)
        ..add(newBranchEntry);
      final (leftEntries, rightEntries) =
          NghGraphEngine.splitBranchEntriesBalanced(all);
      ownerPage.entries
        ..clear()
        ..addAll(leftEntries);
      ownerPage.isLeafLevel = true;
      ownerPage.invalidateSearch48Pack();

      final rightPage = NghNavBTreePage(
        rootCentroidId: rootId,
        flags: NghNavBTreePage.flagLeafLevel,
        entries: rightEntries,
      );
      final rightId = _allocNavPage(rightPage);

      final rightSummary = NghGraphEngine.summaryEntryForChild(
        childPageId: rightId,
        childPage: rightPage,
        fallbackCentroidId: rootId,
      );
      promoteBranchEntryUp(
        rootId: rootId,
        newEntry: rightSummary,
        path: path,
        splitChildId: ownerId,
        splitChildPage: ownerPage,
      );
    }

    void applySlotToLeaf(
      int rootId,
      CentroidBranchEntry branchEntry,
      NghPageId ownerId,
      NghNavBTreePage ownerPage,
      List<_NavPathStep> path,
      NghLeafSlot newSlot,
      NghLeafPage leafPage,
    ) {
      // Compact dead tombstones in-place before splitting if heavily deleted.
      if (leafPage.slots.length >= _maxSlotsPerPage) {
        var deadCount = 0;
        for (int i = 0; i < leafPage.slots.length; i++) {
          if (leafPage.slots[i].isDeleted) deadCount++;
        }
        if (deadCount >= max(4, leafPage.slots.length >> 2)) {
          final liveOnly = <NghLeafSlot>[];
          for (int i = 0; i < leafPage.slots.length; i++) {
            final s = leafPage.slots[i];
            if (!s.isDeleted) liveOnly.add(s);
          }
          leafPage.replaceSlots(liveOnly);
          _deletedCount = max(0, _deletedCount - deadCount);
          _totalSlotCount = max(0, _totalSlotCount - deadCount);
          _compactPendingLeaves.remove(leafPage);
        }
      }

      if (leafPage.slots.length < _maxSlotsPerPage) {
        leafPage.addSlot(newSlot);
        _totalSlotCount++;
        _registerPlacement(newSlot.primaryKey, leafPage, newSlot);
        branchEntry.leafSlotCount = leafPage.slots.length;
        if (branchEntry.centroid48D.length >= _lowDim) {
          leafPage.writeNormalizedMean48(branchEntry.centroid48D);
        } else {
          branchEntry.centroid48D = leafPage.normalizedMean48();
          branchEntry.centroid48DSimd =
              Float32x4List.sublistView(branchEntry.centroid48D);
        }
        ownerPage.invalidateSearch48Pack();
        schedulePendingBubble(
          ownerId: ownerId,
          rootId: rootId,
          ownerPage: ownerPage,
          path: path,
        );
        return;
      }

      // 50/50 Balanced Geometric Hyperplane Split (matches NghGraphEngine).
      flushAllPendingBubbles();
      leafPage.addSlot(newSlot);
      _totalSlotCount++;
      _registerPlacement(newSlot.primaryKey, leafPage, newSlot);

      final slots = leafPage.slots;
      final slotCount = slots.length;
      final seedASimd = slots[0].getLow48DSimd(dimensions);
      var bestBIdx = 1;
      var minSimToA = 1e9;
      for (int i = 1; i < slotCount; i++) {
        final sSimd = slots[i].getLow48DSimd(dimensions);
        final sim = innerProduct48(seedASimd, sSimd, 0);
        if (sim < minSimToA) {
          minSimToA = sim;
          bestBIdx = i;
        }
      }
      final seedBSimd = slots[bestBIdx].getLow48DSimd(dimensions);

      if (_splitScoresScratch.length < slotCount) {
        final newCap = max(slotCount * 2, 128);
        _splitScoresScratch = Float64List(newCap);
        _splitIndicesScratch = Int32List(newCap);
      }
      final projScores = _splitScoresScratch;
      final projIndices = _splitIndicesScratch;
      for (int i = 0; i < slotCount; i++) {
        final sSimd = slots[i].getLow48DSimd(dimensions);
        final simA = innerProduct48(seedASimd, sSimd, 0);
        final simB = innerProduct48(seedBSimd, sSimd, 0);
        projScores[i] = simA - simB;
        projIndices[i] = i;
      }
      _quicksortProj(projScores, projIndices, 0, slotCount - 1);

      final mid = slotCount ~/ 2;
      final countB = slotCount - mid;
      final groupA = List<NghLeafSlot>.filled(mid, slots[projIndices[0]]);
      for (int i = 1; i < mid; i++) {
        groupA[i] = slots[projIndices[i]];
      }
      final groupB = List<NghLeafSlot>.filled(countB, slots[projIndices[mid]]);
      for (int i = 1; i < countB; i++) {
        groupB[i] = slots[projIndices[mid + i]];
      }

      leafPage.replaceSlots(groupA);
      branchEntry.leafSlotCount = groupA.length;
      branchEntry.centroid48D = leafPage.normalizedMean48();
      branchEntry.centroid48DSimd =
          Float32x4List.sublistView(branchEntry.centroid48D);
      ownerPage.invalidateSearch48Pack();

      final nextCentroidId = ++state!.nextCentroidId;
      final splitLeafPage = NghLeafPage(
        centroidId: nextCentroidId,
        dimensions: dimensions,
        slots: <NghLeafSlot>[],
      )..replaceSlots(groupB);
      final newLeafPageId = _allocLeafPage(splitLeafPage);

      // Update PK placements for all live slots moved to [splitLeafPage].
      for (int i = 0; i < groupB.length; i++) {
        final moved = groupB[i];
        if (moved.isDeleted) continue;
        _relocatePlacement(moved.primaryKey, leafPage, splitLeafPage, moved);
      }

      final newBranchEntry = CentroidBranchEntry(
        centroidId: nextCentroidId,
        leafPageId: newLeafPageId,
        leafSlotCount: groupB.length,
        centroid48D: splitLeafPage.normalizedMean48(),
      );
      appendLeafLevelEntry(
        rootId: rootId,
        ownerId: ownerId,
        ownerPage: ownerPage,
        newBranchEntry: newBranchEntry,
        path: path,
      );
    }

    void insertSlotIntoLeaf(
      int rootId,
      CentroidBranchEntry branchEntry,
      NghPageId ownerId,
      NghNavBTreePage ownerPage,
      List<_NavPathStep> path,
      NghLeafSlot newSlot,
    ) {
      var leafPageId = branchEntry.leafPageId;
      NghLeafPage? leafPage;
      if (leafPageId.isNone) {
        leafPage = NghLeafPage.empty(
          centroidId: branchEntry.centroidId,
          dimensions: dimensions,
        );
        leafPageId = _allocLeafPage(leafPage);
        branchEntry.leafPageId = leafPageId;
      } else {
        leafPage = _resolveLeaf(leafPageId);
        if (leafPage == null) {
          throw DbException([
            GeneralStatus(
              type: ResultType.engError,
              message:
                  'NGH overlay missing leaf page $leafPageId (root=$rootId).',
            )
          ]);
        }
      }
      applySlotToLeaf(
        rootId,
        branchEntry,
        ownerId,
        ownerPage,
        path,
        newSlot,
        leafPage,
      );
    }

    int touchGen = ++_rootTouchGen;
    if (touchGen >= 2147483640) {
      _touchedRootStamp.fillRange(0, _touchedRootStamp.length, 0);
      touchGen = _rootTouchGen = 1;
    }
    var touchedRootCount = 0;

    @pragma('vm:prefer-inline')
    void markRootTouched(int rootId) {
      if (rootId >= 0 &&
          rootId < _touchedRootStamp.length &&
          _touchedRootStamp[rootId] != touchGen) {
        _touchedRootStamp[rootId] = touchGen;
        _touchedRoots[touchedRootCount++] = rootId;
      }
    }

    void insertIntoRoot(
      int rootId,
      int nodeId,
      String pk,
      Sq8VectorData sq8,
      Float32List lowVec,
      Float32x4List qLowSimd,
    ) {
      markRootTouched(rootId);
      var headId = state!.firstInternalByRoot[rootId];
      if (headId.isNone) {
        final emptyP = NghNavBTreePage(
          rootCentroidId: rootId,
          flags: NghNavBTreePage.flagLeafLevel,
          entries: <CentroidBranchEntry>[],
        );
        headId = _allocNavPage(emptyP);
        state.setFirstInternal(rootId, headId);
      }

      var curId = headId;
      var cur = _resolveNav(curId)!;
      final path = <_NavPathStep>[];
      var hop = 0;

      NghPageId? dualMidChildId;
      List<_NavPathStep>? dualMidPath;
      while (!cur.isLeafLevel) {
        if (++hop > NghNavBTreePage.maxTreeHops) {
          throw DbException([
            GeneralStatus(
              type: ResultType.engError,
              message:
                  'NGH overlay insert exceeded maxTreeHops=${NghNavBTreePage.maxTreeHops} (root=$rootId).',
            )
          ]);
        }
        flushPendingBubblesUnder(curId);
        final top = _insertTop2Nav(cur, qLowSimd);
        dualMidChildId = null;
        dualMidPath = null;
        if (top.secondIdx >= 0 &&
            top.secondScore >= top.bestScore * dualRatio) {
          final altId = cur.entries[top.secondIdx].childPageId;
          if (!altId.isNone) {
            dualMidChildId = altId;
            dualMidPath = <_NavPathStep>[
              ...path,
              _NavPathStep(curId, cur, top.secondIdx),
            ];
          }
        }
        final childId = cur.entries[top.bestIdx].childPageId;
        path.add(_NavPathStep(curId, cur, top.bestIdx));
        curId = childId;
        cur = _resolveNav(curId)!;
      }

      NghLeafSlot makeSlot() => NghLeafSlot(
            nodeId: nodeId,
            primaryKey: pk,
            sq8Codes: sq8.codes,
            offset: sq8.offset,
            scale: sq8.scale,
            squaredNorm: sq8.squaredNorm,
            low48D: lowVec,
          );

      if (cur.entries.isEmpty) {
        flushAllPendingBubbles();
        final leafCentroidId = ++state.nextCentroidId;
        final slot = makeSlot();
        final leafPage = NghLeafPage(
          centroidId: leafCentroidId,
          dimensions: dimensions,
          slots: <NghLeafSlot>[],
        )..addSlot(slot);
        _totalSlotCount++;
        final leafId = _allocLeafPage(leafPage);
        _registerPlacement(pk, leafPage, slot);

        cur.entries.add(CentroidBranchEntry(
          centroidId: leafCentroidId,
          leafPageId: leafId,
          leafSlotCount: 1,
          centroid48D: leafPage.normalizedMean48(),
        ));
        cur.invalidateSearch48Pack();
        bubbleSummaryUp(
          rootId: rootId,
          childId: curId,
          childPage: cur,
          path: path,
        );
        return;
      }

      final leafTop = _insertTop2Nav(cur, qLowSimd);
      final bestEntry = cur.entries[leafTop.bestIdx];
      final secondEntry =
          leafTop.secondIdx >= 0 ? cur.entries[leafTop.secondIdx] : null;
      final needLeafDual = secondEntry != null &&
          !identical(secondEntry, bestEntry) &&
          leafTop.secondScore >= leafTop.bestScore * dualRatio;

      // Primary leaf placement.
      insertSlotIntoLeaf(rootId, bestEntry, curId, cur, path, makeSlot());

      // Leaf-level dual-home under the same nav page (boundary vectors).
      if (needLeafDual) {
        insertSlotIntoLeaf(rootId, secondEntry, curId, cur, path, makeSlot());
      }

      // Mid dual-fork: also plant under the near-second mid child.
      if (dualMidChildId != null && dualMidPath != null) {
        final alt = _resolveNav(dualMidChildId);
        if (alt != null && alt.isLeafLevel && alt.entries.isNotEmpty) {
          final altTop = _insertTop2Nav(alt, qLowSimd);
          insertSlotIntoLeaf(
            rootId,
            alt.entries[altTop.bestIdx],
            dualMidChildId,
            alt,
            dualMidPath,
            makeSlot(),
          );
        }
      }
    }

    int? spawnFarL0Root(Float32List low48) {
      if (!state!.canGrowRoot) return null;
      final seed = NghGraphEngine.normalize48Mean(Float32List.fromList(low48));
      final newRootId = state.numRootCentroids;
      final page = NghNavBTreePage(
        rootCentroidId: newRootId,
        flags: NghNavBTreePage.flagLeafLevel,
        entries: <CentroidBranchEntry>[],
      );
      final pageId = _allocNavPage(page);
      final assigned = state.appendRoot(
        centroid48D: seed,
        firstInternal: pageId,
      );
      if (assigned < 0) return null;
      return assigned;
    }

    void refreshRootCentroidFromHead(int rootId) {
      if (rootId < 0 || rootId >= state!.numRootCentroids) return;
      final headId = state.firstInternalByRoot[rootId];
      if (headId.isNone) return;
      final page = _resolveNav(headId);
      if (page == null || page.entries.isEmpty) return;
      state.setRootCentroid48(
        rootId,
        NghGraphEngine.normalize48Mean(
          NghGraphEngine.mean48BranchEntries(page.entries),
        ),
      );
    }

    bool tryHeavyRootSplitOnce() {
      if (!state!.canGrowRoot || state.numRootCentroids <= 0) return false;
      var bestRoot = -1;
      var bestWeight = 0;
      var secondWeight = 0;
      var weightSum = 0;
      var weighedRoots = 0;
      NghNavBTreePage? bestPage;

      for (int r = 0; r < state.numRootCentroids; r++) {
        final hid = state.firstInternalByRoot[r];
        if (hid.isNone) continue;
        final page = _resolveNav(hid);
        if (page == null || page.entries.length < 2) continue;
        final w = NghGraphEngine.branchEntriesWeight(page.entries);
        weightSum += w;
        weighedRoots++;
        if (w > bestWeight) {
          secondWeight = bestWeight;
          bestWeight = w;
          bestRoot = r;
          bestPage = page;
        } else if (w > secondWeight) {
          secondWeight = w;
        }
      }
      if (bestRoot < 0 || bestPage == null) return false;

      final projectedN = _liveCount + validPks.length;
      final fair = max(1, projectedN ~/ max(1, state.numRootCentroids));
      final avgW = weighedRoots > 0 ? max(1, weightSum ~/ weighedRoots) : fair;
      final underTarget = state.numRootCentroids < NghGraphEngine.targetL0Roots;
      final heavyThresh =
          max(512, min(fair, avgW) * (underTarget ? 110 : 115) ~/ 100);
      final peerHot = secondWeight > 0 && bestWeight >= secondWeight * 3 ~/ 2;
      if (bestWeight < heavyThresh && !peerHot) return false;

      final (left, right) = NghGraphEngine.splitBranchEntriesBalanced(
        List<CentroidBranchEntry>.from(bestPage.entries),
      );
      if (left.isEmpty || right.isEmpty) return false;

      final wasLeaf = bestPage.isLeafLevel;
      bestPage.entries
        ..clear()
        ..addAll(left);
      bestPage.isLeafLevel = wasLeaf;
      bestPage.invalidateSearch48Pack();

      final leftMean = NghGraphEngine.normalize48Mean(
        NghGraphEngine.mean48BranchEntries(left),
      );
      final rightMean = NghGraphEngine.normalize48Mean(
        NghGraphEngine.mean48BranchEntries(right),
      );
      state.setRootCentroid48(bestRoot, leftMean);

      final newRootId = state.numRootCentroids;
      final rightPage = NghNavBTreePage(
        rootCentroidId: newRootId,
        flags: wasLeaf ? NghNavBTreePage.flagLeafLevel : 0,
        entries: right,
      );
      final rightId = _allocNavPage(rightPage);
      final assigned = state.appendRoot(
        centroid48D: rightMean,
        firstInternal: rightId,
      );
      return assigned >= 0;
    }

    bool tryHeavyRootSplit() {
      flushAllPendingBubbles();
      final n = state!.numRootCentroids;
      final cap = state.maxRoots;
      final budget = !state.canGrowRoot
          ? 0
          : (n < NghGraphEngine.targetL0Roots
              ? 5
              : (n < (cap * 9) ~/ 10 ? 2 : 1));
      var anySplit = false;
      for (int i = 0; i < budget; i++) {
        if (!tryHeavyRootSplitOnce()) break;
        anySplit = true;
      }
      return anySplit;
    }

    // 2. Catch-up L0 expansion when growing from tiny cold-start to large batch.
    var catchUpExpandedL0 = false;
    if (state.canGrowRoot) {
      final projectedN = _liveCount + validPks.length;
      final want =
          min(state.maxRoots, NghGraphEngine.initialL0RootCount(projectedN));
      var need = want - state.numRootCentroids;
      if (need > 0 &&
          (validPks.length >= 64 ||
              projectedN >= NghGraphEngine.bootstrapMinVectors)) {
        final sampleCap = min(2048, normVecs.length);
        final step = max(1, normVecs.length ~/ sampleCap);
        final samples = <Float32List>[];
        for (int i = 0;
            i < normVecs.length && samples.length < sampleCap;
            i += step) {
          samples.add(NghGraphEngine.extractLow48(normVecs[i]));
        }
        need = min(
            need, min(samples.length, state.maxRoots - state.numRootCentroids));
        if (need > 0) {
          final seeds = NghGraphEngine.kMeansInit48(
            samples: samples,
            k: need,
            iterations: samples.length >= 256 ? 4 : 3,
          );
          for (final seed in seeds) {
            if (!state.canGrowRoot) break;
            var tooClose = false;
            for (int r = 0; r < state.numRootCentroids; r++) {
              if (NghGraphEngine.dot48Flat(
                      seed, 0, state.rootCentroids48Flat, r * _lowDim) >=
                  l0TwinCosine) {
                tooClose = true;
                break;
              }
            }
            if (tooClose) continue;
            spawnFarL0Root(seed);
          }
          catchUpExpandedL0 = state.numRootCentroids >= (want * 3) ~/ 4;
        }
      }
    }

    // 3. Insert every vector with L0/Mid/Leaf dual-homing & far-spawn.
    for (int i = 0; i < validPks.length; i++) {
      final pk = validPks[i];
      final fullVec = normVecs[i];
      final lowVec = NghGraphEngine.extractLow48(fullVec);
      _insertQLow.setRange(0, _lowDim, lowVec);
      final qLowSimd = _insertQLowSimd;

      var bestRoot0 = 0;
      var bestRoot1 = 0;
      var maxScore0 = -1e9;
      var maxScore1 = -1e9;
      final numRoots = state.numRootCentroids;
      final rootSimd = state.rootCentroids48Simd;
      for (int r = 0; r < numRoots; r++) {
        final s = innerProduct48(qLowSimd, rootSimd, r * 12);
        if (s > maxScore0) {
          maxScore1 = maxScore0;
          bestRoot1 = bestRoot0;
          maxScore0 = s;
          bestRoot0 = r;
        } else if (s > maxScore1) {
          maxScore1 = s;
          bestRoot1 = r;
        }
      }

      final sq8 = ScalarQuantizer.quantize(fullVec);
      final nodeId = _allocNodeId();
      _liveCount++;

      var farThresh = catchUpExpandedL0
          ? 0.0
          : NghGraphEngine.l0FarSpawnThreshold(
              state.numRootCentroids,
              maxRoots: state.maxRoots,
            );
      final farBoost = l0FarSpawnBoost;
      if (farBoost != null) {
        farThresh = min(l0FarSpawnCap, farThresh + farBoost);
      }
      if (state.canGrowRoot && maxScore0 < farThresh) {
        final spawned = spawnFarL0Root(lowVec);
        if (spawned != null) {
          insertIntoRoot(spawned, nodeId, pk, sq8, lowVec, qLowSimd);
          continue;
        }
      }

      insertIntoRoot(bestRoot0, nodeId, pk, sq8, lowVec, qLowSimd);
      if (numRoots > 1 &&
          bestRoot1 != bestRoot0 &&
          maxScore1 >= maxScore0 * dualRatio) {
        insertIntoRoot(bestRoot1, nodeId, pk, sq8, lowVec, qLowSimd);
      }
    }

    // 4. Drain deferred mid summaries, amortize heavy-root-split across >=64
    //    inserts, and refresh only the L0 roots actually touched in this batch.
    flushAllPendingBubbles();
    _insertsSinceHeavySplitCheck += validPks.length;
    var didHeavySplit = false;
    if (_insertsSinceHeavySplitCheck >= 64) {
      _insertsSinceHeavySplitCheck = 0;
      didHeavySplit = tryHeavyRootSplit();
    }
    if (didHeavySplit || touchedRootCount >= state.numRootCentroids) {
      for (int r = 0; r < state.numRootCentroids; r++) {
        refreshRootCentroidFromHead(r);
      }
    } else {
      for (int i = 0; i < touchedRootCount; i++) {
        refreshRootCentroidFromHead(_touchedRoots[i]);
      }
    }
  }

  /// Mark [pk] removed across all dual-homed leaves in O(1).
  bool removePk(String pk) {
    final locs = _pkLocators.remove(pk);
    if (locs == null || locs.isEmpty) return false;
    for (int i = 0; i < locs.length; i++) {
      final page = locs[i].page;
      page.markSlotDeleted(locs[i].slot);
      final totalSlots = page.slots.length;
      if (totalSlots > 0) {
        final live = page.liveSlotCount;
        if (live == 0 || (totalSlots - live) > (totalSlots >> 1)) {
          _compactPendingLeaves.add(page);
        }
      }
    }
    _liveCount--;
    _deletedCount += locs.length;
    if (_liveCount <= 0) {
      clear();
    }
    return true;
  }

  /// True when continuous churn (writes + partial flush evictions without ever
  /// draining to zero) has inflated [_nextNodeId] / [_visitedTag], built
  /// excessive dead slots, or fragmented empty leaf/nav pages. Callers can
  /// destroy and lazily rebuild on next search with zero secondary
  /// quantization loss.
  bool get needsRebuild {
    if (_liveCount <= 0) return false;
    if (_nextNodeId > max(4096, _liveCount * 4)) return true;
    final expectedLeaves = max(1, _liveCount ~/ max(1, _maxSlotsPerPage >> 2));
    if (_leafCount > max(64, expectedLeaves * 4)) return true;
    // Each active L0 root legitimately owns a head nav page (up to _maxL0Roots),
    // so only flag nav bloat well above the healthy root + tree ceiling.
    final navCeiling = max(_maxL0Roots * 4, expectedLeaves * 4);
    if (_navPages.length > navCeiling) return true;
    if (_deletedCount > max(1024, _liveCount * 4)) return true;
    return false;
  }

  @pragma('vm:prefer-inline')
  void _compactSingleDirtyLeaf(NghLeafPage leaf) {
    final total = leaf.slots.length;
    if (total == 0) return;
    final live = leaf.liveSlotCount;
    final dead = total - live;
    if (live == 0) {
      leaf.replaceSlots(const <NghLeafSlot>[]);
      _deletedCount = max(0, _deletedCount - dead);
      _totalSlotCount = max(0, _totalSlotCount - dead);
    } else if (dead > (total >> 1)) {
      final liveOnly = <NghLeafSlot>[];
      for (int s = 0; s < total; s++) {
        final slot = leaf.slots[s];
        if (!slot.isDeleted) liveOnly.add(slot);
      }
      leaf.replaceSlots(liveOnly);
      _deletedCount = max(0, _deletedCount - dead);
      _totalSlotCount = max(0, _totalSlotCount - dead);
    }
  }

  /// Reclaim tombstones incrementally over dirty leaves flagged by [removePk].
  ///
  /// When [maxLeaves] is provided (e.g. on synchronous search paths), bounds
  /// work to at most [maxLeaves] leaves (<0.1ms) to protect UI frame budgets.
  void compactIfNeeded({int? maxLeaves}) {
    if (_liveCount <= 0) {
      clear();
      return;
    }
    if (_compactPendingLeaves.isEmpty ||
        _deletedCount <= _liveCount ||
        (_liveCount + _deletedCount) <= 256) {
      return;
    }
    var budget = maxLeaves ?? _compactPendingLeaves.length;
    while (_compactPendingLeaves.isNotEmpty && budget > 0) {
      final leaf = _compactPendingLeaves.first;
      _compactPendingLeaves.remove(leaf);
      _compactSingleDirtyLeaf(leaf);
      budget--;
    }
  }

  /// Cooperative async compaction using [YieldController] so large-batch
  /// partial flush evictions never stall the UI main thread.
  Future<void> compactIfNeededAsync({
    YieldController? yieldController,
    bool Function()? shouldAbort,
  }) async {
    if (_liveCount <= 0) {
      clear();
      return;
    }
    if (_compactPendingLeaves.isEmpty ||
        _deletedCount <= _liveCount ||
        (_liveCount + _deletedCount) <= 256) {
      return;
    }
    final yc = yieldController ??
        YieldController(
          'NghPendingOverlayIndex.compactIfNeeded',
          checkInterval: 64,
          budgetMs: 8,
        );
    while (_compactPendingLeaves.isNotEmpty) {
      if (shouldAbort != null && shouldAbort()) return;
      final y = yc.maybeYield();
      if (y != null) await y;
      if (shouldAbort != null && shouldAbort()) return;
      if (_liveCount <= 0) {
        clear();
        return;
      }
      if (_compactPendingLeaves.isEmpty) return;
      final leaf = _compactPendingLeaves.first;
      _compactPendingLeaves.remove(leaf);
      _compactSingleDirtyLeaf(leaf);
    }
  }

  /// Release all allocated pages, scratch object references, and reset to empty.
  void clear() {
    _state = null;
    _navPages
      ..clear()
      ..add(null);
    _leafPages
      ..clear()
      ..add(null);
    _pkLocators.clear();
    _compactPendingLeaves.clear();
    _pickedLeaves.fillRange(0, _pickedLeaves.length, null);
    _pickedLeafPages.fillRange(0, _pickedLeafPages.length, null);
    _branchHeap.releaseReferences();
    _slotHeap.releaseReferences();
    _topHeap.releaseAndShrink(64);
    _scratchQFull = null;
    _scratchQFullSimd = null;
    if (_splitScoresScratch.length > 512) {
      _splitScoresScratch = Float64List(128);
      _splitIndicesScratch = Int32List(128);
    }
    _leafCount = 0;
    _liveCount = 0;
    _deletedCount = 0;
    _totalSlotCount = 0;
    _nextNodeId = 1;
    _insertsSinceHeavySplitCheck = 0;
    if (_visitedTag.length > 4096) {
      _visitedTag = Int32List(256);
      _currentStamp = 0;
    }
  }

  // =====================================================================
  // Directed Hierarchical Search (100% Aligned with NghGraphEngine)
  // =====================================================================

  /// Synchronous directed hierarchical search over all live pending vectors.
  List<VectorSearchResult> searchSync({
    required Float32List query,
    required int topK,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    Set<String>? excludedPks,
  }) {
    final state = _state;
    if (_liveCount <= 0 ||
        state == null ||
        state.numRootCentroids <= 0 ||
        topK <= 0 ||
        dimensions <= 0) {
      return const <VectorSearchResult>[];
    }

    final isCosine = metric == VectorDistanceMetric.cosine;
    final isIP = metric == VectorDistanceMetric.innerProduct;
    final isL2 = !isCosine && !isIP;
    final dim = dimensions;

    Float32List searchQuery = query;
    if (isCosine) {
      final normBuf = _ensureScratchQFull();
      _normalizeInto(query, normBuf, dim);
      searchQuery = normBuf;
    }

    final searchQuerySimd = identical(searchQuery, _scratchQFull)
        ? _scratchQFullSimd
        : ((searchQuery.offsetInBytes & 15) == 0 && searchQuery.length >= 4
            ? Float32x4List.view(
                searchQuery.buffer,
                searchQuery.offsetInBytes,
                searchQuery.length >> 2,
              )
            : null);

    NghGraphEngine.extractLow48Into(
      searchQuery,
      _scratchQLow,
      fullSimd: searchQuerySimd,
      outSimd: _scratchQLowSimd,
    );

    // Compute qFullSum and qSquaredNorm.
    double qFullSum = 0.0;
    double qSquaredNorm = 0.0;
    final qLen = min(dim, searchQuery.length);
    for (int d = 0; d < qLen; d++) {
      final v = searchQuery[d];
      qFullSum += v;
      qSquaredNorm += v * v;
    }

    final plan = NghGraphEngine.resolveCentroidBTreeProbePlan(
      totalVectors: _liveCount,
      topK: topK,
      dimensions: dim,
      leafPageSize: _leafPageSize,
      leafPageCount: _leafCount,
      searchDepth: searchDepth,
    );

    final stamp = _nextQueryStamp();
    final stampCheck = _visitedTag;
    final hasExcluded = excludedPks != null && excludedPks.isNotEmpty;
    final hasThreshold = distanceThreshold != null;
    final double effThreshold;
    if (!hasThreshold) {
      effThreshold = 0.0;
    } else if (isL2) {
      effThreshold = distanceThreshold < 0.0
          ? -1.0
          : distanceThreshold * distanceThreshold;
    } else {
      effThreshold = distanceThreshold;
    }

    final calibration = VectorScoreCalibrator.forQuery(dim, _liveCount);
    _topHeap.reset(topK);

    // Ultra-fast exact path for small pending sets (<= candSlots): score every
    // live slot directly with zero 48-D approximation loss.
    if (_liveCount <= plan.candSlots && _leafCount <= 64) {
      for (int li = 1; li < _leafPages.length; li++) {
        final leaf = _leafPages[li];
        if (leaf == null) continue;
        final slots = leaf.slots;
        for (int si = 0; si < slots.length; si++) {
          final slot = slots[si];
          if ((slot.flags & NghLeafSlot.flagDeleted) != 0) continue;
          final nodeId = slot.nodeId;
          if (nodeId < stampCheck.length) {
            if (stampCheck[nodeId] == stamp) continue;
            stampCheck[nodeId] = stamp;
          }
          final pk = slot.primaryKey;
          if (hasExcluded && excludedPks.contains(pk)) continue;
          _rescoreAndPushSlot(
            slot: slot,
            pk: pk,
            q: searchQuery,
            qFullSum: qFullSum,
            qSquaredNorm: qSquaredNorm,
            dim: dim,
            isCosine: isCosine,
            isIP: isIP,
            hasThreshold: hasThreshold,
            effThreshold: effThreshold,
            minScore: minScore,
            calibration: calibration,
          );
        }
      }
      return _topHeap.drainSorted();
    }

    // 1. Level 0: score all L0 roots (identical to NghGraphEngine).
    final qLowSimd = _scratchQLowSimd;
    final q0 = qLowSimd[0];
    final q1 = qLowSimd[1];
    final q2 = qLowSimd[2];
    final q3 = qLowSimd[3];
    final q4 = qLowSimd[4];
    final q5 = qLowSimd[5];
    final q6 = qLowSimd[6];
    final q7 = qLowSimd[7];
    final q8 = qLowSimd[8];
    final q9 = qLowSimd[9];
    final q10 = qLowSimd[10];
    final q11 = qLowSimd[11];

    final numRoots = state.numRootCentroids;
    final wantRoots = plan.wantRoots;
    final rootSimd = state.rootCentroids48Simd;
    int rootsToProbe = 0;

    if (wantRoots <= 6) {
      int r0 = 0, r1 = 0, r2 = 0, r3 = 0, r4 = 0, r5 = 0;
      double s0 = -1e9, s1 = -1e9, s2 = -1e9, s3 = -1e9, s4 = -1e9, s5 = -1e9;
      for (int i = 0; i < numRoots; i++) {
        final s = innerProduct48Reg(
          q0,
          q1,
          q2,
          q3,
          q4,
          q5,
          q6,
          q7,
          q8,
          q9,
          q10,
          q11,
          rootSimd,
          i * 12,
        );
        if (s > s0) {
          s5 = s4;
          r5 = r4;
          s4 = s3;
          r4 = r3;
          s3 = s2;
          r3 = r2;
          s2 = s1;
          r2 = r1;
          s1 = s0;
          r1 = r0;
          s0 = s;
          r0 = i;
        } else if (s > s1) {
          s5 = s4;
          r5 = r4;
          s4 = s3;
          r4 = r3;
          s3 = s2;
          r3 = r2;
          s2 = s1;
          r2 = r1;
          s1 = s;
          r1 = i;
        } else if (s > s2) {
          s5 = s4;
          r5 = r4;
          s4 = s3;
          r4 = r3;
          s3 = s2;
          r3 = r2;
          s2 = s;
          r2 = i;
        } else if (s > s3) {
          s5 = s4;
          r5 = r4;
          s4 = s3;
          r4 = r3;
          s3 = s;
          r3 = i;
        } else if (s > s4) {
          s5 = s4;
          r5 = r4;
          s4 = s;
          r4 = i;
        } else if (s > s5) {
          s5 = s;
          r5 = i;
        }
      }
      rootsToProbe = min(wantRoots, numRoots);
      if (rootsToProbe > 0) _probedRoots[0] = r0;
      if (rootsToProbe > 1) _probedRoots[1] = r1;
      if (rootsToProbe > 2) _probedRoots[2] = r2;
      if (rootsToProbe > 3) _probedRoots[3] = r3;
      if (rootsToProbe > 4) _probedRoots[4] = r4;
      if (rootsToProbe > 5) _probedRoots[5] = r5;
    } else {
      final maxTrack = min(numRoots, _rootScores.length);
      for (int i = 0; i < maxTrack; i++) {
        _rootScores[i] = innerProduct48Reg(
          q0,
          q1,
          q2,
          q3,
          q4,
          q5,
          q6,
          q7,
          q8,
          q9,
          q10,
          q11,
          rootSimd,
          i * 12,
        );
        _rootIndices[i] = i;
      }
      rootsToProbe = min(wantRoots, maxTrack);
      for (int i = 0; i < rootsToProbe; i++) {
        var bestIdx = i;
        var bestScore = _rootScores[i];
        for (int j = i + 1; j < maxTrack; j++) {
          if (_rootScores[j] > bestScore) {
            bestScore = _rootScores[j];
            bestIdx = j;
          }
        }
        if (bestIdx != i) {
          final ts = _rootScores[i];
          _rootScores[i] = _rootScores[bestIdx];
          _rootScores[bestIdx] = ts;
          final ti = _rootIndices[i];
          _rootIndices[i] = _rootIndices[bestIdx];
          _rootIndices[bestIdx] = ti;
        }
        _probedRoots[i] = _rootIndices[i];
      }
    }

    // 2. Level 1+: descend each probed L0 root with adaptive mid beam.
    final maxLeavesToRead = min(plan.wantLeaves, _pickedLeaves.length);
    final beamWidth = plan.beamWidth;
    _branchHeap.reset(maxLeavesToRead);
    for (int r = 0; r < rootsToProbe; r++) {
      _scoreNavSubtreeSync(
        state: state,
        rootId: _probedRoots[r],
        q0: q0,
        q1: q1,
        q2: q2,
        q3: q3,
        q4: q4,
        q5: q5,
        q6: q6,
        q7: q7,
        q8: q8,
        q9: q9,
        q10: q10,
        q11: q11,
        maxLeavesToRead: maxLeavesToRead,
        beamWidth: beamWidth,
      );
    }

    // Best-first leaf order (strongest 48-D hits fill slotHeap first).
    final leavesToPick = _branchHeap.size;
    for (int i = 0; i < leavesToPick; i++) {
      _pickedLeaves[i] = _branchHeap.entries[i + 1];
      _rootScores[i] = _branchHeap.scores[i + 1];
    }
    if (leavesToPick > 2) {
      for (int i = 1; i < leavesToPick; i++) {
        final entry = _pickedLeaves[i];
        final score = _rootScores[i];
        var j = i - 1;
        while (j >= 0 && _rootScores[j] < score) {
          _pickedLeaves[j + 1] = _pickedLeaves[j];
          _rootScores[j + 1] = _rootScores[j];
          j--;
        }
        _pickedLeaves[j + 1] = entry;
        _rootScores[j + 1] = score;
      }
    }
    for (int i = 0; i < leavesToPick; i++) {
      _pickedLeafPages[i] = _resolveLeaf(_pickedLeaves[i]!.leafPageId);
    }

    // 3. Level 2A: 48-D SIMD coarse scoring with stamp dedup into slotHeap.
    _slotHeap.reset(plan.candSlots);
    final heap = _slotHeap;
    final heapCap = heap.capacity;
    for (int l = 0; l < leavesToPick; l++) {
      final leafPage = _pickedLeafPages[l];
      if (leafPage == null) continue;
      if (leafPage.searchLow48Simd == null) {
        leafPage.ensureLow48Ready();
      }
      final packed = leafPage.searchLow48Simd;
      final liveSlots = leafPage.searchLiveSlots;
      if (packed == null || liveSlots == null) continue;

      final n = liveSlots.length;
      var i = 0;
      final n2 = n - 1;
      while (i < n2) {
        final slot0 = liveSlots[i];
        final slot1 = liveSlots[i + 1];
        final id0 = slot0.nodeId;
        final id1 = slot1.nodeId;
        var skip0 = (slot0.flags & NghLeafSlot.flagDeleted) != 0;
        var skip1 = (slot1.flags & NghLeafSlot.flagDeleted) != 0;
        if (!skip0 && id0 < stampCheck.length) {
          if (stampCheck[id0] == stamp) {
            skip0 = true;
          } else {
            stampCheck[id0] = stamp;
          }
        }
        if (!skip1 && id1 < stampCheck.length) {
          if (stampCheck[id1] == stamp) {
            skip1 = true;
          } else {
            stampCheck[id1] = stamp;
          }
        }
        if (!skip0) {
          final s48 = innerProduct48Reg(
            q0,
            q1,
            q2,
            q3,
            q4,
            q5,
            q6,
            q7,
            q8,
            q9,
            q10,
            q11,
            packed,
            i * 12,
          );
          if (!(heap.size >= heapCap && s48 <= heap.minScore)) {
            heap.push(slot0, s48);
          }
        }
        if (!skip1) {
          final s48 = innerProduct48Reg(
            q0,
            q1,
            q2,
            q3,
            q4,
            q5,
            q6,
            q7,
            q8,
            q9,
            q10,
            q11,
            packed,
            (i + 1) * 12,
          );
          if (!(heap.size >= heapCap && s48 <= heap.minScore)) {
            heap.push(slot1, s48);
          }
        }
        i += 2;
      }
      if (i < n) {
        final slot = liveSlots[i];
        final id = slot.nodeId;
        var skip = (slot.flags & NghLeafSlot.flagDeleted) != 0;
        if (!skip && id < stampCheck.length) {
          if (stampCheck[id] == stamp) {
            skip = true;
          } else {
            stampCheck[id] = stamp;
          }
        }
        if (!skip) {
          final s48 = innerProduct48Reg(
            q0,
            q1,
            q2,
            q3,
            q4,
            q5,
            q6,
            q7,
            q8,
            q9,
            q10,
            q11,
            packed,
            i * 12,
          );
          if (!(heap.size >= heapCap && s48 <= heap.minScore)) {
            heap.push(slot, s48);
          }
        }
      }
    }

    // 4. Level 2B: full-dimension SQ8 rescore on top [plan.candSlots].
    final slotCount = _slotHeap.size;
    for (int i = 1; i <= slotCount; i++) {
      final slot = _slotHeap.slots[i]!;
      _slotHeap.slots[i] = null;
      if ((slot.flags & NghLeafSlot.flagDeleted) != 0) continue;
      final pk = slot.primaryKey;
      if (hasExcluded && excludedPks.contains(pk)) continue;
      _rescoreAndPushSlot(
        slot: slot,
        pk: pk,
        q: searchQuery,
        qFullSum: qFullSum,
        qSquaredNorm: qSquaredNorm,
        dim: dim,
        isCosine: isCosine,
        isIP: isIP,
        hasThreshold: hasThreshold,
        effThreshold: effThreshold,
        minScore: minScore,
        calibration: calibration,
      );
    }
    _slotHeap.clear();
    if (leavesToPick > 0) {
      _pickedLeaves.fillRange(0, leavesToPick, null);
      _pickedLeafPages.fillRange(0, leavesToPick, null);
      _branchHeap.entries.fillRange(1, leavesToPick + 1, null);
    }
    _branchHeap.clear();

    return _topHeap.drainSorted();
  }

  // =====================================================================
  // Internal Navigation & Scoring Helpers
  // =====================================================================

  void _scoreNavSubtreeSync({
    required CentroidBTreeState state,
    required int rootId,
    required Float32x4 q0,
    required Float32x4 q1,
    required Float32x4 q2,
    required Float32x4 q3,
    required Float32x4 q4,
    required Float32x4 q5,
    required Float32x4 q6,
    required Float32x4 q7,
    required Float32x4 q8,
    required Float32x4 q9,
    required Float32x4 q10,
    required Float32x4 q11,
    required int maxLeavesToRead,
    required int beamWidth,
  }) {
    if (rootId < 0 || rootId >= state.firstInternalByRoot.length) return;
    final head = state.firstInternalByRoot[rootId];
    if (head.isNone) return;

    var frontier = <NghPageId>[head];
    var hop = 0;
    while (frontier.isNotEmpty) {
      if (++hop > NghNavBTreePage.maxTreeHops) {
        throw DbException([
          GeneralStatus(
            type: ResultType.engError,
            message:
                'NGH overlay nav descent exceeded maxTreeHops=${NghNavBTreePage.maxTreeHops} (root=$rootId).',
          )
        ]);
      }
      final midScored = <({NghPageId child, double score})>[];
      var sawMid = false;
      for (int fi = 0; fi < frontier.length; fi++) {
        final page = _resolveNav(frontier[fi]);
        if (page == null) continue;
        page.ensureSearch48Ready();
        final packed = page.search48Simd!;
        final entries = page.entries;
        final n = entries.length;
        if (page.isLeafLevel) {
          for (int i = 0; i < n; i++) {
            final s = innerProduct48Reg(
              q0,
              q1,
              q2,
              q3,
              q4,
              q5,
              q6,
              q7,
              q8,
              q9,
              q10,
              q11,
              packed,
              i * 12,
            );
            if (_branchHeap.size >= maxLeavesToRead &&
                s <= _branchHeap.minScore) {
              continue;
            }
            _branchHeap.push(entries[i], s);
          }
        } else {
          sawMid = true;
          for (int i = 0; i < n; i++) {
            final e = entries[i];
            if (e.childPageId.isNone) continue;
            final s = innerProduct48Reg(
              q0,
              q1,
              q2,
              q3,
              q4,
              q5,
              q6,
              q7,
              q8,
              q9,
              q10,
              q11,
              packed,
              i * 12,
            );
            midScored.add((child: e.childPageId, score: s));
          }
        }
      }
      if (!sawMid) return;
      midScored.sort((a, b) => b.score.compareTo(a.score));
      final take = NghGraphEngine.navBeamTake(
        beamWidth: beamWidth,
        midScored: midScored,
      );
      frontier = <NghPageId>[
        for (int i = 0; i < take; i++) midScored[i].child,
      ];
    }
  }

  @pragma('vm:prefer-inline')
  void _rescoreAndPushSlot({
    required NghLeafSlot slot,
    required String pk,
    required Float32List q,
    required double qFullSum,
    required double qSquaredNorm,
    required int dim,
    required bool isCosine,
    required bool isIP,
    required bool hasThreshold,
    required double effThreshold,
    required double? minScore,
    required VectorScoreCalibration calibration,
  }) {
    final codes = slot.sq8Codes;
    double dot0 = 0.0;
    double dot1 = 0.0;
    int d = 0;
    final n = min(dim, codes.length);
    if (n > 16) {
      final unroll16 = n - 15;
      while (d < unroll16) {
        dot0 += q[d] * codes[d] +
            q[d + 2] * codes[d + 2] +
            q[d + 4] * codes[d + 4] +
            q[d + 6] * codes[d + 6] +
            q[d + 8] * codes[d + 8] +
            q[d + 10] * codes[d + 10] +
            q[d + 12] * codes[d + 12] +
            q[d + 14] * codes[d + 14];
        dot1 += q[d + 1] * codes[d + 1] +
            q[d + 3] * codes[d + 3] +
            q[d + 5] * codes[d + 5] +
            q[d + 7] * codes[d + 7] +
            q[d + 9] * codes[d + 9] +
            q[d + 11] * codes[d + 11] +
            q[d + 13] * codes[d + 13] +
            q[d + 15] * codes[d + 15];
        d += 16;
      }
    }
    while (d < n) {
      dot0 += q[d] * codes[d];
      d++;
    }

    final ip = slot.offset * qFullSum + slot.scale * (dot0 + dot1);
    final double internalDist;
    if (isCosine) {
      final sn = slot.squaredNorm;
      final cosSim =
          (sn > 0.99 && sn < 1.01) ? ip : (sn > 0 ? ip / sqrt(sn) : 0.0);
      internalDist = cosSim >= 1.0 ? 0.0 : (cosSim <= 0.0 ? 1.0 : 1.0 - cosSim);
    } else if (isIP) {
      internalDist = -ip;
    } else {
      final d2 = qSquaredNorm + slot.squaredNorm - 2.0 * ip;
      internalDist = d2 < 0.0 ? 0.0 : d2;
    }

    if (hasThreshold && internalDist > effThreshold) return;

    final ({double distance, double rawScore, double score}) calibrated;
    switch (metric) {
      case VectorDistanceMetric.cosine:
        calibrated = VectorScoreCalibrator.fromCosine(
          cosineSimilarity: 1.0 - internalDist,
          calibration: calibration,
          validNorms: qSquaredNorm > 0.0 && slot.squaredNorm > 0.0,
        );
      case VectorDistanceMetric.innerProduct:
        calibrated = VectorScoreCalibrator.fromInnerProduct(
          innerProduct: -internalDist,
          querySquaredNorm: qSquaredNorm,
          candidateSquaredNorm: slot.squaredNorm,
          calibration: calibration,
        );
      case VectorDistanceMetric.l2:
        calibrated = VectorScoreCalibrator.fromSquaredL2(
          squaredDistance: internalDist,
          querySquaredNorm: qSquaredNorm,
          candidateSquaredNorm: slot.squaredNorm,
          calibration: calibration,
        );
    }
    if (minScore != null && calibrated.score < minScore) return;

    _topHeap.push(
      pk: pk,
      distance: calibrated.distance,
      rawScore: calibrated.rawScore,
      score: calibrated.score,
    );
  }

  static ({int bestIdx, double bestScore, int secondIdx, double secondScore})
      _insertTop2Nav(NghNavBTreePage page, Float32x4List qLowSimd) {
    final entries = page.entries;
    final n = entries.length;
    var bestIdx = 0;
    var secondIdx = -1;
    var bestScore = -1e9;
    var secondScore = -1e9;
    for (int i = 0; i < n; i++) {
      final s = innerProduct48(qLowSimd, entries[i].centroid48DSimd, 0);
      if (s > bestScore) {
        secondScore = bestScore;
        secondIdx = bestIdx;
        bestScore = s;
        bestIdx = i;
      } else if (s > secondScore) {
        secondScore = s;
        secondIdx = i;
      }
    }
    return (
      bestIdx: bestIdx,
      bestScore: bestScore,
      secondIdx: secondIdx,
      secondScore: secondScore,
    );
  }

  static void _quicksortProj(
    Float64List scores,
    Int32List indices,
    int low,
    int high,
  ) {
    if (low >= high) return;
    if (high - low < 12) {
      for (int i = low + 1; i <= high; i++) {
        final s = scores[i];
        final idx = indices[i];
        int j = i - 1;
        while (j >= low &&
            (scores[j] < s || (scores[j] == s && indices[j] > idx))) {
          scores[j + 1] = scores[j];
          indices[j + 1] = indices[j];
          j--;
        }
        scores[j + 1] = s;
        indices[j + 1] = idx;
      }
      return;
    }
    final mid = low + ((high - low) >> 1);
    final pScore = scores[mid];
    final pIndex = indices[mid];

    int i = low;
    int j = high;
    while (i <= j) {
      while (
          scores[i] > pScore || (scores[i] == pScore && indices[i] < pIndex)) {
        i++;
      }
      while (
          scores[j] < pScore || (scores[j] == pScore && indices[j] > pIndex)) {
        j--;
      }
      if (i <= j) {
        final ts = scores[i];
        scores[i] = scores[j];
        scores[j] = ts;
        final ti = indices[i];
        indices[i] = indices[j];
        indices[j] = ti;
        i++;
        j--;
      }
    }
    if (low < j) _quicksortProj(scores, indices, low, j);
    if (i < high) _quicksortProj(scores, indices, i, high);
  }

  // =====================================================================
  // Page Table, Node ID & Placement Bookkeeping
  // =====================================================================

  @pragma('vm:prefer-inline')
  NghPageId _allocNavPage(NghNavBTreePage page) {
    final no = _navPages.length;
    _navPages.add(page);
    return NghPageId(0, no);
  }

  @pragma('vm:prefer-inline')
  NghPageId _allocLeafPage(NghLeafPage page) {
    final no = _leafPages.length;
    _leafPages.add(page);
    _leafCount++;
    return NghPageId(0, no);
  }

  @pragma('vm:prefer-inline')
  NghNavBTreePage? _resolveNav(NghPageId id) {
    if (id.isNone || id.pageNo <= 0 || id.pageNo >= _navPages.length) {
      return null;
    }
    return _navPages[id.pageNo];
  }

  @pragma('vm:prefer-inline')
  NghLeafPage? _resolveLeaf(NghPageId id) {
    if (id.isNone || id.pageNo <= 0 || id.pageNo >= _leafPages.length) {
      return null;
    }
    return _leafPages[id.pageNo];
  }

  @pragma('vm:prefer-inline')
  int _allocNodeId() {
    final id = _nextNodeId++;
    if (id >= _visitedTag.length) {
      var newCap = _visitedTag.length << 1;
      while (newCap <= id) {
        newCap <<= 1;
      }
      _visitedTag = Int32List(newCap);
      _currentStamp = 0;
    }
    return id;
  }

  @pragma('vm:prefer-inline')
  int _nextQueryStamp() {
    _currentStamp++;
    if (_currentStamp >= 2147483640) {
      _visitedTag.fillRange(0, _visitedTag.length, 0);
      _currentStamp = 1;
    }
    return _currentStamp;
  }

  @pragma('vm:prefer-inline')
  void _registerPlacement(String pk, NghLeafPage page, NghLeafSlot slot) {
    final list = _pkLocators[pk];
    if (list == null) {
      _pkLocators[pk] = <_PkLeafPlacement>[_PkLeafPlacement(page, slot)];
    } else {
      list.add(_PkLeafPlacement(page, slot));
    }
  }

  @pragma('vm:prefer-inline')
  void _relocatePlacement(
    String pk,
    NghLeafPage oldPage,
    NghLeafPage newPage,
    NghLeafSlot slot,
  ) {
    final list = _pkLocators[pk];
    if (list == null) return;
    for (int i = 0; i < list.length; i++) {
      if (identical(list[i].slot, slot) && identical(list[i].page, oldPage)) {
        list[i].page = newPage;
        return;
      }
    }
  }

  Float32List _ensureScratchQFull() {
    var buf = _scratchQFull;
    if (buf == null || buf.length < dimensions) {
      buf = Float32List(dimensions);
      _scratchQFull = buf;
      _scratchQFullSimd = Float32x4List.view(
        buf.buffer,
        0,
        max(0, dimensions >> 2),
      );
    }
    return buf;
  }

  static void _normalizeInto(Float32List src, Float32List dst, int dim) {
    final n = min(dim, src.length);
    var normSq = 0.0;
    for (int i = 0; i < n; i++) {
      final v = src[i];
      normSq += v * v;
    }
    if (normSq > 1e-12) {
      final inv = 1.0 / sqrt(normSq);
      for (int i = 0; i < n; i++) {
        dst[i] = src[i] * inv;
      }
    } else {
      for (int i = 0; i < n; i++) {
        dst[i] = 0.0;
      }
    }
    for (int i = n; i < dim; i++) {
      dst[i] = 0.0;
    }
  }
}

final class _PkLeafPlacement {
  NghLeafPage page;
  final NghLeafSlot slot;
  _PkLeafPlacement(this.page, this.slot);
}

final class _NavPathStep {
  final NghPageId pageId;
  final NghNavBTreePage page;
  final int childIdx;
  const _NavPathStep(this.pageId, this.page, this.childIdx);
}

final class _PendingBubble {
  final int rootId;
  final NghPageId childId;
  final NghNavBTreePage childPage;
  final List<_NavPathStep> path;
  const _PendingBubble({
    required this.rootId,
    required this.childId,
    required this.childPage,
    required this.path,
  });
}

/// Reusable max-heap (ordered by worst distance at root) for Top-K results.
final class _OverlayTopKHeap {
  List<String?> _pks;
  Float64List _dists;
  Float64List _rawScores;
  Float64List _scores;
  int _size = 0;
  int _capacity;

  _OverlayTopKHeap(int initialCapacity)
      : _capacity = max(1, initialCapacity),
        _pks = List<String?>.filled(max(1, initialCapacity) + 1, null),
        _dists = Float64List(max(1, initialCapacity) + 1),
        _rawScores = Float64List(max(1, initialCapacity) + 1),
        _scores = Float64List(max(1, initialCapacity) + 1);

  void reset(int k) {
    final cap = max(1, k);
    if (cap >= _pks.length) {
      _pks = List<String?>.filled(cap + 1, null);
      _dists = Float64List(cap + 1);
      _rawScores = Float64List(cap + 1);
      _scores = Float64List(cap + 1);
    }
    _capacity = cap;
    _size = 0;
  }

  /// Release retained PK strings and shrink oversized scratch arrays.
  void releaseAndShrink(int defaultCap) {
    final cap = max(1, defaultCap);
    if (_pks.length > cap * 4 + 1) {
      _pks = List<String?>.filled(cap + 1, null);
      _dists = Float64List(cap + 1);
      _rawScores = Float64List(cap + 1);
      _scores = Float64List(cap + 1);
      _capacity = cap;
    } else {
      _pks.fillRange(0, _pks.length, null);
    }
    _size = 0;
  }

  @pragma('vm:prefer-inline')
  void push({
    required String pk,
    required double distance,
    required double rawScore,
    required double score,
  }) {
    if (_size >= _capacity) {
      if (distance >= _dists[1]) return;
      var i = 1;
      var child = 2;
      while (child <= _size) {
        if (child < _size && _dists[child + 1] > _dists[child]) {
          child++;
        }
        if (distance >= _dists[child]) break;
        _pks[i] = _pks[child];
        _dists[i] = _dists[child];
        _rawScores[i] = _rawScores[child];
        _scores[i] = _scores[child];
        i = child;
        child = i << 1;
      }
      _pks[i] = pk;
      _dists[i] = distance;
      _rawScores[i] = rawScore;
      _scores[i] = score;
      return;
    }

    _size++;
    var i = _size;
    var parent = i >> 1;
    while (i > 1 && _dists[parent] < distance) {
      _pks[i] = _pks[parent];
      _dists[i] = _dists[parent];
      _rawScores[i] = _rawScores[parent];
      _scores[i] = _scores[parent];
      i = parent;
      parent = i >> 1;
    }
    _pks[i] = pk;
    _dists[i] = distance;
    _rawScores[i] = rawScore;
    _scores[i] = score;
  }

  List<VectorSearchResult> drainSorted() {
    if (_size == 0) return const <VectorSearchResult>[];
    final out = <VectorSearchResult>[];
    for (int i = 1; i <= _size; i++) {
      out.add(VectorSearchResult(
        primaryKey: _pks[i]!,
        distance: _dists[i],
        rawScore: _rawScores[i],
        score: _scores[i],
      ));
      _pks[i] = null;
    }
    _size = 0;
    out.sort((a, b) => a.distance.compareTo(b.distance));
    return out;
  }
}

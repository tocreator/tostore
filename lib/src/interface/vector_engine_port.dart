import 'dart:typed_data';

import '../core/compute/yield_controller.dart';
import '../core/maintenance/prewarm_budget_ledger.dart';
import '../model/index_entry.dart';
import '../model/ngh_index_meta.dart';
import '../model/parallel_journal_entry.dart';
import '../model/query_result.dart';
import '../model/read_consistency.dart';
import '../model/table_context.dart';
import '../model/table_identity.dart';
import '../model/table_schema.dart';

/// Optional callback registered by [ToStoreModules.vector] for brute-force vector
/// condition evaluation inside [ConditionEvaluator] without statically
/// referencing `ngh/vector_score_calibrator.dart` from the core query path.
typedef VectorScoreEvaluator = ({double distance, double score}) Function({
  required VectorDistanceMetric metric,
  required int dimensions,
  required int corpusSize,
  double? nullFloorMu,
  double? nullFloorDEff,
  required double innerProduct,
  required double querySquaredNorm,
  required double candidateSquaredNorm,
});

/// Internal engine port for the optional NGH dense-vector subsystem.
///
/// Core engine components depend only on this interface so that omitting
/// [ToStoreModules.vector] allows Dart AOT tree-shaking to drop `core/ngh/` and
/// `upgrade/legacy_ngh/` completely.
abstract interface class VectorEnginePort {
  /// Global hook populated when [ToStoreModules.vector] is attached.
  static VectorScoreEvaluator? scoreEvaluator;

  void syncVectorSearchCacheBudget();

  PrewarmBudgetLedger createLeafPrewarmLedger({int? maxBytes});

  bool hasActivePendingOverlay(TableUid tableUid);

  void notifyPendingPkMutated(TableUid tableUid, String pk);

  void notifyPendingBatchMutated(TableUid tableUid, List<String> pks);

  void onPendingPkEvictedSync(TableUid tableUid, String pk);

  Future<void> onPendingEvictionFinishedAsync(
    TableUid tableUid, {
    required bool tableStillHasPending,
    YieldController? yieldController,
  });

  void onPendingTableCleared(TableUid tableUid);

  void onAllPendingCleared();

  Future<void> writeChanges({
    required TableContext table,
    List<Map<String, dynamic>> inserts = const [],
    List<IndexRecordUpdate> updates = const [],
    List<Map<String, dynamic>> deletes = const [],
    BatchContext? batchContext,
    int? concurrency,
    TableSchema? schemaOverride,
    List<IndexSchema>? targetIndexesOverride,
  });

  Future<void> applyMemoryChanges({
    required TableContext table,
    List<Map<String, dynamic>> inserts = const [],
    List<IndexRecordUpdate> updates = const [],
    List<Map<String, dynamic>> deletes = const [],
    TableSchema? schemaOverride,
  });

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
  });

  Future<int> prewarmVectorIndex(
    TableContext table,
    IndexUid indexUid, {
    int? maxBytes,
    bool navOnly = false,
    PrewarmBudgetLedger? leafLedger,
  });

  Future<NghIndexMeta?> getNghIndexMeta(TableContext table, IndexUid indexUid);

  List<String> collectLivePksFromPkStructureRedoPayloads(
    Iterable<Uint8List> pkRedoPayloads,
  );

  Future<Map<String, Map<String, dynamic>>?> preloadRecordsForPkRedo({
    required TableContext table,
    required IndexUid indexUid,
    required List<String> primaryKeys,
  });

  Future<Uint8List?> materializeLeafPkRedoPage({
    required TableContext table,
    required IndexUid indexUid,
    required Uint8List pkRedoPayload,
    Map<String, Map<String, dynamic>>? recordsByPk,
  });

  Future<void> deletePhysicalIndexArtifacts(
    TableContext table,
    IndexUid indexUid,
  );

  Future<void> beginIndexBuild(TableContext table, IndexSchema indexSchema);

  Future<void> endIndexBuild(TableContext table, IndexUid indexUid);

  Future<void> ensureIndexBuilding(TableContext table, IndexSchema indexSchema);

  Future<void> resetEmptyIndexMeta(TableContext table, IndexSchema indexSchema);

  void evictPendingOverlaysUnderPressure({bool force = false});

  int getCurrentCacheSize();

  Future<void> evictCache({
    double ratio = 0.3,
    bool force = false,
    Future<bool> Function()? shouldContinue,
  });

  void clearCacheForTable(TableUid tableUid);

  void clearCacheForIndex(TableUid tableUid, IndexUid indexUid);

  Future<void> dispose();

  Future<void> rewriteEncryptedPages(TableContext table, IndexUid indexUid);
}

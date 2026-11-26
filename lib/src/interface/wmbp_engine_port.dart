import '../core/maintenance/prewarm_budget_ledger.dart';
import '../model/index_entry.dart';
import '../model/parallel_journal_entry.dart';
import '../model/sparse_vector_data.dart';
import '../model/table_context.dart';
import '../model/table_identity.dart';
import '../model/table_schema.dart';
import '../model/text_query.dart';
import '../model/wmbp_hit.dart';

/// Internal engine port for the optional WMBP full-text and neural sparse
/// retrieval subsystem.
///
/// Core engine components depend only on this interface so that omitting
/// [ToStoreModules.textSparse] allows Dart AOT tree-shaking to drop `core/wmbp/`
/// completely.
abstract interface class WmbpEnginePort {
  List<WmbpHit>? searchTextSync({
    required TableContext table,
    required String fieldName,
    required TextQuery query,
    required int topK,
    TextMatchOperator operator = TextMatchOperator.or,
  });

  Future<List<WmbpHit>> searchText({
    required TableContext table,
    required String fieldName,
    required TextQuery query,
    required int topK,
    TextMatchOperator operator = TextMatchOperator.or,
  });

  List<WmbpHit>? searchSparseSync({
    required TableContext table,
    required String fieldName,
    required SparseVectorData query,
    required int topK,
  });

  Future<List<WmbpHit>> searchSparse({
    required TableContext table,
    required String fieldName,
    required SparseVectorData query,
    required int topK,
  });

  bool applyChangesSync({
    required TableContext table,
    required TableSchema schema,
    List<Map<String, dynamic>> inserts = const [],
    List<IndexRecordUpdate> updates = const [],
    List<Map<String, dynamic>> deletes = const [],
    List<IndexSchema>? targetIndexes,
  });

  Future<void> applyChanges({
    required TableContext table,
    required TableSchema schema,
    List<Map<String, dynamic>> inserts = const [],
    List<IndexRecordUpdate> updates = const [],
    List<Map<String, dynamic>> deletes = const [],
    bool seal = false,
    BatchContext? batchContext,
    int? concurrency,
    List<IndexSchema>? targetIndexes,
  });

  int resolveWmbpCacheBudget();

  int getCurrentCacheSize();

  Future<void> evictCaches({
    required double ratio,
    Future<bool> Function()? shouldContinue,
    bool protectFlushNav = false,
  });

  Future<int> prewarmTable(
    TableContext table, {
    PrewarmBudgetLedger? ledger,
    bool navOnly = false,
  });

  Future<void> rewriteEncryptedPages();

  void clearTable(TableUid tableUid);

  void dropIndex(TableContext table, IndexSchema index);

  void invalidateIndex(TableUid tableUid, IndexUid indexUid);

  void clearAll();
}

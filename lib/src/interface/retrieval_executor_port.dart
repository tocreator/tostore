import '../core/maintenance/promote_primary_key.dart';
import '../core/query/query_condition.dart';
import '../core/query/query_executor.dart';
import '../model/join_clause.dart';
import '../model/query_aggregation.dart';
import '../model/query_result.dart';
import '../model/read_consistency.dart';
import '../model/sparse_vector_data.dart';
import '../model/table_context.dart';
import '../model/table_schema.dart';
import '../model/text_query.dart';

/// Synchronous fast-path outcome for pure WMBP retrieval queries.
typedef PureSyncRetrievalOutcome = ({
  ExecuteResult? syncResult,
  Future<ExecuteResult>? asyncFallback,
});

/// Pure single-vector match specification extracted from [QueryBuilder].
typedef PureVectorMatchInput = ({
  String field,
  VectorData vector,
  double weight,
  int? searchDepth,
  double? distanceThreshold,
  double? minScore,
  ReadConsistency? consistency,
});

/// Pure single-text match specification extracted from [QueryBuilder].
typedef PureTextMatchInput = ({
  String field,
  TextQuery query,
  TextMatchOperator operator,
  double weight,
  double? minScore,
});

/// Pure single-sparse match specification extracted from [QueryBuilder].
typedef PureSparseMatchInput = ({
  String field,
  SparseVectorData query,
  double weight,
  double? minScore,
});

/// Abstract port for vector, full-text, sparse, and multi-way hybrid retrieval
/// orchestration.
///
/// Kept in `interface/` so [ToStoreModules.core] can tree-shake the entire
/// retrieval execution and fusion pipeline in Dart AOT builds.
abstract class RetrievalExecutorPort {
  /// Full retrieval & hybrid fusion execution entry point called by [QueryExecutor].
  Future<ExecuteResult> executeRetrievalQuery(
    TableContext table, {
    required QueryExecutor queryExecutor,
    QueryCondition? condition,
    List<String>? orderBy,
    int? limit,
    int? offset,
    String? cursor,
    List<JoinClause>? joins,
    bool onlyCount = false,
    List<QueryAggregation>? aggregations,
    List<String>? groupBy,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    RetrievalFusionMethod? fusionMethod,
  });

  /// Direct ANN fast path for pure `matchVector` queries from [QueryBuilder].
  Future<ExecuteResult?> executePureMatchVector({
    required String tableName,
    required PureVectorMatchInput pure,
    List<String>? selectedFields,
    int? limit,
  });

  /// Direct WMBP fast path for pure `matchText` queries from [QueryBuilder].
  Future<ExecuteResult?> executePureMatchText({
    required String tableName,
    required PureTextMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
  });

  /// Synchronous fast path for in-memory pure `matchText` queries.
  PureSyncRetrievalOutcome? tryExecutePureMatchTextSync({
    required String tableName,
    required PureTextMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
    required bool hasAggregationsOrJoins,
  });

  /// Direct WMBP fast path for pure `matchSparse` queries from [QueryBuilder].
  Future<ExecuteResult?> executePureMatchSparse({
    required String tableName,
    required PureSparseMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
  });

  /// Synchronous fast path for in-memory pure `matchSparse` queries.
  PureSyncRetrievalOutcome? tryExecutePureMatchSparseSync({
    required String tableName,
    required PureSparseMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
    required bool hasAggregationsOrJoins,
  });
}

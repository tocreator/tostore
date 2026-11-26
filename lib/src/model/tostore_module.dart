import '../core/engine/data_store_impl.dart';
import '../core/ngh/vector_index_manager.dart';
import '../core/ngh/vector_score_calibrator.dart';
import '../core/query/hybrid_retrieval_executor.dart';
import '../core/wmbp/wmbp_index_manager.dart';
import '../interface/retrieval_executor_port.dart';
import '../interface/tostore_module.dart';
import '../interface/vector_engine_port.dart';
import '../interface/wmbp_engine_port.dart';
import 'table_schema.dart';

/// Optional engine capability presets for [ToStore.open] and [ToStore.memory].
///
/// By default, omitting `modules` uses [ToStoreModules.all], enabling structured
/// tables, KV, dense vector search, BM25 full-text search, and neural sparse
/// vector retrieval out of the box.
///
/// To reduce Flutter/Dart AOT binary size, pass a narrower preset or combine
/// presets with `+` at every `ToStore.open` / `ToStore.memory` call site:
/// - [ToStoreModules.core]: structured tables + KV only (all retrieval engines tree-shaken)
/// - [ToStoreModules.vector]: tables + KV + dense vector search (text/sparse tree-shaken)
/// - [ToStoreModules.textSparse]: tables + KV + full-text & neural sparse (dense vector tree-shaken)
/// - `ToStoreModules.vector + ToStoreModules.textSparse`: compose any subset freely
/// - [ToStoreModules.all]: full capabilities (default)
abstract class ToStoreModules extends ToStoreModulesBase {
  const ToStoreModules._();

  /// Structured tables and KV only (vector, full-text, and neural sparse engines are tree-shaken in AOT).
  static const ToStoreModules core = _CoreOnlyModules();

  /// Structured tables, KV, and dense vector search (full-text and neural sparse are tree-shaken in AOT).
  static const ToStoreModules vector = _VectorOnlyModules();

  /// Structured tables, KV, BM25 full-text, and neural sparse retrieval (dense vector is tree-shaken in AOT).
  static const ToStoreModules textSparse = _TextSparseOnlyModules();

  /// Full capabilities: tables, KV, dense vector, BM25 full-text, and neural sparse retrieval (default).
  static const ToStoreModules all = _AllToStoreModules();

  /// Combines this module set with [other] without using SDK `List`,
  /// preserving exact Dart AOT tree-shaking for unreferenced engines.
  ToStoreModules operator +(ToStoreModules other) =>
      _CombinedModules(this, other);
}

VectorEnginePort _createVectorEngineImpl(DataStoreImpl dataStore) {
  VectorEnginePort.scoreEvaluator ??= ({
    required VectorDistanceMetric metric,
    required int dimensions,
    required int corpusSize,
    double? nullFloorMu,
    double? nullFloorDEff,
    required double innerProduct,
    required double querySquaredNorm,
    required double candidateSquaredNorm,
  }) {
    final calibration = VectorScoreCalibrator.forQuery(
      dimensions,
      corpusSize,
      mu: nullFloorMu,
      dEff: nullFloorDEff,
    );
    final scored = VectorScoreCalibrator.evaluate(
      metric: metric,
      innerProduct: innerProduct,
      querySquaredNorm: querySquaredNorm,
      candidateSquaredNorm: candidateSquaredNorm,
      calibration: calibration,
    );
    return (distance: scored.distance, score: scored.score);
  };
  return VectorIndexManager(dataStore);
}

final class _CoreOnlyModules extends ToStoreModules {
  const _CoreOnlyModules() : super._();

  @override
  int get moduleMask => 0;
}

final class _VectorOnlyModules extends ToStoreModules {
  const _VectorOnlyModules() : super._();

  @override
  int get moduleMask => 1;

  @override
  VectorEnginePort createVectorEngine(DataStoreImpl dataStore) =>
      _createVectorEngineImpl(dataStore);

  @override
  RetrievalExecutorPort createRetrievalExecutor(DataStoreImpl dataStore) =>
      HybridRetrievalExecutor(dataStore);
}

final class _TextSparseOnlyModules extends ToStoreModules {
  const _TextSparseOnlyModules() : super._();

  @override
  int get moduleMask => 2;

  @override
  WmbpEnginePort createWmbpEngine(DataStoreImpl dataStore) =>
      WmbpIndexManager(dataStore);

  @override
  RetrievalExecutorPort createRetrievalExecutor(DataStoreImpl dataStore) =>
      HybridRetrievalExecutor(dataStore);
}

final class _AllToStoreModules extends ToStoreModules {
  const _AllToStoreModules() : super._();

  @override
  int get moduleMask => 3;

  @override
  VectorEnginePort createVectorEngine(DataStoreImpl dataStore) =>
      _createVectorEngineImpl(dataStore);

  @override
  WmbpEnginePort createWmbpEngine(DataStoreImpl dataStore) =>
      WmbpIndexManager(dataStore);

  @override
  RetrievalExecutorPort createRetrievalExecutor(DataStoreImpl dataStore) =>
      HybridRetrievalExecutor(dataStore);
}

final class _CombinedModules extends ToStoreModules {
  final ToStoreModules _a;
  final ToStoreModules _b;

  const _CombinedModules(this._a, this._b) : super._();

  @override
  int get moduleMask => _a.moduleMask | _b.moduleMask;

  @override
  VectorEnginePort? createVectorEngine(DataStoreImpl dataStore) =>
      _a.createVectorEngine(dataStore) ?? _b.createVectorEngine(dataStore);

  @override
  WmbpEnginePort? createWmbpEngine(DataStoreImpl dataStore) =>
      _a.createWmbpEngine(dataStore) ?? _b.createWmbpEngine(dataStore);

  @override
  RetrievalExecutorPort? createRetrievalExecutor(DataStoreImpl dataStore) =>
      _a.createRetrievalExecutor(dataStore) ??
      _b.createRetrievalExecutor(dataStore);
}

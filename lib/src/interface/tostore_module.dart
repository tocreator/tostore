import '../core/engine/data_store_impl.dart';
import 'retrieval_executor_port.dart';
import 'vector_engine_port.dart';
import 'wmbp_engine_port.dart';

/// Internal engine contract implemented by [ToStoreModules] presets.
///
/// Kept in `interface/` with zero imports of `ngh/` or `wmbp/` so core engine
/// files stay completely decoupled for Dart AOT tree-shaking.
abstract class ToStoreModulesBase {
  /// @nodoc
  const ToStoreModulesBase();

  /// Bitmask identifier (`0` = core, `1` = vector, `2` = textSparse, `3` = all).
  int get moduleMask;

  /// @nodoc
  VectorEnginePort? createVectorEngine(DataStoreImpl dataStore) => null;

  /// @nodoc
  WmbpEnginePort? createWmbpEngine(DataStoreImpl dataStore) => null;

  /// @nodoc
  RetrievalExecutorPort? createRetrievalExecutor(DataStoreImpl dataStore) =>
      null;
}

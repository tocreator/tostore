import 'dart:async';

import '../core/chain/schema_builder.dart';
import '../core/chain/stream_query_builder.dart';
import '../interface/chain_builder.dart';
import '../interface/kv_store.dart';
import '../model/backup_scope.dart';
import '../model/data_store_config.dart';
import '../model/db_result.dart';
import '../model/db_startup_stage.dart';
import '../model/flush_mode.dart';
import '../model/migration_task.dart';
import '../model/query_result.dart';
import '../model/read_consistency.dart';
import '../model/space_info.dart';
import '../model/table_info.dart';
import '../model/table_schema.dart';
import '../model/transaction_result.dart';
import 'status_provider.dart';

/// Data store engine interface
abstract class DataStoreInterface {
  /// Initialize data store engine
  /// [reinitialize] when true, force reinitialize (close then reopen)
  /// [noPersistOnClose] when reinitializing, skip pending buffer flush on close
  /// (same as `close(flush: false)`); only clear caches / release handles
  /// [applyActiveSpaceOnDefault] when true (default), if config spaceName is default, use stored activeSpace so first open lands in last used space
  Future<void> initialize({
    String? dbPath,
    String? dbName,
    DataStoreConfig? config,
    bool reinitialize = false,
    bool noPersistOnClose = false,
    bool applyActiveSpaceOnDefault = false,
    StartupProgressCallback? onStartupProgress,
  });

  /// query data
  QueryBuilder query(String tableName);

  /// stream query data
  StreamQueryBuilder streamQuery(String tableName);

  /// insert data, returns the operation result with primary key if successful
  Future<DbResult> insert(String tableName, Map<String, dynamic> data,
      {RecoveryDurability? durability});

  /// upsert data; conflict target from primary key or unique index in data
  Future<DbResult> upsert(String tableName, Map<String, dynamic> data,
      {RecoveryDurability? durability});

  /// batch insert data, returns the operation result with successful and failed keys
  Future<DbResult> batchInsert(
      String tableName, List<Map<String, dynamic>> records,
      {bool allowPartialErrors = true,
      bool returnResultDetails = true,
      RecoveryDurability? durability});

  /// batch upsert data based on unique constraints.
  Future<DbResult> batchUpsert(
      String tableName, List<Map<String, dynamic>> records,
      {bool allowPartialErrors = true,
      bool returnResultDetails = true,
      RecoveryDurability? durability});

  /// batch update data based on primary keys or unique identifiers.
  Future<DbResult> batchUpdate(
      String tableName, List<Map<String, dynamic>> records,
      {bool allowPartialErrors = true,
      bool returnResultDetails = true,
      RecoveryDurability? durability});

  /// update data
  UpdateBuilder update(String tableName,
      [Map<String, dynamic> data = const {}]);

  /// delete data
  DeleteBuilder delete(String tableName);

  /// set key-value pair
  Future<DbResult> setValue(
    String key,
    dynamic value, {
    Duration? ttl,
    DateTime? expiresAt,
    bool isGlobal = false,
    RecoveryDurability? durability,
  });

  /// get key-value pair
  Future<dynamic> getValue(String key, {bool isGlobal = false});

  /// watch a single key-value pair and emit the current value immediately
  Stream<T?> watchValue<T>(String key,
      {bool isGlobal = false, T? defaultValue, bool distinct = true});

  /// watch multiple key-value pairs and emit the latest snapshot immediately
  Stream<Map<String, dynamic>> watchValues(Iterable<String> keys,
      {bool isGlobal = false, bool distinct = true});

  /// remove key-value pair
  Future<DbResult> removeValue(String key, {bool isGlobal = false});

  /// create table
  Future<DbResult> createTable(TableSchema schema);

  /// create multiple tables
  Future<DbResult> createTables(List<TableSchema> schemas);

  /// update table schema
  SchemaBuilder updateSchema(String tableName);

  /// drop table
  Future<DbResult> dropTable(String tableName);

  /// clear table
  Future<DbResult> clear(String tableName);

  /// Check if a table has been defined in the current database (space-agnostic).
  Future<bool> tableExists(String tableName);

  /// get table schema
  Future<TableSchema?> getTableSchema(String tableName);

  /// get table info
  Future<TableInfo?> getTableInfo(String tableName);

  /// Get table names.
  ///
  /// By default returns **all** tables. Pass [isGlobal] to filter
  /// (`true` / `false` / `null` = both). Non-global schemas are shared across
  /// spaces; only table data is space-isolated.
  Future<List<String>> getTableNames({bool? isGlobal});

  /// Perform approximate nearest neighbor (ANN) vector similarity search
  Future<List<VectorSearchResult>> vectorSearch(
    String tableName, {
    required String fieldName,
    required VectorData queryVector,
    int topK = 10,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  });

  /// switch space
  ///
  /// [keepActive] When true, saves this space as last active for next launch.
  Future<bool> switchSpace(
      {String spaceName = 'default', bool keepActive = true});

  /// Rotate encryption key
  Future<DbResult> rotateEncryptionKey({
    String? oldKey,
    required String? newKey,
  });

  /// Explicitly flush pending writes to storage.
  ///
  /// Routine writes already carry recovery guarantees before returning
  /// (default: [RecoveryDurability.standard]), and the engine automatically
  /// manages flushing around critical operations such as major schema changes,
  /// [backup], and [close]. Do not call [flush] after normal insert/update/delete
  /// or KV writes; reserve it for rare cases such as after a batch of
  /// [RecoveryDurability.async] writes. For stronger per-write durability,
  /// prefer `durability: RecoveryDurability.durable`.
  ///
  /// [mode] controls scope and durability (default: [FlushMode.full]):
  /// - [FlushMode.recovery]: fastest; ensures crash-safe recovery (survives
  ///   app interrupt / crash restart; power loss may still lose data).
  /// - [FlushMode.recoveryDurable]: slower; ensures power-loss safe recovery
  ///   so startup can recover all committed data.
  /// - [FlushMode.full]: most expensive; persists all pending table and index
  ///   data to physical storage.
  ///
  Future<void> flush({
    FlushMode mode = FlushMode.full,
    @Deprecated('Use mode: FlushMode.recovery, recoveryDurable, or full')
    bool? flushStorage,
  });

  /// close data store engine
  /// [flush] when true (default), drain pending buffers to disk; when false, discard them.
  /// [keepActiveSpace] when false, clears active space so next launch uses default (e.g. logout). Default true.
  Future<void> close({bool flush = true, bool keepActiveSpace = true});

  /// backup database
  Future<String> backup(
      {bool compress = true,
      BackupScope scope = BackupScope.currentSpaceWithGlobal});

  /// restore database
  Future<bool> restore(String backupPath,
      {bool deleteAfterRestore = false, bool cleanupBeforeRestore = true});

  /// Run a transaction
  Future<TransactionResult> transaction<T>(
    FutureOr<T> Function() action, {
    bool rollbackOnError = true,
    bool? persistRecoveryOnCommit,
    TransactionIsolationLevel? isolation,
  });

  /// get current config
  DataStoreConfig get config;

  /// get current space name
  String? get currentSpaceName;

  /// get database version
  Future<int> getVersion();

  /// set database version
  Future<void> setVersion(int version);

  /// Query migration task status
  Future<MigrationStatus?> queryMigrationTaskStatus(String taskId);

  /// delete database
  Future<void> deleteDatabase({String? dbPath, String? dbName});

  /// Get information about the current space
  Future<SpaceInfo> getSpaceInfo({bool useCache = true});

  /// Delete a space
  Future<DbResult> deleteSpace(String spaceName);

  /// List all space names (e.g. for multi-account switch or admin).
  /// Returns sorted list; at least contains 'default'.
  Future<List<String>> listSpaces();

  /// Get unified status and diagnostics
  DbStatus get status;

  /// Key-value storage namespace
  KvStore get kv;
}

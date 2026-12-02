/// ToStore is a high-performance distributed data storage engine that builds intelligent data networks
/// using multi-partition parallel mechanisms and interconnected topologies.
///
/// Key features:
/// - Precise table structure change detection and automatic migration
/// - Encryption protection and multi-space architecture
/// - Isolate parallel processing to fully utilize multi-core performance
/// - Cross-platform support from mobile edge devices to cloud servers
/// - Multiple distributed primary key algorithms and horizontal node expansion
///
/// ToStore provides a distributed data foundation for immersive virtual-real fusion,
/// multimodal interaction, 3D spatial features, generative AI, and semantic vector space modeling.
library;

import 'dart:async';

import 'src/core/chain/schema_builder.dart';
import 'src/core/chain/stream_query_builder.dart';
import 'src/core/engine/data_store_impl.dart';
import 'src/handler/logger.dart';
import 'src/interface/chain_builder.dart';
import 'src/interface/data_store_interface.dart';
import 'src/interface/engine_binding.dart';
import 'src/interface/kv_store.dart';
import 'src/interface/status_provider.dart';
import 'src/model/backup_scope.dart';
import 'src/model/data_store_config.dart';
import 'src/model/db_exception.dart';
import 'src/model/db_result.dart';
import 'src/model/db_startup_stage.dart';
import 'src/model/flush_mode.dart';
import 'src/model/migration_task.dart';
import 'src/model/query_result.dart';
import 'src/model/read_consistency.dart';
import 'src/model/result_status.dart';
import 'src/model/result_type.dart';
import 'src/model/space_info.dart';
import 'src/model/system_table.dart';
import 'src/model/table_info.dart';
import 'src/model/table_schema.dart';
import 'src/model/tostore_module.dart';
import 'src/model/transaction_result.dart';

export 'src/core/chain/kv_query_builder.dart';
export 'src/core/query/query_condition.dart';
export 'src/handler/logger.dart' show LogLevel, LogRecord, LogConfig, LogType;
export 'src/handler/to_crypto.dart';
export 'src/interface/chain_builder.dart';
export 'src/interface/status_provider.dart';
export 'src/model/backup_scope.dart';
export 'src/model/config_info.dart';
export 'src/model/data_store_config.dart';
export 'src/model/db_exception.dart';
export 'src/model/db_result.dart';
export 'src/model/db_startup_stage.dart';
export 'src/model/expr.dart';
export 'src/model/flush_mode.dart';
export 'src/model/memory_info.dart';
export 'src/model/migration_config.dart';
export 'src/model/migration_task.dart';
export 'src/model/migration_write_mode.dart';
export 'src/model/query_aggregation.dart';
export 'src/model/query_result.dart';
export 'src/model/read_consistency.dart';
export 'src/model/result_status.dart';
export 'src/model/result_type.dart';
export 'src/model/schema_update_result.dart';
export 'src/model/space_info.dart';
export 'src/model/sparse_vector_data.dart';
export 'src/model/table_info.dart';
export 'src/model/table_schema.dart';
export 'src/model/text_query.dart';
export 'src/model/tostore_module.dart';
export 'src/model/transaction_result.dart';

/// High-performance storage engine
/// Features:
/// - Chain operations
/// - Multi-space architecture with global data tables
/// - Supports multiple instances with isolated resources
/// - Each instance has independent file storage, cache, index, and transactions
///
/// 高性能数据存储引擎
/// 特性：
/// - 支持链式操作
/// - 多空间架构设计，支持全局共享数据表
/// - 支持多实例，资源完全隔离
/// - 每个实例拥有独立的文件存储、缓存、索引和事务
class ToStore implements DataStoreInterface {
  /// Create independent instances with different database paths
  /// [dbPath] Database root path. On Android/iOS: REQUIRED -- provide a persistent app
  /// directory (e.g., using path_provider's getApplicationDocumentsDirectory()).
  /// On desktop/server: optional -- if omitted, a standard OS application data
  /// directory will be used.
  /// [dbName] Database name for quickly creating different database instances (will be stored in dbPath/dbName/)
  /// [config] Database configuration
  /// [schemas] Database table schemas, Designed for mobile application scenarios, auto upgrade
  /// [onConfigure] Callback when configuring database
  /// [onCreate] Callback when database is first created
  /// [onOpen] Callback when database is opened
  ///
  /// 以数据库路径的不同创建独立的实例
  /// [dbPath] 数据库的根路径。移动端(Android/iOS)必须手动填写，推荐使用 path_provider
  /// 的 getApplicationDocumentsDirectory() 作为持久化目录；桌面/服务器平台可缺省，未提供时
  /// 将自动解析到系统应用数据目录。
  /// [dbName] 数据库名称，用于在dbPath下创建独立的数据库实例目录（如 'dbPath/dbName/'）。默认为 'default'。
  /// [config] 数据库配置。dbPath和dbName参数会覆盖此配置中的同名值。
  /// [schemas] 数据库表结构定义，适用移动应用场景，自动化升级
  /// [onConfigure] 数据库配置时的回调
  /// [onCreate] 数据库首次创建时的回调
  /// [onOpen] 数据库打开时的回调
  @Deprecated('Use ToStore.open() instead')
  factory ToStore({
    String? dbPath,
    String? dbName,
    DataStoreConfig? config,
    List<TableSchema> schemas = const [],
    ToStoreModules modules = ToStoreModules.all,
    Future<void> Function(ToStore db)? onConfigure,
    Future<void> Function(ToStore db)? onCreate,
    Future<void> Function(ToStore db)? onOpen,
  }) {
    return _getOrCreateInstance(
      dbPath: dbPath,
      dbName: dbName,
      config: config,
      schemas: schemas,
      modules: modules,
      onConfigure: onConfigure,
      onCreate: onCreate,
      onOpen: onOpen,
      reinitialize: false,
    );
  }

  static ToStore _getOrCreateInstance({
    String? dbPath,
    String? dbName,
    DataStoreConfig? config,
    required List<TableSchema> schemas,
    required ToStoreModules modules,
    Future<void> Function(ToStore db)? onConfigure,
    Future<void> Function(ToStore db)? onCreate,
    Future<void> Function(ToStore db)? onOpen,
    required bool reinitialize,
  }) {
    final effectiveDbPath = dbPath ?? config?.dbPath ?? 'default';
    final effectiveDbName = dbName ?? config?.dbName ?? 'default';
    String instanceKey = '$effectiveDbPath-$effectiveDbName';

    final existing = _instances[instanceKey];
    if (existing == null) {
      final impl = DataStoreImpl(
        dbPath: dbPath,
        dbName: dbName,
        config: config,
        schemas: schemas,
        modules: modules,
        onConfigure: onConfigure != null
            ? (db) => onConfigure(ToStore._fromImpl(db))
            : null,
        onCreate:
            onCreate != null ? (db) => onCreate(ToStore._fromImpl(db)) : null,
        onOpen: onOpen != null ? (db) => onOpen(ToStore._fromImpl(db)) : null,
      );
      final created = ToStore._internal(impl);
      _instances[instanceKey] = created;
      return created;
    }

    if (reinitialize) {
      existing._impl.updateModulesForReinitialize(modules);
    } else if (!existing._impl.hasSameModules(modules)) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devInvalidArgumentFormat,
          message:
              'Database instance "$effectiveDbName" is already open with different modules. '
              'Close it first or pass reinitialize: true.',
          parameterName: 'modules',
        ),
      ]);
    }
    return existing;
  }

  /// Open a database instance (Single-step initialization).
  ///
  /// This is the preferred way to obtain an initialized ToStore instance.
  /// For multi-instance scenarios, different [dbName] or [dbPath] will return different instances.
  ///
  /// [dbPath] Database root path.
  /// [dbName] Database name (instances are stored in dbPath/dbName/).
  /// [config] Database configuration.
  /// [schemas] Initial table schemas for automatic migration.
  /// [modules] Optional capability preset ([ToStoreModules.all] by default).
  /// Pass [ToStoreModules.core], [ToStoreModules.vector], [ToStoreModules.textSparse],
  /// or combine them with `+` at every `open`/`memory` call site to exclude unused
  /// retrieval capabilities from release builds.
  /// [onStartupProgress] Callback for tracking startup progress (0.0--1.0) and the current stage.
  /// [onConfigure] Callback invoked when the database is being configured.
  /// [onCreate] Callback invoked when the database is first created.
  /// [onOpen] Callback invoked when the database is successfully opened.
  /// [reinitialize] If true, forces a re-initialization (close then open).
  /// [noPersistOnClose] If true, skips flushing the buffer during close (used with reinitialize).
  /// Same effect as the reinitialize path calling `close(flush: false)`.
  /// [applyActiveSpaceOnDefault] If true, uses the last active space when opening the 'default' space.
  ///
  /// 打开数据库实例（一步初始化）。
  ///
  /// 获取或创建实例并完成初始化的首选方式。
  /// 在多实例场景下，不同的 [dbName] 或 [dbPath] 会返回不同的实例。
  ///
  /// [dbPath] 数据库根路径。
  /// [dbName] 数据库名称（实例存储在 dbPath/dbName/ 目录下）。
  /// [config] 数据库配置。
  /// [schemas] 初始表结构定义，用于自动化迁移。
  /// [modules] 可选功能模块配置（默认为 [ToStoreModules.all]，包含全部检索能力）。
  /// 如需在正式打包时裁剪未使用的检索能力以减小安装包体积，可在所有 `open`/`memory` 调用处
  /// 传入 [ToStoreModules.core]、[ToStoreModules.vector]、[ToStoreModules.textSparse] 或使用 `+` 自由组合。
  /// [onStartupProgress] 启动进度回调，参数为当前进度（0.0--1.0）和所处阶段。
  /// [onConfigure] 数据库配置时的回调。
  /// [onCreate] 数据库首次创建时的回调。
  /// [onOpen] 数据库打开成功后的回调。
  /// [reinitialize] 为 true 时强制重新初始化（先关闭后打开）。
  /// [noPersistOnClose] 为 true 时关闭时不落盘缓冲数据（与 reinitialize 配合使用，等价于 `close(flush: false)`）。
  /// [applyActiveSpaceOnDefault] 为 true 时，打开 'default' 空间将自动切换到上次活跃的空间。
  static Future<ToStore> open({
    String? dbPath,
    String? dbName,
    DataStoreConfig? config,
    List<TableSchema> schemas = const [],
    ToStoreModules modules = ToStoreModules.all,
    StartupProgressCallback? onStartupProgress,
    Future<void> Function(ToStore db)? onConfigure,
    Future<void> Function(ToStore db)? onCreate,
    Future<void> Function(ToStore db)? onOpen,
    bool reinitialize = false,
    bool noPersistOnClose = false,
    bool applyActiveSpaceOnDefault = true,
  }) async {
    final db = _getOrCreateInstance(
      dbPath: dbPath,
      dbName: dbName,
      config: config,
      schemas: schemas,
      modules: modules,
      onConfigure: onConfigure,
      onCreate: onCreate,
      onOpen: onOpen,
      reinitialize: reinitialize,
    );
    // ignore: deprecated_member_use_from_same_package
    await db.initialize(
      dbPath: dbPath,
      dbName: dbName,
      config: config,
      reinitialize: reinitialize,
      noPersistOnClose: noPersistOnClose,
      applyActiveSpaceOnDefault: applyActiveSpaceOnDefault,
      onStartupProgress: onStartupProgress,
    );
    return db;
  }

  /// Open a pure in-memory database instance (no file IO).
  ///
  /// - No WAL, no recovery, no meta/config persistence.
  /// - All data lives in memory.
  /// - [modules] Optional capability preset ([ToStoreModules.all] by default); pass
  ///   [ToStoreModules.core] or a subset to exclude unused retrieval capabilities in release builds.
  ///
  /// Use this for testing, ephemeral session stores, or ultra-fast in-process caches.
  static Future<ToStore> memory({
    String? dbName,
    DataStoreConfig? config,
    List<TableSchema> schemas = const [],
    ToStoreModules modules = ToStoreModules.all,
    Future<void> Function(ToStore db)? onConfigure,
    Future<void> Function(ToStore db)? onCreate,
    Future<void> Function(ToStore db)? onOpen,
    bool reinitialize = false,
  }) async {
    final base = config ?? DataStoreConfig();
    final effectiveName = dbName ?? base.dbName;

    // Force memory-mode invariants.
    final memConfig = base.copyWith(
      persistenceMode: PersistenceMode.memory,
      dbPath: '__memory__',
      dbName: effectiveName,
      enableJournal: false,
      persistRecoveryOnCommit: false,
    );

    final db = _getOrCreateInstance(
      dbPath: '__memory__',
      dbName: effectiveName,
      config: memConfig,
      schemas: schemas,
      modules: modules,
      onConfigure: onConfigure,
      onCreate: onCreate,
      onOpen: onOpen,
      reinitialize: reinitialize,
    );

    // ignore: deprecated_member_use_from_same_package
    await db.initialize(
      dbPath: '__memory__',
      dbName: effectiveName,
      config: memConfig,
      reinitialize: reinitialize,
      noPersistOnClose: true,
      applyActiveSpaceOnDefault: false,
    );
    return db;
  }

  /// Initialize database
  /// Ensure the engine is fully initialized before any operations.
  ///
  /// Parameters:
  /// - [dbPath]: Optional root path. If provided, overrides `config.dbPath`.
  /// - [dbName]: Optional database name. If provided, overrides `config.dbName`.
  /// - [config]: Database configuration. When `dbPath`/`dbName` are provided, they take precedence
  ///   over the corresponding fields in this config.
  /// - [reinitialize]: When true, force a re-open of the database (close then open).
  /// - [noPersistOnClose]: Used together with `reinitialize`. When true, do NOT persist pending
  ///   buffers on the close-before-reopen path (same as `close(flush: false)`).
  /// - [onStartupProgress]: Callback for tracking startup progress (0.0--1.0) and the current stage.
  ///
  /// Examples:
  /// ```dart
  /// final db = await ToStore.open(
  ///   dbName: 'my_db',
  ///   schemas: [UserSchema],
  /// );
  /// ```
  ///
  /// 初始化数据库
  /// 在任何操作前确保引擎已就绪。
  ///
  /// 参数说明：
  /// - dbPath：可选数据库根路径；传入时优先级高于 `config.dbPath`。
  /// - dbName：可选数据库名称；传入时优先级高于 `config.dbName`。
  /// - config：数据库配置；当同时传入 dbPath/dbName 时，以参数值覆盖配置中的同名字段。
  /// - reinitialize：为 true 时强制重新初始化（先关闭后打开）。
  /// - noPersistOnClose：与 reinitialize 配合；为 true 时关闭阶段不落盘缓冲数据（等价于 `close(flush: false)`）
  /// - onStartupProgress：启动进度回调，参数为当前进度（0.0--1.0）和所处阶段。
  ///
  /// Examples:
  /// ```dart
  /// await db.initialize(reinitialize: true); // 持久化缓冲并重启
  /// ```
  @override
  @Deprecated('Use ToStore.open() instead')
  Future<void> initialize(
      {String? dbPath,
      String? dbName,
      DataStoreConfig? config,
      bool reinitialize = false,
      bool noPersistOnClose = false,
      bool applyActiveSpaceOnDefault = true,
      StartupProgressCallback? onStartupProgress}) async {
    await _impl.initialize(
      dbPath: dbPath,
      dbName: dbName,
      config: config,
      reinitialize: reinitialize,
      noPersistOnClose: noPersistOnClose,
      applyActiveSpaceOnDefault: applyActiveSpaceOnDefault,
      onStartupProgress: onStartupProgress,
    );
  }

  /// Create a database table with the provided schema.
  ///
  /// [schema] The table schema definition.
  /// Returns a [DbResult] indicating success or failure.
  ///
  /// Example:
  /// ```dart
  /// final result = await db.createTable(
  ///  TableSchema(
  ///   name: 'table_name',
  ///   primaryKeyConfig: PrimaryKeyConfig(
  ///     name: 'userId',
  ///     type: PrimaryKeyType.timestampBased,
  ///   ),
  ///   fields: [
  ///     FieldSchema(
  ///       name: 'userName',
  ///       type: DataType.text,
  ///       nullable: false,
  ///       unique: true,
  ///     ),
  ///   ],
  ///   indexes: [
  ///     IndexSchema(
  ///       fields: `['userName']`,
  ///     ),
  ///   ],
  /// ));
  /// if (result.hasErrors) {
  ///   print('Failed to create table: ${result.message}');
  /// }
  /// ```
  ///
  /// 创建数据表。
  ///
  /// [schema] 表结构定义。
  /// 返回 [DbResult] 表示操作成功或失败。
  @override
  Future<DbResult> createTable(TableSchema schema) async {
    final result = await _impl.createTable(schema);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Create multiple tables
  /// [schemas] List of table schemas
  /// Returns [DbResult] to allow graceful error handling for business logic errors
  ///
  /// 创建多个表
  /// [schemas] 表结构定义列表
  /// 返回 [DbResult] 方便处理业务逻辑错误
  ///
  /// Example:
  /// ```dart
  /// final result = await db.createTables([
  ///   TableSchema(...),
  ///   TableSchema(...),
  /// ]);
  /// if (result.isPartialSuccess) {
  ///   print('Some tables created: ${result.successKeys}');
  ///   print('Failed: ${result.failedKeys}');
  /// }
  /// ```
  @override
  Future<DbResult> createTables(List<TableSchema> schemas) async {
    final result = await _impl.createTables(schemas);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Insert a record into a table.
  ///
  /// [tableName] The name of the table.
  /// [data] The map of fields and values to insert.
  /// [durability] Optional recovery guarantee level (overrides global config).
  /// - [RecoveryDurability.standard] (default): Crash-safe before response returns.
  /// - [RecoveryDurability.durable]: Power-loss safe before response returns.
  /// - [RecoveryDurability.async]: Returns immediately; on small writes, typically leaves a brief few-millisecond window after response before reaching persistent storage.
  /// Returns a [DbResult] containing the primary key of the inserted record.
  ///
  /// 插入单条数据。
  ///
  /// [tableName] 表名。
  /// [data] 要插入的数据（键值对）。
  /// [durability] 可选的恢复能力级别（覆盖全局配置）。
  /// - [RecoveryDurability.standard]（默认）：返回结果前即具备防闪退与强杀自愈能力；
  /// - [RecoveryDurability.durable]：返回结果前即具备防断电自愈能力；
  /// - [RecoveryDurability.async]：极速返回，在返回响应结果后小数据量多数存在几毫秒极其短暂的丢失窗口期。
  /// 返回操作结果 [DbResult]，成功时包含主键信息。
  @override
  Future<DbResult> insert(String tableName, Map<String, dynamic> data,
      {RecoveryDurability? durability}) async {
    _checkSystemTableAccess(
        tableName, 'cannot be accessed manually', 'ToStore.insert');

    final result = await _impl.insert(tableName, data, durability: durability);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Get a query builder for chain-style operations.
  ///
  /// [tableName] The name of the table to query.
  /// Returns a [QueryBuilder] to build and execute the query.
  ///
  /// Example:
  /// ```dart
  /// await db.query('table_name')
  ///         .where('id', '=', 1);
  /// ```
  ///
  /// 查询构建器，支持链式操作。
  ///
  /// [tableName] 表名。
  /// 返回 [QueryBuilder] 用于构建和执行查询。
  @override
  QueryBuilder query(String tableName) {
    _checkSystemTableAccess(
        tableName, 'cannot be queried manually', 'ToStore.query');

    return QueryBuilder(_impl, tableName, binding: _engineBinding);
  }

  /// Get a stream query builder for reactive data updates.
  ///
  /// [tableName] The name of the table to watch.
  /// Returns a [StreamQueryBuilder] to build and listen to data changes.
  ///
  /// Example:
  /// ```dart
  /// // Use directly as a Stream with listen
  /// db.streamQuery('users')
  ///   .where('age', '>', 18)
  ///   .select(`['name', 'email']`)
  ///   .listen((user) {
  ///     print(user);
  ///   });
  ///
  /// // Or with async for loop
  /// await for (final user in db.streamQuery('users').where('id', '=', 123).stream) {
  ///   print(user);
  /// }
  /// ```
  /// 流式查询构建器，支持响应式数据更新。
  ///
  /// [tableName] 表名。
  /// 返回 [StreamQueryBuilder] 用于构建和监听数据变化。
  @override
  StreamQueryBuilder streamQuery(String tableName) {
    _checkSystemTableAccess(
        tableName, 'cannot be watched manually', 'ToStore.streamQuery');

    return StreamQueryBuilder(_impl, tableName);
  }

  /// Upsert a record: updates if it exists, otherwise inserts.
  ///
  /// Existing records are located via primary key or unique indexes.
  ///
  /// [tableName] The name of the table.
  /// [data] The data map to insert or update.
  /// [durability] Optional recovery guarantee level (overrides global config).
  /// - [RecoveryDurability.standard] (default): Crash-safe before response returns.
  /// - [RecoveryDurability.durable]: Power-loss safe before response returns.
  /// - [RecoveryDurability.async]: Returns immediately; on small writes, typically leaves a brief few-millisecond window after response before reaching persistent storage.
  /// Returns a [DbResult] indicating success or failure.
  ///
  /// Example:
  /// ```dart
  /// await db.upsert('users', {'id': 1, 'username': 'john', 'email': 'john@example.com'});
  /// await db.upsert('users', {'username': 'john', 'email': 'john@example.com'});
  /// ```
  ///
  /// 自动存储数据：如果记录存在（基于主键或唯一索引）则更新，否则插入。
  ///
  /// [tableName] 表名。
  /// [data] 要插入或更新的数据。
  /// [durability] 可选的恢复能力级别（覆盖全局配置）。
  /// - [RecoveryDurability.standard]（默认）：返回结果前即具备防闪退与强杀自愈能力；
  /// - [RecoveryDurability.durable]：返回结果前即具备防断电自愈能力；
  /// - [RecoveryDurability.async]：极速返回，在返回响应结果后小数据量多数存在几毫秒极其短暂的丢失窗口期。
  /// 返回 [DbResult] 表示操作成功或失败。
  @override
  Future<DbResult> upsert(String tableName, Map<String, dynamic> data,
      {RecoveryDurability? durability}) async {
    _checkSystemTableAccess(
        tableName, 'cannot be modified manually', 'ToStore.upsert');

    final result = await _impl.upsert(tableName, data, durability: durability);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Perform an approximate nearest neighbor (ANN) vector similarity search.
  ///
  /// [tableName] The name of the table.
  /// [fieldName] The name of the vector field.
  /// [queryVector] The target vector to search for.
  /// [topK] Number of most similar results to return.
  /// [searchDepth] Search depth (`>= 1`). Larger values typically raise
  /// recall and latency. Approximate nearest neighbor — not a guaranteed
  /// recall@K. When null, uses [VectorIndexConfig.defaultSearchDepth] (`50`).
  /// [distanceThreshold] Maximum distance for results to be included.
  /// [minScore] Minimum normalized relevance score (`[0,1]`);
  /// candidates below it are dropped (same semantics as [QueryBuilder.matchVector]).
  /// [consistency] Read consistency strategy for balancing latency and
  /// immediate visibility of newly written data. When null, uses
  /// [DataStoreConfig.defaultVectorReadConsistency] (default: [ReadConsistency.auto]).
  /// Returns a list of [VectorSearchResult] sorted by similarity.
  ///
  /// Example:
  /// ```dart
  /// final results = await db.vectorSearch(
  ///   'articles',
  ///   fieldName: 'embedding',
  ///   queryVector: VectorData([0.1, 0.2, ...]),
  ///   topK: 10,
  ///   minScore: 0.40,
  /// );
  /// for (final r in results) {
  ///   print('pk=${r.primaryKey}, score=${r.score}');
  /// }
  /// ```
  ///
  /// 向量相似度搜索（ANN 搜索）。
  ///
  /// [tableName] 表名。
  /// [fieldName] 向量字段名称。
  /// [queryVector] 查询目标向量。
  /// [topK] 返回最相似的结果数量。
  /// [searchDepth] 检索深度（`>= 1`）。数值越大通常召回越高、耗时也越大。
  /// 近似最近邻，不保证 recall@K。未传时使用
  /// [VectorIndexConfig.defaultSearchDepth]（`50`）。
  /// [distanceThreshold] 距离阈值，超过此值的记录将被过滤。
  /// [minScore] 归一化相关度评分下限（`[0,1]`）；低于阈值的候选会被裁剪
  /// （与 [QueryBuilder.matchVector] 语义相同）。
  /// [consistency] 检索一致性策略，用于平衡检索延迟与新写入数据的立即可见性。
  /// 未传时使用 [DataStoreConfig.defaultVectorReadConsistency]（默认 [ReadConsistency.auto]）。
  /// 返回按相似度排序的 [VectorSearchResult] 列表。
  @override
  Future<List<VectorSearchResult>> vectorSearch(
    String tableName, {
    required String fieldName,
    required VectorData queryVector,
    int topK = 10,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  }) {
    _checkSystemTableAccess(
        tableName, 'cannot be searched manually', 'ToStore.vectorSearch');
    return _impl.vectorSearch(
      tableName,
      fieldName: fieldName,
      queryVector: queryVector,
      topK: topK,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      minScore: minScore,
      consistency: consistency,
    );
  }

  /// Switch to a different data space.
  ///
  /// Data is isolated between spaces, except for global tables.
  ///
  /// [spaceName] The name of the space to switch to (default is 'default').
  /// [keepActive] If true, saves this space as the active space for the next session.
  /// Returns true if the switch was successful.
  ///
  /// 切换到不同的数据空间。
  ///
  /// 不同空间的数据是相互隔离的，但全局表不受影响。
  ///
  /// [spaceName] 要切换的空间名称（默认为 'default'）。
  /// [keepActive] 为 true 时，将该空间记为活跃空间，下次启动时可自动切换。
  /// 返回 true 表示切换成功。
  @override
  Future<bool> switchSpace(
      {String spaceName = 'default', bool keepActive = true}) async {
    // Serialize concurrent switches on this facade.
    while (_spaceSwitchInFlight != null) {
      await _spaceSwitchInFlight;
    }
    final gate = Completer<void>();
    _spaceSwitchInFlight = gate.future;
    try {
      return await _switchSpaceImpl(
        spaceName: spaceName,
        keepActive: keepActive,
      );
    } finally {
      gate.complete();
      if (identical(_spaceSwitchInFlight, gate.future)) {
        _spaceSwitchInFlight = null;
      }
    }
  }

  Future<bool> _switchSpaceImpl({
    required String spaceName,
    required bool keepActive,
  }) async {
    if (!_impl.isInitialized) {
      await _impl.ensureInitialized();
    }

    final old = _impl;
    final oldSpaceName = old.currentSpaceName;
    if (oldSpaceName == spaceName) {
      return true;
    }

    DataStoreImpl? next;
    try {
      final paused = await old.prepareForSpaceSwitch();
      if (!paused) {
        Logger.warn(
          'Space switch aborted: encodingKey migration did not pause in time '
          '(oldSpace=[$oldSpaceName], target=[$spaceName]). '
          'Refusing to open another space while file handles may still be held.',
        );
        return false;
      }

      // Detach live watches before tearing down the old engine so user streams
      // do not observe close errors; they re-attach after the successor is live.
      _notifyEngineReplacing();

      // Tear down the current engine completely (registry + storage). Orphan
      // async on [old] may still run briefly but only touches [old]'s state.
      await old.close(closeStorage: true, removeRegistry: true);

      next = old.spawnSuccessor(spaceName: spaceName);
      await next.initialize(applyActiveSpaceOnDefault: false);
      _impl = next;
      next = null;
      _notifyEngineReplaced();

      final globalConfig = await _impl.getGlobalConfig();
      if (globalConfig != null) {
        var needsUpdate = false;
        var updatedConfig = globalConfig;
        if (!globalConfig.spaceNames.contains(spaceName)) {
          updatedConfig = updatedConfig.addSpace(spaceName);
          needsUpdate = true;
        }
        if (keepActive && globalConfig.activeSpace != spaceName) {
          updatedConfig = updatedConfig.copyWith(activeSpace: spaceName);
          needsUpdate = true;
        }
        if (needsUpdate) {
          await _impl.saveGlobalConfig(updatedConfig);
        }
      }

      Logger.info(
        'Switched space from [$oldSpaceName] to [$spaceName] '
        '(engine instance replaced)',
      );
      return true;
    } catch (e) {
      Logger.error('Space switch failed', rawError: e);
      if (next != null) {
        try {
          await next.close(
            flush: false,
            closeStorage: true,
            removeRegistry: true,
          );
        } catch (_) {}
      }
      try {
        if (!_impl.isInitialized) {
          final recovered = old.spawnSuccessor(spaceName: oldSpaceName);
          await recovered.initialize(applyActiveSpaceOnDefault: false);
          _impl = recovered;
          _notifyEngineReplaced();
        }
      } catch (rollbackError) {
        Logger.error('Space switch rollback failed', rawError: rollbackError);
      }
      return false;
    }
  }

  /// Get an update builder to modify records.
  ///
  /// [tableName] The name of the table.
  /// [data] Initial fields and values to update.
  /// Returns an [UpdateBuilder] to specify conditions and execute the update.
  ///
  /// chain methods on [UpdateBuilder]:
  /// - `.where(field, op, value)` -- filter condition
  /// - `.allowLargeScaleOperation()` -- explicitly allow a large-scale data update
  ///     that would otherwise be rejected to prevent OOM. Runs in background batches
  ///     via the unified write scheduler and **blocks until completion**. Returns
  ///     [DbResult.successCount] only (no success/failure primary keys or per-record
  ///     status details). Not allowed inside a transaction (rejected with rollback).
  ///     If interrupted, already-persisted changes are kept; retry to continue.
  /// - `.allowUpdateAll()` -- allow updating all records without a condition
  /// - `.allowPartialErrors()` -- continue on partial record failures
  /// - `.durability(level)` -- set recovery guarantee level for this update (durable / standard / async)
  ///
  /// Example:
  /// ```dart
  /// // Update with condition
  /// await db.update('users', {'name': 'new_name'})
  ///         .where('id', '=', 1);
  ///
  /// // Update all records, if there is no condition, the update operation will be rejected to prevent accidental update.
  /// await db.update('users', {'status': 'inactive'})
  ///         .allowUpdateAll();
  ///
  /// // Continue even if some records fail
  /// await db.update('users', {'email': 'unique@example.com'})
  ///         .where('status', '=', 'inactive')
  ///         .allowPartialErrors();
  ///
  /// // Explicitly allow large-scale data update (blocks until complete)
  /// await db.update('users', {'status': 'inactive'})
  ///         .allowLargeScaleOperation()
  ///         .where('last_login', '<', expiredDate);
  /// ```
  ///
  /// 获取更新构建器，用于修改记录。
  ///
  /// [tableName] 表名。
  /// [data] 初始更新字段和值。
  /// 返回 [UpdateBuilder] 用于指定条件并执行更新。
  ///
  /// [UpdateBuilder] 链式方法：
  /// - `.where(field, op, value)` -- 筛选条件
  /// - `.allowLargeScaleOperation()` -- 显式允许大规模数据更新（否则防 OOM 拒绝）。
  ///     经统一写调度分批执行并**阻塞等待完成**；仅返回 [DbResult.successCount]，
  ///     不返回成功/失败主键与逐条状态。事务内不允许（拒绝并触发回滚）。
  ///     中断后已落盘部分保留，需自行重试继续。
  /// - `.allowUpdateAll()` -- 允许无条件更新全部记录
  /// - `.allowPartialErrors()` -- 部分记录失败时继续执行
  /// - `.durability(level)` -- 设置本次更新的响应恢复能力级别（防断电 durable / 防闪退强杀 standard / 极速异步 async）
  @override
  UpdateBuilder update(String tableName,
      [Map<String, dynamic> data = const {}]) {
    _checkSystemTableAccess(
        tableName, 'cannot be updated manually', 'ToStore.update');

    return UpdateBuilder(_impl, tableName, data);
  }

  /// Batch insert multiple records.
  ///
  /// [tableName] Table name.
  /// [dataList] List of records to insert.
  /// [allowPartialErrors] Whether to continue when some records fail to insert (defaults to true).
  /// [returnResultDetails] Whether to collect success/failure primary key lists and status details.
  ///   Setting false skips result detail collection, improving performance and avoiding memory overhead (defaults to true).
  /// [durability] Optional recovery guarantee level (overrides global config).
  /// - [RecoveryDurability.standard] (default): Crash-safe before response returns.
  /// - [RecoveryDurability.durable]: Power-loss safe before response returns.
  /// - [RecoveryDurability.async]: Returns immediately; on small writes, typically leaves a brief few-millisecond window after response before reaching persistent storage.
  ///
  /// Returns the operation result with successful and failed keys.
  ///
  /// 批量插入多条记录。
  /// [tableName] 表名。
  /// [dataList] 要插入的数据列表。
  /// [allowPartialErrors] 当部分记录插入失败时是否继续处理其他记录（默认为 true）。
  /// [returnResultDetails] 是否收集成功/失败的主键列表和状态详情。
  ///   设置 false 不返回结果详情，能够提升性能及避免内存开销（默认为 true）。
  /// [durability] 可选的恢复能力级别（覆盖全局配置）。
  /// - [RecoveryDurability.standard]（默认）：返回结果前即具备防闪退与强杀自愈能力；
  /// - [RecoveryDurability.durable]：返回结果前即具备防断电自愈能力；
  /// - [RecoveryDurability.async]：极速返回，在返回响应结果后小数据量多数存在几毫秒极其短暂的丢失窗口期。
  ///
  /// 返回包含成功和失败主键信息的操作结果。
  @override
  Future<DbResult> batchInsert(
      String tableName, List<Map<String, dynamic>> dataList,
      {bool allowPartialErrors = true,
      bool returnResultDetails = true,
      RecoveryDurability? durability}) async {
    _checkSystemTableAccess(
        tableName, 'cannot be batchInserted manually', 'ToStore.batchInsert');

    final result = await _impl.batchInsert(
      tableName,
      dataList,
      allowPartialErrors: allowPartialErrors,
      returnResultDetails: returnResultDetails,
      durability: durability,
    );
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Batch upsert multiple records based on unique constraints.
  ///
  /// - Each record must contain all non-nullable (nullable=false) fields except the primary key,
  ///   as well as all fields that participate in unique indexes.
  /// - For each record, existing records are located using unique indexes; if found, the record is updated,
  ///   otherwise a new record is inserted.
  /// - When the table has no unique constraints, this operation is not supported and will return an error.
  /// [tableName] Table name.
  /// [dataList] List of records to upsert.
  /// [allowPartialErrors] When false, the operation fails immediately if any record fails. Defaults to true.
  /// [returnResultDetails] Whether to collect success/failure primary key lists and status details.
  ///   Setting false skips result detail collection, improving performance and avoiding memory overhead (defaults to true).
  /// [durability] Optional recovery guarantee level (overrides global config).
  /// - [RecoveryDurability.standard] (default): Crash-safe before response returns.
  /// - [RecoveryDurability.durable]: Power-loss safe before response returns.
  /// - [RecoveryDurability.async]: Returns immediately; on small writes, typically leaves a brief few-millisecond window after response before reaching persistent storage.
  ///
  ///  ///
  /// Example:
  /// ```dart
  /// // Insert multiple records and continue even if some fail (default behavior)
  /// final result = await db.batchInsert('users', [
  ///   {'name': 'John', 'email': 'john@example.com'},
  ///   {'name': 'Jane', 'email': 'jane@example.com'}
  /// ]);
  ///
  /// // Check results
  /// print('Successful: ${result.successCount}, Failed: ${result.failedCount}');
  ///
  /// // Stop on first error
  /// final strictResult = await db.batchInsert('users', records,
  ///   allowPartialErrors: false);
  /// ```
  ///
  /// 批量 UPSERT 数据（基于唯一约束判断插入或更新）。
  ///
  /// - 每条记录必须包含除主键外的所有非空（nullable=false）字段，以及参与唯一索引的所有字段。
  /// - 对于每条记录，系统会通过唯一索引定位现有行；如果找到则更新，否则插入新行。
  /// - 当表没有定义唯一约束时，不支持此操作并会返回错误。
  ///
  /// [tableName] 表名。
  /// [dataList] 记录列表。
  /// [allowPartialErrors] 当部分记录失败时是否继续处理其他记录（默认为 true）。
  /// [returnResultDetails] 是否收集成功/失败的主键列表和状态详情。
  ///   设置 false 不返回结果详情，能够提升性能及避免内存开销（默认为 true）。
  /// [durability] 可选的恢复能力级别（覆盖全局配置）。
  /// - [RecoveryDurability.standard]（默认）：返回结果前即具备防闪退与强杀自愈能力；
  /// - [RecoveryDurability.durable]：返回结果前即具备防断电自愈能力；
  /// - [RecoveryDurability.async]：极速返回，在返回响应结果后小数据量多数存在几毫秒极其短暂的丢失窗口期。
  @override
  Future<DbResult> batchUpsert(
      String tableName, List<Map<String, dynamic>> dataList,
      {bool allowPartialErrors = true,
      bool returnResultDetails = true,
      RecoveryDurability? durability}) async {
    _checkSystemTableAccess(
        tableName, 'cannot be batchUpserted manually', 'ToStore.batchUpsert');

    final result = await _impl.batchUpsert(
      tableName,
      dataList,
      allowPartialErrors: allowPartialErrors,
      returnResultDetails: returnResultDetails,
      durability: durability,
    );
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Batch update multiple records based on primary key.
  ///
  /// - Each record must contain the primary key.
  /// - Only the fields provided in the record will be updated (partial update).
  /// [tableName] Table name.
  /// [dataList] List of records to update.
  /// [allowPartialErrors] When false, the operation fails immediately if any record fails. Defaults to true.
  /// [returnResultDetails] Whether to collect success/failure primary key lists and status details.
  ///   Setting false skips result detail collection, improving performance and avoiding memory overhead (defaults to true).
  /// [durability] Optional recovery guarantee level (overrides global config).
  /// - [RecoveryDurability.standard] (default): Crash-safe before response returns.
  /// - [RecoveryDurability.durable]: Power-loss safe before response returns.
  /// - [RecoveryDurability.async]: Returns immediately; on small writes, typically leaves a brief few-millisecond window after response before reaching persistent storage.
  ///
  /// Example:
  /// ```dart
  /// final result = await db.batchUpdate('users', [
  ///   {'id': 1, 'name': 'John'},
  ///   {'id': 2, 'age': 30}
  /// ]);
  /// ```
  ///
  /// 批量更新数据（基于主键判断）。
  ///
  /// - 每条记录必须包含主键。
  /// - 仅更新记录中提供的字段（增量更新/局部更新）。
  ///
  /// [tableName] 表名。
  /// [dataList] 记录列表。
  /// [allowPartialErrors] 当部分记录失败时是否继续处理其他记录（默认为 true）。
  /// [returnResultDetails] 是否收集成功/失败的主键列表和状态详情。
  ///   设置 false 不返回结果详情，能够提升性能及避免内存开销（默认为 true）。
  /// [durability] 可选的恢复能力级别（覆盖全局配置）。
  /// - [RecoveryDurability.standard]（默认）：返回结果前即具备防闪退与强杀自愈能力；
  /// - [RecoveryDurability.durable]：返回结果前即具备防断电自愈能力；
  /// - [RecoveryDurability.async]：极速返回，在返回响应结果后小数据量多数存在几毫秒极其短暂的丢失窗口期。
  @override
  Future<DbResult> batchUpdate(
      String tableName, List<Map<String, dynamic>> dataList,
      {bool allowPartialErrors = true,
      bool returnResultDetails = true,
      RecoveryDurability? durability}) async {
    _checkSystemTableAccess(
        tableName, 'cannot be batchUpdated manually', 'ToStore.batchUpdate');

    final result = await _impl.batchUpdate(
      tableName,
      dataList,
      allowPartialErrors: allowPartialErrors,
      returnResultDetails: returnResultDetails,
      durability: durability,
    );
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Set a key-value pair in the KV store.
  ///
  /// [key] The unique identifier for the value.
  /// [value] The data to store.
  /// [ttl] Relative expiration duration (mutually exclusive with [expiresAt]).
  /// [expiresAt] Absolute expiration time (mutually exclusive with [ttl]).
  /// [isGlobal] If true, the value is shared across all spaces.
  /// [durability] Optional recovery guarantee level (overrides global config).
  /// - [RecoveryDurability.standard] (default): Crash-safe before response returns.
  /// - [RecoveryDurability.durable]: Power-loss safe before response returns.
  /// - [RecoveryDurability.async]: Returns immediately; on small writes, typically leaves a brief few-millisecond window after response before reaching persistent storage.
  /// Returns a [DbResult] indicating success or failure.
  ///
  /// 在 KV 存储中设置键值对。
  ///
  /// [key] 键。
  /// [value] 值。
  /// [ttl] 相对过期时间（与 [expiresAt] 互斥）。
  /// [expiresAt] 绝对过期时间（与 [ttl] 互斥）。
  /// [isGlobal] 为 true 时，该键值对在所有空间共享。
  /// [durability] 可选的恢复能力级别（覆盖全局配置）。
  /// - [RecoveryDurability.standard]（默认）：返回结果前即具备防闪退与强杀自愈能力；
  /// - [RecoveryDurability.durable]：返回结果前即具备防断电自愈能力；
  /// - [RecoveryDurability.async]：极速返回，在返回响应结果后小数据量多数存在几毫秒极其短暂的丢失窗口期。
  /// 返回 [DbResult] 表示操作成功或失败。
  @override
  Future<DbResult> setValue(
    String key,
    dynamic value, {
    Duration? ttl,
    DateTime? expiresAt,
    bool isGlobal = false,
    RecoveryDurability? durability,
  }) async {
    final result = await _impl.setValue(
      key,
      value,
      ttl: ttl,
      expiresAt: expiresAt,
      isGlobal: isGlobal,
      durability: durability,
    );
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Get a value from the KV store.
  ///
  /// [key] The unique identifier for the value.
  /// [isGlobal] If true, looks up the value in the global space.
  /// Returns the stored value, or null if it does not exist or has expired.
  ///
  /// 从 KV 存储中获取值。
  ///
  /// [key] 键。
  /// [isGlobal] 为 true 时，从全局空间查找。
  /// 返回存储的值；如果不存在或已过期，则返回 null。
  @override
  Future<dynamic> getValue(String key, {bool isGlobal = false}) async {
    return await _impl.getValue(key, isGlobal: isGlobal);
  }

  /// Watch a key-value pair for changes.
  ///
  /// Emits the current value immediately upon subscription.
  ///
  /// Survives [switchSpace]: the stream detaches before the old engine closes
  /// and re-attaches to the new space (emits a fresh snapshot).
  ///
  /// [key] The unique identifier for the value.
  /// [isGlobal] If true, watches the value in the global space.
  /// [defaultValue] The value to emit if the key does not exist.
  /// [distinct] If true, suppresses consecutive identical values.
  /// Returns a [Stream] of the value.
  ///
  /// 监听键值对的变化。
  ///
  /// 订阅时会立即发出当前值。切空间后自动重绑到新引擎。
  ///
  /// [key] 键。
  /// [isGlobal] 为 true 时，监听全局空间的值。
  /// [defaultValue] 当键不存在时使用的默认值。
  /// [distinct] 为 true 时，抑制连续重复的值。
  /// 返回该值的 [Stream]。
  @override
  Stream<T?> watchValue<T>(String key,
      {bool isGlobal = false, T? defaultValue, bool distinct = true}) {
    return bindEngineStream<T?>(
      binding: _engineBinding,
      open: (engine) => engine.watchValue<T>(
        key,
        isGlobal: isGlobal,
        defaultValue: defaultValue,
        distinct: distinct,
      ),
    );
  }

  /// Watch multiple key-value pairs for changes.
  ///
  /// [keys] The list of keys to watch.
  /// [isGlobal] If true, watches the values in the global space.
  /// [distinct] If true, suppresses emissions if the snapshot has not changed.
  /// Returns a [Stream] of the snapshot map.
  ///
  /// Survives [switchSpace] via engine rebind (same as [watchValue]).
  ///
  /// 监听多个键值对的变化。
  ///
  /// 订阅时会立即发出包含所有键值的快照 Map。
  ///
  /// [keys] 要监听的键列表。
  /// [isGlobal] 为 true 时，监听全局空间的值。
  /// [distinct] 为 true 时，如果快照未发生变化则抑制发射。
  /// 返回快照 Map 的 [Stream]。
  @override
  Stream<Map<String, dynamic>> watchValues(Iterable<String> keys,
      {bool isGlobal = false, bool distinct = true}) {
    return bindEngineStream<Map<String, dynamic>>(
      binding: _engineBinding,
      open: (engine) => engine.watchValues(
        keys,
        isGlobal: isGlobal,
        distinct: distinct,
      ),
    );
  }

  /// Delete key-value pair
  /// [key] Key
  /// [isGlobal] Whether it's global key-value pair, default false
  ///
  /// 删除键值对
  /// [key] 键
  /// [isGlobal] 是否为全局键值对，默认false
  @override
  Future<DbResult> removeValue(String key, {bool isGlobal = false}) async {
    final result = await _impl.removeValue(key, isGlobal: isGlobal);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Create a backup of the database.
  ///
  /// [compress] If true, compresses the backup into a ZIP file.
  /// [scope] The scope of the backup (e.g., current space, global data).
  /// Returns the file path of the created backup.
  ///
  /// 创建数据库备份。
  ///
  /// [compress] 为 true 时，将备份压缩为 ZIP 文件。
  /// [scope] 备份范围（如：当前空间、全局数据等）。
  /// 返回生成的备份文件路径。
  @override
  Future<String> backup(
      {bool compress = true,
      BackupScope scope = BackupScope.currentSpaceWithGlobal}) async {
    return await _impl.backup(compress: compress, scope: scope);
  }

  /// Restore database from backup
  /// [backupPath] Backup file path
  /// [deleteAfterRestore] Whether to delete the backup file after restore, default is false
  /// [cleanupBeforeRestore] Whether to cleanup the related data before restore, default is true
  ///
  /// 从备份恢复数据库
  /// [backupPath] 备份文件路径
  /// [deleteAfterRestore] 是否在恢复后删除备份文件，默认为 false
  /// [cleanupBeforeRestore] 是否在恢复前清空相关数据，默认为 true
  @override
  Future<bool> restore(String backupPath,
      {bool deleteAfterRestore = false,
      bool cleanupBeforeRestore = true}) async {
    return await _impl.restore(backupPath,
        deleteAfterRestore: deleteAfterRestore,
        cleanupBeforeRestore: cleanupBeforeRestore);
  }

  /// Run a transaction scope
  /// [action] Transaction action
  /// [rollbackOnError] Rolls back on error if true.
  /// [persistRecoveryOnCommit] Overrides the default recovery mechanism for this transaction.
  /// [isolation] Overrides the default isolation level for this transaction.
  ///
  /// 运行一个事务范围
  /// [action] 事务操作
  /// [rollbackOnError] 如果为 true，则在发生错误时回滚。
  /// [persistRecoveryOnCommit] 为本次事务恢复机制是否持久化，如果为null则使用配置的默认值。
  /// [isolation] 为本次事务指定隔离级别，如果为null则使用配置的默认值。
  ///
  /// Example:
  /// ```dart
  /// await db.transaction(() async {
  ///   await db.insert('users', {'name': 'John'});
  /// });
  /// ```
  @override
  Future<TransactionResult> transaction<T>(FutureOr<T> Function() action,
      {bool rollbackOnError = true,
      bool? persistRecoveryOnCommit,
      TransactionIsolationLevel? isolation}) async {
    final result = await _impl.transaction<T>(action,
        rollbackOnError: rollbackOnError,
        persistRecoveryOnCommit: persistRecoveryOnCommit,
        isolation: isolation);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Get a delete builder to remove records.
  ///
  /// [tableName] The name of the table.
  /// Returns a [DeleteBuilder] to specify conditions and execute deletion.
  ///
  /// chain methods on [DeleteBuilder]:
  /// - `.where(field, op, value)` -- filter condition
  /// - `.allowLargeScaleOperation()` -- explicitly allow a large-scale data delete
  ///     that would otherwise be rejected to prevent OOM. Runs in background batches
  ///     via the unified write scheduler and **blocks until completion**. Returns
  ///     [DbResult.successCount] only (no success/failure primary keys or per-record
  ///     status details). Not allowed inside a transaction (rejected with rollback).
  ///     If interrupted, already-persisted changes are kept; retry to continue.
  /// - `.allowDeleteAll()` -- allow deleting all records without a condition
  /// - `.durability(level)` -- set recovery guarantee level for this delete (durable / standard / async)
  ///
  /// Example:
  /// ```dart
  /// await db.delete('users')
  ///         .where('id', '=', 1);
  ///
  /// // Explicitly allow large-scale data delete (blocks until complete)
  /// await db.delete('users')
  ///         .allowLargeScaleOperation()
  ///         .where('created_at', '<', expiredDate);
  /// ```
  ///
  /// 获取删除构建器，用于删除记录。
  ///
  /// [tableName] 表名。
  /// 返回 [DeleteBuilder] 用于指定条件并执行删除。
  ///
  /// [DeleteBuilder] 链式方法：
  /// - `.where(field, op, value)` -- 筛选条件
  /// - `.allowLargeScaleOperation()` -- 显式允许大规模数据删除（否则防 OOM 拒绝）。
  ///     经统一写调度分批执行并**阻塞等待完成**；仅返回 [DbResult.successCount]，
  ///     不返回成功/失败主键与逐条状态。事务内不允许（拒绝并触发回滚）。
  ///     中断后已落盘部分保留，需自行重试继续。
  /// - `.allowDeleteAll()` -- 允许无条件删除全部记录
  /// - `.durability(level)` -- 设置本次删除的响应恢复能力级别（防断电 durable / 防闪退强杀 standard / 极速异步 async）
  @override
  DeleteBuilder delete(String tableName) {
    _checkSystemTableAccess(
        tableName, 'cannot be deleted from manually', 'ToStore.delete');

    return DeleteBuilder(_impl, tableName);
  }

  /// Drop table
  /// [tableName] Table name
  /// Returns [DbResult] to allow graceful error handling for business logic errors
  ///
  /// 删除表
  /// [tableName] 表名
  /// 返回 [DbResult] 方便处理业务逻辑错误
  @override
  Future<DbResult> dropTable(String tableName) async {
    _checkSystemTableAccess(
        tableName, 'cannot be dropped manually', 'ToStore.dropTable');

    final result = await _impl.dropTable(tableName);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Clear all data in a table.
  ///
  /// [tableName] The name of the table to clear.
  /// Returns a [DbResult] indicating success or failure.
  ///
  /// 清空表数据。
  ///
  /// [tableName] 表名。
  /// 返回 [DbResult] 表示操作成功或失败。
  @override
  Future<DbResult> clear(String tableName) async {
    _checkSystemTableAccess(
        tableName, 'cannot be cleared manually', 'ToStore.clear');

    final result = await _impl.clear(tableName);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Check if a table has been defined in the current database (space-agnostic).
  ///
  /// This method only checks whether the table structure exists and can be used,
  /// not whether the table contains any records.
  ///
  /// [tableName] The name of the table to check.
  /// Returns true if the table structure exists.
  ///
  /// 检查当前数据库中是否已经存在指定表的结构定义（与 Space 无关），仅代表该表可以被使用，
  /// 不代表表中是否已有数据。
  ///
  /// [tableName] 要检查的表名。
  /// 如果表结构存在则返回 true。
  @override
  Future<bool> tableExists(String tableName) async {
    return await _impl.tableExists(tableName);
  }

  /// Get table schema
  /// [tableName] Table name
  /// Returns the [TableSchema] if found, otherwise null.
  ///
  /// 获取表结构
  /// [tableName] 表名
  /// 返回表结构 [TableSchema]，若未找到则返回 null。
  @override
  Future<TableSchema?> getTableSchema(String tableName) async {
    return await _impl.getTableSchema(tableName);
  }

  /// Get table names.
  ///
  /// By default returns **all** tables. Pass [isGlobal] to filter:
  /// `true` = global only, `false` = non-global only, `null` = both.
  /// Non-global schemas are shared across spaces; only table *data* is
  /// space-isolated.
  ///
  /// 返回 schema 清单中的表名。
  /// 默认返回全部表。[isGlobal]：`true` 仅全局表，`false` 仅非全局表，`null` 全部。
  /// 非全局表结构跨空间共享，仅数据按空间隔离。
  @override
  Future<List<String>> getTableNames({bool? isGlobal}) async {
    return await _impl.getTableNames(
      isGlobal: isGlobal,
      onlyUserTables: true,
    );
  }

  /// Get table information including:
  /// - [TableInfo.totalRecordCount]
  /// - [TableInfo.totalTableDataSizeBytes] / [TableInfo.totalIndexDataSizeBytes]
  /// - [TableInfo.indexCount] (number of indexes)
  /// - Schema, last modified time, created time, global flag
  ///
  /// [tableName] The name of the table to retrieve info for.
  /// Returns [TableInfo] containing metadata, or null if not found.
  ///
  /// 获取表信息，包括：
  /// - [TableInfo.totalRecordCount] 记录总数
  /// - [TableInfo.totalTableDataSizeBytes] / [TableInfo.totalIndexDataSizeBytes]
  /// - [TableInfo.indexCount] 索引个数
  /// - 表结构、最后修改时间、创建时间、是否全局表
  ///
  /// [tableName] 要获取信息的表名。
  /// 返回包含元数据的 [TableInfo]，若未找到则返回 null。
  @override
  Future<TableInfo?> getTableInfo(String tableName) async {
    return await _impl.getTableInfo(tableName);
  }

  /// Get database configuration
  ///
  /// 获取数据库配置
  @override
  DataStoreConfig get config => _impl.config;

  /// Get current space name
  ///
  /// 获取当前空间名称
  @override
  String? get currentSpaceName => _impl.currentSpaceName;

  /// Get current database version number
  /// Only used for user-defined maintenance, not involved in any database internal logic.
  ///
  /// 获取当前数据库版本号
  /// 仅由用户自定义维护，不参与数据库内部任何逻辑。
  @override
  Future<int> getVersion() async {
    return await _impl.getVersion();
  }

  /// Get the final storage path of the database instance.
  ///
  /// 获取数据库实例最终存储目录的完整路径。
  String? get instancePath => _impl.instancePath;

  /// Set database version number
  /// Only used for user-defined maintenance, not involved in any database internal logic.
  /// [version] New version number to set
  ///
  /// 设置数据库版本号
  /// 仅由用户自定义维护，不参与数据库内部任何逻辑。
  /// [version] 要设置的新版本号
  @override
  Future<void> setVersion(int version) async {
    return await _impl.setVersion(version);
  }

  /// Rotate [EncryptionConfig.encryptionKey].
  ///
  /// Use when your security policy requires rotating the master encryption key.
  /// [oldKey] is the key currently in use; pass `null` or `""` to use the
  /// engine built-in default (first-time move from unset -> explicit key).
  /// [newKey] takes effect immediately and should be passed on the next [open];
  /// pass `null` or `""` to revert to the engine built-in default key
  /// (whitespace characters are preserved verbatim).
  ///
  /// Does not rewrite table, index, or log data. To rotate the data encryption
  /// key, change [EncryptionConfig.encodingKey] instead -- the engine migrates
  /// data automatically.
  ///
  /// 轮换 [EncryptionConfig.encryptionKey]。
  ///
  /// 用于按安全策略定期更换主加密密钥。[oldKey] 为当前正在使用的密钥；
  /// 传 `null` 或 `""` 表示使用引擎内置默认密钥（从未配置 -> 首次配置）。
  /// [newKey] 立即对本实例生效，并应在下次 [open] 时传入；传 `null` 或 `""`
  /// 表示切换回引擎内置默认密钥（空格等空白字符按原样保留，不做裁剪）。
  ///
  /// 不会重新加密已有的表、索引与日志数据。若要更换数据加密密钥，
  /// 请修改 [EncryptionConfig.encodingKey]，引擎会自动迁移数据。
  @override
  Future<DbResult> rotateEncryptionKey({
    String? oldKey,
    required String? newKey,
  }) async {
    final result = await _impl.rotateEncryptionKey(
      oldKey: oldKey,
      newKey: newKey,
    );
    DbException.checkDeveloperError(result);
    return result;
  }

  /// Explicitly flush pending writes to storage.
  ///
  /// Routine writes already carry recovery guarantees before returning
  /// (default: [RecoveryDurability.standard]), and the engine automatically
  /// manages flushing around critical operations such as major schema changes,
  /// [backup], and [close]. Do not call [flush] after normal insert/update/delete
  /// or KV writes (especially the default [FlushMode.full], which is expensive).
  /// Only call it explicitly in rare cases—for example, to establish a recovery
  /// barrier after a batch of [RecoveryDurability.async] writes. For stronger
  /// per-write durability, prefer `durability: RecoveryDurability.durable`.
  ///
  /// [mode] controls scope and durability (default: [FlushMode.full]):
  /// - [FlushMode.recovery]: fastest; ensures crash-safe recovery (survives
  ///   app interrupt / crash restart; power loss may still lose data).
  /// - [FlushMode.recoveryDurable]: slower; ensures power-loss safe recovery
  ///   so startup can recover all committed data.
  /// - [FlushMode.full]: most expensive; persists all pending table and index
  ///   data to physical storage.
  ///
  /// 按需显式将待处理写入刷入存储。
  ///
  /// 常规增删改及 KV 写入在返回结果前已按默认 [RecoveryDurability.standard] 具备
  /// 崩溃恢复保障，且重大表结构变更、[backup]、[close] 等关键节点引擎均会自动
  /// 维护落盘，因此**切勿**在常规写操作后手动调用 [flush]（默认 [FlushMode.full]
  /// 开销很高）。仅在批量使用 [RecoveryDurability.async] 写入后需显式确保恢复
  /// 保障等极少数场景按需调用；若单次写入需防断电保障，优先使用
  /// `durability: RecoveryDurability.durable`。
  ///
  /// [mode] 控制刷盘范围与恢复强度（默认 [FlushMode.full]）：
  /// - [FlushMode.recovery]：最快；确保具备防应用中断、崩溃重启恢复能力（不防突发断电）。
  /// - [FlushMode.recoveryDurable]：较耗时；确保具备防突发断电恢复能力，断电重启可恢复全部已提交数据。
  /// - [FlushMode.full]：开销最高；全量落盘，将所有待处理表数据与索引写入物理存储。
  ///
  /// Example (rare barrier after async batch writes):
  /// ```dart
  /// await db.batchInsert('logs', logList, durability: RecoveryDurability.async);
  /// await db.flush(mode: FlushMode.recovery);
  /// ```
  @override
  Future<void> flush({
    FlushMode mode = FlushMode.full,
    @Deprecated('Use mode: FlushMode.recovery, recoveryDurable, or full')
    bool? flushStorage,
  }) async {
    await _impl.flush(mode: mode);
  }

  /// Close database and clean up resources
  /// [flush] When true (default), drain pending buffers to disk before closing.
  /// When false, discard unpersisted buffers and close quickly (e.g. about to
  /// delete the database directory, or ephemeral benchmark cleanup).
  /// [keepActiveSpace] When false, clears active space so next launch uses default (e.g. logout). Default true.
  ///
  /// Removes current instance from instance pool
  /// 关闭数据库并清理资源
  /// [flush] 为 true（默认）时关闭前将未落盘缓冲刷盘；为 false 时丢弃未落盘数据并快速关闭
  /// （例如即将删除数据库目录，或基准测试清理临时目录）
  /// [keepActiveSpace] 为 false 时清除活跃空间（如退出登录），下次启动将使用 default 空间
  @override
  Future<void> close({
    bool flush = true,
    bool keepActiveSpace = true,
  }) async {
    await _impl.close(flush: flush, keepActiveSpace: keepActiveSpace);
    String? instanceKey;
    _instances.forEach((key, value) {
      if (value == this) {
        instanceKey = key;
      }
    });
    if (instanceKey != null) {
      _instances.remove(instanceKey);
    }
  }

  /// Delete database
  /// [dbPath] Optional database path to delete
  /// [dbName] Optional database name to delete
  /// Removes current instance from instance pool
  ///
  /// 删除数据库
  /// [dbPath] 可选的要删除的数据库路径
  /// [dbName] 可选的要删除的数据库名称
  /// 从实例池中移除当前实例
  @override
  Future<void> deleteDatabase({String? dbPath, String? dbName}) async {
    await _impl.deleteDatabase(dbPath: dbPath, dbName: dbName);

    String? instanceKey;
    _instances.forEach((key, value) {
      if (value == this) {
        instanceKey = key;
      }
    });
    if (instanceKey != null) {
      _instances.remove(instanceKey);
    }
  }

  /// Delete database directory and clean up resources directly without opening an instance.
  ///
  /// Safely closes any existing in-memory instance for [dbPath]/[dbName] first,
  /// then directly deletes the database folder on disk.
  ///
  /// 直接删除数据库目录并释放可能存在的缓存实例，无需提前调用 open 打开。
  static Future<void> deleteDatabaseDirect({
    String? dbPath,
    String? dbName,
    DataStoreConfig? config,
  }) async {
    final effectiveDbPath = dbPath ?? config?.dbPath ?? 'default';
    final effectiveDbName = dbName ?? config?.dbName ?? 'default';
    final instanceKey = '$effectiveDbPath-$effectiveDbName';

    final existingStore = _instances.remove(instanceKey);
    if (existingStore != null) {
      try {
        await existingStore.close(flush: false);
      } catch (_) {}
    }

    await DataStoreImpl.deleteDatabaseDirect(
      dbPath: dbPath,
      dbName: dbName,
      config: config,
    );
  }

  /// Update table schema, supports chain operations
  /// [tableName] Table name
  ///
  /// Example:
  /// ```dart
  /// final result = await db.updateSchema('users')
  ///   .addField('age', DataType.integer)
  ///   .removeField('old_field')
  ///   .renameField('name', 'full_name')
  ///   .modifyField('email', (field) => field.unique());
  /// final taskId = result.taskId;
  /// ```
  ///
  /// 更新表结构，支持链式操作
  /// [tableName] 表名
  @override
  SchemaBuilder updateSchema(String tableName) {
    _checkSystemTableAccess(tableName, 'its schema cannot be modified manually',
        'ToStore.updateSchema');
    return SchemaBuilder(_impl, tableName);
  }

  /// 查询迁移任务状态
  /// [taskId] 任务ID，可从updateSchema()方法中直接获取
  /// 返回任务的详细状态，如果任务不存在则返回null
  ///
  /// Example:
  /// ```dart
  /// // 先执行更新操作获取任务ID
  /// final result = await db.updateSchema('users')
  ///   .renameField('nickname', 'displayName');
  /// final taskId = result.taskId;
  ///
  /// // 查询任务状态
  /// if (taskId != null) {
  ///   final status = await db.queryMigrationTaskStatus(taskId);
  ///   print('Migration progress: ${status?.progressPercentage}%');
  /// }
  /// ```
  @override
  Future<MigrationStatus?> queryMigrationTaskStatus(String taskId) async {
    if (_impl.migrationManager == null) {
      return null;
    }
    return _impl.migrationManager!.queryTaskStatus(taskId);
  }

  /// Get space-local aggregates for the current working space:
  /// [SpaceInfo.totalRecordCount], [SpaceInfo.totalTableDataSizeBytes],
  /// [SpaceInfo.totalIndexDataSizeBytes] (and [SpaceInfo.totalSizeBytes]).
  ///
  /// [useCache] Whether to use cached aggregates. Defaults to true.
  /// Set to false to fully reconcile from table/index meta.
  ///
  /// 获取当前空间的本地聚合统计：记录总数、表数据体积、索引数据体积。
  /// [useCache] 是否使用缓存聚合，默认为 true；false 时从元数据全量重算。
  @override
  Future<SpaceInfo> getSpaceInfo({bool useCache = true}) async {
    return await _impl.getSpaceInfo(useCache: useCache);
  }

  /// Delete a space
  /// [spaceName] Space name to delete
  /// Cannot delete the default space or the currently active space
  /// Returns [DbResult] to allow graceful error handling for business logic errors
  ///
  /// 删除空间
  /// [spaceName] 要删除的空间名称
  /// 不能删除默认空间或当前活动空间
  /// 返回 [DbResult] 方便处理业务逻辑错误
  @override
  Future<DbResult> deleteSpace(String spaceName) async {
    final result = await _impl.deleteSpace(spaceName);
    DbException.checkDeveloperError(result);
    return result;
  }

  /// List all space names (e.g. for multi-account switch or admin).
  /// Returns sorted list; at least contains 'default'.
  ///
  /// 列出所有空间名称（如多账号切换、管理端）
  /// 返回有序列表，至少包含 'default'
  @override
  Future<List<String>> listSpaces() async {
    return await _impl.listSpaces();
  }

  /// Get unified status and diagnostics
  /// Returns a [DbStatus] object containing memory, space, table, config, and migration status information
  ///
  /// 获取统一的状态和诊断信息
  /// 返回一个 [DbStatus] 对象，包含内存、空间、表、配置和迁移状态信息
  @override
  DbStatus get status => _impl.status;

  /// Key-value storage namespace (follows the live engine across [switchSpace]).
  @override
  KvStore get kv => _kv;

  /// @nodoc
  static final Map<String, ToStore> _instances = {};

  /// @nodoc
  /// Replaced on [switchSpace] so each space has an isolated engine instance.
  DataStoreImpl _impl;

  /// Internal live-engine handle for watch rebind (not part of public API).
  late final _LiveEngineBinding _engineBinding = _LiveEngineBinding(this);

  late final KvStore _kv = KvStore.withBinding(_engineBinding);

  /// Serializes [switchSpace] on this facade.
  Future<void>? _spaceSwitchInFlight;

  void _notifyEngineReplacing() => _engineBinding.notifyReplacing();

  void _notifyEngineReplaced() => _engineBinding.notifyReplaced();

  /// @nodoc
  ToStore._internal(this._impl);

  /// @nodoc
  static ToStore _fromImpl(DataStoreImpl impl) {
    return ToStore._internal(impl);
  }

  /// Check system table access and throw exception if denied
  void _checkSystemTableAccess(String tableName, String action, String label) {
    if (SystemTable.isSystemTable(tableName)) {
      final msg = 'Table $tableName is a system table and $action.';
      Logger.error(msg);
      throw DbException([
        GeneralStatus(
          type: ResultType.devUnsupportedOperation,
          message: msg,
          target: tableName,
          operation: label,
        )
      ]);
    }
  }

  /// Configure global log settings.
  ///
  /// [onLog] Global log record callback.
  /// [logLabel] Light gray header label displayed on the top line, used to identify the app or database instance.
  /// [logLevel] Minimum log level threshold to output.
  /// [enableLog] Whether to enable database logging.
  ///
  /// 配置全局日志设置。
  ///
  /// [onLog] 全局日志记录回调。
  /// [logLabel] 日志顶部浅灰标题标签，用于区分应用或数据库实例。
  /// [logLevel] 允许输出的最低日志级别门槛。
  /// [enableLog] 是否启用数据库日志记录。
  static void setLogConfig({
    void Function(LogRecord log)? onLog,
    String? logLabel,
    LogLevel? logLevel,
    bool enableLog = true,
  }) {
    Logger.setLogConfig(
      enableLog: enableLog,
      onLog: onLog,
      logLabel: logLabel,
      logLevel: logLevel,
    );
  }
}

/// Package-private live engine pointer for watch rebind across [ToStore.switchSpace].
///
/// Kept off the public [ToStore] type so apps cannot call
/// `db.addEngineReplacingListener` / similar hooks.
class _LiveEngineBinding implements EngineBinding {
  _LiveEngineBinding(this._store);

  final ToStore _store;
  final List<void Function()> _replacingListeners = [];
  final StreamController<void> _replacedController =
      StreamController<void>.broadcast();

  @override
  DataStoreImpl get engine => _store._impl;

  @override
  void addEngineReplacingListener(void Function() listener) {
    _replacingListeners.add(listener);
  }

  @override
  void removeEngineReplacingListener(void Function() listener) {
    _replacingListeners.remove(listener);
  }

  @override
  Stream<void> get onEngineReplaced => _replacedController.stream;

  void notifyReplacing() {
    for (final listener in List<void Function()>.of(_replacingListeners)) {
      try {
        listener();
      } catch (_) {}
    }
  }

  void notifyReplaced() {
    if (!_replacedController.isClosed) {
      _replacedController.add(null);
    }
  }
}

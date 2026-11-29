import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../../handler/logger.dart';
import '../../model/background_write_entry.dart';
import '../../model/background_write_type.dart';
import '../../model/buffer_entry.dart';
import '../../model/cancellation_token.dart';
import '../../model/data_store_config.dart';
import '../../model/db_exception.dart';
import '../../model/id_generator.dart';
import '../../model/key_migration_info.dart';
import '../../model/meta_info.dart';
import '../../model/migration_meta.dart';
import '../../model/migration_task.dart';
import '../../model/migration_write_mode.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/system_table.dart';
import '../../model/table_context.dart';
import '../../model/table_identity.dart';
import '../../model/table_schema.dart';
import '../../model/wal_pointer.dart';
import '../../upgrade/legacy_model/pre_v3.dart';
import '../codec/binary_schema_codec.dart';
import '../codec/migration_meta_codec.dart';
import '../codec/migration_task_codec.dart';
import '../compute/compute_manager.dart';
import '../compute/compute_tasks.dart';
import '../compute/yield_controller.dart';
import '../engine/data_store_impl.dart';
import '../storage/path_manager.dart';
import '../txn/transaction_context.dart';
import 'backup_manager.dart';
import 'crontab_manager.dart';
import 'key_migration_progress.dart';
import 'key_migration_runner.dart';
import 'large_operation_runner.dart';
import 'promote_primary_key.dart';
import 'resource_manager.dart';

/// Migration manager for handling database version upgrades
///
/// 1. Efficiently and automatically detect table structure changes
///   - Accurately detect field renaming, table renaming, and table deletion
///   - Use field ID or weight system to avoid misjudgment
///   - Table renaming detection based on multi-dimensional similarity analysis
///
/// 2. Optimized migration process
///   - Automatically generate migration tasks and execute them by space
///   - Transaction guarantee and error recovery mechanism
///   - Migration task persistence and status tracking
///
/// 3. High-performance data transformation
///   - Batch processing to optimize performance
///   - Priority processing for important spaces
///   - Memory management and cache optimization
class MigrationManager {
  final DataStoreImpl _dataStore;
  // Pending migration tasks
  final List<MigrationTask> _pendingTasks = [];
  // Whether migration tasks are being processed
  bool _isProcessingTasks = false;
  // Telemetry for migration progress
  final _MigrationTelemetry _telemetry = _MigrationTelemetry();

  // Active progress callback for blocking/synchronized migration task.
  void Function(double progress)? _activeTaskProgressCallback;

  // In-memory cache for migration metadata to avoid frequent file reads
  MigrationMeta? _migrationMetaCache;
  // Current directory index cache (derived from directoryMapping)
  int? _currentDirIndexCache;
  // Lock for thread-safe access to cache
  Future<MigrationMeta>? _loadingFuture;
  // Serializes migration_meta read-modify-write (mapping + keyMigrationInfo).
  Future<void> _migrationMetaWriteChain = Future<void>.value();
  // Runtime conversion descriptors for tables that are schema-updated but data not fully migrated yet.
  final Map<TableUid, _RuntimeMigrationDescriptor> _runtimeMigrations =
      <TableUid, _RuntimeMigrationDescriptor>{};

  /// Active promote-to-PK shadow dual-path descriptors (hot-path gated).
  final Map<TableUid, PromoteRuntimeDescriptor> _promoteRuntimes =
      <TableUid, PromoteRuntimeDescriptor>{};

  /// Fast check if any table currently has an active promote runtime.
  bool get hasAnyActivePromotes => _promoteRuntimes.isNotEmpty;

  /// Returns promote runtime if [tableUid] is mid promoteFieldToPrimaryKey.
  PromoteRuntimeDescriptor? getPromoteRuntime(TableUid tableUid) =>
      _promoteRuntimes[tableUid];

  /// Logical target schema overlay while promote is active (old meta may
  /// already include sibling field changes; PK promote lives only on shadow).
  TableSchema? getPromoteTargetSchema(TableUid tableUid) =>
      _promoteRuntimes[tableUid]?.targetSchema;

  bool hasActivePromote(TableUid tableUid) =>
      _promoteRuntimes.containsKey(tableUid);

  Future<TableContext?> getPromoteShadowTableContext(
      TableUid logicalTableUid) async {
    final desc = _promoteRuntimes[logicalTableUid];
    if (desc == null) return null;
    return _dataStore.tableMetaManager?.getTableContext(desc.shadowTableUid);
  }

  void _registerPromoteRuntime(MigrationTask task) {
    if (!task.isPromotePrimaryKeyTask) return;
    final shadowUid = task.shadowTableUid;
    final oldSchema = task.oldSchemaSnapshot;
    final targetSchema = task.targetSchemaSnapshot;
    if (shadowUid == null || oldSchema == null || targetSchema == null) {
      return;
    }
    MigrationOperation? promoteOp;
    for (final op in task.operations) {
      if (op.type == MigrationType.promoteFieldToPrimaryKey) {
        promoteOp = op;
        break;
      }
    }
    final sourceFieldName = promoteOp?.fieldName;
    if (sourceFieldName == null) return;

    _promoteRuntimes[task.tableUid] = PromoteRuntimeDescriptor(
      taskId: task.taskId,
      tableUid: task.tableUid,
      shadowTableUid: shadowUid,
      oldSchema: oldSchema,
      targetSchema: targetSchema,
      operations: task.operations,
      sourceFieldName: sourceFieldName,
      sourceFieldId: promoteOp?.sourceFieldId,
      sourceUniqueIndexUid:
          findSourceUniqueIndexUid(oldSchema, sourceFieldName),
    );
  }

  void _clearPromoteRuntime(TableUid tableUid) {
    _promoteRuntimes.remove(tableUid);
  }

  /// Child schemas that FK-reference [parent] (for promote PK validation).
  Future<List<TableSchema>> _collectPromoteReferencingSchemas(
    TableContext parent,
  ) async {
    final fkManager = _dataStore.foreignKeyManager;
    final schemaMgr = _dataStore.tableMetaManager;
    if (fkManager == null || schemaMgr == null) return const [];
    final refs = await fkManager.findReferencingTables(parent);
    if (refs.isEmpty) return const [];
    final out = <TableSchema>[];
    final yieldController = YieldController(
      'MigrationManager.collectPromoteReferencingSchemas',
      checkInterval: 32,
    );
    for (final uid in refs.keys) {
      final y1 = yieldController.maybeYield();
      if (y1 != null) await y1;
      final schema = await schemaMgr.getTableSchema(uid);
      if (schema != null) out.add(schema);
    }
    return out;
  }

  // Cache of versioned table schemas for active migrations keyed by schemaVersion
  final Map<String, TableSchema> _schemaByVersion = {};

  /// Register schema version in memory cache.
  void registerSchemaVersion(TableSchema schema) {
    if (schema.schemaVersion != null && schema.schemaVersion!.isNotEmpty) {
      _schemaByVersion[schema.schemaVersion!] = schema;
    }
  }

  /// Batch register schema versions from migration tasks.
  void registerSchemaVersionsFromTasks(List<MigrationTask> tasks) {
    for (final task in tasks) {
      if (task.oldSchemaSnapshot != null) {
        registerSchemaVersion(task.oldSchemaSnapshot!);
      }
      if (task.targetSchemaSnapshot != null) {
        registerSchemaVersion(task.targetSchemaSnapshot!);
      }
    }
  }

  /// Retrieve TableSchema by schema version.
  TableSchema? getTableSchemaByVersion(String schemaVersion) {
    return _schemaByVersion[schemaVersion];
  }

  static const String _globalMigrationScope = '__global__';

  // Active partition stream controllers for graceful cancellation
  final Map<String, CancellationToken> _activeControllers = {};

  // Active migration instances: spaceName -> DataStoreImpl
  final Map<String, DataStoreImpl> _activeMigrationInstances = {};

  // Active migration tasks: spaceName -> Future
  final Map<String, Future<void>> _activeSpaceMigrationTasks = {};

  // Key: tableUid, Value: latest in-memory read cursor during active migration
  final Map<String, String> _activeReadCursors = {};

  // Active executing task ID
  String? _activeExecutingTaskId;
  // Active executing task Future
  Future<void>? _activeTaskFuture;

  /// Exit at cooperative points when the datastore is closing / switching space.
  ///
  /// Uses [DataStoreImpl.isBaseInitialized] (not [DataStoreImpl.isInitialized]):
  /// startup schema/data migration runs after base is ready but before the DB is
  /// marked fully open for external callers.
  ///
  /// Throws [DbClosedException] only as internal control-flow. Callers must
  /// swallow it silently -- close/pause is expected, not an error.
  void _throwIfMigrationStopped([String? detail]) {
    if (!_dataStore.isBaseInitialized) {
      throw DbClosedException(detail ?? 'Migration stopped');
    }
  }

  /// Start background processing for any queued schema migration tasks.
  ///
  /// Safe to call multiple times; [processMigrationTasks] is single-flight.
  /// Cooperative stop ([DbClosedException]) is swallowed silently.
  void schedulePendingMigrationWork() {
    if (_pendingTasks.isEmpty) return;
    unawaited(processMigrationTasks().catchError((e) {
      if (e is DbClosedException) {
        return MigrationTasksResult(success: false);
      }
      throw e;
    }));
  }

  /// Whether schema or key migration work is still pending.
  static bool computeHasPendingMigrationWork({
    required bool hasSchemaTasks,
    required KeyMigrationInfo? keyMigrationInfo,
  }) {
    final hasKeyMigration =
        keyMigrationInfo != null && keyMigrationInfo.isRunning;
    return hasSchemaTasks || hasKeyMigration;
  }

  /// Read persisted key migration metadata.
  Future<KeyMigrationInfo?> getKeyMigrationInfo() async {
    final meta = await _getOrLoadMigrationMeta();
    return meta.keyMigrationInfo;
  }

  /// Whether a key re-encryption migration is in progress (uses in-memory meta cache).
  bool hasRunningKeyMigration() {
    final info = _migrationMetaCache?.keyMigrationInfo;
    return info != null && info.isRunning;
  }

  /// Persist key migration metadata and sync [GlobalConfig.hasMigrationTask].
  Future<void> persistKeyMigrationInfo(KeyMigrationInfo info) async {
    await _runMigrationMetaWrite(() async {
      final meta = await _getOrLoadMigrationMeta();
      await _saveMigrationMeta(meta.copyWith(keyMigrationInfo: info));
    });
    await syncHasMigrationTask();
  }

  /// Remove key migration metadata after successful completion.
  Future<void> clearKeyMigrationInfo() async {
    await _runMigrationMetaWrite(() async {
      final meta = await _getOrLoadMigrationMeta();
      if (meta.keyMigrationInfo == null) return;
      await _saveMigrationMeta(meta.copyWith(clearKeyMigrationInfo: true));
    });
    await syncHasMigrationTask();
  }

  /// Single entry point to align [GlobalConfig.hasMigrationTask] with migration meta.
  ///
  /// Clears the flag only when both schema tasks and key migration are complete.
  Future<void> syncHasMigrationTask() async {
    final globalConfig = await _dataStore.getGlobalConfig();
    if (globalConfig == null) return;

    final meta = await _getOrLoadMigrationMeta();
    final hasPending = computeHasPendingMigrationWork(
      hasSchemaTasks: _pendingTasks.isNotEmpty,
      keyMigrationInfo: meta.keyMigrationInfo,
    );

    final shouldClearLegacyKv = globalConfig.hasLegacyJsonKv &&
        !_pendingTasks.any((t) =>
            t.isPromotePrimaryKeyTask &&
            t.promotePhase != PromotePhase.done &&
            SystemTable.isKeyValueTable(t.tableName));

    if (globalConfig.hasMigrationTask != hasPending || shouldClearLegacyKv) {
      await _dataStore.saveGlobalConfig(
        globalConfig.copyWith(
          hasMigrationTask: hasPending,
          hasLegacyJsonKv:
              shouldClearLegacyKv ? false : globalConfig.hasLegacyJsonKv,
        ),
      );
    }
  }

  /// Get the active in-memory read cursor for a table undergoing migration
  String? getActiveReadCursor(TableContext table) {
    return _activeReadCursors[table.tableUid];
  }

  /// Prefer this after schema cutover / rename -- names may no longer resolve.
  Future<TableContext> _requireTableContextByUid(TableUid tableUid) async {
    final ctx = await _tableContextForUid(tableUid);
    if (ctx != null) return ctx;
    final display = await _resolveTableDisplayName(tableUid);
    throw DbException([
      SchemaValidationStatus(
        type: ResultType.devTableNotFound,
        message: 'Table $display does not exist',
        tableName: display,
      ),
    ]);
  }

  Future<TableContext?> _tableContextForUid(TableUid tableUid) async =>
      _dataStore.tableMetaManager?.getTableContext(tableUid);

  String _resolveCurrentTableNameFromName(
    String tableName,
    List<MigrationOperation> operations,
  ) {
    final renameOp = _findRenameOperation(operations);
    return renameOp?.newTableName ?? tableName;
  }

  MigrationManager(this._dataStore) {
    _startPollingTimer();
  }

  void _startPollingTimer() {
    // Use global CrontabManager for energy-efficient safety-net polling.
    // This ensures migration progress even if event-based notifications are missed.
    CrontabManager.addCallback(ExecuteInterval.seconds30, _triggerFlushes);
  }

  void _triggerFlushes() {
    if (!_dataStore.isInitialized) return;
    // Trigger flush for the primary datastore
    if (!_dataStore.backgroundWriteScheduler.isEmpty) {
      _dataStore.parallelJournalManager.scheduleFlushIfNeeded();
    }
    // Trigger flush for all active space migration instances
    for (final space in _activeMigrationInstances.keys) {
      final instance = _activeMigrationInstances[space];
      if (instance != null && !instance.backgroundWriteScheduler.isEmpty) {
        instance.parallelJournalManager.scheduleFlushIfNeeded();
      }
    }
  }

  void dispose() {
    CrontabManager.removeCallback(ExecuteInterval.seconds30, _triggerFlushes);
  }

  bool get hasPendingTasks => _pendingTasks.isNotEmpty;

  /// Whether unfinished **schema** migration tasks exist (in memory or on disk).
  ///
  /// Does not include key migration; use [hasPendingKeyMigrationWork] for that.
  Future<bool> hasPendingSchemaMigrationWork() async {
    if (_pendingTasks.isNotEmpty) return true;
    return (await _findUnfinishedSchemaTaskIdsForTableUid(null)).isNotEmpty;
  }

  /// Whether key re-encryption migration is still in progress (reads persisted meta).
  Future<bool> hasPendingKeyMigrationWork() async {
    final info = await getKeyMigrationInfo();
    return info != null && info.isRunning;
  }

  /// Whether schema or key migration work is still pending (authoritative meta check).
  Future<bool> hasAnyPendingMigrationWork() async {
    if (await hasPendingSchemaMigrationWork()) return true;
    return hasPendingKeyMigrationWork();
  }

  /// Get all currently pending migration tasks.
  List<MigrationTask> get pendingTasks => List.unmodifiable(_pendingTasks);

  /// Unfinished = remaining spaces, **or** promote-to-PK still awaiting
  /// shadow finalize (`shadowTableUid` is only used there). Ordinary
  /// addIndex / rewrite tasks are unfinished iff spaces remain.
  bool _isUnfinishedSchemaTask(MigrationTask task) {
    return task.pendingMigrationSpaces.isNotEmpty ||
        task.shadowTableUid != null;
  }

  /// Unfinished schema tasks for [tableUid] from memory, then disk.
  ///
  /// Safe before [initialize] (engine upgrades). Does not mutate mappings.
  Future<List<MigrationTask>> unfinishedTasksForTable(TableUid tableUid) async {
    final out = <MigrationTask>[];
    final seen = <String>{};
    for (final task in _pendingTasks) {
      if (task.tableUid != tableUid) continue;
      if (!_isUnfinishedSchemaTask(task)) continue;
      out.add(task);
      seen.add(task.taskId);
    }

    final meta = await _getOrLoadMigrationMeta();
    if (meta.directoryMapping.idToDir.isEmpty) return out;

    for (final entry in meta.directoryMapping.idToDir.entries) {
      final taskId = entry.key;
      if (seen.contains(taskId)) continue;
      try {
        final taskPath =
            _dataStore.pathManager.getMigrationTaskPath(entry.value, taskId);
        if (!await _dataStore.storage.existsFile(taskPath)) continue;
        final bytes = await _dataStore.storage.readAsBytes(taskPath);
        if (bytes.isEmpty) continue;
        final task = MigrationTaskCodec.decodeFile(
          bytes,
          encryptionManager: _dataStore.encryptionManager,
        );
        if (task.tableUid != tableUid) continue;
        if (!_isUnfinishedSchemaTask(task)) continue;
        out.add(task);
        seen.add(taskId);
      } catch (_) {
        continue;
      }
    }
    return out;
  }

  /// Check if there is an unfinished migration task for the table that builds the specified index.
  bool hasPendingIndexBuild(TableUid tableUid, IndexUid indexUid) {
    for (final task in _pendingTasks) {
      if (task.tableUid != tableUid || task.pendingMigrationSpaces.isEmpty) {
        continue;
      }
      if (task.specificIndexUids == null) return true;
      final schema = task.targetSchemaSnapshot ?? task.oldSchemaSnapshot;
      for (final field in task.specificIndexUids!) {
        if (field == indexUid) return true;
        if (schema == null) continue;
        final a = _dataStore.tableMetaManager
            ?.resolveIndexUidFromField(schema, field);
        if (a != null && a == indexUid) return true;
      }
    }
    return false;
  }

  bool get hasActiveRuntimeMigrations => _runtimeMigrations.isNotEmpty;

  bool hasRuntimeMigrationForTable(TableContext table) {
    if (_runtimeMigrations.isEmpty) return false;
    return _findRuntimeMigrationDescriptor(table) != null;
  }

  String? getPersistedCheckpointKey(TableUid tableUid, String spaceName) {
    final task = _findTaskInMemoryByTableUid(tableUid);
    if (task == null) return null;
    return task.checkpointKeyForSpace(spaceName);
  }

  String? getPersistedCheckpointKeyForTask(String taskId, String spaceName) {
    for (final task in _pendingTasks) {
      if (task.taskId == taskId) {
        return task.checkpointKeyForSpace(spaceName);
      }
    }
    return null;
  }

  MigrationTask? _findTaskInMemoryByTableUid(TableUid tableUid) {
    try {
      return _pendingTasks.firstWhere((t) => t.tableUid == tableUid);
    } catch (_) {
      return null;
    }
  }

  /// Callback when a batch of background write entries are successfully persisted.
  Future<void> onBackgroundWritePersisted(
      Map<String, BgTaskProgress> progressMap) async {
    if (progressMap.isEmpty) return;

    final yieldController =
        YieldController('MigrationManager.onBackgroundWritePersisted');

    try {
      final currentSpace = _dataStore.currentSpaceName;

      // Update task checkpoints atomically per task
      for (final entry in progressMap.entries) {
        final y2 = yieldController.maybeYield();
        if (y2 != null) await y2;
        final taskId = entry.key;
        final progress = entry.value;

        if (taskId.startsWith('large_delete_')) {
          final tableUid = LargeOperationRunner.tableUidForOpId(taskId);
          if (tableUid != null) {
            final tableCtx = await _tableContextForUid(tableUid);
            if (tableCtx != null) {
              await _dataStore.tableDataManager.updateTableRecordCountDelta(
                tableCtx,
                deleteDelta: progress.count,
              );
              await _dataStore.cacheManager.invalidateCache(tableCtx);
            }
          }
          continue;
        }

        if (taskId.startsWith('large_update_')) {
          final tableUid = LargeOperationRunner.tableUidForOpId(taskId);
          if (tableUid != null) {
            final tableCtx = await _tableContextForUid(tableUid);
            if (tableCtx != null) {
              await _dataStore.cacheManager.invalidateCache(tableCtx);
            }
          }
          continue;
        }

        final keyMigrationTableUid =
            KeyMigrationRunner.tableUidFromTaskId(taskId);
        if (keyMigrationTableUid != null) {
          if (progress.checkpointKey != null) {
            final tableCtx =
                await _tableContextForUid(TableUid(keyMigrationTableUid));
            if (tableCtx != null) {
              final scope =
                  KeyMigrationRunner.scopeForTable(_dataStore, tableCtx);
              await KeyMigrationProgressStore.upsertRunning(
                _dataStore,
                table: tableCtx,
                spaceName: scope,
                checkpointKey: progress.checkpointKey,
              );
            }
          }
          continue;
        }

        final task = _findTaskInMemory(taskId);
        if (task == null) continue;

        MigrationTask updatedTask = task;
        if (progress.checkpointKey != null) {
          final checkpointBytes = base64Decode(progress.checkpointKey!);
          updatedTask = _updateTaskCheckpointForSpace(
            updatedTask,
            currentSpace,
            checkpointBytes,
          );
        }

        await _saveMigrationTask(updatedTask);
        _updatePendingTaskInMemory(updatedTask);
        _rebuildRuntimeMigrations(TableUid(updatedTask.tableUid));

        // Update telemetry
        _telemetry.recordRecordsProcessed(taskId, progress.count);

        if (_activeTaskProgressCallback != null) {
          final allSpaces =
              await _getMigrationScopesForSchema(updatedTask.oldSchemaSnapshot);
          final totalSpaces = allSpaces.isNotEmpty ? allSpaces.length : 1;
          final progressVal = _telemetry.getTaskProgress(
            taskId,
            totalSpaces,
            updatedTask.pendingMigrationSpaces.length,
          );
          _activeTaskProgressCallback!(progressVal);
        }
      }
    } catch (e) {
      Logger.error('Failed to notify background write completion', rawError: e);
    }
  }

  MigrationTask? _findTaskInMemory(String taskId) {
    try {
      return _pendingTasks.firstWhere((t) => t.taskId == taskId);
    } catch (_) {
      return null;
    }
  }

  /// Stop all active migrations managed by this manager.
  ///
  /// Cooperative: cancels space-level work via [stopMigrationForSpace], then
  /// awaits the active task future (cutover / backup / gaps with no space
  /// controller yet). Schema cutover is not interrupted mid-flight; the task
  /// exits at the next cooperative point so checkpoint resume remains valid.
  ///
  /// Waits at most [MigrationConfig.stopTimeout] (default 60s) so close /
  /// switchSpace cannot hang indefinitely when a task ignores cancel.
  ///
  /// Scheduler cleanup is left to the caller ([DataStoreImpl.close] uses
  /// [BackgroundWriteScheduler.clearAll]).
  Future<void> stopAllMigrations() async {
    final timeout = _dataStore.config.migrationConfig?.stopTimeout ??
        const Duration(seconds: 60);
    final deadline = DateTime.now().add(timeout);

    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      return left.isNegative ? Duration.zero : left;
    }

    final spaces = {
      ..._activeControllers.keys,
      ..._activeSpaceMigrationTasks.keys,
      ..._activeMigrationInstances.keys,
    }.toList();

    // Signal cancel on every space first so awaits below can observe it.
    for (final space in spaces) {
      _activeControllers[space]?.cancel();
    }

    for (final space in spaces) {
      final left = remaining();
      if (left == Duration.zero) {
        Logger.warn(
          'Migration stop budget exhausted before space [$space]; '
          'force-clearing remaining state',
        );
        break;
      }
      await stopMigrationForSpace(space, timeout: left);
    }

    // Covers phases with no space controller (pre-cutover wait, cutover,
    // backup, between-space gaps). close() already set isBaseInitialized=false.
    final taskFuture = _activeTaskFuture;
    if (taskFuture != null) {
      final left = remaining();
      try {
        if (left == Duration.zero) {
          Logger.warn(
            'Migration task stop budget exhausted; '
            'force-clearing in-memory migration state (checkpoints retained)',
          );
        } else {
          await taskFuture.timeout(left);
        }
      } on TimeoutException {
        Logger.warn(
          'Migration task stop timed out after ${timeout.inSeconds}s; '
          'force-clearing in-memory migration state (checkpoints retained)',
        );
      } catch (e) {
        // Cooperative stop is expected on close -- silent.
        if (e is! DbClosedException) {
          Logger.error('Failed to wait for migration task stop', rawError: e);
        }
      }
    }

    // Force-close any migration instances left after budget exhaustion.
    for (final entry in Map<String, DataStoreImpl>.from(
      _activeMigrationInstances,
    ).entries) {
      if (entry.value == _dataStore) continue;
      try {
        await entry.value.close().timeout(const Duration(seconds: 5));
      } catch (e) {
        Logger.warn(
          'Force-close migration instance for [${entry.key}] failed',
          rawError: e,
        );
      }
    }

    // Clear global migration caches to ensure fresh state on next open/switch.
    // Disk task files / checkpoints are retained for resume after re-init.
    _migrationMetaCache = null;
    _currentDirIndexCache = null;
    _pendingTasks.clear();
    _runtimeMigrations.clear();
    _isProcessingTasks = false;
    _activeExecutingTaskId = null;
    _activeTaskFuture = null;
    _activeControllers.clear();
    _activeSpaceMigrationTasks.clear();
    _activeMigrationInstances.clear();
  }

  /// Stop any active migration for a specific space (e.g. during space switch).
  Future<void> stopMigrationForSpace(
    String spaceName, {
    Duration? timeout,
  }) async {
    final effectiveTimeout = timeout ??
        _dataStore.config.migrationConfig?.stopTimeout ??
        const Duration(seconds: 60);

    final controller = _activeControllers[spaceName];
    if (controller != null) {
      controller.cancel();
      // Do not remove from _activeControllers yet, let the task finish
    }

    // Wait for the migration task future to complete
    final taskFuture = _activeSpaceMigrationTasks[spaceName];
    if (taskFuture != null) {
      try {
        await taskFuture.timeout(effectiveTimeout);
      } on TimeoutException {
        Logger.warn(
          'Space migration stop timed out for [$spaceName] after '
          '${effectiveTimeout.inSeconds}s',
        );
      } catch (e) {
        // Cooperative stop is expected -- silent.
        if (e is! DbClosedException) {
          Logger.error('Failed to wait for migration task stop', rawError: e);
        }
      }
    }

    // Ensure the migration instance is closed (this will flush remaining migration data)
    final instance = _activeMigrationInstances[spaceName];
    if (instance != null && instance != _dataStore) {
      try {
        await instance.close().timeout(effectiveTimeout);
      } on TimeoutException {
        Logger.warn(
          'Migration instance close timed out for space [$spaceName]',
        );
      } catch (e) {
        Logger.error('Failed to close migration instance', rawError: e);
      }
    }

    // Cleanup
    _activeControllers.remove(spaceName);
    _activeSpaceMigrationTasks.remove(spaceName);
    _activeMigrationInstances.remove(spaceName);
  }

  /// Abort and remove every pending/running schema migration task for [table]
  /// before a destructive [DataStoreImpl.clear].
  ///
  /// Also drops **all** buffered [BackgroundWriteScheduler] entries for the
  /// table (schema / key migration / large update / large delete) and stops
  /// producers that could re-enqueue, so a late flush cannot resurrect records.
  ///
  /// Returns `true` when key migration was paused for this table; the caller
  /// must call [resumeKeyMigrationAfterDestructive] **after** the physical
  /// clear completes (pause is global -- other tables stay stopped until then).
  Future<bool> reconcileOnClear(TableContext table) async {
    return _reconcileDestructiveTableLifecycle(table, reason: 'clear');
  }

  /// Abort and remove every pending/running schema migration task for [table]
  /// before a destructive [DataStoreImpl.dropTable].
  ///
  /// The subsequent [addMigrationTask] drop op (other spaces) is added separately.
  ///
  /// Returns `true` when key migration was paused; call
  /// [resumeKeyMigrationAfterDestructive] only after the physical drop
  /// completes (same contract as [reconcileOnClear]).
  Future<bool> reconcileOnDrop(TableContext table) async {
    return _reconcileDestructiveTableLifecycle(table, reason: 'dropTable');
  }

  /// Shared clear/drop lifecycle: cooperative abort -> stop background producers
  /// -> drop buffered writes of every type -> delete all in-memory/disk tasks.
  ///
  /// Abort must run **before** acquiring the table exclusive lock: the rewrite
  /// path may need that same lock to exit after CancellationToken fires.
  ///
  /// Key migration pause is **global** (the runner walks every table). When
  /// this returns `true`, callers must call [resumeKeyMigrationAfterDestructive]
  /// only after the physical clear/drop finishes -- otherwise remaining tables
  /// stay paused forever.
  Future<bool> _reconcileDestructiveTableLifecycle(
    TableContext table, {
    required String reason,
  }) async {
    final tableUid = table.tableUid;
    final currentSpace = _dataStore.currentSpaceName;

    // 1. Cooperative abort without holding the table lock (avoid deadlock).
    await _abortExecutingTaskForTableUid(tableUid, waitForExit: true);

    // 2. Stop producers that may keep enqueueing writes for this table.
    final pauseLargeOps = _tableHasRunningLargeOps(tableUid);
    // KeyMigrationRunner is process-global: pausing stops work for ALL tables.
    final keyMigrating = KeyMigrationRunner.isTableMigrating(table);
    if (pauseLargeOps) {
      await LargeOperationRunner.pauseAndAwait(currentSpace);
    }
    if (keyMigrating) {
      final paused = await _dataStore.keyManager.pauseKeyMigration();
      if (!paused) {
        throw DbException([
          GeneralStatus(
            type: ResultType.engError,
            message:
                'Cannot $reason while encodingKey migration is still running '
                '(pause timed out). Retry after migration yields.',
          ),
        ]);
      }
    }

    final lockMgr = _dataStore.lockManager;
    final tableLockResource = _tableLockResource(tableUid);
    final tableLockOpId = GlobalIdGenerator.generate('mig_lifecycle_');
    if (lockMgr != null) {
      final locked = await lockMgr.acquireExclusiveLock(
        tableLockResource,
        tableLockOpId,
      );
      if (!locked) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysTimeoutLockAcquisition,
            message:
                'Timed out waiting to reconcile migration tasks on $reason '
                'for table [${table.tableName}].',
          ),
        ]);
      }
    }
    try {
      // Drop every buffered background write type (not only schemaMigration).
      await _dataStore.backgroundWriteScheduler
          .clearEntriesForTableUid(tableUid);

      final matching = _pendingTasks
          .where((t) => t.tableUid == tableUid)
          .toList(growable: false);
      for (final task in matching) {
        await _removePendingTaskCompletely(
          task,
          reason: '$reason lifecycle reconciliation',
        );
      }

      _activeReadCursors.remove(tableUid);
      _rebuildRuntimeMigrations(tableUid);
      await syncHasMigrationTask();

      if (matching.isNotEmpty) {
        Logger.info(
          'Cancelled ${matching.length} migration task(s) on $reason '
          'for table [${table.tableName}] (tableUid=$tableUid)',
        );
      }
    } finally {
      lockMgr?.releaseExclusiveLock(tableLockResource, tableLockOpId);
    }
    return keyMigrating;
  }

  /// Resume global key migration after a destructive clear/drop.
  ///
  /// Must be paired with a `true` result from [reconcileOnClear] /
  /// [reconcileOnDrop]. Safe to call with `false` (no-op).
  void resumeKeyMigrationAfterDestructive(bool wasPaused) {
    if (!wasPaused) return;
    unawaited(_dataStore.keyManager
        .startDeferredKeyMigrationWork()
        .catchError((_) {}, test: (e) => e is DbClosedException));
  }

  /// Whether any running large-scale data operation targets [tableUid].
  bool _tableHasRunningLargeOps(TableUid tableUid) {
    return LargeOperationRunner.isTableOperationRunning(tableUid);
  }

  /// Invalidate buffered schema-migration writes for [table].
  ///
  /// Safe while data rewrite is serial: the newer task has not enqueued yet
  /// when older tasks are superseded during [addMigrationTask].
  Future<void> _purgeSchemaMigrationBackgroundWrites(TableContext table) async {
    await _dataStore.backgroundWriteScheduler.clearEntriesForTableUid(
      table.tableUid,
      BackgroundWriteType.schemaMigration,
    );
  }

  /// Request cancel on the active rewrite if it belongs to [tableUid].
  ///
  /// When [waitForExit] is true, awaits the active future. Callers that already
  /// hold the table exclusive lock must pass `false` to avoid deadlock.
  Future<void> _abortExecutingTaskForTableUid(
    TableUid tableUid, {
    bool waitForExit = true,
  }) async {
    final activeId = _activeExecutingTaskId;
    if (activeId == null) return;

    MigrationTask? activeTask;
    for (final task in _pendingTasks) {
      if (task.taskId == activeId) {
        activeTask = task;
        break;
      }
    }
    if (activeTask == null || activeTask.tableUid != tableUid) {
      return;
    }

    for (final controller in _activeControllers.values) {
      controller.cancel();
    }

    if (!waitForExit) return;

    final future = _activeTaskFuture;
    if (future == null) return;
    try {
      await future;
    } catch (e) {
      // Expected when CancellationToken trips DbClosedException control-flow.
      if (e is! DbClosedException) {
        Logger.warn(
          'Waiting for aborted migration task [$activeId] failed',
          rawError: e,
        );
      }
    }
  }

  /// Remove one pending task from memory, runtime maps, schema cache, and disk.
  Future<void> _removePendingTaskCompletely(
    MigrationTask task, {
    required String reason,
  }) async {
    // Drop promote dual-write overlay + orphan shadow before removing the task.
    // Sibling schema applied to the logical table is not rolled back.
    if (task.shadowTableUid != null || hasActivePromote(task.tableUid)) {
      await _cleanupPromoteShadowArtifacts(task);
    }
    _pendingTasks.removeWhere((t) => t.taskId == task.taskId);
    final oldVer = task.oldSchemaSnapshot?.schemaVersion;
    if (oldVer != null && oldVer.isNotEmpty) {
      final stillNeeded = _pendingTasks.any((t) =>
          t.targetSchemaSnapshot?.schemaVersion == oldVer ||
          t.oldSchemaSnapshot?.schemaVersion == oldVer);
      if (!stillNeeded) {
        _schemaByVersion.remove(oldVer);
      }
    }
    final targetVer = task.targetSchemaSnapshot?.schemaVersion;
    if (targetVer != null && targetVer.isNotEmpty) {
      // Keep target schema version if another pending task still references it.
      final stillNeeded = _pendingTasks.any((t) =>
          t.targetSchemaSnapshot?.schemaVersion == targetVer ||
          t.oldSchemaSnapshot?.schemaVersion == targetVer);
      if (!stillNeeded) {
        _schemaByVersion.remove(targetVer);
      }
    }
    await _clearIndexBuildingFlagsForRemovedTask(task);
    await _cleanupTask(task);
    _unregisterRuntimeMigrationForTask(task);
    Logger.info(
      'Cancelled migration task [${task.taskId}] on table [${task.tableName}] '
      'due to $reason',
    );
  }

  /// Clear promote runtime and delete shadow meta/directories across scopes.
  ///
  /// Does not reverse sibling cutover already applied to the logical table.
  Future<void> _cleanupPromoteShadowArtifacts(MigrationTask task) async {
    _clearPromoteRuntime(task.tableUid);
    final shadowUid = task.shadowTableUid;
    if (shadowUid == null) return;

    final schema = task.targetSchemaSnapshot ?? task.oldSchemaSnapshot;
    final scopes = await _getMigrationScopesForSchema(schema);
    for (final space in scopes) {
      final isGlobal = space == _globalMigrationScope;
      final reusePrimary = isGlobal || _dataStore.currentSpaceName == space;
      final instance = reusePrimary
          ? _dataStore
          : DataStoreImpl(
              dbPath: _dataStore.config.dbPath,
              dbName: _dataStore.config.dbName,
              config: _dataStore.config.copyWith(spaceName: space),
              modules: _dataStore.modules,
              isMigrationInstance: true,
            );
      try {
        if (!reusePrimary) {
          await instance.initialize();
        }
        try {
          await instance.writeBufferManager.clearTableByUid(shadowUid);
          await instance.backgroundWriteScheduler
              .clearEntriesForTableUid(shadowUid);
        } catch (e) {
          Logger.warn(
            'Failed clearing promote shadow buffers for ${shadowUid.value} '
            'space=$space task=${task.taskId}',
            rawError: e,
          );
        }
        try {
          final shadowCtx =
              await instance.tableMetaManager?.getTableContext(shadowUid);
          final shadowPath = shadowCtx != null
              ? instance.pathManager.getTablePathByContext(shadowCtx)
              : await instance.pathManager.getTablePathByUid(shadowUid);
          if (await instance.storage.existsDirectory(shadowPath)) {
            await instance.storage.deleteDirectory(shadowPath);
          }
        } catch (e) {
          Logger.warn(
            'Failed deleting promote shadow directory for ${shadowUid.value} '
            'space=$space task=${task.taskId}',
            rawError: e,
          );
        }
      } finally {
        if (!reusePrimary) {
          await instance.close();
        }
      }
    }

    try {
      await _dataStore.tableMetaManager?.deleteTableMeta(shadowUid);
    } catch (e) {
      Logger.warn(
        'Failed deleting promote shadow meta for ${shadowUid.value} '
        'task=${task.taskId}',
        rawError: e,
      );
    }
  }

  /// After task removal: clear isBuilding for indexes no longer owned by any
  /// pending schema rebuild (skip while key migration is rewriting the table).
  Future<void> _clearIndexBuildingFlagsForRemovedTask(
      MigrationTask task) async {
    final specific = task.specificIndexUids;
    if (specific == null || specific.isEmpty) return;
    final indexManager = _dataStore.indexManager;
    if (indexManager == null) return;
    final table = await _tableContextForUid(task.tableUid);
    if (table == null) return;
    if (KeyMigrationRunner.isTableMigrating(table)) {
      return;
    }
    final liveIndexes = <IndexSchema>[
      ...table.schema.getAllIndexes(),
      ...indexManager.getEngineManagedBtreeIndexes(table, table.schema),
    ];
    for (final indexUid in specific) {
      if (hasPendingIndexBuild(task.tableUid, indexUid)) continue;
      final idxSchema = _resolveSpecificIndexSchemaForTask(
        task,
        liveIndexes,
        indexUid,
      );
      // Prefer task-snapshot type: live schema may already have dropped the uid.
      if (idxSchema.type == IndexType.vector) {
        await _dataStore.vectorIndexManager?.endIndexBuild(table, indexUid);
      } else {
        await indexManager.endIndexBuild(table, indexUid);
      }
    }
  }

  /// Active-space authority: mark target indexes building only when the table
  /// already has persisted records. Empty tables get empty meta with isBuilding=false.
  Future<void> _applyIndexBuildingFlagsForActiveSpace(
    MigrationTask task, {
    int? recordCountOverride,
  }) async {
    if (task.specificIndexUids == null || task.specificIndexUids!.isEmpty) {
      return;
    }
    final indexManager = _dataStore.indexManager;
    if (indexManager == null) return;
    final currentSchema = task.targetSchemaSnapshot;
    if (currentSchema == null) return;

    final indexTableCtx = await _tableContextForUid(task.tableUid);
    if (indexTableCtx == null) return;

    final recordCount = recordCountOverride ??
        await _dataStore.tableDataManager.getTableRecordCount(indexTableCtx);
    final allIndexes = <IndexSchema>[
      ...currentSchema.getAllIndexes(),
      ...indexManager.getEngineManagedBtreeIndexes(
          indexTableCtx, currentSchema),
    ];

    for (final indexField in task.specificIndexUids!) {
      final idxSchema = _resolveSpecificIndexSchemaForTask(
        task,
        allIndexes,
        indexField,
      );
      if (idxSchema.indexUid.isEmpty) continue;
      if (recordCount > 0) {
        await indexManager.beginIndexBuild(indexTableCtx, idxSchema);
      } else if (idxSchema.type == IndexType.vector) {
        // Never write btree IndexMeta for vector indexes.
        await _dataStore.vectorIndexManager
            ?.resetEmptyIndexMeta(indexTableCtx, idxSchema);
      } else {
        await indexManager.deletePhysicalIndexArtifacts(
          indexTableCtx,
          idxSchema.indexUid,
        );
        await indexManager.updateIndexMeta(
          table: indexTableCtx,
          indexUid: idxSchema.indexUid,
          updatedMeta: IndexMeta.createEmpty(
            indexUid: idxSchema.indexUid,
            tableUid: indexTableCtx.tableUid,
            isUnique: idxSchema.unique,
            isBuilding: false,
          ),
        );
      }
    }
  }

  bool _taskHasTableWrite(MigrationTask task) {
    if (task.forceDataMigration) return true;
    final mode = task.writeMode;
    return mode == MigrationWriteMode.tableOnly ||
        mode == MigrationWriteMode.tableAndIndex;
  }

  /// Whether a buffered write should be normalized through runtime migration
  /// operations before flush.
  ///
  /// Rule:
  /// - no runtime descriptor => false
  /// - alias table name (e.g. pre-rename name) => true
  /// - cutover unknown / wal pointer missing => true (safe default)
  /// - record newer than cutover => false (already written in new logical shape)
  /// - otherwise => true
  bool shouldNormalizeBufferedWrite(
      TableContext table, WalPointer? walPointer) {
    final descriptor = _findRuntimeMigrationDescriptor(table);
    if (descriptor == null) {
      return false;
    }

    // Alias / pre-rename name on context -> normalize through migration ops.
    if (table.tableName.value != descriptor.canonicalTableName) {
      return true;
    }

    final cutover = descriptor.cutoverPointer;
    if (cutover == null || walPointer == null) {
      return true;
    }

    final walCycle = _dataStore.config.logPartitionCycle;
    return !walPointer.isNewerThan(cutover, walCycle);
  }

  List<FieldStructure>? getLegacyFieldStructureForWrite(TableContext table) {
    final descriptor = _findRuntimeMigrationDescriptor(table);
    if (descriptor == null) {
      return null;
    }
    return descriptor.oldFieldStruct;
  }

  TableSchema? getLegacySchemaForWrite(TableContext table) {
    final descriptor = _findRuntimeMigrationDescriptor(table);
    return descriptor?.oldSchema;
  }

  List<String> getRuntimeReadTableCandidates(TableContext table) {
    final descriptor = _findRuntimeMigrationDescriptor(table);
    if (descriptor == null) {
      return const <String>[];
    }
    final out = <String>[];
    for (final alias in descriptor.tableAliases) {
      if (alias == table.tableName) continue;
      out.add(alias);
    }
    return out;
  }

  _RuntimeMigrationDescriptor? _findRuntimeMigrationDescriptor(
      TableContext table) {
    return _runtimeMigrations[table.tableUid];
  }

  /// Normalize a recovered WAL entry (data and optional oldValues) to the
  /// latest active schema when the table has a runtime migration whose cutover
  /// covers [walPointer].
  ({Map<String, dynamic> data, Map<String, dynamic>? oldValues})
      normalizeRecoveredWalRecordIfNeeded(
    TableContext table,
    Map<String, dynamic> data, {
    Map<String, dynamic>? oldValues,
    WalPointer? walPointer,
    String schemaVersion = '',
  }) {
    if (!hasRuntimeMigrationForTable(table) ||
        !shouldNormalizeBufferedWrite(table, walPointer)) {
      return (data: data, oldValues: oldValues);
    }
    final normalizedData = normalizeRecordToLatestSync(
      table,
      data,
      fromVersion: schemaVersion,
      walPointer: walPointer,
    );
    final normalizedOldValues = (oldValues != null && oldValues.isNotEmpty)
        ? normalizeRecordToLatestSync(
            table,
            oldValues,
            fromVersion: schemaVersion,
            walPointer: walPointer,
          )
        : oldValues;
    return (data: normalizedData, oldValues: normalizedOldValues);
  }

  static bool _isTaskEligibleForWal(
    MigrationTask task,
    WalPointer? walPointer,
    int walCycle,
  ) {
    if (walPointer == null) return true;
    final cutover = task.schemaCutoverWalPointer;
    return cutover == null || !walPointer.isNewerThan(cutover, walCycle);
  }

  /// Symmetrically normalizes a record from a historical version up to the latest active schema version.
  Map<String, dynamic> normalizeRecordToLatestSync(
    TableContext table,
    Map<String, dynamic> record, {
    required String fromVersion,
    WalPointer? walPointer,
  }) {
    final descriptor = _findRuntimeMigrationDescriptor(table);
    final List<MigrationTask> tableTasks;
    if (descriptor != null) {
      tableTasks = descriptor.orderedTasks;
    } else {
      tableTasks = _pendingTasks.where((t) {
        final currentName = t.currentTableName ??
            _resolveCurrentTableNameFromName(t.tableName, t.operations);
        return t.tableUid == table.tableUid ||
            t.tableName == table.tableName ||
            currentName == table.tableName;
      }).toList()
        ..sort((a, b) => a.createTime.compareTo(b.createTime));
    }
    if (tableTasks.isEmpty) {
      return record;
    }

    // Fast path: record already tagged with the latest target schema version
    // requires zero migration work when no task above it applies.
    if (fromVersion.isNotEmpty &&
        fromVersion == tableTasks.last.targetSchemaSnapshot?.schemaVersion) {
      return record;
    }

    // Copy-on-write: return the original reference when no migration ops apply.
    // Critical for getBufferedRecordForRead identical() short-circuit.
    var currentRecord = record;
    var owned = false;
    final walCycle =
        walPointer != null ? _dataStore.config.logPartitionCycle : 0;

    if (fromVersion.isEmpty) {
      bool shouldApply = false;
      for (final task in tableTasks) {
        if (!_isTaskEligibleForWal(task, walPointer, walCycle)) {
          continue;
        }
        if (!shouldApply) {
          for (final op in task.operations) {
            final renamePair = _extractFieldRenamePair(op);
            if (renamePair != null &&
                record.containsKey(renamePair.oldName) &&
                !record.containsKey(renamePair.newName)) {
              shouldApply = true;
              break;
            }
            if (op.type == MigrationType.addField) {
              final newName = op.field?.name ?? op.fieldName;
              if (newName != null && !record.containsKey(newName)) {
                shouldApply = true;
                break;
              }
            }
          }
        }
        if (shouldApply) {
          // applyMigrationOperationsSync mutates in place.
          if (!owned) {
            currentRecord = Map<String, dynamic>.from(currentRecord);
            owned = true;
          }
          currentRecord = applyMigrationOperationsSync(
            currentRecord,
            task.operations,
            task.oldSchemaSnapshot,
          );
        }
      }
      return currentRecord;
    }

    bool startUpgrading = false;

    for (final task in tableTasks) {
      final taskOldVersion = task.oldSchemaSnapshot?.schemaVersion;
      final taskTargetVersion = task.targetSchemaSnapshot?.schemaVersion;

      if (taskOldVersion == fromVersion) {
        startUpgrading = true;
      }

      if (startUpgrading && _isTaskEligibleForWal(task, walPointer, walCycle)) {
        if (!owned) {
          currentRecord = Map<String, dynamic>.from(currentRecord);
          owned = true;
        }
        currentRecord = applyMigrationOperationsSync(
          currentRecord,
          task.operations,
          task.oldSchemaSnapshot,
        );
      }

      if (taskTargetVersion == fromVersion) {
        startUpgrading = true;
      }
    }

    return currentRecord;
  }

  /// Resolve historical field storage layout by on-disk fieldCount (slot total).
  ///
  /// Matches pending migration task snapshots first (old then target), so
  /// deleted-slot layouts and compacted targets remain selectable by totalSlots.
  /// Falls back to current meta layout when it matches [slotCount].
  Future<ResolvedFieldLayoutBySlotCount?> resolveFieldLayoutBySlotCount(
    TableContext table,
    int slotCount,
  ) async {
    final tableTasks = _pendingTasks.where((t) {
      final currentName = t.currentTableName ??
          _resolveCurrentTableNameFromName(t.tableName, t.operations);
      return t.tableUid == table.tableUid ||
          t.tableName == table.tableName ||
          currentName == table.tableName;
    }).toList(growable: false)
      ..sort((a, b) {
        final c = b.createTime.compareTo(a.createTime);
        if (c != 0) return c;
        return b.taskId.compareTo(a.taskId);
      });

    for (final t in tableTasks) {
      final oldLayout = t.oldFieldLayoutSnapshot;
      if (oldLayout != null && oldLayout.totalSlots == slotCount) {
        return ResolvedFieldLayoutBySlotCount(
          layout: oldLayout,
          schema: t.oldSchemaSnapshot,
        );
      }
      final targetLayout = t.targetFieldLayoutSnapshot;
      if (targetLayout != null && targetLayout.totalSlots == slotCount) {
        return ResolvedFieldLayoutBySlotCount(
          layout: targetLayout,
          schema: t.targetSchemaSnapshot,
        );
      }
    }

    final schemaMgr = _dataStore.tableMetaManager;
    if (schemaMgr == null) return null;
    final current = await schemaMgr.getTableFieldLayout(table.tableUid);
    if (current.totalSlots == slotCount) {
      return ResolvedFieldLayoutBySlotCount(
        layout: current,
        schema: await schemaMgr.getTableSchema(table.tableUid),
      );
    }
    return null;
  }

  /// Execute migration from old version to new version
  Future<void> migrate({
    required List<TableSchema> userSchemas,
    required List<TableSchema> systemSchemas,
    int batchSize = 1000,
    bool waitForCompletion = false,
    void Function(double progress)? onProgress,
  }) async {
    try {
      final targetSchemas = <TableSchema>[];

      // System schemas: trusted engine definitions -- do not strip engine fields.
      for (final schema in systemSchemas) {
        final reservedSystemTableNames = SystemTable.systemTableNames;
        final systemSchema = schema.copyWith(isSystemTable: true);
        systemSchema.validateTableSchema(
          reservedTableNames: reservedSystemTableNames,
          allowReservedTableNames: true,
          allowInternalTableNamePrefix: true,
          allowOtherInternalFields: true,
        );
        targetSchemas.add(systemSchema);
      }

      // User schemas: strip any injected engine fields at the migrate boundary.
      for (final schema in userSchemas) {
        final reservedSystemTableNames = SystemTable.systemTableNames;
        final userSchema = schema.cleanInternalFields();
        userSchema.validateTableSchema(
          reservedTableNames: reservedSystemTableNames,
          allowReservedTableNames: false,
          allowInternalTableNamePrefix: false,
          allowOtherInternalFields: false,
        );
        targetSchemas.add(userSchema);
      }

      Logger.info(
        'Start database migration: involving ${targetSchemas.length} tables',
      );

      // Performance optimization: Skip migration if no schemas
      if (targetSchemas.isEmpty) {
        return;
      }

      // Get all existing tables
      final existingTables = await _dataStore.getTableNames();

      final allTasks = <MigrationTask>[];

      // Record migration start time
      final startTime = DateTime.now();

      // 1. First detect table renaming to avoid subsequent processing misidentifying renamed tables as new + deleted
      final detectRenameResult =
          await _detectRenamedTables(existingTables, targetSchemas);
      final renamedTables = detectRenameResult.renamedTables;
      final tablesToCreate = detectRenameResult.tablesToCreate;
      final rawTablesToDrop = detectRenameResult.tablesToDrop;

      final tablesToDrop = userSchemas.isNotEmpty
          ? rawTablesToDrop
          : rawTablesToDrop.where(SystemTable.isSystemTable).toList();

      final renamedTableTargets = <String, String>{};
      for (final entry in renamedTables.entries) {
        renamedTableTargets[entry.key] = entry.value.name;
      }

      // Perform global database schema consistency validation before executing migration
      await _validateGlobalSchemaConsistency(
        targetSchemas: targetSchemas,
        renamedTableTargets: renamedTableTargets,
        existingTables: existingTables,
      );

      final existingTableSet = existingTables.toSet();
      final tablesToDropSet = tablesToDrop.toSet();
      final tablesToCreateSet = tablesToCreate.toSet();
      final renamedNewNames = <String>{
        for (final s in renamedTables.values) s.name,
      };
      final targetSchemaByName = <String, TableSchema>{
        for (final s in targetSchemas) s.name: s,
      };
      final renamedOldByNewName = <String, String>{
        for (final e in renamedTables.entries) e.value.name: e.key,
      };
      // Populated lazily during the single migration pass (or on-demand only when
      // a child table appears before a parent whose referenced field/PK renamed).
      final resolvedRefFieldsByTable = <String, Map<String, String>>{};

      void cacheTableFieldRenames(
        TableSchema oldSchema,
        TableSchema newSchema,
        List<MigrationOperation> ops,
      ) {
        if (ops.isEmpty) return;
        final hints = _buildFieldRenameHints(ops);
        if (hints.isEmpty) return;
        resolvedRefFieldsByTable[newSchema.name] = hints;
        if (oldSchema.name != newSchema.name) {
          resolvedRefFieldsByTable[oldSchema.name] = hints;
        }
      }

      Future<void> resolveReferencedTableFieldRenamesOnDemand(
        String refTableName,
      ) async {
        if (resolvedRefFieldsByTable.containsKey(refTableName)) return;
        final metaMgr = _dataStore.tableMetaManager;
        final newParentSchema = targetSchemaByName[refTableName];
        if (metaMgr == null || newParentSchema == null) {
          resolvedRefFieldsByTable[refTableName] = const <String, String>{};
          return;
        }

        final oldParentName = renamedOldByNewName[refTableName] ?? refTableName;
        TableSchema? oldParentSchema;
        if (oldParentName != refTableName) {
          oldParentSchema =
              await metaMgr.getTableSchemaByName(TableName(oldParentName));
        } else if (existingTableSet.contains(refTableName) &&
            !tablesToDropSet.contains(refTableName)) {
          final uid = newParentSchema.tableUid.isNotEmpty
              ? TableUid(newParentSchema.tableUid)
              : await metaMgr.getUidByName(TableName(refTableName));
          if (uid != null) {
            oldParentSchema = await metaMgr.getTableSchema(uid);
          }
        }
        if (oldParentSchema == null) {
          resolvedRefFieldsByTable[refTableName] = const <String, String>{};
          return;
        }

        final hints = <String, String>{};
        if (oldParentSchema.primaryKey != newParentSchema.primaryKey &&
            detectPromoteFieldToPrimaryKey(oldParentSchema, newParentSchema) ==
                null) {
          hints[oldParentSchema.primaryKey] = newParentSchema.primaryKey;
        }
        final oldNames = oldParentSchema.fields.map((f) => f.name).toSet();
        final newNames = newParentSchema.fields.map((f) => f.name).toSet();
        final tmpOps = <MigrationOperation>[
          for (final oldField in oldParentSchema.fields)
            if (!newNames.contains(oldField.name))
              MigrationOperation(
                type: MigrationType.removeField,
                fieldName: oldField.name,
              ),
          for (final newField in newParentSchema.fields)
            if (!oldNames.contains(newField.name))
              MigrationOperation(
                type: MigrationType.addField,
                field: newField,
              ),
        ];
        if (tmpOps.isNotEmpty) {
          await _detectRenamedFields(oldParentSchema, newParentSchema, tmpOps);
          for (final op in tmpOps) {
            final pair = _extractFieldRenamePair(op);
            if (pair != null) {
              hints[pair.oldName] = pair.newName;
            }
          }
        }
        cacheTableFieldRenames(oldParentSchema, newParentSchema, [
          for (final e in hints.entries)
            MigrationOperation(
              type: MigrationType.renameField,
              fieldName: e.key,
              newName: e.value,
            ),
        ]);
      }

      // Handle renamed tables
      for (final entry in renamedTables.entries) {
        final oldTableName = entry.key;
        final newSchema = entry.value;

        try {
          // Get old table schema
          final oldSchema = await _dataStore.tableMetaManager
              ?.getTableSchemaByName(TableName(oldTableName));
          if (oldSchema == null) {
            continue;
          }

          // Compare possible structure changes
          final schemaOperations = await _compareSchemasAndGenerateOperations(
            oldSchema,
            newSchema,
            renamedTableTargets: renamedTableTargets,
            renamedRefFieldsByTable: resolvedRefFieldsByTable,
            onResolveRefFieldRenames:
                resolveReferencedTableFieldRenamesOnDemand,
          );
          cacheTableFieldRenames(oldSchema, newSchema, schemaOperations);

          // Generate final operations list
          final operations = <MigrationOperation>[];
          // 1. First add structural changes (performed on the old table name)
          operations.addAll(schemaOperations);
          // 2. Finally add the table rename operation
          operations.add(MigrationOperation(
            type: MigrationType.renameTable,
            newTableName: newSchema.name,
          ));

          if (!SystemTable.isSystemTable(oldTableName)) {
            Logger.info(
              'Table [$oldTableName -> ${newSchema.name}] generated ${operations.length} migration operations',
            );
          }

          // Create migration task but do not process immediately
          final task = await addMigrationTask(
            TableUid(oldSchema.tableUid),
            operations,
            startProcessing: false,
            isAutoGenerated: true,
            targetSchemaSnapshot: newSchema,
          );
          if (task != null) {
            allTasks.add(task);
          }
        } catch (e) {
          Logger.error(
              'Failed to handle table renaming [$oldTableName -> ${newSchema.name}]',
              rawError: e);
          rethrow;
        }
      }

      // 2. Handle remaining tables
      int tablesUpdated = 0;
      int tablesCreated = 0;
      final migrateYield = YieldController('MigrationManager.migrate');

      for (var schema in targetSchemas) {
        final y = migrateYield.maybeYield();
        if (y != null) await y;
        try {
          // Skip already processed renamed tables
          if (renamedNewNames.contains(schema.name)) {
            continue;
          }

          if (existingTableSet.contains(schema.name) &&
              !tablesToDropSet.contains(schema.name)) {
            // Migrate existing table
            final task = await _migrateExistingTable(
              schema,
              batchSize: batchSize,
              renamedTableTargets: renamedTableTargets,
              renamedRefFieldsByTable: resolvedRefFieldsByTable,
              onResolveRefFieldRenames:
                  resolveReferencedTableFieldRenamesOnDemand,
            );
            if (task != null) {
              allTasks.add(task);
              tablesUpdated++;
            }
          } else if (tablesToCreateSet.contains(schema.name)) {
            // Create new table (isSystemTable already set at migrate entry)
            await _dataStore.createTable(
              schema,
              isSystemTable: schema.isSystemTable,
            );
            tablesCreated++;

            if (!schema.isSystemTable) {
              Logger.info(
                'Create new table: ${schema.name}',
              );
            }
          }
        } catch (e) {
          Logger.error('Failed to handle table [${schema.name}]', rawError: e);
          rethrow;
        }
      }

      // 3. Handle tables to be deleted
      int tablesDropped = 0;
      for (final tableName in tablesToDrop) {
        try {
          // Skip old names of already processed renamed tables
          if (renamedTables.containsKey(tableName)) {
            continue;
          }

          // Create delete task for tables to be deleted
          final operations = <MigrationOperation>[
            const MigrationOperation(
              type: MigrationType.dropTable,
            ),
          ];

          final tableUid = await _dataStore.tableMetaManager
                  ?.getUidByName(TableName(tableName)) ??
              TableUid(tableName);
          final task = await addMigrationTask(tableUid, operations,
              startProcessing: false, isAutoGenerated: true);
          if (task != null) {
            allTasks.add(task);
            tablesDropped++;
          }

          if (!SystemTable.isSystemTable(tableName)) {
            Logger.info(
              'Handle table deletion: $tableName',
            );
          }
        } catch (e) {
          Logger.error('Failed to handle table deletion [$tableName]',
              rawError: e);
          rethrow;
        }
      }

      // Start migration task processing
      if (allTasks.isNotEmpty) {
        if (waitForCompletion) {
          Logger.info(
            'Database migration generated ${allTasks.length} migration tasks, starting execution...',
          );
          final migrateResult = await processMigrationTasks();

          if (!migrateResult.success) {
            Logger.error(
              'Some migration tasks failed, please check the log for details',
            );
            if (migrateResult.errors.isNotEmpty) {
              final firstError = migrateResult.errors.first;
              if (firstError is DbException) {
                throw firstError;
              } else {
                throw DbException([
                  GeneralStatus(
                    type: ResultType.engError,
                    message: 'Migration task failed: $firstError',
                  ),
                ]);
              }
            }
            throw DbException([
              GeneralStatus(
                type: ResultType.engError,
                message: 'Some migration tasks failed',
              ),
            ]);
          } else {
            Logger.info(
              'All migration tasks have been successfully completed',
            );
          }
        } else {
          Logger.info(
            'Schema migration generated ${allTasks.length} migration tasks'
            '${_dataStore.isInitialized ? ', running asynchronously in background' : ', scheduled to run after database open'}.',
          );
          // During startup, DataStoreImpl.schedulePendingMigrationWork runs
          // after isInitialized=true. After open, start immediately.
          if (_dataStore.isInitialized) {
            schedulePendingMigrationWork();
          }
        }
      }

      // Calculate and record total duration
      final endTime = DateTime.now();
      final duration = endTime.difference(startTime);

      Logger.info(
        'Schema migration applied: Renamed tables [${renamedTables.length}], Updated tables [$tablesUpdated], New tables [$tablesCreated], Deleted tables [$tablesDropped], Pending data tasks [${allTasks.length}], Duration [${duration.inMilliseconds}ms]',
      );
    } catch (e) {
      Logger.error('Database migration failed', rawError: e);
      rethrow;
    }
  }

  /// Perform global database schema consistency validation before executing migration
  Future<void> _validateGlobalSchemaConsistency({
    required List<TableSchema> targetSchemas,
    required Map<String, String> renamedTableTargets,
    required List<String> existingTables,
  }) async {
    // 1. Check duplicate table names in target schemas
    final seenTableNames = <String>{};
    for (final schema in targetSchemas) {
      if (seenTableNames.contains(schema.name)) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devSchemaTableExists,
            message:
                'Duplicate table name "${schema.name}" found in target schema list.',
            tableName: schema.name,
          ),
        ]);
      }
      seenTableNames.add(schema.name);
    }

    final targetSchemaMap = {for (final s in targetSchemas) s.name: s};

    // 2. Validate cross-table foreign key constraints and other inconsistencies
    for (final schema in targetSchemas) {
      // Validate duplicate foreign key names within the same table
      final seenFkNames = <String>{};
      for (final fk in schema.foreignKeys) {
        final fkName = fk.actualName;
        if (seenFkNames.contains(fkName)) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaForeignKey,
              message:
                  'Duplicate foreign key name "$fkName" in table "${schema.name}".',
              tableName: schema.name,
              field: fk.fields.join(','),
              wrongValue: fkName,
            )
          ]);
        }
        seenFkNames.add(fkName);

        if (!fk.enabled) continue;

        final refTableName = fk.referencedTable;

        // Check if referenced table exists in target schemas
        if (!targetSchemaMap.containsKey(refTableName)) {
          // Check if it was renamed but not updated in foreign key config
          if (renamedTableTargets.containsKey(refTableName)) {
            final newName = renamedTableTargets[refTableName];
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devTableNotFound,
                message:
                    'Foreign key "${fk.actualName}" in table "${schema.name}" references table "$refTableName", '
                    'which has been renamed to "$newName". Please update the foreign key definition in the schema code to reference the new table name.',
                tableName: schema.name,
                field: fk.fields.join(','),
                wrongValue: {
                  'referencedTable': refTableName,
                  'renamedTo': newName,
                },
              )
            ]);
          } else {
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devTableNotFound,
                message:
                    'Foreign key "${fk.actualName}" in table "${schema.name}" references non-existent table "$refTableName".',
                tableName: schema.name,
                field: fk.fields.join(','),
                wrongValue: refTableName,
              )
            ]);
          }
        }

        // Validate foreign key with referenced table
        final referencedSchema = targetSchemaMap[refTableName]!;
        if (!schema.validateForeignKeyWithReferencedTable(
            fk, referencedSchema)) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaForeignKey,
              message:
                  'Invalid foreign key "${fk.actualName}" in table "${schema.name}": '
                  'referenced fields in table "$refTableName" are not compatible or do not exist.',
              tableName: schema.name,
              field: fk.fields.join(','),
              wrongValue: {
                'referencedFields': fk.referencedFields.join(','),
                'referencedTable': refTableName,
              },
            )
          ]);
        }

        // Validate space consistency: Space tables cannot reference Global tables and vice versa
        if (schema.isGlobal != referencedSchema.isGlobal) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaSpaceMismatch,
              message:
                  'Space mismatch in foreign key "${fk.actualName}" of table "${schema.name}": '
                  '${schema.name} is ${schema.isGlobal ? "global" : "space-specific"} but '
                  'referenced table $refTableName is ${referencedSchema.isGlobal ? "global" : "space-specific"}. '
                  'Foreign key relationships across global and space boundaries are not allowed.',
              tableName: schema.name,
              field: fk.fields.join(','),
              wrongValue: {
                'tableIsGlobal': schema.isGlobal,
                'referencedTable': refTableName,
                'referencedTableIsGlobal': referencedSchema.isGlobal,
              },
            )
          ]);
        }
      }
    }
  }

  /// Detect renamed tables
  Future<RenamedTableResult> _detectRenamedTables(
      List<String> existingTables, List<TableSchema> newSchemas) async {
    try {
      // Result set
      final renamedTables = <String, TableSchema>{};
      final remainingExistingTables = List<String>.from(existingTables);
      final remainingNewTables = List<TableSchema>.from(newSchemas);

      // 0. First filter out tables with the same name, these do not need renaming matching
      final existingTableNames = Set<String>.from(remainingExistingTables);
      final newTableNames = remainingNewTables.map((s) => s.name).toSet();

      // Find tables with the same name and remove them from the matching list
      final commonTableNames = existingTableNames.intersection(newTableNames);
      if (commonTableNames.isNotEmpty) {
        // Remove tables with the same name from the matching list
        remainingExistingTables
            .removeWhere((name) => commonTableNames.contains(name));
        remainingNewTables
            .removeWhere((schema) => commonTableNames.contains(schema.name));
      }

      // Performance optimization: If after removing tables with the same name, all tables match (i.e., old and new tables are completely consistent), return the result directly
      if (remainingExistingTables.isEmpty && remainingNewTables.isEmpty) {
        return const RenamedTableResult(
          renamedTables: {},
          tablesToCreate: [],
          tablesToDrop: [],
        );
      }

      // 1. First match directly by tableId
      await _detectRenamedTablesByTableId(
          remainingExistingTables, remainingNewTables, renamedTables);

      // 2. Then match by similarity
      if (remainingExistingTables.isNotEmpty && remainingNewTables.isNotEmpty) {
        await _detectRenamedTablesBySimilarity(
            remainingExistingTables, remainingNewTables, renamedTables);
      }

      // 3. Determine tables to be created and to be deleted
      final tablesToCreate = <String>[];
      for (final schema in remainingNewTables) {
        tablesToCreate.add(schema.name);
      }

      final tablesToDrop = List<String>.from(remainingExistingTables);

      // Output detailed results
      if (renamedTables.isNotEmpty) {
        final userRenamedTables = renamedTables.entries
            .where((e) => !SystemTable.isSystemTable(e.key));
        if (userRenamedTables.isNotEmpty) {
          final renameInfo = userRenamedTables
              .map((e) => '${e.key} -> ${e.value.name}')
              .join(', ');
          Logger.info(
            'Final result of table renaming detection: $renameInfo',
          );
        }
      }

      if (tablesToCreate.isNotEmpty) {
        final userTablesToCreate = tablesToCreate
            .where((name) => !SystemTable.isSystemTable(name))
            .toList();
        if (userTablesToCreate.isNotEmpty) {
          Logger.info(
            'Tables to be created: ${userTablesToCreate.join(', ')}',
          );
        }
      }

      if (tablesToDrop.isNotEmpty) {
        final userTablesToDrop = tablesToDrop
            .where((name) => !SystemTable.isSystemTable(name))
            .toList();
        if (userTablesToDrop.isNotEmpty) {
          Logger.info(
            'Tables to be deleted: ${userTablesToDrop.join(', ')}',
          );
        }
      }

      return RenamedTableResult(
        renamedTables: renamedTables,
        tablesToCreate: tablesToCreate,
        tablesToDrop: tablesToDrop,
      );
    } catch (e) {
      Logger.error('Error occurred during table renaming detection',
          rawError: e);

      // Return empty result in case of error to avoid misjudgment
      return const RenamedTableResult(
        renamedTables: {},
        tablesToCreate: [],
        tablesToDrop: [],
      );
    }
  }

  /// Detect renamed tables by tableId
  Future<void> _detectRenamedTablesByTableId(
      List<String> existingTables,
      List<TableSchema> newSchemas,
      Map<String, TableSchema> renamedTables) async {
    final matchedExistingTables = <String>{};
    final matchedNewSchemas = <TableSchema>{};

    for (final newSchema in newSchemas) {
      // Only process tables with tableId set
      if (newSchema.tableId == null) continue;

      for (final existingTableName in existingTables) {
        // Skip tables with the same name, these don't need to be identified as renamed
        if (existingTableName == newSchema.name) continue;

        final existingSchema = await _dataStore.tableMetaManager
            ?.getTableSchemaByName(TableName(existingTableName));
        if (existingSchema == null) continue;

        // Check if tableId matches
        if (existingSchema.tableId != null &&
            existingSchema.tableId == newSchema.tableId &&
            existingTableName != newSchema.name) {
          // Record renamed table
          renamedTables[existingTableName] = newSchema;
          matchedExistingTables.add(existingTableName);
          matchedNewSchemas.add(newSchema);

          break;
        }
      }
    }

    // Remove matched tables
    existingTables
        .removeWhere((table) => matchedExistingTables.contains(table));
    newSchemas.removeWhere((schema) => matchedNewSchemas.contains(schema));
  }

  /// Detect renamed tables by similarity
  Future<void> _detectRenamedTablesBySimilarity(
      List<String> existingTables,
      List<TableSchema> newSchemas,
      Map<String, TableSchema> renamedTables) async {
    try {
      // Similarity threshold, above which tables are considered the same
      const similarityThreshold = 0.75;

      // prepare parallel calculation requests
      final similarityRequests = <TableSimilarityRequest>[];
      final existingSchemasMap = <String, TableSchema>{};

      // get all old table schemas
      for (final existingTableName in existingTables) {
        final existingSchema = await _dataStore.tableMetaManager
            ?.getTableSchemaByName(TableName(existingTableName));
        if (existingSchema == null) continue;
        existingSchemasMap[existingTableName] = existingSchema;
      }

      // build all similarity requests
      for (final existingTableName in existingSchemasMap.keys) {
        final existingSchema = existingSchemasMap[existingTableName]!;

        for (final newSchema in newSchemas) {
          // skip tables with the same name, these should not be identified as renamed tables
          if (existingTableName == newSchema.name) {
            continue;
          }

          similarityRequests.add(TableSimilarityRequest(
            oldSchema: existingSchema,
            newSchema: newSchema,
            oldTableIndex: existingTables.indexOf(existingTableName),
            newTableIndex: newSchemas.indexOf(newSchema),
            oldTablesCount: existingTables.length,
            newTablesCount: newSchemas.length,
          ));
        }
      }

      // if no requests to process, return
      if (similarityRequests.isEmpty) {
        return;
      }

      // max concurrent
      final maxConcurrent = _dataStore.config.maxConcurrency;

      // batch processing requests
      final int batchSize = (similarityRequests.length / maxConcurrent).ceil();
      final batches = <List<TableSimilarityRequest>>[];

      for (int i = 0; i < similarityRequests.length; i += batchSize) {
        final end = min(i + batchSize, similarityRequests.length);
        batches.add(similarityRequests.sublist(i, end));
      }

      // parallel processing all batches
      final batchResults =
          await Future.wait(batches.map((batch) => ComputeManager.run(
                ComputeTask(
                  function: calculateBatchTableSimilarity,
                  message: BatchTableSimilarityRequest(requests: batch),
                ),
                useIsolate: similarityRequests.length > 20,
              )));

      // merge all results
      final allResults = <TableSimilarityResult>[];
      for (final batchResult in batchResults) {
        allResults.addAll(batchResult.results);
      }

      // sort results by similarity
      allResults.sort((a, b) => b.similarity.compareTo(a.similarity));

      // greedy matching algorithm
      final processedOldTables = <String>{};
      final processedNewSchemas = <TableSchema>{};

      for (final result in allResults) {
        // if table is already processed, skip
        if (processedOldTables.contains(result.oldTableName) ||
            processedNewSchemas.contains(result.newSchema)) {
          continue;
        }

        // if best match is above threshold, consider as renamed table
        if (result.similarity >= similarityThreshold) {
          // additional check: even with high similarity, tables with the same name should not be considered renamed
          if (result.oldTableName == result.newSchema.name) {
            continue;
          }

          // add to renamed results
          renamedTables[result.oldTableName] = result.newSchema;

          // record processed tables
          processedOldTables.add(result.oldTableName);
          processedNewSchemas.add(result.newSchema);

          // remove from remaining lists
          existingTables.remove(result.oldTableName);
          newSchemas.remove(result.newSchema);
        } else {
          // if similarity is not high enough, break
          break;
        }
      }
    } catch (e) {
      Logger.error('Error during parallel table similarity detection',
          rawError: e);
    }
  }

  /// Migrate existing table schema
  Future<MigrationTask?> _migrateExistingTable(
    TableSchema newSchema, {
    required int batchSize,
    Map<String, String> renamedTableTargets = const {},
    Map<String, Map<String, String>>? renamedRefFieldsByTable,
    Future<void> Function(String refTableName)? onResolveRefFieldRenames,
  }) async {
    final tableName = newSchema.name;
    final tableUid = newSchema.tableUid.isNotEmpty
        ? TableUid(newSchema.tableUid)
        : (await _dataStore.tableMetaManager
                ?.getUidByName(TableName(tableName)) ??
            TableUid(tableName));
    final oldSchema =
        await _dataStore.tableMetaManager?.getTableSchema(tableUid);
    if (oldSchema == null) {
      return null;
    }

    // Compare schemas and generate operations
    final operations = await _compareSchemasAndGenerateOperations(
      oldSchema,
      newSchema,
      renamedTableTargets: renamedTableTargets,
      renamedRefFieldsByTable: renamedRefFieldsByTable ?? const {},
      onResolveRefFieldRenames: onResolveRefFieldRenames,
    );
    if (renamedRefFieldsByTable != null && operations.isNotEmpty) {
      final hints = _buildFieldRenameHints(operations);
      if (hints.isNotEmpty) {
        renamedRefFieldsByTable[newSchema.name] = hints;
      }
    }

    if (operations.isEmpty) {
      return null;
    } else {
      if (!SystemTable.isSystemTable(tableName)) {
        Logger.info(
          'Found ${operations.length} changes for table $tableName',
        );
      }
    }

    // Additional schema diff tasks coalesce in addMigrationTask when data migration
    // has not started yet.
    final existingTaskIds =
        await _findUnfinishedSchemaTaskIdsForTableUid(tableUid);
    if (existingTaskIds.isNotEmpty) {
      Logger.info(
        'Table [$tableName] has ${existingTaskIds.length} unfinished schema migration task(s); '
        'new changes will coalesce when background rewrite has not started',
      );
    }

    final task = await addMigrationTask(
      tableUid,
      operations,
      startProcessing: false,
      isAutoGenerated: true,
      targetSchemaSnapshot: newSchema,
    );
    return task;
  }

  /// Add migration task for table schema update across all spaces.
  ///
  /// Returns `null` when every operation is already satisfied by the effective
  /// schema (idempotent no-op). This is common for auto-generated startup
  /// migrations after a crash/restart.
  Future<MigrationTask?> addMigrationTask(
      TableUid tableUid, List<MigrationOperation> operations,
      {bool isAutoGenerated = false,
      bool startProcessing = true,
      bool allowAfterDataMigration = false,
      TableSchema? targetSchemaSnapshot,

      /// Optional pre-delete snapshot. Required when meta was already removed
      /// (e.g. [DataStoreImpl.dropTable] enqueues cross-space cleanup).
      TableSchema? oldSchemaSnapshot,
      MigrationWriteMode? writeMode,
      List<IndexUid>? specificIndexUids}) async {
    final latestPending = _findLatestPendingTaskForTableUid(tableUid);
    final oldSchema = oldSchemaSnapshot ??
        (latestPending != null
            ? latestPending.targetSchemaSnapshot
            : await _dataStore.tableMetaManager?.getTableSchema(tableUid));

    TableSchema? targetSchema = targetSchemaSnapshot;
    if (targetSchema != null) {
      // Snapshot is already sanitized at migrate/create boundaries.
      // Runtime updateSchema does not pass a snapshot.
      // schemaVersion bumps only when a migration task is added.
      // Note: generateAutoIndexes is deferred until sortedOperations are parsed below.
      targetSchema = targetSchema.copyWith(
        tableUid: tableUid,
        schemaVersion: GlobalIdGenerator.generate("s"),
      );
    }

    final tableDisplayName = await _resolveTableDisplayName(
      tableUid,
      schemaHint: targetSchema ?? oldSchema,
    );

    // Scheme A: no concurrent schema task while promote dual-write is active.
    if (hasActivePromote(tableUid)) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devMigrationPromoteLargeOpNotAllowed,
          message:
              'Table [$tableDisplayName] is running promoteFieldToPrimaryKey. '
              'Wait until that migration completes before applying further '
              'schema changes.',
          tableName: tableDisplayName,
        ),
      ]);
    }

    // Promote-only: probe non-emptiness BEFORE the exclusive table lock --
    // queries/flushes under that lock deadlock or see empty buffers.
    // Non-promote paths skip this entirely (no extra I/O / scans).
    final promoteRequested = _containsPromotePrimaryKeyOp(operations);
    var promoteNonEmptyHint = false;
    if (promoteRequested) {
      promoteNonEmptyHint = await _probePromoteNonEmptyHint(
        tableUid,
        schema: targetSchema ?? oldSchema,
      );
    }

    final tableLockResource = _tableLockResource(tableUid);
    final tableLockOpId = GlobalIdGenerator.generate('add_migration_');
    final lockMgr = _dataStore.lockManager;
    if (lockMgr != null) {
      final locked = await lockMgr.acquireExclusiveLock(
        tableLockResource,
        tableLockOpId,
      );
      if (!locked) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysTimeoutLockAcquisition,
            message:
                'Timed out waiting to add schema migration task for table [$tableDisplayName]. '
                'Another schema change or write may be in progress on this table.',
          ),
        ]);
      }
    }
    try {
      final isDropTable =
          _containsMigrationType(operations, MigrationType.dropTable);
      final normalizedOperations = (oldSchema != null && !isDropTable)
          ? _normalizeAndEnrichPrimaryKeyOps(operations, oldSchema)
          : operations;
      var sortedOperations =
          _sortOperations(List<MigrationOperation>.from(normalizedOperations));
      final renameOp = _findRenameOperation(sortedOperations);

      var fieldRenames = _buildFieldRenameHints(sortedOperations);
      var indexRenames = _buildIndexRenameHints(sortedOperations);

      final tableName =
          oldSchema?.name ?? targetSchema?.name ?? tableDisplayName;

      if (sortedOperations.isEmpty) {
        throw DbException([
          InvalidArgumentStatus(
            type: ResultType.devInvalidArgumentMissing,
            message:
                "Failed to add migration task for table '$tableName' because no schema operations were provided. "
                "If you are updating the schema programmatically, please ensure at least one operation (such as addField, renameField, or alterField) "
                "is added to the operation list before executing the migration.",
            parameterName: 'operations',
            passedValue: operations,
          ),
        ]);
      }

      if (oldSchema != null && !isDropTable) {
        final indexTableCtx = await _requireTableContextByUid(tableUid);
        sortedOperations = await _foldRedundantMigrationOperations(
          effectiveSchema: oldSchema,
          operations: sortedOperations,
          tableUid: tableUid,
          table: indexTableCtx,
          tableName: tableName,
          isAutoGenerated: isAutoGenerated,
          declaredTargetSchema: targetSchema,
        );
        if (sortedOperations.isEmpty) {
          return null;
        }
        // Fold may drop redundant rename ops; rebuild maps from the final list.
        fieldRenames = _buildFieldRenameHints(sortedOperations);
        indexRenames = _buildIndexRenameHints(sortedOperations);
      }

      // Reuse pre-lock promoteRequested: fold never inserts promote ops, so
      // non-promote tasks skip a second full scan. Re-check after fold only
      // when promote was present (fold may drop redundant ops).
      final hasPromoteOp =
          promoteRequested && _containsPromotePrimaryKeyOp(sortedOperations);

      FieldStorageLayout? oldFieldLayout;
      final schemaMgrForLayout = _dataStore.tableMetaManager;
      if (latestPending != null) {
        // Prefer the previous task's atomically persisted target layout
        // (covers compaction). Fall back to evolve only for legacy tasks.
        oldFieldLayout = latestPending.targetFieldLayoutSnapshot;
        if (oldFieldLayout == null) {
          final prevLayout = latestPending.oldFieldLayoutSnapshot;
          if (prevLayout != null &&
              latestPending.targetSchemaSnapshot != null) {
            final renameHints = _buildFieldRenameHints(
              latestPending.operations,
              includePrimaryKey: false,
            );
            oldFieldLayout = schemaMgrForLayout?.evolveFieldStorageLayout(
              existingLayout: prevLayout,
              nextSchema: latestPending.targetSchemaSnapshot!,
              renameHints: renameHints,
            );
          }
        }
      } else if (!isDropTable) {
        // Real persisted layout from meta/cache (never schema-derived).
        oldFieldLayout =
            await schemaMgrForLayout?.getTableFieldLayout(tableUid);
      }

      if (oldSchema == null) {
        // Drop is often enqueued after the current-space meta/dir is already
        // deleted; pending sibling tasks may also have been cleared by
        // reconcileOnDrop. Allow drop-only tasks without an old schema.
        if (!isAutoGenerated && !isDropTable) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devTableNotFound,
              message:
                  'Table [$tableName] does not exist. updateSchema can only be used to modify existing tables.',
              tableName: tableName,
            )
          ]);
        }
      } else {
        if (!isDropTable) {
          // Runtime updateSchema: validate ops against effective schema.
          // Auto-generated startup migrations rely on declarative [targetSchema]
          // validation plus [_foldRedundantMigrationOperations] idempotency instead.
          if (!isAutoGenerated) {
            for (final op in sortedOperations) {
              switch (op.type) {
                case MigrationType.addField:
                  final field = op.field;
                  if (field != null &&
                      oldSchema.fields.any((f) => f.name == field.name)) {
                    throw DbException([
                      SchemaValidationStatus(
                        type: ResultType.devSchemaFieldExists,
                        message:
                            'Cannot add field [${field.name}] to table [$tableName]: field already exists.',
                        tableName: tableName,
                        field: field.name,
                      )
                    ]);
                  }
                  break;
                case MigrationType.removeField:
                case MigrationType.renameField:
                case MigrationType.modifyField:
                  final fieldName = op.fieldName ?? op.fieldUpdate?.name;
                  if (op.type == MigrationType.renameField &&
                      fieldName == oldSchema.primaryKey) {
                    throw DbException([
                      SchemaValidationStatus(
                        type: ResultType.devInvalidSchemaPrimaryKey,
                        message:
                            'Cannot rename primary key field [$fieldName] using renameField on table [$tableName]. '
                            'Please use renamePrimaryKey() or setPrimaryKeyConfig() instead.',
                        tableName: tableName,
                        field: fieldName,
                      )
                    ]);
                  }
                  if (fieldName != null &&
                      !oldSchema.fields.any((f) => f.name == fieldName)) {
                    throw DbException([
                      SchemaValidationStatus(
                        type: ResultType.devInvalidSchemaFieldName,
                        message:
                            'Cannot ${op.type.name} field [$fieldName] in table [$tableName]: field does not exist.',
                        tableName: tableName,
                        field: fieldName,
                      )
                    ]);
                  }
                  break;
                default:
                  break;
              }
            }
          }

          // Validate the declarative target structure (duplicate names, reserved
          // words, etc.) regardless of migration source.
          if (targetSchema == null) {
            targetSchema = _predictTargetSchema(
              oldSchema,
              sortedOperations,
              isAutoGenerated: isAutoGenerated,
            );
            // Inherit engine fields from oldSchema; only bump schemaVersion.
            targetSchema = targetSchema
                .copyWith(
                  tableUid: tableUid,
                  schemaVersion: GlobalIdGenerator.generate("s"),
                )
                .generateAutoIndexes(
                  oldSchema: oldSchema,
                  fieldRenames: fieldRenames,
                  indexRenames: indexRenames,
                );
          } else {
            targetSchema = targetSchema.generateAutoIndexes(
              oldSchema: oldSchema,
              fieldRenames: fieldRenames,
              indexRenames: indexRenames,
            );
          }
          final reservedSystemTableNames = SystemTable.systemTableNames;
          final allowSystemSchema = targetSchema.isSystemTable;
          targetSchema.validateTableSchema(
            reservedTableNames: reservedSystemTableNames,
            allowReservedTableNames: allowSystemSchema,
            allowInternalTableNamePrefix: allowSystemSchema,
            allowOtherInternalFields: allowSystemSchema,
            requireTtlSourceField: TableTtlConfig.shouldRequireSourceField(
              oldTtl: oldSchema.ttlConfig,
              newTtl: targetSchema.ttlConfig,
              isNewTable: false,
            ),
          );

          // 3. For runtime manual migrations, validate new foreign key constraints
          if (!isAutoGenerated) {
            for (final fk in targetSchema.foreignKeys) {
              if (!fk.enabled) continue;

              final referencedSchema = await _dataStore.tableMetaManager
                  ?.getTableSchemaByName(TableName(fk.referencedTable));
              if (referencedSchema == null) {
                throw DbException([
                  SchemaValidationStatus(
                    type: ResultType.devTableNotFound,
                    message:
                        'Cannot upgrade table $tableName: Referenced table "${fk.referencedTable}" does not exist for foreign key "${fk.actualName}".',
                    tableName: tableName,
                    field: fk.fields.join(','),
                    wrongValue: fk.referencedTable,
                  )
                ]);
              }

              if (targetSchema.isGlobal != referencedSchema.isGlobal) {
                throw DbException([
                  SchemaValidationStatus(
                    type: ResultType.devInvalidSchemaSpaceMismatch,
                    message:
                        'Space mismatch in foreign key "${fk.actualName}" of table "${targetSchema.name}": '
                        '${targetSchema.name} is ${targetSchema.isGlobal ? "global" : "space-specific"} but '
                        'referenced table ${fk.referencedTable} is ${referencedSchema.isGlobal ? "global" : "space-specific"}. '
                        'Foreign key relationships across global and space boundaries are not allowed.',
                    tableName: targetSchema.name,
                    field: fk.fields.join(','),
                    wrongValue: {
                      'tableIsGlobal': targetSchema.isGlobal,
                      'referencedTable': fk.referencedTable,
                      'referencedTableIsGlobal': referencedSchema.isGlobal,
                    },
                  )
                ]);
              }

              if (!targetSchema.validateForeignKeyWithReferencedTable(
                  fk, referencedSchema)) {
                throw DbException([
                  SchemaValidationStatus(
                    type: ResultType.devInvalidSchemaForeignKey,
                    message:
                        'Invalid foreign key "${fk.actualName}" in table "${targetSchema.name}": '
                        'referenced fields in table "${fk.referencedTable}" are not compatible or do not exist.',
                    tableName: targetSchema.name,
                    field: fk.fields.join(','),
                    wrongValue: {
                      'referencedFields': fk.referencedFields.join(','),
                      'referencedTable': fk.referencedTable,
                    },
                  )
                ]);
              }
            }
          }

          // Only check for existing tables
          bool isAllowed = false;
          if (allowAfterDataMigration) {
            isAllowed = true;
          } else if (isAutoGenerated) {
            final allowedTables = _dataStore
                    .config.migrationConfig?.allowedAfterDataMigrationTables ??
                [];
            // Accept old or new table name after renameTable.
            final namesToMatch = <String>{
              tableName,
              oldSchema.name,
              targetSchema.name,
            };
            if (namesToMatch.any(allowedTables.contains)) {
              isAllowed = true;
            }
          }
          // Promote is an explicit migration declaration.
          if (hasPromoteOp) {
            isAllowed = true;
            if (_containsMigrationType(
                sortedOperations, MigrationType.setPrimaryKeyConfig)) {
              throw DbException([
                SchemaValidationStatus(
                  type: ResultType.devInvalidSchemaPrimaryKey,
                  message:
                      'Cannot combine promoteFieldToPrimaryKey with setPrimaryKeyConfig '
                      'on table "$tableName". Use promote alone (sibling field/index '
                      'ops are allowed).',
                  tableName: tableName,
                ),
              ]);
            }
          }

          final requiresMigration = await _requiresDataMigration(
              sortedOperations, oldSchema,
              targetSchema: targetSchema, isAllowed: isAllowed);

          if (requiresMigration) {
            if (!isAllowed) {
              final tableCtx = await _requireTableContextByUid(tableUid);
              final recordCount = await _dataStore.tableDataManager
                  .getTableRecordCount(tableCtx);
              if (recordCount != 0) {
                throw DbException([
                  SchemaValidationStatus(
                    type: ResultType.devMigrationNotAllowedWithData,
                    message:
                        'Migration for table "$tableName" requires data modification and was not explicitly allowed. '
                        'This is to prevent accidental data loss or long-running migrations. \n'
                        'For changes during app startup, add the table name to `MigrationConfig.allowedAfterDataMigrationTables`. \n'
                        'For changes via SchemaBuilder, use the `.allowAfterDataMigration()` method before calling `.future`.',
                    tableName: tableName,
                  )
                ]);
              }
            }
          }
        }
      }
      // Pass targetSchema so addField of capacity/TTL sourceField forces a
      // table rewrite to materialize defaults; specificIndexUids still limits
      // rebuild to only new/changed indexes.
      final needsTableWrite = _needDataMigration(
        sortedOperations,
        oldSchema,
        targetSchema: targetSchema,
      );

      // Plan field layout for atomic schema cutover (evolve +/- deleted-slot compact).
      FieldStorageLayout? targetFieldLayout;
      var enableDeletedSlotCompaction = false;
      if (!isDropTable && targetSchema != null && schemaMgrForLayout != null) {
        final renameHints = _buildFieldRenameHints(
          sortedOperations,
          includePrimaryKey: false,
        );
        final evolvedLayout = schemaMgrForLayout.evolveFieldStorageLayout(
          existingLayout: oldFieldLayout,
          nextSchema: targetSchema,
          renameHints: renameHints,
        );
        enableDeletedSlotCompaction = _shouldCompactDeletedSlots(
          tableUid: tableUid,
          tableName: tableName,
          evolvedLayout: evolvedLayout,
          operations: sortedOperations,
          sourceLayout: oldFieldLayout,
        );
        // Promote physically re-encodes on a fresh shadow (or empty cutover);
        // never keep the promoted source field as a deleted leading slot.
        targetFieldLayout = (enableDeletedSlotCompaction || hasPromoteOp)
            ? evolvedLayout.compactDeletedSlots()
            : evolvedLayout;
        if (enableDeletedSlotCompaction) {
          Logger.info(
            'Table [$tableName] deleted slots ratio reached '
            '${(evolvedLayout.deletedSlotsRatio * 100).toStringAsFixed(1)}%, '
            'will atomically persist compacted field layout '
            '(${evolvedLayout.totalSlots} -> ${targetFieldLayout.totalSlots} slots) '
            'and enable background rewrite migration.',
          );
        }
      }

      // create new migration task
      final taskId = GlobalIdGenerator.generate('m');
      final dirIndex = await _getNextDirIndex();
      final spaces = await _getMigrationScopesForSchema(
        targetSchema ?? oldSchema,
      );
      final cutoverPointer = _dataStore.walManager.currentPointer;

      final childIndexesToDrop = <TableUid, List<IndexUid>>{};

      // Use pre-lock hint; under the exclusive lock counts/queries are unreliable.
      final promoteWithData =
          hasPromoteOp && !isDropTable && promoteNonEmptyHint;

      var task = MigrationTask(
        taskId: taskId,
        tableUid: tableUid,
        isSchemaUpdated: false,
        pendingMigrationSpaces: spaces,
        operations: sortedOperations,
        createTime: DateTime.now(),
        dirIndex: dirIndex,
        isAutoGenerated: isAutoGenerated,
        oldSchemaSnapshot: oldSchema,
        targetSchemaSnapshot: targetSchema,
        oldFieldLayoutSnapshot: oldFieldLayout,
        targetFieldLayoutSnapshot: targetFieldLayout,
        schemaCutoverWalPointer: cutoverPointer,
        forceDataMigration: enableDeletedSlotCompaction,
        writeMode: writeMode,
        specificIndexUids: specificIndexUids,
        referencingChildIndexesToDrop: childIndexesToDrop,
        promotePhase: promoteWithData ? PromotePhase.creating : null,
      );

      // Promote with data: apply sibling schema/layout to the logical (old)
      // table WITHOUT PK promote and WITHOUT deleted-slot compaction, then
      // create a shadow with the full target schema. Online path dual-writes
      // old-first; queries read only the old table until swap.
      // Empty-table promote (or non-promote): normal schema cutover on logical table.
      if (!task.isSchemaUpdated && task.targetSchemaSnapshot != null) {
        if (promoteWithData) {
          final siblingOps =
              siblingOperationsExcludingPromote(sortedOperations);
          // Old working schema keeps auto PK + source unique field; only
          // sibling field/index/FK/TTL/rename changes are applied.
          var oldWorkingSchema = oldSchema!;
          FieldStorageLayout? oldWorkingLayout = oldFieldLayout;
          if (siblingOps.isNotEmpty) {
            oldWorkingSchema = _predictTargetSchema(
              oldSchema,
              siblingOps,
              isAutoGenerated: isAutoGenerated,
            );
            oldWorkingSchema = oldWorkingSchema
                .copyWith(
                  tableUid: tableUid,
                  primaryKeyConfig: oldSchema.primaryKeyConfig,
                  schemaVersion: GlobalIdGenerator.generate('s'),
                )
                .generateAutoIndexes(
                  oldSchema: oldSchema,
                  fieldRenames: _buildFieldRenameHints(siblingOps),
                  indexRenames: _buildIndexRenameHints(siblingOps),
                );

            // Never compactDeletedSlots on the old working table during promote.
            oldWorkingLayout = schemaMgrForLayout?.evolveFieldStorageLayout(
              existingLayout: oldFieldLayout,
              nextSchema: oldWorkingSchema,
              renameHints: _buildFieldRenameHints(
                siblingOps,
                includePrimaryKey: false,
              ),
            );

            // Persist via normal cutover ritual (FK sync, rename side effects,
            // BWS/large-op pause) -- but with sibling-only ops + oldWorking schema.
            final logicalCtx = await _requireTableContextByUid(tableUid);
            await TransactionContext.runAsSystemOperation(() async {
              await executeSchemaOperations(
                logicalCtx,
                siblingOps,
                targetSchema: oldWorkingSchema,
                fieldLayout: oldWorkingLayout,
                tableLockHeldExternally: true,
              );
            });
            // executeSchemaOperations only invalidates on table rename; sibling
            // field/layout changes still need schema cache drop here.
            await _dataStore.cacheManager.invalidateCache(
              logicalCtx,
              invalidateSchema: true,
            );
          }

          final shadowSchema = task.targetSchemaSnapshot!
              .copyWith(
                name: promoteShadowTableName(taskId),
                tableUid: TableUid.empty,
                tableId: promoteShadowTableName(taskId),
              )
              .materializeForCreate(isSystemTable: true);
          final createResult = await _dataStore.createTable(
            shadowSchema,
            isSystemTable: true,
          );
          if (createResult.hasErrors) {
            throw DbException([
              GeneralStatus(
                type: ResultType.engError,
                message:
                    'Failed to create promote shadow table for "$tableName": '
                    '${createResult.message}',
              ),
            ]);
          }
          // Shadow is created with an initial layout (no deleted slots). Align
          // the task snapshot to that physical encoding -- evolve snapshots may
          // still carry the promoted source field as a deleted slot.
          final shadowLayout = await _dataStore.tableMetaManager
              ?.getTableFieldLayout(shadowSchema.tableUid);
          task = task.copyWith(
            isSchemaUpdated: true,
            shadowTableUid: shadowSchema.tableUid,
            promotePhase: PromotePhase.backfilling,
            // Dual-write + shadow backfill -- not in-place table/index rewrite.
            writeMode: MigrationWriteMode.none,
            specificIndexUids: const <IndexUid>[],
            // Old snapshot becomes working schema (siblings applied, PK unchanged).
            oldSchemaSnapshot: oldWorkingSchema,
            oldFieldLayoutSnapshot: oldWorkingLayout ?? oldFieldLayout,
            targetFieldLayoutSnapshot:
                shadowLayout ?? task.targetFieldLayoutSnapshot,
          );
          _registerPromoteRuntime(task);
          Logger.info(
            'Promote shadow table created for [$tableName] '
            '(logical=${tableUid.value}, shadow=${shadowSchema.tableUid.value}).',
          );
        } else {
          await TransactionContext.runAsSystemOperation(() async {
            await executeSchemaOperations(
              await _requireTableContextByUid(tableUid),
              sortedOperations,
              targetSchema: task.targetSchemaSnapshot!,
              fieldLayout: task.targetFieldLayoutSnapshot,
              tableLockHeldExternally: true,
              outDroppedChildIndexes: childIndexesToDrop,
            );
          });
          final liveAfterEnqueueCutover =
              await _dataStore.tableMetaManager?.getTableSchema(tableUid);
          task = task.copyWith(
            isSchemaUpdated: true,
            targetSchemaSnapshot:
                liveAfterEnqueueCutover ?? task.targetSchemaSnapshot,
            referencingChildIndexesToDrop:
                childIndexesToDrop.isNotEmpty ? childIndexesToDrop : null,
            clearPromotePhase: true,
            clearShadowTableUid: true,
          );
        }
      }

      // Drop tasks are often enqueued after current-space meta is already gone.
      // Skip physical table lookups; other spaces are cleaned asynchronously.
      if (isDropTable) {
        task = task.copyWith(
          writeMode: task.writeMode ?? MigrationWriteMode.none,
          specificIndexUids: task.specificIndexUids ?? const <IndexUid>[],
          estimateDuration: task.estimateDuration ?? Duration.zero,
        );
      }

      // Promote never uses in-place table/index rewrite ownership. Empty promote
      // is schema cutover only; with-data promote is shadow backfill + swap.
      if (hasPromoteOp && !isDropTable) {
        task = task.copyWith(
          writeMode: MigrationWriteMode.none,
          specificIndexUids: const <IndexUid>[],
        );
      } else if (!isDropTable &&
          (task.writeMode == null || task.specificIndexUids == null)) {
        // Pre-calculate MigrationWriteMode and specificIndexUids upfront
        final calcOldSchema = task.oldSchemaSnapshot ?? oldSchema;
        final calcTargetSchema = task.targetSchemaSnapshot ?? targetSchema;
        final currentNeedsTableWrite =
            task.forceDataMigration || needsTableWrite;
        final indexesToBuild = _calculateBuildingIndexes(
          oldSchema: calcOldSchema,
          targetSchema: calcTargetSchema,
          sortedOperations: sortedOperations,
          table: await _requireTableContextByUid(tableUid),
        );

        final derivedWriteMode = task.writeMode ??
            (currentNeedsTableWrite
                ? (indexesToBuild.isNotEmpty
                    ? MigrationWriteMode.tableAndIndex
                    : MigrationWriteMode.tableOnly)
                : (indexesToBuild.isNotEmpty
                    ? MigrationWriteMode.indexOnly
                    : MigrationWriteMode.none));
        final derivedSpecificIndexes = task.specificIndexUids ?? indexesToBuild;

        task = task.copyWith(
          writeMode: derivedWriteMode,
          specificIndexUids: derivedSpecificIndexes,
        );
      }

      // Calculate and set estimateDuration
      int? activeSpaceRecordCount;
      if (!isDropTable && task.estimateDuration == null) {
        final physicalTableCtx = await _requireTableContextByUid(tableUid);
        activeSpaceRecordCount = await _dataStore.tableDataManager
            .getTableRecordCount(physicalTableCtx);
        // Promote-with-data cost ~= full row rewrite (shadow insert); estimate
        // with tableAndIndex rates without claiming rewrite writeMode.
        final estimateMode = promoteWithData
            ? MigrationWriteMode.tableAndIndex
            : (task.writeMode ?? MigrationWriteMode.none);
        final duration =
            _estimateMigrationDuration(estimateMode, activeSpaceRecordCount);
        task = task.copyWith(
          estimateDuration: duration,
        );
      }

      await _saveMigrationTask(task);
      _updatePendingTaskInMemory(task);
      _pendingTasks.add(task);

      // Reconcile pending tasks for the table to merge or cancel redundant ops
      // (always by tableUid -- rename cutover invalidates the pre-rename name).
      final reconcileTable = await _tableContextForUid(tableUid);
      if (reconcileTable != null) {
        await _reconcilePendingTasksForTable(
          reconcileTable,
          triggerTask: task,
        );
      } else if (isDropTable) {
        // Meta already deleted in current space; siblings were cleared by
        // reconcileOnDrop. Still drop any leftover same-uid tasks except self.
        final leftovers = _pendingTasks
            .where((t) => t.tableUid == tableUid && t.taskId != task.taskId)
            .toList(growable: false);
        for (final sibling in leftovers) {
          await _removePendingTaskCompletely(
            sibling,
            reason: 'dropTable supersede (meta already deleted)',
          );
        }
      } else {
        await _reconcilePendingTasksForTable(
          await _requireTableContextByUid(tableUid),
          triggerTask: task,
        );
      }

      // After reconcile: only non-empty tables lock target indexes as building.
      // Promote (shadow dual-write / empty cutover) must not mark old indexes.
      if (!isDropTable && !hasPromoteOp) {
        final latest = _findLatestPendingTaskForTableUid(tableUid);
        if (latest != null) {
          await _applyIndexBuildingFlagsForActiveSpace(
            latest,
            recordCountOverride: activeSpaceRecordCount,
          );
        }
      }

      await syncHasMigrationTask();

      // Promote still needs read-cache drop (overlay / PK shape changed) even
      // though writeMode stays none and no in-place rewrite is scheduled.
      final hasScheduledIndexBuild = !hasPromoteOp &&
          task.writeMode != MigrationWriteMode.none &&
          (task.specificIndexUids?.isNotEmpty ?? false);
      final needDataMigration =
          hasPromoteOp || task.forceDataMigration || needsTableWrite;

      if (!isDropTable || await _tableContextForUid(tableUid) != null) {
        await _invalidatePrimaryInstanceCachesForMigration(
          tableUid: tableUid,
          operations: sortedOperations,
          renameOp: renameOp,
          needDataMigration: needDataMigration,
          applyInMemoryTransforms: !hasScheduledIndexBuild,
        );
      }
      if (!isDropTable) {
        _registerRuntimeMigration(task);
      }

      if (task.oldSchemaSnapshot != null) {
        registerSchemaVersion(task.oldSchemaSnapshot!);
      }
      if (task.targetSchemaSnapshot != null) {
        registerSchemaVersion(task.targetSchemaSnapshot!);
      }

      // only trigger task processing when startProcessing is true
      if (startProcessing) {
        schedulePendingMigrationWork();
      }

      if (Logger.shouldLog(LogLevel.debug) &&
          !SystemTable.isSystemTable(tableName)) {
        final opsSummary = _formatMigrationOperationsSummary(task.operations);
        Logger.debug(
          'Added migration task [${task.taskId}] for table "$tableName" '
          '(tableUid: ${tableUid.value}, writeMode: ${task.writeMode?.name ?? "none"}). '
          'Operations: $opsSummary',
        );
      }

      return task;
    } catch (e) {
      if (e is! DbClosedException) {
        Logger.error('Add migration task failed', rawError: e);
      }
      rethrow;
    } finally {
      lockMgr?.releaseExclusiveLock(tableLockResource, tableLockOpId);
    }
  }

  MigrationTask? _findLatestPendingTaskForTableUid(TableUid tableUid) {
    MigrationTask? latest;
    for (final task in _pendingTasks) {
      if (task.tableUid == tableUid) {
        if (latest == null || task.createTime.isAfter(latest.createTime)) {
          latest = task;
        }
      }
    }
    return latest;
  }

  /// Format migration operations into a concise human-readable summary for debug logging.
  static String _formatMigrationOperationsSummary(
      List<MigrationOperation> operations) {
    if (operations.isEmpty) return '[]';
    final parts = <String>[];
    for (final op in operations) {
      switch (op.type) {
        case MigrationType.addField:
          parts.add('addField(${op.field?.name ?? op.fieldName ?? "?"})');
          break;
        case MigrationType.removeField:
          parts.add('removeField(${op.fieldName ?? "?"})');
          break;
        case MigrationType.renameField:
          parts
              .add('renameField(${op.fieldName ?? "?"}->${op.newName ?? "?"})');
          break;
        case MigrationType.modifyField:
          parts.add(
              'modifyField(${op.fieldUpdate?.name ?? op.fieldName ?? "?"})');
          break;
        case MigrationType.addIndex:
          parts.add(
              'addIndex(${op.index?.actualIndexName ?? op.indexName ?? "?"})');
          break;
        case MigrationType.removeIndex:
          parts.add('removeIndex(${op.indexName ?? "?"})');
          break;
        case MigrationType.modifyIndex:
          parts.add(
              'modifyIndex(${op.index?.actualIndexName ?? op.indexName ?? "?"})');
          break;
        case MigrationType.renameIndex:
          parts
              .add('renameIndex(${op.indexName ?? "?"}->${op.newName ?? "?"})');
          break;
        case MigrationType.renameTable:
          parts.add('renameTable(${op.newTableName ?? "?"})');
          break;
        case MigrationType.setPrimaryKeyConfig:
          parts.add('setPrimaryKeyConfig');
          break;
        case MigrationType.setTableTtlConfig:
          parts.add('setTableTtlConfig');
          break;
        case MigrationType.setTableCapacityConfig:
          parts.add('setTableCapacityConfig');
          break;
        case MigrationType.dropTable:
          parts.add('dropTable');
          break;
        case MigrationType.addForeignKey:
          parts.add(
              'addForeignKey(${op.foreignKey?.actualName ?? op.foreignKeyName ?? "?"})');
          break;
        case MigrationType.removeForeignKey:
          parts.add('removeForeignKey(${op.foreignKeyName ?? "?"})');
          break;
        case MigrationType.modifyForeignKey:
          parts.add(
              'modifyForeignKey(${op.foreignKey?.actualName ?? op.foreignKeyName ?? "?"})');
          break;
        case MigrationType.promoteFieldToPrimaryKey:
          parts.add('promoteFieldToPrimaryKey(${op.fieldName ?? "?"})');
          break;
      }
    }
    return '[${parts.join(", ")}]';
  }

  /// Wait for a specific migration task to complete (either currently executing or in queue).
  Future<void> waitForTaskCompletion(
    String taskId, {
    void Function(double progress)? onProgress,
  }) async {
    if (onProgress != null) {
      _activeTaskProgressCallback = onProgress;
    }

    // Wait until the task is no longer pending and no longer executing.
    while (_pendingTasks.any((t) => t.taskId == taskId) ||
        _activeExecutingTaskId == taskId) {
      if (_activeExecutingTaskId == taskId && _activeTaskFuture != null) {
        // Directly await the running future zero-polling, event-driven.
        try {
          await _activeTaskFuture;
        } catch (_) {
          // Ignore task failure during wait; let the caller of migrate() surface the error.
        }
      } else {
        // Task is still queued, waiting for its turn in the serial channel.
        await Future.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  bool _taskMatchesTable(
      MigrationTask task, TableContext table, String targetTableName) {
    final currentName = task.currentTableName ??
        _resolveCurrentTableNameFromName(task.tableName, task.operations);
    return task.tableUid == table.tableUid ||
        task.tableName == table.tableName ||
        task.tableName == targetTableName ||
        currentName == table.tableName ||
        currentName == targetTableName;
  }

  void _registerRuntimeMigration(MigrationTask task) {
    _rebuildRuntimeMigrations(TableUid(task.tableUid));
  }

  void _unregisterRuntimeMigrationForTask(MigrationTask task) {
    _rebuildRuntimeMigrations(TableUid(task.tableUid));
  }

  Set<String> _taskRuntimeAliases(MigrationTask task) {
    final aliases = <String>{task.tableName};
    final current = task.currentTableName ??
        _resolveCurrentTableNameFromName(task.tableName, task.operations);
    aliases.add(current);
    return aliases;
  }

  List<MigrationTask> _collectLinkedPendingTasks(
    List<MigrationTask> source,
    MigrationTask seed,
  ) {
    final linked = <MigrationTask>[];
    final aliasSet = _taskRuntimeAliases(seed);
    var changed = true;

    while (changed) {
      changed = false;
      for (final task in source) {
        if (linked.contains(task)) continue;
        final aliases = _taskRuntimeAliases(task);
        var intersects = false;
        for (final alias in aliases) {
          if (aliasSet.contains(alias)) {
            intersects = true;
            break;
          }
        }
        if (!intersects) continue;
        linked.add(task);
        aliasSet.addAll(aliases);
        changed = true;
      }
    }

    return linked;
  }

  _RuntimeMigrationDescriptor? _buildRuntimeDescriptorForComponent(
    List<MigrationTask> tasks,
  ) {
    if (tasks.isEmpty) return null;

    tasks.sort((a, b) {
      final c = a.createTime.compareTo(b.createTime);
      if (c != 0) return c;
      return a.taskId.compareTo(b.taskId);
    });

    MigrationTask? oldestWithSnapshot;
    for (final task in tasks) {
      if (task.oldSchemaSnapshot != null) {
        oldestWithSnapshot = task;
        break;
      }
    }
    if (oldestWithSnapshot == null) {
      return null;
    }

    final oldSchema = oldestWithSnapshot.oldSchemaSnapshot!;
    final aliases = <String>{};
    final operations = <MigrationOperation>[];
    var needBridge = false;

    for (final task in tasks) {
      aliases.addAll(_taskRuntimeAliases(task));
      final schemaForNeed = task.oldSchemaSnapshot ?? oldSchema;
      if (task.forceDataMigration ||
          _needRuntimeRecordBridge(task.operations, schemaForNeed)) {
        needBridge = true;
      }
      operations.addAll(
          _sortOperations(List<MigrationOperation>.from(task.operations)));
    }

    if (!needBridge) {
      return null;
    }

    final oldLayoutSnap = oldestWithSnapshot.oldFieldLayoutSnapshot;
    final oldFieldStruct = oldLayoutSnap != null
        ? (_dataStore.tableMetaManager
                ?.buildStorageFieldStructureFromLayout(oldLayoutSnap) ??
            oldSchema.fields
                .map((f) =>
                    FieldStructure(name: f.name, typeIndex: f.type.index))
                .toList(growable: false))
        : oldSchema.fields
            .map((f) => FieldStructure(name: f.name, typeIndex: f.type.index))
            .toList(growable: false);

    final latest = tasks.last;

    final currentSpaceName = _dataStore.currentSpaceName;
    Uint8List? checkpointKey;
    for (final task in tasks) {
      final checkpointScope =
          task.pendingMigrationSpaces.contains(_globalMigrationScope)
              ? _globalMigrationScope
              : currentSpaceName;
      final encoded = task.checkpointKeyForSpace(checkpointScope);
      if (encoded == null || encoded.isEmpty) {
        continue;
      }
      try {
        checkpointKey = Uint8List.fromList(base64Decode(encoded));
      } catch (_) {
        checkpointKey = null;
      }
      break;
    }

    WalPointer? latestCutover;
    final walCycle = _dataStore.config.logPartitionCycle;
    for (final task in tasks) {
      final ptr = task.schemaCutoverWalPointer;
      if (ptr == null) {
        latestCutover = null;
        break;
      }
      if (latestCutover == null || ptr.isNewerThan(latestCutover, walCycle)) {
        latestCutover = ptr;
      }
    }

    var canonicalTableName = oldSchema.name;
    for (final op in operations) {
      if (op.type == MigrationType.renameTable && op.newTableName != null) {
        canonicalTableName = op.newTableName!;
      }
    }

    return _RuntimeMigrationDescriptor(
      taskId: latest.taskId,
      tableUid: TableUid(latest.tableUid),
      canonicalTableName: canonicalTableName,
      oldSchema: oldSchema,
      operations: operations,
      orderedTasks: List<MigrationTask>.unmodifiable(tasks),
      oldFieldStruct: oldFieldStruct,
      cutoverPointer: latestCutover,
      currentSpaceCheckpointKey: checkpointKey,
      tableAliases: Set<String>.unmodifiable(aliases),
    );
  }

  void _rebuildRuntimeMigrations([TableUid? affectedTableUid]) {
    final currentSpaceName = _dataStore.currentSpaceName;
    // Promote tasks use [_promoteRuntimes], not the in-place rewrite bridge.
    final pending = <MigrationTask>[
      for (final task in _pendingTasks)
        if (!task.isPromotePrimaryKeyTask &&
            (task.pendingMigrationSpaces.contains(currentSpaceName) ||
                task.pendingMigrationSpaces.contains(_globalMigrationScope)))
          task,
    ];

    if (affectedTableUid == null) {
      _runtimeMigrations.clear();
      if (pending.isEmpty) {
        return;
      }

      final visitedTaskIds = <String>{};
      for (final seed in pending) {
        if (visitedTaskIds.contains(seed.taskId)) continue;
        final component = _collectLinkedPendingTasks(pending, seed);
        for (final task in component) {
          visitedTaskIds.add(task.taskId);
        }
        final descriptor = _buildRuntimeDescriptorForComponent(component);
        if (descriptor == null) continue;
        _runtimeMigrations[descriptor.tableUid] = descriptor;
      }
    } else {
      // Incremental rebuild for a specific table component
      MigrationTask? seed;
      for (final task in pending) {
        if (task.tableUid == affectedTableUid) {
          seed = task;
          break;
        }
      }

      // If no task found for this table, remove any existing descriptor
      if (seed == null) {
        _runtimeMigrations.remove(affectedTableUid);
        return;
      }

      // Collect component and rebuild
      final component = _collectLinkedPendingTasks(pending, seed);
      final descriptor = _buildRuntimeDescriptorForComponent(component);

      // Remove old descriptor for this table uid
      _runtimeMigrations.remove(affectedTableUid);

      // Add new descriptor
      if (descriptor != null) {
        _runtimeMigrations[descriptor.tableUid] = descriptor;
      }
    }
  }

  Map<String, dynamic>? decodeLegacyRecordForReadSync(
    TableContext table,
    Uint8List encodedRecord,
  ) {
    final descriptor = _findRuntimeMigrationDescriptor(table);
    if (descriptor == null) {
      return null;
    }
    final decoded = BinarySchemaCodec.decodeRecord(
      encodedRecord,
      descriptor.oldFieldStruct,
    );
    if (decoded == null) {
      return null;
    }
    return applyMigrationOperationsSync(
      decoded,
      descriptor.operations,
      descriptor.oldSchema,
    );
  }

  /// Execute operations - only handle logical table structure updates.
  ///
  /// This is the synchronous cutover phase. It must stay cheap: persist the
  /// target schema and the minimum path metadata needed for the active scope.
  /// Physical index work and per-space data/layout migration are performed by
  /// [_executeMigrationTask].
  Future<String> executeSchemaOperations(
    TableContext table,
    List<MigrationOperation> operations, {
    required TableSchema targetSchema,
    FieldStorageLayout? fieldLayout,
    bool tableLockHeldExternally = false,
    Map<TableUid, List<IndexUid>>? outDroppedChildIndexes,
  }) async {
    final tableName = table.tableName;
    final renameOp = _findRenameOperation(operations);
    final lockMgr = _dataStore.lockManager;
    final tableLockResource = _tableLockResource(table.tableUid);
    final acquiredLocks = <String, String>{};
    if (!tableLockHeldExternally && lockMgr != null) {
      final opId = GlobalIdGenerator.generate('schema_cutover_');
      final locked = await lockMgr.acquireExclusiveLock(
        tableLockResource,
        opId,
      );
      if (!locked) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysTimeoutLockAcquisition,
            message:
                'Failed to acquire schema cutover lock for table [${table.tableName}]',
          ),
        ]);
      }
      acquiredLocks[tableLockResource] = opId;
    }

    final currentSpace = _dataStore.currentSpaceName;
    bool keyMigrating = false;

    try {
      // 1. Pause large-scale data ops to isolate schema cutover
      await LargeOperationRunner.pauseAndAwait(currentSpace);

      keyMigrating = KeyMigrationRunner.isTableMigrating(table);
      if (keyMigrating) {
        final paused = await _dataStore.keyManager.pauseKeyMigration();
        if (!paused) {
          throw DbException([
            GeneralStatus(
              type: ResultType.engError,
              message:
                  'Cannot apply schema cutover while encodingKey migration is '
                  'still running (pause timed out).',
            ),
          ]);
        }
      }

      // 2. Clear pending background write scheduler entries for this table
      await _dataStore.backgroundWriteScheduler.clearEntriesForTableUid(
          table.tableUid, BackgroundWriteType.largeUpdate);
      await _dataStore.backgroundWriteScheduler.clearEntriesForTableUid(
          table.tableUid, BackgroundWriteType.largeDelete);
      await _dataStore.backgroundWriteScheduler.clearEntriesForTableUid(
          table.tableUid, BackgroundWriteType.keyMigration);

      final currentTableName = targetSchema.name;
      final fieldRenameHints = _buildFieldRenameHints(
        operations,
        includePrimaryKey: false,
      );
      final hasPkRename = operations.any((op) =>
          op.type == MigrationType.setPrimaryKeyConfig &&
          op.oldPrimaryKeyConfig != null &&
          op.primaryKeyConfig != null &&
          op.oldPrimaryKeyConfig!.name != op.primaryKeyConfig!.name);
      final indexFieldRenameHints = hasPkRename
          ? _buildFieldRenameHints(operations, includePrimaryKey: true)
          : fieldRenameHints;
      final isTableRename = renameOp != null &&
          renameOp.newTableName != null &&
          tableName != currentTableName;

      final tableUid = targetSchema.tableUid.isNotEmpty
          ? targetSchema.tableUid
          : table.tableUid;
      final schemaToSave = targetSchema;

      final tableForSave = TableContext(
        tableUid: TableUid(tableUid),
        tableName: TableName(currentTableName),
        isGlobal: targetSchema.isGlobal,
        dirIndex: table.dirIndex,
        schema: schemaToSave,
      );

      final schemaMgr = _dataStore.tableMetaManager;
      if (schemaMgr != null) {
        await schemaMgr.updateTableMeta(
          TableUid(tableUid),
          tableName: TableName(currentTableName),
          schema: schemaToSave,
          layoutOverride: fieldLayout,
          fieldRenameHints: fieldRenameHints,
          indexFieldRenameHints: indexFieldRenameHints,
        );
      }

      // Match child FKs by old and/or new parent name: cutover may already use
      // the new table name while child schemas still reference the old name
      // until applyTableRenameSideEffects runs below.
      await _syncReferencingForeignKeysMetadata(
        tableForSave,
        targetSchema: schemaToSave,
        operations: operations,
        parentTableNames: {
          currentTableName,
          if (isTableRename) tableName,
        },
        outDroppedChildIndexes: outDroppedChildIndexes,
      );

      if (isTableRename) {
        await _dataStore.applyTableRenameSideEffects(
          oldTableName: tableName,
          newTableName: currentTableName,
        );
      }

      final fkManager = _dataStore.foreignKeyManager;
      await fkManager?.updateSystemTableForTable(
        tableForSave,
        targetSchema,
      );

      if (isTableRename) {
        await _dataStore.cacheManager.invalidateCache(table);
        await _dataStore.cacheManager.invalidateCache(
          tableForSave,
          invalidateSchema: true,
        );
      }
      return currentTableName;
    } finally {
      if (keyMigrating) {
        unawaited(_dataStore.keyManager
            .startDeferredKeyMigrationWork()
            .catchError((_) {}, test: (e) => e is DbClosedException));
      }
      if (lockMgr != null) {
        for (final entry in acquiredLocks.entries.toList().reversed) {
          lockMgr.releaseExclusiveLock(entry.key, entry.value);
        }
      }
    }
  }

  /// Extract (oldName, newName) when [operation] renames a regular field or PK.
  ({String oldName, String newName})? _extractFieldRenamePair(
    MigrationOperation operation,
  ) {
    if (operation.type == MigrationType.renameField &&
        operation.fieldName != null &&
        operation.newName != null) {
      return (oldName: operation.fieldName!, newName: operation.newName!);
    }
    if (operation.type == MigrationType.setPrimaryKeyConfig) {
      final oldPk = operation.oldPrimaryKeyConfig;
      final newPk = operation.primaryKeyConfig;
      if (oldPk != null && newPk != null && oldPk.name != newPk.name) {
        return (oldName: oldPk.name, newName: newPk.name);
      }
    }
    return null;
  }

  Map<String, String> _buildFieldRenameHints(
    List<MigrationOperation> operations, {
    bool includePrimaryKey = true,
  }) {
    // oldFieldName -> newFieldName (compose multi-hop non-cyclic renames).
    final hints = <String, String>{};
    for (final operation in operations) {
      final ({String oldName, String newName})? pair;
      if (includePrimaryKey) {
        pair = _extractFieldRenamePair(operation);
      } else if (operation.type == MigrationType.renameField &&
          operation.fieldName != null &&
          operation.newName != null) {
        pair = (oldName: operation.fieldName!, newName: operation.newName!);
      } else {
        pair = null;
      }
      if (pair == null || pair.oldName == pair.newName) continue;

      String? matchedKey;
      List<String>? extraKeys;
      if (hints.isNotEmpty) {
        for (final entry in hints.entries) {
          if (entry.value == pair.oldName) {
            if (matchedKey == null) {
              matchedKey = entry.key;
            } else {
              (extraKeys ??= <String>[]).add(entry.key);
            }
          }
        }
      }
      if (matchedKey != null) {
        if (matchedKey == pair.newName) {
          hints.remove(matchedKey);
        } else {
          hints[matchedKey] = pair.newName;
        }
        if (extraKeys != null) {
          for (final k in extraKeys) {
            if (k == pair.newName) {
              hints.remove(k);
            } else {
              hints[k] = pair.newName;
            }
          }
        }
      } else if (!hints.containsKey(pair.oldName)) {
        hints[pair.oldName] = pair.newName;
      }
    }
    return hints;
  }

  List<MapEntry<String, String>> _buildOrderedFieldRenames(
    List<MigrationOperation> operations,
  ) {
    final renames = <MapEntry<String, String>>[];
    for (final operation in operations) {
      final pair = _extractFieldRenamePair(operation);
      if (pair != null) {
        renames.add(MapEntry<String, String>(pair.oldName, pair.newName));
      }
    }
    return renames;
  }

  /// Whether changing PK from [oldConfig] to [newConfig] alters key generation
  /// or physical ordering and therefore requires a full table rewrite.
  /// Pure PK field renames (same type and matcher) apply immediately without
  /// rewriting table or index B+Tree files.
  bool _isPrimaryKeyDataRewriteRequired(
    PrimaryKeyConfig oldConfig,
    PrimaryKeyConfig newConfig,
  ) {
    if (oldConfig.type != newConfig.type) {
      return true;
    }
    if (oldConfig.getMatcherType() != newConfig.getMatcherType()) {
      return true;
    }
    return false;
  }

  /// Update indexes, foreign keys, TTL, and capacity configs when a field
  /// (regular or primary key) is renamed inside [schema].
  TableSchema _propagateFieldRenameInSchema(
    TableSchema schema,
    String oldName,
    String newName,
  ) {
    if (oldName == newName) return schema;
    return schema.copyWith(
      indexes: schema.indexes.map((idx) {
        if (idx.fields.contains(oldName)) {
          return idx.copyWith(
            fields: idx.fields.map((f) => f == oldName ? newName : f).toList(),
          );
        }
        return idx;
      }).toList(),
      foreignKeys: schema.foreignKeys.map((fk) {
        if (fk.fields.contains(oldName)) {
          return fk.copyWith(
            fields: fk.fields.map((f) => f == oldName ? newName : f).toList(),
          );
        }
        return fk;
      }).toList(),
      ttlConfig: schema.ttlConfig?.sourceField == oldName
          ? schema.ttlConfig!.copyWith(sourceField: newName)
          : schema.ttlConfig,
      capacityConfig: schema.capacityConfig?.sourceField == oldName
          ? schema.capacityConfig!.copyWith(sourceField: newName)
          : schema.capacityConfig,
    );
  }

  /// old indexName/actualIndexName -> new name (for stable indexUid inheritance).
  Map<String, String> _buildIndexRenameHints(
    List<MigrationOperation> operations,
  ) {
    final hints = <String, String>{};
    for (final operation in operations) {
      if (operation.type == MigrationType.renameIndex &&
          operation.indexName != null &&
          operation.newName != null) {
        hints[operation.indexName!] = operation.newName!;
      }
    }
    return hints;
  }

  MigrationOperation? _findRenameOperation(
      List<MigrationOperation> operations) {
    for (final operation in operations) {
      if (operation.type == MigrationType.renameTable) {
        return operation;
      }
    }
    return null;
  }

  String resolveCurrentTableName(
      TableContext table, List<MigrationOperation> operations) {
    return _resolveCurrentTableName(table, operations);
  }

  String _resolveCurrentTableName(
      TableContext table, List<MigrationOperation> operations) {
    return _resolveCurrentTableNameFromName(table.tableName, operations);
  }

  /// Asynchronously clean up a migration backup file or directory
  void _cleanupMigrationBackup(String backupPath) {
    unawaited(() async {
      try {
        final isDir = await _dataStore.storage.existsDirectory(backupPath);
        final isFile =
            !isDir && await _dataStore.storage.existsFile(backupPath);

        if (isDir) {
          await _dataStore.storage.deleteDirectory(backupPath);
        } else if (isFile) {
          await _dataStore.storage.deleteFile(backupPath);
        }

        Logger.info('Cleaned up migration backup: $backupPath');
      } catch (e) {
        if (e is DbClosedException) return;
        // Just log warning, backup cleanup is non-critical
        Logger.warn('Failed to cleanup migration backup [$backupPath]',
            rawError: e);
      }
    }());
  }

  void _updatePendingTaskInMemory(MigrationTask task) {
    final index = _pendingTasks.indexWhere((t) => t.taskId == task.taskId);
    if (index >= 0) {
      _pendingTasks[index] = task;
    }
  }

  MigrationTask _updateTaskCheckpointForSpace(
    MigrationTask task,
    String spaceName,
    Uint8List checkpointKey,
  ) {
    final updated = task.upsertCheckpointKeyForSpace(spaceName, checkpointKey);
    _updatePendingTaskInMemory(updated);
    return updated;
  }

  Future<TableSchema?> _resolveOldSchemaSnapshot(MigrationTask task) async {
    if (task.oldSchemaSnapshot != null) {
      return task.oldSchemaSnapshot;
    }

    final renameOp = _findRenameOperation(task.operations);
    if (renameOp != null) {
      if (task.forceDataMigration ||
          _mayNeedDataRewriteWithoutSnapshot(task.operations)) {
        Logger.error(
          'Migration task [${task.taskId}] is missing an old schema snapshot for rename + data rewrite. Continuing would decode old records with the wrong layout.',
        );
        return null;
      }

      final currentSchema = await _dataStore.tableMetaManager
          ?.getTableSchemaByName(
              TableName(renameOp.newTableName ?? task.tableName));
      if (currentSchema != null) {
        Logger.warn(
          'Migration task [${task.taskId}] is missing an old schema snapshot for rename-only migration. Falling back to the current schema of ${currentSchema.name}.',
        );
      }
      return currentSchema;
    }

    if (!task.isSchemaUpdated) {
      final currentSchema = await _dataStore.tableMetaManager
          ?.getTableSchemaByName(TableName(task.tableName));
      if (currentSchema != null) {
        Logger.warn(
          'Migration task [${task.taskId}] is missing an old schema snapshot. Falling back to the current schema of ${task.tableName}.',
        );
      }
      return currentSchema;
    }

    Logger.error(
      'Migration task [${task.taskId}] is missing an old schema snapshot after schema update. In-place data rewrite cannot continue safely.',
    );
    return null;
  }

  bool _mayNeedDataRewriteWithoutSnapshot(List<MigrationOperation> operations) {
    for (final operation in operations) {
      switch (operation.type) {
        case MigrationType.modifyField:
          return true;
        case MigrationType.setPrimaryKeyConfig:
          final oldPk = operation.oldPrimaryKeyConfig;
          final newPk = operation.primaryKeyConfig;
          if (oldPk == null ||
              newPk == null ||
              _isPrimaryKeyDataRewriteRequired(oldPk, newPk)) {
            return true;
          }
          break;
        default:
          break;
      }
    }
    return false;
  }

  bool _specificIndexFieldMatches(IndexSchema index, IndexUid field) =>
      index.indexUid == field;

  IndexSchema _resolveSpecificIndexSchema(
    List<IndexSchema> allIndexes,
    IndexUid field,
  ) {
    for (final i in allIndexes) {
      if (_specificIndexFieldMatches(i, field)) return i;
    }
    return IndexSchema(indexName: field.value, fields: const []);
  }

  /// Resolve a task-owned IndexUid against live schema, then task snapshots.
  ///
  /// Engine vector rebuilds (v3/v4 indexOnly) may still list IndexUids from the
  /// pre-cutover snapshot after a newer schema task has already rewritten live
  /// meta. Falling back to the task snapshot keeps begin/endIndexBuild from
  /// being skipped -- skipping endIndexBuild leaves `ngh_old/` forever.
  IndexSchema _resolveSpecificIndexSchemaForTask(
    MigrationTask task,
    List<IndexSchema> liveIndexes,
    IndexUid field,
  ) {
    final fromLive = _resolveSpecificIndexSchema(liveIndexes, field);
    if (fromLive.indexUid.isNotEmpty) return fromLive;
    for (final schema in <TableSchema?>[
      task.targetSchemaSnapshot,
      task.oldSchemaSnapshot,
    ]) {
      if (schema == null) continue;
      final fromSnap =
          _resolveSpecificIndexSchema(schema.getAllIndexes(), field);
      if (fromSnap.indexUid.isNotEmpty) return fromSnap;
    }
    return IndexSchema(indexName: field.value, fields: const []);
  }

  void _markIndexRemoved(Set<String> removed, IndexSchema index) {
    if (index.indexUid.isNotEmpty) {
      removed.add(index.indexUid.value);
    }
    // Legacy aliases for persisted tasks that still reference logical names.
    removed.add(index.actualIndexName);
    final logicalName = index.indexName;
    if (logicalName != null && logicalName.isNotEmpty) {
      removed.add(logicalName);
    }
  }

  List<IndexUid> _calculateBuildingIndexes({
    required TableSchema? oldSchema,
    required TableSchema? targetSchema,
    required List<MigrationOperation> sortedOperations,
    required TableContext table,
  }) {
    final indexesToBuild = <IndexUid>[];

    if (oldSchema != null && targetSchema != null) {
      final fieldRenames = _buildFieldRenameHints(sortedOperations);

      final oldAllIndexes = <IndexSchema>[
        ...oldSchema.getAllIndexes(),
        ...?_dataStore.indexManager
            ?.getEngineManagedBtreeIndexes(table, oldSchema),
      ];

      final targetAllIndexes = <IndexSchema>[
        ...targetSchema.getAllIndexes(),
        ...?_dataStore.indexManager
            ?.getEngineManagedBtreeIndexes(table, targetSchema),
      ];

      // 1. Identify newly added or modified index definitions (including unique constraints, TTL, foreign keys)
      for (final newIdx in targetAllIndexes) {
        final newIdxUid = newIdx.indexUid;
        IndexSchema? oldIdx;

        // Prefer stable indexUid even when fields were renamed; fall back to
        // mapped field lists / explicit names.
        for (final oldIndex in oldAllIndexes) {
          if (oldIndex.indexUid.isNotEmpty &&
              newIdx.indexUid.isNotEmpty &&
              oldIndex.indexUid == newIdx.indexUid) {
            oldIdx = oldIndex;
            break;
          }
        }
        if (oldIdx == null && fieldRenames.isNotEmpty) {
          for (final oldIndex in oldAllIndexes) {
            final mappedOldFields =
                oldIndex.fields.map((f) => fieldRenames[f] ?? f).toList();
            final sameName = oldIndex.indexName != null &&
                newIdx.indexName != null &&
                oldIndex.indexName == newIdx.indexName;
            final sameFields =
                _areIndexFieldsEqual(mappedOldFields, newIdx.fields);
            if (sameName || sameFields) {
              oldIdx = oldIndex;
              break;
            }
          }
        }
        if (oldIdx == null) {
          for (final oldIndex in oldAllIndexes) {
            if (oldIndex.actualIndexName == newIdx.actualIndexName) {
              oldIdx = oldIndex;
              break;
            }
          }
        }

        if (oldIdx == null) {
          // Brand new index, must be physically built
          if (newIdxUid.isNotEmpty) {
            indexesToBuild.add(newIdxUid);
          }
        } else {
          // Existing index, check if its definition changed
          bool definitionChanged = false;
          final mappedOldFields =
              oldIdx.fields.map((f) => fieldRenames[f] ?? f).toList();

          if (mappedOldFields.length != newIdx.fields.length) {
            definitionChanged = true;
          } else {
            for (int i = 0; i < mappedOldFields.length; i++) {
              if (mappedOldFields[i] != newIdx.fields[i]) {
                definitionChanged = true;
                break;
              }
            }
          }

          // Check if any field in the index changed its data type
          bool typeChanged = false;
          for (final oldFieldName in oldIdx.fields) {
            final newFieldName = fieldRenames[oldFieldName] ?? oldFieldName;
            FieldSchema? oldField;
            for (final f in oldSchema.fields) {
              if (f.name == oldFieldName) {
                oldField = f;
                break;
              }
            }
            FieldSchema? targetField;
            for (final f in targetSchema.fields) {
              if (f.name == newFieldName) {
                targetField = f;
                break;
              }
            }
            if (oldField != null &&
                targetField != null &&
                oldField.type != targetField.type) {
              typeChanged = true;
              break;
            }
          }

          if (oldIdx.unique != newIdx.unique ||
              oldIdx.type != newIdx.type ||
              oldIdx.vectorConfig != newIdx.vectorConfig ||
              typeChanged) {
            definitionChanged = true;
          }

          if (definitionChanged && newIdxUid.isNotEmpty) {
            indexesToBuild.add(newIdxUid);
          }
        }
      }

      // 2. Identify indexes impacted by field type modifications
      for (final op in sortedOperations) {
        if (op.type == MigrationType.modifyField) {
          final fieldUpdate = op.fieldUpdate!;
          FieldSchema? oldField;
          for (final f in oldSchema.fields) {
            if (f.name == fieldUpdate.name) {
              oldField = f;
              break;
            }
          }
          if (oldField != null &&
              fieldUpdate.type != null &&
              oldField.type != fieldUpdate.type) {
            final newFieldName =
                fieldRenames[fieldUpdate.name] ?? fieldUpdate.name;
            // Rebuild all indexes referencing the modified field name
            for (final idx in targetAllIndexes) {
              if (idx.fields.contains(fieldUpdate.name) ||
                  idx.fields.contains(newFieldName)) {
                if (idx.indexUid.isNotEmpty) {
                  indexesToBuild.add(idx.indexUid);
                }
              }
            }
          }
        }
      }
    }

    return indexesToBuild.toSet().toList();
  }

  bool _needDataMigration(
    List<MigrationOperation> operations,
    TableSchema? oldSchema, {
    TableSchema? targetSchema,
  }) {
    if (oldSchema == null) return false;
    for (final operation in operations) {
      if (operation.type == MigrationType.promoteFieldToPrimaryKey) {
        return true;
      }
      if (operation.type == MigrationType.addField) {
        // Capacity/TTL sourceField only: engine-owned implicits need defaults
        // materialised or their index stays empty. Explicit / unique / FK
        // indexes stay index-only (caller owns backfill semantics).
        // Rebuild scope stays limited via specificIndexUids.
        //
        // Runtime [updateSchema] often omits [targetSchema] - also detect
        // sourceField from sibling setTtlConfig / setCapacityConfig ops.
        final field = operation.field;
        if (field != null &&
            _addedFieldNeedsSourceDefaultMaterialize(
              field,
              operations: operations,
              targetSchema: targetSchema,
              oldSchema: oldSchema,
            )) {
          return true;
        }
      }
      if (operation.type == MigrationType.setTableTtlConfig) {
        // Attaching/changing an explicit sourceField must rewrite rows when
        // defaults may be missing (new column, cross-task addField without
        // materialize, or grandfather -> explicit). Same sourceField + ttlMs
        // only -> index/schema metadata, no rewrite.
        if (_ttlOrCapacitySourceAttachNeedsRewrite(
          newSourceField: operation.ttlConfig?.sourceField,
          oldSourceField: operation.oldTtlConfig?.sourceField ??
              oldSchema.ttlConfig?.sourceField,
          oldHadConfig:
              operation.oldTtlConfig != null || oldSchema.ttlConfig != null,
          oldSchema: oldSchema,
          operations: operations,
        )) {
          return true;
        }
      }
      if (operation.type == MigrationType.setTableCapacityConfig) {
        final cap = operation.capacityConfig;
        if (cap != null &&
            (cap.policy == CapacityEvictionPolicy.lru ||
                cap.needsFifoSourceFieldIndex(
                    oldSchema.primaryKeyConfig.type)) &&
            _ttlOrCapacitySourceAttachNeedsRewrite(
              newSourceField: cap.sourceField,
              oldSourceField: operation.oldCapacityConfig?.sourceField ??
                  oldSchema.capacityConfig?.sourceField,
              oldHadConfig: operation.oldCapacityConfig != null ||
                  oldSchema.capacityConfig != null,
              oldSchema: oldSchema,
              operations: operations,
            )) {
          return true;
        }
      }
      if (operation.type == MigrationType.modifyField) {
        // Only migrate data if field definition changes affect storage or constraints
        final update = operation.fieldUpdate!;
        final oldField = oldSchema.fields.cast<FieldSchema?>().firstWhere(
              (f) => f?.name == update.name,
              orElse: () => null,
            );

        if (oldField != null) {
          // 1. Type change requires migration
          if (update.type != null && oldField.type != update.type) {
            return true;
          }
          // 2. Nullable -> Non-nullable requires migration (to fill defaults)
          if (oldField.nullable && update.nullable == false) {
            return true;
          }
          // 3. Length constraints requires migration
          if (update.maxLength != null &&
              (oldField.maxLength == null ||
                  update.maxLength! < oldField.maxLength!)) {
            return true;
          }
          if (update.minLength != null &&
              (oldField.minLength == null ||
                  update.minLength! > oldField.minLength!)) {
            return true;
          }
          // 4. Value range constraints requires migration
          if (update.minValue != null &&
              (oldField.minValue == null ||
                  update.minValue! > oldField.minValue!)) {
            return true;
          }
          if (update.maxValue != null &&
              (oldField.maxValue == null ||
                  update.maxValue! < oldField.maxValue!)) {
            return true;
          }
        }
      } else if (operation.type == MigrationType.setPrimaryKeyConfig) {
        final newConfig = operation.primaryKeyConfig;
        final oldConfig =
            operation.oldPrimaryKeyConfig ?? oldSchema.primaryKeyConfig;
        if (newConfig != null &&
            _isPrimaryKeyDataRewriteRequired(oldConfig, newConfig)) {
          return true;
        }
      }
    }
    return false;
  }

  /// True when an added field is a TTL/capacity `sourceField` that must be
  /// materialised with defaults (otherwise the new index stays empty).
  bool _addedFieldNeedsSourceDefaultMaterialize(
    FieldSchema field, {
    required List<MigrationOperation> operations,
    TableSchema? targetSchema,
    TableSchema? oldSchema,
  }) {
    final hasDefault = field.defaultValue != null ||
        field.defaultValueType != DefaultValueType.none;
    if (!hasDefault) return false;

    if (targetSchema != null &&
        _fieldIsCapacityOrTtlSource(field.name, targetSchema)) {
      return true;
    }

    final pkType = targetSchema?.primaryKeyConfig.type ??
        oldSchema?.primaryKeyConfig.type ??
        PrimaryKeyType.sequential;

    // Runtime updateSchema: infer from sibling ops in this task.
    for (final op in operations) {
      if (op.type == MigrationType.setTableTtlConfig) {
        final src = op.ttlConfig?.sourceField;
        if (src != null && src.isNotEmpty && src == field.name) {
          return true;
        }
      }
      if (op.type == MigrationType.setTableCapacityConfig) {
        final cap = op.capacityConfig;
        final src = cap?.sourceField;
        if (cap != null &&
            src != null &&
            src.isNotEmpty &&
            src == field.name &&
            (cap.policy == CapacityEvictionPolicy.lru ||
                cap.needsFifoSourceFieldIndex(pkType))) {
          return true;
        }
      }
    }
    return false;
  }

  bool _fieldIsCapacityOrTtlSource(String fieldName, TableSchema schema) {
    final ttl = schema.ttlConfig;
    if (ttl != null) {
      final ttlSource = ttl.sourceField;
      if (ttlSource != null && ttlSource.isNotEmpty && fieldName == ttlSource) {
        return true;
      }
    }

    final capacity = schema.capacityConfig;
    if (capacity != null) {
      final capSource = capacity.sourceField;
      if (capSource != null &&
          capSource.isNotEmpty &&
          fieldName == capSource &&
          (capacity.policy == CapacityEvictionPolicy.lru ||
              capacity
                  .needsFifoSourceFieldIndex(schema.primaryKeyConfig.type))) {
        return true;
      }
    }
    return false;
  }

  /// Whether attaching/changing an explicit [newSourceField] needs row rewrite.
  ///
  /// - Field absent from old schema / added in this task rewrite (defaults).
  /// - First enable or grandfather-explicit / sourceField rename - rewrite
  ///   (cross-task `addField` without materialize otherwise leaves empty index).
  /// - Same explicit sourceField already in use - no rewrite.
  bool _ttlOrCapacitySourceAttachNeedsRewrite({
    required String? newSourceField,
    required String? oldSourceField,
    required bool oldHadConfig,
    required TableSchema oldSchema,
    required List<MigrationOperation> operations,
  }) {
    if (newSourceField == null || newSourceField.isEmpty) return false;

    final existsInOld = oldSchema.fields.any((f) => f.name == newSourceField);
    final addedHere = operations.any((op) =>
        op.type == MigrationType.addField && op.field?.name == newSourceField);
    if (!existsInOld || addedHere) return true;

    final oldSrc = (oldSourceField == null || oldSourceField.isEmpty)
        ? null
        : oldSourceField;
    final oldImplicit = !oldHadConfig || oldSrc == null;
    if (oldImplicit) return true;
    return oldSrc != newSourceField;
  }

  bool _needRuntimeRecordBridge(
    List<MigrationOperation> operations,
    TableSchema? oldSchema,
  ) {
    if (_needDataMigration(operations, oldSchema)) {
      return true;
    }

    for (final operation in operations) {
      if (_extractFieldRenamePair(operation) != null) {
        return true;
      }
      switch (operation.type) {
        case MigrationType.addField:
        case MigrationType.removeField:
        case MigrationType.renameTable:
          return true;
        default:
          break;
      }
    }
    return false;
  }

  /// True when modifyField may clamp/default existing row values during rewrite.
  bool _operationsMayAdjustFieldValues(List<MigrationOperation> operations) {
    for (final op in operations) {
      if (op.type != MigrationType.modifyField) continue;
      final u = op.fieldUpdate;
      if (u == null) continue;
      if (u.type != null) return true;
      if (u.nullable == false) return true;
      if (u.isExplicitlySet('minValue') ||
          u.isExplicitlySet('maxValue') ||
          u.isExplicitlySet('minLength') ||
          u.isExplicitlySet('maxLength')) {
        return true;
      }
    }
    return false;
  }

  /// Resolve referenced parent tables' renamed fields strictly on demand when
  /// a child FK changed `referencedFields` before its parent was compared.
  Future<void> _prepareMissingRefFieldRenamesForForeignKeys(
    TableSchema oldSchema,
    TableSchema newSchema,
    Map<String, String> fieldRenames, {
    required Map<String, Map<String, String>> renamedRefFieldsByTable,
    required Future<void> Function(String refTableName)
        onResolveRefFieldRenames,
  }) async {
    for (final newFk in newSchema.foreignKeys) {
      final refName = newFk.referencedTable;
      if (renamedRefFieldsByTable.containsKey(refName)) {
        continue;
      }
      var hasRefFieldMismatch = false;
      for (final oldFk in oldSchema.foreignKeys) {
        if (oldFk.referencedTable != refName) continue;
        final mappedFields = fieldRenames.isEmpty
            ? oldFk.fields
            : oldFk.fields
                .map((f) => fieldRenames[f] ?? f)
                .toList(growable: false);
        if (oldFk.actualName == newFk.actualName ||
            _areFieldListsEqual(mappedFields, newFk.fields)) {
          if (!_areFieldListsEqual(
              oldFk.referencedFields, newFk.referencedFields)) {
            hasRefFieldMismatch = true;
            break;
          }
        }
      }
      if (hasRefFieldMismatch) {
        await onResolveRefFieldRenames(refName);
      }
    }
  }

  /// Compare schemas and generate operations
  Future<List<MigrationOperation>> _compareSchemasAndGenerateOperations(
      TableSchema oldSchema, TableSchema newSchema,
      {Map<String, String> renamedTableTargets = const {},
      Map<String, Map<String, String>> renamedRefFieldsByTable = const {},
      Future<void> Function(String refTableName)?
          onResolveRefFieldRenames}) async {
    final normalizedOldSchema = _normalizeSchemaForRenameAwareComparison(
      oldSchema,
      renamedTableTargets,
    );
    final normalizedNewSchema = _normalizeSchemaForRenameAwareComparison(
      newSchema,
      renamedTableTargets,
    );

    if (oldSchema.isGlobal != newSchema.isGlobal) {
      final tableName = newSchema.name;
      final recordCount = await _dataStore.tableDataManager.getTableRecordCount(
        await _requireTableContextByUid(oldSchema.tableUid),
      );

      if (recordCount != 0) {
        Logger.warn(
          'Attempted to change "isGlobal" for table $tableName with existing data (recordCount=$recordCount). '
          'This requires complex data migration between spaces and the global scope and is therefore rejected.',
        );
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaSpaceMismatch,
            message:
                'Changing the "isGlobal" property (from ${oldSchema.isGlobal} to ${newSchema.isGlobal}) for an existing table ($tableName) with existing data is not supported. '
                'Please perform the data migration manually, or clear the table before changing "isGlobal".',
            tableName: tableName,
            wrongValue: {
              'oldIsGlobal': oldSchema.isGlobal,
              'newIsGlobal': newSchema.isGlobal,
              'recordCount': recordCount,
            },
          )
        ]);
      }

      Logger.info(
        'Table $tableName has no data (recordCount=0), allowing "isGlobal" change '
        'from ${oldSchema.isGlobal} to ${newSchema.isGlobal}.',
      );
    }
    final operations = <MigrationOperation>[];

    // Prefer promote detection before field/PK diffs to avoid mis-splitting
    // into removeField + setPrimaryKeyConfig (which non-empty tables reject).
    final promoteDetection = detectPromoteFieldToPrimaryKey(
      normalizedOldSchema,
      normalizedNewSchema,
    );
    if (promoteDetection != null) {
      operations.add(buildPromoteOperation(
        oldSchema: normalizedOldSchema,
        detection: promoteDetection,
      ));
    }

    // Check field changes
    await _compareFields(normalizedOldSchema, normalizedNewSchema, operations);

    // check primary key config change (skipped when promote already captured it)
    if (promoteDetection == null &&
        _isPrimaryKeyConfigChanged(normalizedOldSchema, normalizedNewSchema)) {
      operations.add(MigrationOperation(
        type: MigrationType.setPrimaryKeyConfig,
        primaryKeyConfig: newSchema.primaryKeyConfig,
        oldPrimaryKeyConfig: oldSchema.primaryKeyConfig,
      ));
    }

    // Drop redundant removeField for the promoted source field.
    if (promoteDetection != null) {
      final sourceName = promoteDetection.sourceField.name;
      operations.removeWhere((op) =>
          op.type == MigrationType.removeField && op.fieldName == sourceName);
      // Unique index solely on the promoted field is subsumed by new PK.
      operations.removeWhere((op) =>
          op.type == MigrationType.removeIndex &&
          ((op.fields != null &&
                  op.fields!.length == 1 &&
                  op.fields!.first == sourceName) ||
              (op.index != null &&
                  op.index!.fields.length == 1 &&
                  op.index!.fields.first == sourceName)));
    }

    if (_isTtlConfigChanged(
      normalizedOldSchema.ttlConfig,
      normalizedNewSchema.ttlConfig,
    )) {
      operations.add(MigrationOperation(
        type: MigrationType.setTableTtlConfig,
        ttlConfig: newSchema.ttlConfig,
        oldTtlConfig: oldSchema.ttlConfig,
      ));
    }

    if (_isCapacityConfigChanged(
      normalizedOldSchema.capacityConfig,
      normalizedNewSchema.capacityConfig,
    )) {
      operations.add(MigrationOperation(
        type: MigrationType.setTableCapacityConfig,
        capacityConfig: newSchema.capacityConfig,
        oldCapacityConfig: oldSchema.capacityConfig,
      ));
    }

    // Check indexes changes
    _compareIndexes(normalizedOldSchema, normalizedNewSchema, operations);

    final Map<String, String>? fkFieldRenames =
        (normalizedOldSchema.foreignKeys.isNotEmpty ||
                normalizedNewSchema.foreignKeys.isNotEmpty)
            ? _buildFieldRenameHints(operations)
            : null;

    if (onResolveRefFieldRenames != null &&
        normalizedOldSchema.foreignKeys.isNotEmpty &&
        normalizedNewSchema.foreignKeys.isNotEmpty) {
      await _prepareMissingRefFieldRenamesForForeignKeys(
        normalizedOldSchema,
        normalizedNewSchema,
        fkFieldRenames!,
        renamedRefFieldsByTable: renamedRefFieldsByTable,
        onResolveRefFieldRenames: onResolveRefFieldRenames,
      );
    }

    // Check foreign key changes
    _compareForeignKeys(
      normalizedOldSchema,
      normalizedNewSchema,
      operations,
      renamedRefFieldsByTable: renamedRefFieldsByTable,
      fieldRenamesOverride: fkFieldRenames,
    );

    return operations;
  }

  TableSchema _normalizeSchemaForRenameAwareComparison(
    TableSchema schema,
    Map<String, String> renamedTableTargets,
  ) {
    if (renamedTableTargets.isEmpty || schema.foreignKeys.isEmpty) {
      return schema;
    }

    var changed = false;
    final normalizedForeignKeys = schema.foreignKeys.map((fk) {
      final renamedTarget = renamedTableTargets[fk.referencedTable];
      if (renamedTarget == null || renamedTarget == fk.referencedTable) {
        return fk;
      }
      changed = true;
      return fk.copyWith(referencedTable: renamedTarget);
    }).toList(growable: false);

    if (!changed) {
      return schema;
    }

    return schema.copyWith(foreignKeys: normalizedForeignKeys);
  }

  /// check primary key config change (compare detailed config instead of only type)
  bool _isPrimaryKeyConfigChanged(
      TableSchema oldSchema, TableSchema newSchema) {
    // check added properties change
    // 1. check primary key field name change
    if (oldSchema.primaryKeyConfig.name != newSchema.primaryKeyConfig.name) {
      Logger.info(
        'Primary key name change detected: ${oldSchema.primaryKeyConfig.name} -> ${newSchema.primaryKeyConfig.name}',
      );
      return true;
    }

    // 2. check primary key ordered change
    if (oldSchema.primaryKeyConfig.isOrdered !=
        newSchema.primaryKeyConfig.isOrdered) {
      Logger.info(
        'Primary key ordering change detected: ${oldSchema.primaryKeyConfig.isOrdered} -> ${newSchema.primaryKeyConfig.isOrdered}',
      );
      return true;
    }

    // check primary key generation type change
    if (oldSchema.primaryKeyConfig.type != newSchema.primaryKeyConfig.type) {
      return true;
    }

    // if both are sequential increment mode, check detailed config
    if (oldSchema.primaryKeyConfig.type == PrimaryKeyType.sequential &&
        newSchema.primaryKeyConfig.type == PrimaryKeyType.sequential) {
      final oldConfig = oldSchema.primaryKeyConfig.sequentialConfig;
      final newConfig = newSchema.primaryKeyConfig.sequentialConfig;

      // special handling: if one is null but the other is not null
      if ((oldConfig == null) != (newConfig == null)) {
        // if old config is default config and new config is null, consider as same
        if (newConfig == null &&
            oldConfig != null &&
            oldConfig.initialValue == 1 &&
            oldConfig.increment == 1 &&
            !oldConfig.useRandomIncrement) {
          return false; // consider as no change
        }
        // if new config is default config and old config is null, consider as same
        if (oldConfig == null &&
            newConfig != null &&
            newConfig.initialValue == 1 &&
            newConfig.increment == 1 &&
            !newConfig.useRandomIncrement) {
          return false; // consider as no change
        }
        return true;
      }

      // if both are not null, compare detailed config
      if (oldConfig != null && newConfig != null) {
        if (oldConfig.initialValue != newConfig.initialValue ||
            oldConfig.increment != newConfig.increment ||
            oldConfig.useRandomIncrement != newConfig.useRandomIncrement) {
          return true;
        }
      }
    }

    // if both are timestamp based type, no need to compare detailed config
    if ((oldSchema.primaryKeyConfig.type == PrimaryKeyType.timestampBased ||
                oldSchema.primaryKeyConfig.type ==
                    PrimaryKeyType.datePrefixed) &&
            (newSchema.primaryKeyConfig.type == PrimaryKeyType.timestampBased ||
                newSchema.primaryKeyConfig.type ==
                    PrimaryKeyType.datePrefixed) ||
        (oldSchema.primaryKeyConfig.type == PrimaryKeyType.shortCode ||
            newSchema.primaryKeyConfig.type == PrimaryKeyType.shortCode)) {
      // if timestamp based type changed to date prefixed type, or vice versa, consider as change
      return oldSchema.primaryKeyConfig.type != newSchema.primaryKeyConfig.type;
    }

    // all conditions are not met, config is not changed
    return false;
  }

  bool _isTtlConfigChanged(TableTtlConfig? oldTtl, TableTtlConfig? newTtl) {
    if (identical(oldTtl, newTtl)) return false;
    if (oldTtl == null || newTtl == null) return oldTtl != newTtl;

    final oldSource =
        (oldTtl.sourceField == null || oldTtl.sourceField!.isEmpty)
            ? null
            : oldTtl.sourceField;
    final newSource =
        (newTtl.sourceField == null || newTtl.sourceField!.isEmpty)
            ? null
            : newTtl.sourceField;

    return oldTtl.ttlMs != newTtl.ttlMs || oldSource != newSource;
  }

  bool _isCapacityConfigChanged(
    TableCapacityConfig? oldCapacity,
    TableCapacityConfig? newCapacity,
  ) {
    return !_areCapacityConfigsEqual(oldCapacity, newCapacity);
  }

  /// Compare fields and generate operations
  Future<void> _compareFields(
    TableSchema oldSchema,
    TableSchema newSchema,
    List<MigrationOperation> operations,
  ) async {
    // check added fields
    for (var newField in newSchema.fields) {
      if (!oldSchema.fields.any((f) => f.name == newField.name)) {
        operations.add(MigrationOperation(
          type: MigrationType.addField,
          field: newField,
        ));
        continue;
      }

      // check modified fields
      final oldField = oldSchema.fields.firstWhere(
        (f) => f.name == newField.name,
      );
      if (_isFieldModified(oldField, newField)) {
        // Add check for dangerous type conversions before adding the operation
        if (oldField.type != newField.type) {
          _preventDangerousTypeConversion(oldField, newField);
        }

        if (!SystemTable.isSystemTable(newSchema.name)) {
          Logger.info(
            'Table ${newSchema.name}, field ${newField.name} has been modified',
          );
        }
        operations.add(MigrationOperation(
          type: MigrationType.modifyField,
          fieldUpdate: FieldSchemaUpdate(
            name: newField.name,
            type: newField.type,
            nullable: newField.nullable,
            defaultValue: newField.defaultValue,
            unique: newField.unique,
            comment: newField.comment,
            minLength: newField.minLength,
            maxLength: newField.maxLength,
            minValue: newField.minValue,
            maxValue: newField.maxValue,
            defaultValueType: newField.defaultValueType,
            fieldId: newField.fieldId,
            vectorConfig: newField.vectorConfig,
          ),
        ));
      }
    }

    // Check for removed fields
    for (var oldField in oldSchema.fields) {
      if (!newSchema.fields.any((f) => f.name == oldField.name)) {
        operations.add(MigrationOperation(
          type: MigrationType.removeField,
          fieldName: oldField.name,
        ));
      }
    }

    // Check for renamed fields
    await _detectRenamedFields(oldSchema, newSchema, operations);
  }

  /// Compare effective indexes (explicit + implicit) and generate operations.
  ///
  /// Always diffs [TableSchema.getAllIndexes] - never `indexes` alone - so
  /// FieldSchema.unique / createIndex / TTL / FK implicits and IndexSchema
  /// representation swaps do not spuriously add/remove/rebuild.
  void _compareIndexes(
    TableSchema oldSchema,
    TableSchema newSchema,
    List<MigrationOperation> operations,
  ) {
    final oldIndexes = oldSchema.getAllIndexes();
    final newIndexes = newSchema.getAllIndexes();

    final fieldRenames = _buildFieldRenameHints(operations);

    // First mark all old effective indexes as to be removed
    final indexesToRemove = List<IndexSchema>.from(oldIndexes);

    // Check for added and modified indexes
    for (var newIndex in newIndexes) {
      // Prefer uid / same unique+type over fields-only match so a unique and
      // a non-unique index on the same columns are not paired incorrectly.
      IndexSchema? matchedOldIndex;
      IndexSchema? fieldsOnlyMatch;

      for (var oldIndex in indexesToRemove) {
        final mappedOldFields =
            oldIndex.fields.map((f) => fieldRenames[f] ?? f).toList();
        final mappedOldIndex = oldIndex.copyWith(fields: mappedOldFields);

        if (!_areEffectiveIndexesSame(mappedOldIndex, newIndex)) {
          continue;
        }
        if (oldIndex.indexUid.isNotEmpty &&
            newIndex.indexUid.isNotEmpty &&
            oldIndex.indexUid == newIndex.indexUid) {
          matchedOldIndex = oldIndex;
          break;
        }
        if (mappedOldIndex.unique == newIndex.unique &&
            mappedOldIndex.type == newIndex.type) {
          matchedOldIndex = oldIndex;
          break;
        }
        fieldsOnlyMatch ??= oldIndex;
      }
      matchedOldIndex ??= fieldsOnlyMatch;

      if (matchedOldIndex == null) {
        // No matching old effective index - truly new (incl. new implicits).
        operations.add(MigrationOperation(
          type: MigrationType.addIndex,
          index: newIndex,
        ));
      } else {
        // Defense: IndexSchema(unique) -> FieldSchema.unique representation
        // swap must not emit modifyIndex(unique:false) churn. getAllIndexes
        // already upgrades Field.unique onto single-field indexes, so this
        // mainly covers odd intermediate snapshots.
        final mappedOldFields = matchedOldIndex.fields
            .map((f) => fieldRenames[f] ?? f)
            .toList(growable: false);
        if (_isUniqueRelocatedFromIndexToField(
          oldIndex: matchedOldIndex,
          mappedOldFields: mappedOldFields,
          newIndex: newIndex,
          newSchema: newSchema,
        )) {
          indexesToRemove.remove(matchedOldIndex);
          continue;
        }

        // Found matching old index, remove from to-be-deleted list
        indexesToRemove.remove(matchedOldIndex);

        // Check if rename is needed
        if (matchedOldIndex.actualIndexName != newIndex.actualIndexName) {
          operations.add(MigrationOperation(
            type: MigrationType.renameIndex,
            indexName: matchedOldIndex.actualIndexName,
            newName: newIndex.actualIndexName,
            fields: newIndex.fields,
          ));

          // After rename, it might also be modified (e.g. type changed)
          if (matchedOldIndex.unique != newIndex.unique ||
              matchedOldIndex.type != newIndex.type ||
              matchedOldIndex.vectorConfig != newIndex.vectorConfig ||
              (matchedOldIndex.textConfig ?? TextIndexConfig.defaultConfig) !=
                  (newIndex.textConfig ?? TextIndexConfig.defaultConfig)) {
            operations.add(MigrationOperation(
              type: MigrationType.modifyIndex,
              indexName: newIndex.actualIndexName, // It will be renamed first
              index: newIndex,
              fields: newIndex.fields,
              unique: newIndex.unique,
            ));
          }
        }
        // Check if modification is needed (no rename). Compare fields after
        // applying rename map so field-only renames do not become modifyIndex.
        else if (_isIndexModified(matchedOldIndex, newIndex,
            fieldRenames: fieldRenames)) {
          operations.add(MigrationOperation(
            type: MigrationType.modifyIndex,
            indexName: matchedOldIndex.actualIndexName,
            index: newIndex,
            fields: newIndex.fields,
            unique: newIndex.unique,
          ));
        }
      }
    }

    // Handle indexes that need to be removed
    for (var indexToRemove in indexesToRemove) {
      final mappedFields = indexToRemove.fields
          .map((f) => fieldRenames[f] ?? f)
          .toList(growable: false);
      // Unique still enforced on new schema (Field.unique or remaining
      // single-field unique index) - keep for indexUid inheritance.
      if (indexToRemove.unique &&
          mappedFields.length == 1 &&
          _hasSingleFieldUniqueConstraint(newSchema, mappedFields.first)) {
        continue;
      }

      if (!SystemTable.isSystemTable(oldSchema.name)) {
        Logger.info(
          'Detected index to be removed: ${indexToRemove.actualIndexName}, fields: ${indexToRemove.fields.join(", ")}',
        );
      }

      operations.add(MigrationOperation(
        type: MigrationType.removeIndex,
        indexName: indexToRemove
            .actualIndexName, // Use actualIndexName instead of indexName
        fields: indexToRemove
            .fields, // Also provide field list for more reliable matching
      ));
    }
  }

  /// True when a single-field unique IndexSchema is being replaced by
  /// [FieldSchema.unique] on the same field (uniqueness unchanged).
  bool _isUniqueRelocatedFromIndexToField({
    required IndexSchema oldIndex,
    required List<String> mappedOldFields,
    required IndexSchema newIndex,
    required TableSchema newSchema,
  }) {
    if (!oldIndex.unique || newIndex.unique) return false;
    if (mappedOldFields.length != 1 || newIndex.fields.length != 1) {
      return false;
    }
    if (mappedOldFields.first != newIndex.fields.first) return false;
    return _hasSingleFieldUniqueConstraint(newSchema, newIndex.fields.first);
  }

  /// Match effective indexes: prefer stable [IndexUid], then name/fields.
  bool _areEffectiveIndexesSame(IndexSchema a, IndexSchema b) {
    if (a.indexUid.isNotEmpty &&
        b.indexUid.isNotEmpty &&
        a.indexUid == b.indexUid) {
      return true;
    }
    return _areIndexesSame(a, b);
  }

  /// Check if two indexes are the same
  bool _areIndexesSame(IndexSchema a, IndexSchema b) {
    if (a.indexName != null &&
        b.indexName != null &&
        a.indexName == b.indexName) {
      return true;
    }
    return _areIndexFieldsEqual(a.fields, b.fields);
  }

  /// Compare two index field lists with order preserved.
  bool _areIndexFieldsEqual(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  bool _areFieldListsEqual(List<String> a, List<String> b) {
    return _areIndexFieldsEqual(a, b);
  }

  /// Check if index is modified
  bool _isIndexModified(
    IndexSchema oldIndex,
    IndexSchema newIndex, {
    Map<String, String> fieldRenames = const {},
  }) {
    // Note: logical indexName change is handled by MigrationType.renameIndex
    // (schema only). Physical reconciliation uses stable [IndexUid].
    // ModifyIndex causes a full rebuild (drop + recreate), so it should only trigger
    // if structural configuration (unique, type, vector config, or fields) changes.
    final mappedOldFields = fieldRenames.isEmpty
        ? oldIndex.fields
        : oldIndex.fields
            .map((f) => fieldRenames[f] ?? f)
            .toList(growable: false);
    // Note: textConfig updates persist schema metadata via modifyIndex so
    // subsequent writes/queries use the new setting immediately, while
    // physical rebuild detection intentionally skips textConfig-only changes.
    return oldIndex.unique != newIndex.unique ||
        oldIndex.type != newIndex.type ||
        oldIndex.vectorConfig != newIndex.vectorConfig ||
        (oldIndex.textConfig ?? TextIndexConfig.defaultConfig) !=
            (newIndex.textConfig ?? TextIndexConfig.defaultConfig) ||
        !_areIndexFieldsEqual(mappedOldFields, newIndex.fields);
  }

  /// Compare foreign keys and generate operations
  ///
  /// Foreign key change rules:
  /// - **Allowed to modify**: onDelete, onUpdate, enabled, autoCreateIndex, comment
  /// - **Not allowed to modify**: fields, referencedTable, referencedFields
  ///   (These are core definitions. If changed, must remove old FK and add new FK)
  /// - Local field renames on FK columns are not core changes (map via rename ops).
  void _compareForeignKeys(
    TableSchema oldSchema,
    TableSchema newSchema,
    List<MigrationOperation> operations, {
    Map<String, Map<String, String>> renamedRefFieldsByTable = const {},
    Map<String, String>? fieldRenamesOverride,
  }) {
    final fieldRenames =
        fieldRenamesOverride ?? _buildFieldRenameHints(operations);
    // First mark all old foreign keys as to be removed
    final foreignKeysToRemove =
        List<ForeignKeySchema>.from(oldSchema.foreignKeys);

    List<String> mapReferencedFields(
        ForeignKeySchema oldFk, ForeignKeySchema newFk) {
      final refRenames = renamedRefFieldsByTable[newFk.referencedTable] ??
          renamedRefFieldsByTable[oldFk.referencedTable];
      if (refRenames == null || refRenames.isEmpty) {
        return oldFk.referencedFields;
      }
      return oldFk.referencedFields
          .map((f) => refRenames[f] ?? f)
          .toList(growable: false);
    }

    // Check for added and modified foreign keys
    for (var newFk in newSchema.foreignKeys) {
      // Try to find matching foreign key in old schema by name, then by
      // rename-mapped fields (auto-generated names change with field renames).
      ForeignKeySchema? matchedOldFk;

      for (var oldFk in foreignKeysToRemove) {
        if (oldFk.actualName == newFk.actualName) {
          matchedOldFk = oldFk;
          break;
        }
      }
      if (matchedOldFk == null &&
          (fieldRenames.isNotEmpty || renamedRefFieldsByTable.isNotEmpty)) {
        for (var oldFk in foreignKeysToRemove) {
          final mappedFields = oldFk.fields
              .map((f) => fieldRenames[f] ?? f)
              .toList(growable: false);
          final mappedRefFields = mapReferencedFields(oldFk, newFk);
          if (_areFieldListsEqual(mappedFields, newFk.fields) &&
              oldFk.referencedTable == newFk.referencedTable &&
              _areFieldListsEqual(mappedRefFields, newFk.referencedFields)) {
            matchedOldFk = oldFk;
            break;
          }
        }
      }

      if (matchedOldFk == null) {
        // No matching old foreign key found, this is a new foreign key
        operations.add(MigrationOperation(
          type: MigrationType.addForeignKey,
          foreignKey: newFk,
        ));
      } else {
        // Found matching old foreign key, remove from to-be-deleted list
        foreignKeysToRemove.remove(matchedOldFk);

        // Check if modification is needed
        // Core definitions (fields, referencedTable, referencedFields) cannot be modified
        // If they change, we must remove old FK and add new FK
        final mappedOldFields = matchedOldFk.fields
            .map((f) => fieldRenames[f] ?? f)
            .toList(growable: false);
        final mappedRefFields = mapReferencedFields(matchedOldFk, newFk);
        final coreDefinitionChanged =
            !_areFieldListsEqual(mappedOldFields, newFk.fields) ||
                matchedOldFk.referencedTable != newFk.referencedTable ||
                !_areFieldListsEqual(mappedRefFields, newFk.referencedFields);

        if (coreDefinitionChanged) {
          // Core definition changed - this is a breaking change that requires manual handling
          // Throwing exception to warn developer that this requires data migration
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaForeignKey,
              message:
                  'Foreign key core definition change detected for ${matchedOldFk.actualName} in table ${oldSchema.name}. '
                  'Core definitions (fields, referencedTable, referencedFields) cannot be automatically modified. '
                  'This is a breaking change that may cause data inconsistency.\n'
                  'Old definition: fields=${matchedOldFk.fields}, referencedTable=${matchedOldFk.referencedTable}, referencedFields=${matchedOldFk.referencedFields}\n'
                  'New definition: fields=${newFk.fields}, referencedTable=${newFk.referencedTable}, referencedFields=${newFk.referencedFields}\n'
                  'Please handle this manually:\n'
                  '1. Remove the old foreign key: db.schema("${oldSchema.name}").removeForeignKey("${matchedOldFk.actualName}")\n'
                  '2. Ensure data integrity (check for orphaned records, update data if needed)\n'
                  '3. Add the new foreign key: db.schema("${oldSchema.name}").addForeignKey(...)',
              tableName: oldSchema.name,
              field: matchedOldFk.fields.join(','),
              wrongValue: {
                'oldFk': {
                  'fields': matchedOldFk.fields,
                  'referencedTable': matchedOldFk.referencedTable,
                  'referencedFields': matchedOldFk.referencedFields,
                },
                'newFk': {
                  'fields': newFk.fields,
                  'referencedTable': newFk.referencedTable,
                  'referencedFields': newFk.referencedFields,
                }
              },
            )
          ]);
        } else {
          // Only non-core properties changed - can modify.
          // Auto-generated FK names that follow renamed fields are absorbed by
          // the target schema snapshot; no separate rename op is required.
          final needsModification = matchedOldFk.onDelete != newFk.onDelete ||
              matchedOldFk.onUpdate != newFk.onUpdate ||
              matchedOldFk.enabled != newFk.enabled ||
              matchedOldFk.autoCreateIndex != newFk.autoCreateIndex ||
              matchedOldFk.comment != newFk.comment;

          if (needsModification) {
            operations.add(MigrationOperation(
              type: MigrationType.modifyForeignKey,
              foreignKey: newFk,
              oldForeignKey: matchedOldFk,
            ));
          }
        }
      }
    }

    // Handle foreign keys that need to be removed
    for (var fkToRemove in foreignKeysToRemove) {
      if (!SystemTable.isSystemTable(oldSchema.name)) {
        Logger.info(
          'Detected foreign key to be removed: ${fkToRemove.actualName}',
        );
      }

      operations.add(MigrationOperation(
        type: MigrationType.removeForeignKey,
        foreignKeyName: fkToRemove.actualName,
      ));
    }
  }

  /// Detect renamed fields using strict matching
  Future<void> _detectRenamedFields(
    TableSchema oldSchema,
    TableSchema newSchema,
    List<MigrationOperation> operations,
  ) async {
    // Get removed and added fields
    final removedFields = operations
        .where((op) => op.type == MigrationType.removeField)
        .map((op) => op.fieldName!)
        .toList();
    final addedFields = operations
        .where((op) => op.type == MigrationType.addField)
        .map((op) => op.field!)
        .toList();

    // if no removed or added fields, no need to detect renamed fields
    if (removedFields.isEmpty || addedFields.isEmpty) return;

    // match renamed fields by fieldId directly
    _detectRenamedFieldsByFieldId(
        oldSchema, newSchema, operations, removedFields, addedFields);

    // if there are still fields to match, match by similarity
    if (removedFields.isNotEmpty && addedFields.isNotEmpty) {
      await _detectRenamedFieldsBySimilarityParallel(
          oldSchema, newSchema, operations, removedFields, addedFields);
    }
  }

  /// match renamed fields by fieldId directly
  void _detectRenamedFieldsByFieldId(
    TableSchema oldSchema,
    TableSchema newSchema,
    List<MigrationOperation> operations,
    List<String> removedFields,
    List<FieldSchema> addedFields,
  ) {
    // for storing matched fields, avoid duplicate processing
    final matchedRemovedFields = <String>{};
    final matchedAddedFields = <FieldSchema>{};

    // iterate added fields
    for (var newField in addedFields) {
      // only process fields with fieldId
      if (newField.fieldId == null) continue;

      // if new field is primary key, skip
      if (newField.name == newSchema.primaryKey) continue;

      // find field in old schema with same fieldId
      for (var oldFieldName in removedFields) {
        // if old field is primary key, skip
        if (oldSchema.primaryKey == oldFieldName) continue;

        final oldField = oldSchema.fields.firstWhere(
          (f) => f.name == oldFieldName,
          orElse: () => const FieldSchema(name: '', type: DataType.text),
        );

        // if found matching fieldId, consider as renamed
        if (oldField.fieldId != null && oldField.fieldId == newField.fieldId) {
          // remove existing add and remove operations
          operations.removeWhere((op) =>
              (op.type == MigrationType.removeField &&
                  op.fieldName == oldFieldName) ||
              (op.type == MigrationType.addField && op.field == newField));

          // add rename operation
          operations.add(MigrationOperation(
            type: MigrationType.renameField,
            fieldName: oldFieldName,
            newName: newField.name,
          ));

          // After rename, it might also be modified (e.g. type changed, maxLength changed)
          if (_isFieldModified(oldField, newField)) {
            // Add check for dangerous type conversions before adding the operation
            if (oldField.type != newField.type) {
              _preventDangerousTypeConversion(oldField, newField);
            }

            operations.add(MigrationOperation(
              type: MigrationType.modifyField,
              fieldUpdate: FieldSchemaUpdate(
                name: oldFieldName,
                type: newField.type,
                nullable: newField.nullable,
                defaultValue: newField.defaultValue,
                unique: newField.unique,
                comment: newField.comment,
                minLength: newField.minLength,
                maxLength: newField.maxLength,
                minValue: newField.minValue,
                maxValue: newField.maxValue,
                defaultValueType: newField.defaultValueType,
                fieldId: newField.fieldId,
                vectorConfig: newField.vectorConfig,
              ),
            ));
          }

          // record matched fields
          matchedRemovedFields.add(oldFieldName);
          matchedAddedFields.add(newField);
          break;
        }
      }
    }

    // remove matched fields from original list
    removedFields.removeWhere((field) => matchedRemovedFields.contains(field));
    addedFields.removeWhere((field) => matchedAddedFields.contains(field));
  }

  /// parallel way to detect renamed fields
  Future<void> _detectRenamedFieldsBySimilarityParallel(
    TableSchema oldSchema,
    TableSchema newSchema,
    List<MigrationOperation> operations,
    List<String> removedFields,
    List<FieldSchema> addedFields,
  ) async {
    // field similarity threshold, only fields with score above this value will be considered as renamed
    const similarityThreshold = 0.6;

    // prepare parallel calculation requests
    final similarityRequests = <FieldSimilarityRequest>[];

    // iterate all fields to compare
    for (var oldFieldName in removedFields) {
      // if old field is primary key, skip
      if (oldSchema.primaryKey == oldFieldName) continue;

      final oldField = oldSchema.fields.firstWhere(
        (f) => f.name == oldFieldName,
      );

      for (var newField in addedFields) {
        // if new field is primary key, skip
        if (newSchema.primaryKey == newField.name) continue;

        similarityRequests.add(FieldSimilarityRequest(
          oldField: oldField,
          newField: newField,
          oldFieldIndex: oldSchema.fields.indexOf(oldField),
          newFieldIndex: newSchema.fields.indexOf(newField),
          oldFieldsCount: oldSchema.fields.length,
          newFieldsCount: newSchema.fields.length,
          oldSchema: oldSchema,
          newSchema: newSchema,
        ));
      }
    }

    // if no requests to process, return
    if (similarityRequests.isEmpty) {
      return;
    }

    // max concurrent
    final maxConcurrent = _dataStore.config.maxConcurrency;

    // batch processing requests
    final int batchSize = (similarityRequests.length / maxConcurrent).ceil();
    final batches = <List<FieldSimilarityRequest>>[];

    for (int i = 0; i < similarityRequests.length; i += batchSize) {
      final end = min(i + batchSize, similarityRequests.length);
      batches.add(similarityRequests.sublist(i, end));
    }

    // parallel processing all batches
    final batchResults =
        await Future.wait(batches.map((batch) => ComputeManager.run(
              ComputeTask(
                function: calculateBatchFieldSimilarity,
                message: BatchFieldSimilarityRequest(requests: batch),
              ),
              useIsolate: similarityRequests.length > 100,
            )));

    // merge all results
    final allResults = <FieldSimilarityResult>[];
    for (final batchResult in batchResults) {
      allResults.addAll(batchResult.results);
    }

    // sort results by similarity
    allResults.sort((a, b) => b.similarity.compareTo(a.similarity));

    // greedy matching algorithm
    final processedOldFields = <String>{};
    final processedNewFields = <FieldSchema>{};

    for (final result in allResults) {
      // if field is already processed, skip
      if (processedOldFields.contains(result.oldFieldName) ||
          processedNewFields.contains(result.newField)) {
        continue;
      }

      // if best match is above threshold, consider as renamed field
      if (result.similarity >= similarityThreshold) {
        // remove existing add and remove operations
        operations.removeWhere((op) =>
            (op.type == MigrationType.removeField &&
                op.fieldName == result.oldFieldName) ||
            (op.type == MigrationType.addField && op.field == result.newField));

        // add rename operation
        operations.add(MigrationOperation(
          type: MigrationType.renameField,
          fieldName: result.oldFieldName,
          newName: result.newField.name,
        ));

        final oldField = oldSchema.fields.firstWhere(
          (f) => f.name == result.oldFieldName,
        );

        // After rename, it might also be modified (e.g. type changed, maxLength changed)
        if (_isFieldModified(oldField, result.newField)) {
          // Add check for dangerous type conversions before adding the operation
          if (oldField.type != result.newField.type) {
            _preventDangerousTypeConversion(oldField, result.newField);
          }

          operations.add(MigrationOperation(
            type: MigrationType.modifyField,
            fieldUpdate: FieldSchemaUpdate(
              name: result.oldFieldName,
              type: result.newField.type,
              nullable: result.newField.nullable,
              defaultValue: result.newField.defaultValue,
              unique: result.newField.unique,
              comment: result.newField.comment,
              minLength: result.newField.minLength,
              maxLength: result.newField.maxLength,
              minValue: result.newField.minValue,
              maxValue: result.newField.maxValue,
              defaultValueType: result.newField.defaultValueType,
              fieldId: result.newField.fieldId,
              vectorConfig: result.newField.vectorConfig,
            ),
          ));
        }

        // record processed fields
        processedOldFields.add(result.oldFieldName);
        processedNewFields.add(result.newField);

        // remove from processing list
        removedFields.remove(result.oldFieldName);
        addedFields.remove(result.newField);
      } else {
        // if similarity is not high enough, break
        break;
      }
    }
  }

  /// Prevents unsafe data type conversions during schema migration.
  void _preventDangerousTypeConversion(
      FieldSchema oldField, FieldSchema newField) {
    final oldType = oldField.type;
    final newType = newField.type;
    bool isDangerous = false;
    String reason = '';

    // Converting TO dynamic is always safe and non-destructive.
    if (newType == DataType.dynamic) {
      return;
    }

    // General rule: Converting from a less restrictive type to a more restrictive one is dangerous.
    // e.g., Text -> Integer, Blob -> Anything, Vector -> Anything (except itself), Dynamic -> Specific type

    if (newType == DataType.integer ||
        newType == DataType.double ||
        newType == DataType.bigInt ||
        newType == DataType.datetime) {
      if (oldType == DataType.text ||
          oldType == DataType.blob ||
          oldType == DataType.vector ||
          oldType == DataType.json ||
          oldType == DataType.array ||
          oldType == DataType.dynamic) {
        isDangerous = true;
        reason = 'cannot be reliably converted to a numeric or date type.';
      }
    }

    // Changing from a vector to anything else is dangerous because embeddings would be lost.
    if (oldType == DataType.vector && newType != DataType.vector) {
      isDangerous = true;
      reason = 'would discard all existing vector embedding data.';
    }

    // Changing from blob, json, array, or dynamic to an incompatible type is dangerous.
    if ((oldType == DataType.blob ||
            oldType == DataType.json ||
            oldType == DataType.array ||
            oldType == DataType.dynamic) &&
        (newType != oldType && newType != DataType.text)) {
      isDangerous = true;
      reason =
          'is a complex type and cannot be safely converted to the target type.';
    }

    if (isDangerous) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devMigrationUnsafeTypeConversion,
          message:
              'Unsupported data type change for field "${newField.name}" from ${oldType.name} to ${newType.name}. This conversion is unsafe because existing data $reason This could lead to data loss or migration failure. Please handle this migration manually by creating a new field and migrating the data yourself.',
          tableName: '',
          field: newField.name,
          wrongValue: {
            'oldType': oldType.name,
            'newType': newType.name,
          },
        )
      ]);
    }
  }

  /// Check if field is modified
  bool _isFieldModified(FieldSchema oldField, FieldSchema newField) {
    // check if default value is equal, special handling for datetime type
    bool areDefaultValuesEqual() {
      // if two default values are fully equal, return true directly
      if (oldField.defaultValue == newField.defaultValue) {
        return true;
      }

      // if datetime type, ignore default value change
      if (oldField.type == DataType.datetime &&
          newField.type == DataType.datetime) {
        return true; // consider as equal, no field change
      }

      // other types, default value different consider as not equal
      return false;
    }

    // Check for vector config changes, as this would invalidate existing vector data.
    if (oldField.vectorConfig != newField.vectorConfig) {
      Logger.warn(
        'Detected a change in vectorConfig for field "${newField.name}". This is considered a breaking change.',
      );
      return true;
    }

    // Field.unique flag changes still emit modifyField so persisted schema
    // meta stays in sync. That alone does not require table rewrite
    // (_needDataMigration ignores unique); Index <-> Field relocation must not
    // also emit modifyIndex(unique:false) or schedule index rebuilds.
    return oldField.type != newField.type ||
        oldField.nullable != newField.nullable ||
        oldField.unique != newField.unique ||
        oldField.maxLength != newField.maxLength ||
        oldField.minLength != newField.minLength ||
        oldField.minValue != newField.minValue ||
        oldField.maxValue != newField.maxValue ||
        !areDefaultValuesEqual() ||
        oldField.comment != newField.comment ||
        oldField.defaultValueType != newField.defaultValueType ||
        oldField.fieldId != newField.fieldId;
  }

  /// Get next directory index for migration tasks
  Future<int> _getNextDirIndex() async {
    final meta = await _getOrLoadMigrationMeta();
    final mapping = meta.directoryMapping;
    final maxEntriesPerDir = _dataStore.maxEntriesPerDir;

    // Use cached currentDirIndex if available, otherwise calculate
    int currentDirIndex;
    if (_currentDirIndexCache != null) {
      currentDirIndex = _currentDirIndexCache!;
    } else {
      // Find current directory index (highest dirIndex with files)
      currentDirIndex = 0;
      if (mapping.dirToFileCount.isNotEmpty) {
        currentDirIndex =
            mapping.dirToFileCount.keys.reduce((a, b) => a > b ? a : b);
      }
      _currentDirIndexCache = currentDirIndex;
    }

    // Check if current directory is full
    final currentCount = mapping.getFileCount(currentDirIndex);
    if (currentCount >= maxEntriesPerDir) {
      // Allocate new directory
      final newDirIndex = currentDirIndex + 1;
      _currentDirIndexCache = newDirIndex;
      return newDirIndex;
    }

    return currentDirIndex;
  }

  /// Get or load migration metadata from cache or file
  Future<MigrationMeta> getMigrationMeta() => _getOrLoadMigrationMeta();

  /// Get or load migration metadata from cache or file
  Future<MigrationMeta> _getOrLoadMigrationMeta() async {
    // Return cached value if available
    if (_migrationMetaCache != null) {
      return _migrationMetaCache!;
    }

    // Load from file and cache
    return await _loadMigrationMeta();
  }

  /// Load migration metadata from file and update cache
  Future<MigrationMeta> _loadMigrationMeta() async {
    // If already loading, wait for that operation
    if (_loadingFuture != null) {
      return await _loadingFuture!;
    }

    // Start loading operation
    final loadOp = _performLoadMigrationMeta();
    _loadingFuture = loadOp;

    try {
      final result = await loadOp;
      return result;
    } finally {
      // Clear loading future after completion
      if (identical(_loadingFuture, loadOp)) {
        _loadingFuture = null;
      }
    }
  }

  /// Perform actual loading of migration metadata
  Future<MigrationMeta> _performLoadMigrationMeta() async {
    // Double-check after acquiring lock
    if (_migrationMetaCache != null) {
      return _migrationMetaCache!;
    }

    final metaPath = _dataStore.pathManager.getMigrationMetaPath();
    try {
      if (!await _dataStore.storage.existsFile(metaPath)) {
        _migrationMetaCache = MigrationMeta.initial();
      } else {
        final bytes = await _dataStore.storage.readAsBytes(metaPath);
        if (bytes.isEmpty) {
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoDataCorrupted,
              message: 'migration_meta.tobf is empty',
            ),
          ]);
        } else {
          _migrationMetaCache = MigrationMetaCodec.decodeFile(
            bytes,
            encryptionManager: _dataStore.encryptionManager,
          );
        }
      }
    } catch (e) {
      if (e is DbClosedException) {
        return MigrationMeta.initial();
      }
      // Primary migration_meta failed/corrupt: attempt emergency fallback from stable temp file
      try {
        final tempPath = PathManager.buildTempPath(metaPath);
        if (await _dataStore.storage.existsFile(tempPath)) {
          final tempBytes = await _dataStore.storage.readAsBytes(tempPath);
          if (tempBytes.isNotEmpty) {
            final recovered = MigrationMetaCodec.decodeFile(
              tempBytes,
              encryptionManager: _dataStore.encryptionManager,
            );
            _migrationMetaCache = recovered;
            // Self-heal: rewrite valid meta back to primary path
            unawaited(
              _dataStore.storage
                  .writeAsBytes(metaPath, tempBytes, flush: true)
                  .catchError((_) {}),
            );
            Logger.info(
                'MigrationMeta auto-recovered from temp file ($tempPath)');
          }
        }
      } catch (tempErr) {
        Logger.warn('Fallback to temp MigrationMeta failed', rawError: tempErr);
      }

      if (_migrationMetaCache == null) {
        Logger.warn('Load migration meta failed, use initial', rawError: e);
        _migrationMetaCache = MigrationMeta.initial();
      }
    }

    // Update currentDirIndex cache
    _updateCurrentDirIndexCache();

    return _migrationMetaCache!;
  }

  /// Update current directory index cache from directoryMapping
  void _updateCurrentDirIndexCache() {
    if (_migrationMetaCache == null) {
      _currentDirIndexCache = null;
      return;
    }

    final mapping = _migrationMetaCache!.directoryMapping;
    if (mapping.dirToFileCount.isNotEmpty) {
      _currentDirIndexCache =
          mapping.dirToFileCount.keys.reduce((a, b) => a > b ? a : b);
    } else {
      _currentDirIndexCache = 0;
    }
  }

  /// Run [action] exclusively against migration_meta mutations.
  ///
  /// Callers that read-modify-write [directoryMapping] / keyMigrationInfo must
  /// re-load meta inside [action] so concurrent cleanup cannot be overwritten.
  Future<T> _runMigrationMetaWrite<T>(Future<T> Function() action) async {
    final previous = _migrationMetaWriteChain;
    final gate = Completer<void>();
    _migrationMetaWriteChain = gate.future;
    try {
      await previous;
    } catch (_) {
      // Prior write failure must not stall the chain.
    }
    try {
      return await action();
    } finally {
      gate.complete();
    }
  }

  /// Save migration metadata to file and update cache.
  /// Returns false when the write failed (cache left unchanged).
  Future<bool> _saveMigrationMeta(MigrationMeta meta) async {
    try {
      final metaPath = _dataStore.pathManager.getMigrationMetaPath();
      final bytes = MigrationMetaCodec.encodeFile(
        meta,
        encryptionConfig: _dataStore.config.encryptionConfig,
        encryptionManager: _dataStore.encryptionManager,
      );
      await _dataStore.storage.writeAsBytes(metaPath, bytes);

      // Update cache after successful save
      _migrationMetaCache = meta;
      _updateCurrentDirIndexCache();
      return true;
    } catch (e) {
      Logger.warn('Save migration meta failed', rawError: e);
      return false;
    }
  }

  /// Save migration task to file
  Future<void> _saveMigrationTask(MigrationTask task) async {
    final taskPath =
        _dataStore.pathManager.getMigrationTaskPath(task.dirIndex, task.taskId);
    final bytes = MigrationTaskCodec.encodeFile(
      task,
      encryptionConfig: _dataStore.config.encryptionConfig,
      encryptionManager: _dataStore.encryptionManager,
    );
    // Task body first; crash before mapping update leaves an orphan file (OK).
    await _dataStore.storage.writeAsBytes(taskPath, bytes);

    // Mapping RMW under the meta write chain using the latest cache snapshot.
    final saved = await _runMigrationMetaWrite(() async {
      final meta = await _getOrLoadMigrationMeta();
      final currentMapping = meta.directoryMapping;

      final existingDirIndex = currentMapping.getDirIndex(task.taskId);

      final newIdToDir = Map<String, int>.from(currentMapping.idToDir);
      newIdToDir[task.taskId] = task.dirIndex;

      final newDirToFileCount =
          Map<int, int>.from(currentMapping.dirToFileCount);

      if (existingDirIndex != null && existingDirIndex != task.dirIndex) {
        final oldCount = newDirToFileCount[existingDirIndex] ?? 0;
        if (oldCount > 1) {
          newDirToFileCount[existingDirIndex] = oldCount - 1;
        } else {
          newDirToFileCount.remove(existingDirIndex);
        }
      }

      if (existingDirIndex == null || existingDirIndex != task.dirIndex) {
        final newCount = newDirToFileCount[task.dirIndex] ?? 0;
        newDirToFileCount[task.dirIndex] = newCount + 1;
      }

      final updatedMapping = DirectoryMappingString(
        idToDir: newIdToDir,
        dirToFileCount: newDirToFileCount,
      );

      return await _saveMigrationMeta(
        meta.copyWith(directoryMapping: updatedMapping),
      );
    });

    if (!saved) {
      Logger.warn(
        'Failed to persist directory mapping for taskId[${task.taskId}]',
      );
    }
  }

  /// Get all space names
  Future<List<String>> _getAllSpaces() async {
    final config = await _dataStore.getGlobalConfig();
    return config?.spaceNames.toList() ?? ['default'];
  }

  Future<List<String>> _getMigrationScopesForSchema(TableSchema? schema) async {
    if (schema?.isGlobal == true) {
      return const [_globalMigrationScope];
    }
    return _getAllSpaces();
  }

  /// Process pending migration tasks
  /// [return] MigrationTasksResult indicating if all tasks are successfully processed
  Future<MigrationTasksResult> processMigrationTasks() async {
    if (_isProcessingTasks || _pendingTasks.isEmpty) {
      return MigrationTasksResult(
          success: true); // no task to process, consider as success
    }

    // Run as system operation so close/switchSpace maintenance mode does not
    // park migration lock acquisitions on the maintenance barrier forever.
    return TransactionContext.runAsSystemOperation(() async {
      _isProcessingTasks = true;
      bool success = true; // track if all tasks are successful
      final errors = <dynamic>[];
      try {
        // 1. Wait for primary instance recovery to complete before starting migration tasks.
        // This prevents migration writes from conflicting with WAL replay or missing
        // data that was about to be replayed.
        await _dataStore.parallelJournalManager.waitUntilRecoveryCompleted();
        _throwIfMigrationStopped();

        while (_pendingTasks.isNotEmpty) {
          _throwIfMigrationStopped();
          final task = _pendingTasks.first;

          // Large-scale migration can run for a long time; keep a broad timeout
          // only for deadlock/leak protection.
          const taskTimeout = Duration(hours: 24);
          try {
            _activeExecutingTaskId = task.taskId;
            _activeTaskFuture = _executeMigrationTask(task);
            final completed = await _activeTaskFuture!
                .then((_) => true)
                .timeout(taskTimeout, onTimeout: () {
              Logger.error(
                'Task execution timed out: taskId=${task.taskId}, tableName=${task.tableName}',
              );

              // timeout consider as failed
              success = false;
              errors.add(TimeoutException(
                  'Migration task execution timed out for ${task.tableName}'));
              // timeout not remove task, continue to execute next time
              return false;
            });

            if (!completed) {
              break;
            }

            // task completed successfully, remove and clean up
            _pendingTasks.removeWhere((t) => t.taskId == task.taskId);
            if (task.oldSchemaSnapshot?.schemaVersion != null) {
              _schemaByVersion.remove(task.oldSchemaSnapshot!.schemaVersion!);
            }
            await _cleanupTask(task);
            _unregisterRuntimeMigrationForTask(task);
          } catch (e) {
            if (e is DbClosedException) {
              // Cooperative abort (clear/drop/reconcile) or datastore close.
              // If conflict reconcile already removed this task, continue the
              // queue; otherwise keep it for a later resume after close/re-open.
              final stillQueued =
                  _pendingTasks.any((t) => t.taskId == task.taskId);
              if (!stillQueued && _pendingTasks.isNotEmpty) {
                continue;
              }
              break;
            }

            Logger.error('Migration task execution failed', rawError: e);

            // task execution failed
            success = false;
            errors.add(e);

            final List<ResultStatus> newErrors = [];
            if (e is DbException) {
              newErrors.addAll(e.statuses);
            } else {
              newErrors.add(GeneralStatus(
                type: ResultType.engError,
                message: e.toString(),
              ));
            }
            final updatedTask = task.copyWith(
              errors: newErrors,
            );
            await _saveMigrationTask(updatedTask);
            _updatePendingTaskInMemory(updatedTask);

            // Keep the task on disk and in memory so startup / the next scheduler
            // pass can retry idempotent cutover steps after a crash or transient error.
            _unregisterRuntimeMigrationForTask(task);

            if (e is DbException) {
              final hasCritical = e.statuses.any((s) => s.type.isCriticalError);
              if (hasCritical) {
                rethrow;
              }
            }
            break;
          } finally {
            _activeExecutingTaskId = null;
            _activeTaskFuture = null;
          }
        }

        await syncHasMigrationTask();
      } catch (e) {
        // Close/pause cooperative stop -- silent, not a failure to surface.
        if (e is DbClosedException) {
          return MigrationTasksResult(success: false);
        }
        Logger.error('Process migration tasks failed', rawError: e);
        success = false;
        errors.add(e);
        if (e is DbException) {
          final hasCritical = e.statuses.any((s) => s.type.isCriticalError);
          if (hasCritical) {
            rethrow;
          }
        } else {
          rethrow;
        }
      } finally {
        _isProcessingTasks = false;
      }

      return MigrationTasksResult(success: success, errors: errors);
    });
  }

  /// Execute single migration task across spaces
  Future<void> _executeMigrationTask(MigrationTask task) async {
    var currentTask = task;
    final sortedOperations = _sortOperations(List.from(task.operations));
    final originalTableName = currentTask.tableName;
    var currentTableName = currentTask.currentTableName ??
        _resolveCurrentTableNameFromName(originalTableName, sortedOperations);
    final renameOp = _findRenameOperation(sortedOperations);

    try {
      // record task start time
      final taskStopwatch = Stopwatch()..start();
      _telemetry.recordTaskStart(task.taskId);
      if (!SystemTable.isSystemTable(task.tableName)) {
        Logger.info(
          'Starting migration task execution: ${task.taskId}, table: ${task.tableName}',
        );
      }

      var oldSchema = await _resolveOldSchemaSnapshot(currentTask);
      final shouldFlushBeforeMigration = currentTask.forceDataMigration ||
          _needRuntimeRecordBridge(sortedOperations, oldSchema);
      if (shouldFlushBeforeMigration) {
        _throwIfMigrationStopped();
        await _dataStore.saveAllCacheBeforeExit();
      }
      var oldFieldLayout = currentTask.oldFieldLayoutSnapshot;
      if (oldFieldLayout == null && oldSchema != null) {
        // Prefer real persisted layout; never derive-from-schema (drops deleted slots).
        oldFieldLayout = await _dataStore.tableMetaManager?.getTableFieldLayout(
          TableUid(currentTask.tableUid),
        );
      }
      var targetFieldLayout = currentTask.targetFieldLayoutSnapshot;
      if ((oldSchema != null && currentTask.oldSchemaSnapshot == null) ||
          (oldFieldLayout != null &&
              currentTask.oldFieldLayoutSnapshot == null) ||
          (targetFieldLayout != null &&
              currentTask.targetFieldLayoutSnapshot == null)) {
        currentTask = currentTask.copyWith(
          oldSchemaSnapshot: oldSchema,
          oldFieldLayoutSnapshot: oldFieldLayout,
          targetFieldLayoutSnapshot: targetFieldLayout,
        );
        await _saveMigrationTask(currentTask);
        _updatePendingTaskInMemory(currentTask);
      }

      // Cooperative stop only allowed BEFORE schema cutover starts (atomicity).
      // Once executeSchemaOperations begins, it must run to completion.
      if (!currentTask.isSchemaUpdated &&
          currentTask.targetSchemaSnapshot != null) {
        _throwIfMigrationStopped(
          'Migration stopped before schema cutover for ${currentTask.tableName}',
        );
        // Legacy tasks may lack targetFieldLayoutSnapshot -- compute evolve+/-compact.
        if (currentTask.targetFieldLayoutSnapshot == null) {
          final schemaMgr = _dataStore.tableMetaManager;
          if (schemaMgr != null) {
            final renameHints = _buildFieldRenameHints(
              sortedOperations,
              includePrimaryKey: false,
            );
            final evolved = schemaMgr.evolveFieldStorageLayout(
              existingLayout: currentTask.oldFieldLayoutSnapshot,
              nextSchema: currentTask.targetSchemaSnapshot!,
              renameHints: renameHints,
            );
            final shouldCompact = _shouldCompactDeletedSlots(
              tableUid: TableUid(currentTask.tableUid),
              tableName: currentTableName,
              evolvedLayout: evolved,
              operations: sortedOperations,
              sourceLayout: currentTask.oldFieldLayoutSnapshot,
              excludeTaskId: currentTask.taskId,
            );
            targetFieldLayout =
                shouldCompact ? evolved.compactDeletedSlots() : evolved;
            currentTask = currentTask.copyWith(
              targetFieldLayoutSnapshot: targetFieldLayout,
              forceDataMigration:
                  currentTask.forceDataMigration || shouldCompact,
            );
            await _saveMigrationTask(currentTask);
            _updatePendingTaskInMemory(currentTask);
          }
        }
        final childIndexesToDrop = <TableUid, List<IndexUid>>{};
        currentTableName = await executeSchemaOperations(
          await _requireTableContextByUid(TableUid(currentTask.tableUid)),
          sortedOperations,
          targetSchema: currentTask.targetSchemaSnapshot!,
          fieldLayout: currentTask.targetFieldLayoutSnapshot,
          outDroppedChildIndexes: childIndexesToDrop,
        );
        currentTask = currentTask.copyWith(
          isSchemaUpdated: true,
          referencingChildIndexesToDrop:
              childIndexesToDrop.isNotEmpty ? childIndexesToDrop : null,
        );
        await _saveMigrationTask(currentTask);
        _updatePendingTaskInMemory(currentTask);
        _registerRuntimeMigration(currentTask);
      }

      _throwIfMigrationStopped();

      // 1. Perform pre-migration backup if configured
      if (_dataStore.config.migrationConfig?.backupBeforeMigrate ?? false) {
        bool needNewBackup = true;

        // If a backup path is already recorded, verify its integrity first
        if (currentTask.backupPath != null &&
            currentTask.backupPath!.isNotEmpty) {
          final backupManager = BackupManager(_dataStore);
          final isValid = await backupManager
              .verifyBackup(currentTask.backupPath!, fast: true);
          if (isValid) {
            Logger.info(
              'Found valid existing pre-migration backup at [${currentTask.backupPath}], skipping re-backup.',
            );
            needNewBackup = false;
          } else {
            Logger.warn(
              'Recorded backup at [${currentTask.backupPath}] is missing or invalid.',
            );
          }
        }

        if (needNewBackup) {
          _throwIfMigrationStopped(
            'Migration stopped before backup for ${currentTask.tableName}',
          );
          Logger.info(
            'Starting scheduled backup before data migration for table [${currentTask.tableName}]...',
          );
          try {
            final path = await _dataStore.backup();
            currentTask = currentTask.copyWith(backupPath: path);
            await _saveMigrationTask(currentTask);
            _updatePendingTaskInMemory(currentTask);
          } catch (e) {
            Logger.error('Pre-migration backup failed', rawError: e);
            // In strict mode, backup failure stops the migration for safety
            if (_dataStore.config.migrationConfig?.strictMode ?? false) {
              rethrow;
            }
          }
        }
      }

      oldFieldLayout = currentTask.oldFieldLayoutSnapshot ?? oldFieldLayout;

      final needsTableWrite = _needDataMigration(
        sortedOperations,
        oldSchema,
        targetSchema: currentTask.targetSchemaSnapshot,
      );
      final specificIndexUids =
          currentTask.specificIndexUids ?? const <IndexUid>[];
      final isPromoteShadowBackfill = currentTask.isPromotePrimaryKeyTask &&
          currentTask.shadowTableUid != null;
      // Promote shadow backfill is not in-place rewrite (writeMode stays none),
      // but still needs cache invalidation before dual-write / backfill.
      final needDataMigration = isPromoteShadowBackfill ||
          (currentTask.writeMode != MigrationWriteMode.none &&
              (currentTask.forceDataMigration ||
                  needsTableWrite ||
                  specificIndexUids.isNotEmpty));

      if (renameOp == null && needDataMigration && oldSchema == null) {
        throw DbException([
          GeneralStatus(
            type: ResultType.engError,
            message:
                'Migration task [${currentTask.taskId}] for table [$currentTableName] '
                'requires old schema decoding, but no old schema snapshot is available.',
          ),
        ]);
      }

      await _invalidatePrimaryInstanceCachesForMigration(
        tableUid: TableUid(currentTask.tableUid),
        operations: sortedOperations,
        renameOp: renameOp,
        needDataMigration: needDataMigration,
        applyInMemoryTransforms: false,
      );

      // get latest space priority order
      final globalConfig = await _dataStore.getGlobalConfig();
      final prioritizedSpaces = globalConfig?.spaceNames.toList() ?? [];

      // sort pending spaces by priority order
      final pendingSpaces =
          List<String>.from(currentTask.pendingMigrationSpaces);
      pendingSpaces.sort((a, b) {
        if (a == _globalMigrationScope || b == _globalMigrationScope) {
          return a == _globalMigrationScope ? -1 : 1;
        }
        final isACurrent = a == _dataStore.currentSpaceName;
        final isBCurrent = b == _dataStore.currentSpaceName;
        if (isACurrent != isBCurrent) {
          return isACurrent ? -1 : 1;
        }
        final indexA = prioritizedSpaces.indexOf(a);
        final indexB = prioritizedSpaces.indexOf(b);
        return indexA.compareTo(indexB);
      });

      Logger.info(
        'Preparing to migrate table [${currentTask.tableName}] for ${pendingSpaces.length} spaces',
      );

      final taskScopes = await _getMigrationScopesForSchema(oldSchema);
      final int totalSpaces = taskScopes.isNotEmpty ? taskScopes.length : 1;

      // process data migration for each space
      for (var space in pendingSpaces) {
        _throwIfMigrationStopped(
          'Migration stopped before space [$space] for ${currentTask.tableName}',
        );
        if (_activeTaskProgressCallback != null) {
          final int remainingSpaces =
              pendingSpaces.length - pendingSpaces.indexOf(space);
          final progressVal = _telemetry.getTaskProgress(
            currentTask.taskId,
            totalSpaces,
            remainingSpaces,
          );
          _activeTaskProgressCallback!(progressVal);
        }
        final spaceStopwatch = Stopwatch()..start();

        final isGlobalScope = space == _globalMigrationScope;
        final reusePrimaryInstance =
            isGlobalScope || _dataStore.currentSpaceName == space;
        final migrationInstance = reusePrimaryInstance
            ? _dataStore
            : DataStoreImpl(
                dbPath: _dataStore.config.dbPath,
                dbName: _dataStore.config.dbName,
                config: _dataStore.config.copyWith(spaceName: space),
                modules: _dataStore.modules,
                isMigrationInstance: true,
              );

        // Track active instance
        if (!reusePrimaryInstance) {
          _activeMigrationInstances[space] = migrationInstance;
        }

        final migrationController = CancellationToken();
        _activeControllers[space] = migrationController;

        final spaceMigrationFuture = () async {
          try {
            if (!reusePrimaryInstance) {
              await migrationInstance.initialize();
            }

            // Prefer stable tableUid (rename-safe). Fall back to name mapping
            // for legacy tasks that only recorded names.
            // Schema is database-wide; non-global *data* is per-space and empty
            // spaces naturally no-op during migration.
            bool exists = false;
            final schemaMgr = migrationInstance.tableMetaManager;
            final taskTableUid = TableUid(currentTask.tableUid);
            if (schemaMgr != null) {
              exists = (taskTableUid.isNotEmpty &&
                      await schemaMgr.getTableContext(taskTableUid) != null) ||
                  await schemaMgr.getUidByName(TableName(originalTableName)) !=
                      null ||
                  await schemaMgr.getUidByName(TableName(currentTableName)) !=
                      null;
            }

            if (!exists && !SystemTable.isSystemTable(originalTableName)) {
              Logger.info(
                'Skip migration for table [$originalTableName] in space [$space]: table mapping not found',
              );
              // Still clear this space from the task -- otherwise pendingSpaces
              // never drains and the task can never complete.
              currentTask = currentTask.removePendingSpace(space);
              await _saveMigrationTask(currentTask);
              _updatePendingTaskInMemory(currentTask);
              return;
            }

            final cutover = currentTask.schemaCutoverWalPointer;
            if (cutover != null && reusePrimaryInstance) {
              // Wait until the WAL checkpoint advances past schemaCutoverWalPointer.
              // This ensures all buffered legacy-shape writes are safely flushed to disk.
              // Actively drain WAL/journal -- a pure poll can hang forever when nothing
              // else schedules flush (idle buffer + crontab only watches bg scheduler).
              await _waitForWalCutover(
                cutover: cutover,
                spaceName: space,
                migrationController: migrationController,
              );
            }

            // Resolve TableContext by uid first (rename-safe). Name lookups are
            // fallback only for legacy tasks without tableUid.
            TableContext? resolvedTableCtx;
            if (schemaMgr != null) {
              if (taskTableUid.isNotEmpty) {
                resolvedTableCtx =
                    await schemaMgr.getTableContext(taskTableUid);
              }
              if (resolvedTableCtx == null) {
                final byName = await schemaMgr
                        .getUidByName(TableName(currentTableName)) ??
                    await schemaMgr.getUidByName(TableName(originalTableName));
                if (byName != null) {
                  resolvedTableCtx = await schemaMgr.getTableContext(byName);
                }
              }
            }
            if (resolvedTableCtx == null) {
              Logger.info(
                'Skip migration for table [$originalTableName] in space [$space]: '
                'table context not resolved (uid=${taskTableUid.value})',
              );
              currentTask = currentTask.removePendingSpace(space);
              await _saveMigrationTask(currentTask);
              _updatePendingTaskInMemory(currentTask);
              return;
            }
            // Non-null local so closures (queryEachBatch) keep promotion.
            final migrationTableCtx = resolvedTableCtx;

            await _reconcileSchemaSideEffectsAfterSchemaCutover(
              migrationInstance,
              migrationTableCtx,
              oldSchema: oldSchema,
              targetSchema: await migrationInstance.tableMetaManager
                  ?.getTableSchema(migrationTableCtx.tableUid),
              operations: sortedOperations,
              task: currentTask,
            );

            final shouldDropTable = sortedOperations
                .any((op) => op.type == MigrationType.dropTable);
            if (shouldDropTable) {
              // Use post-cutover name -- task.tableName may be the pre-rename name.
              await migrationInstance.dropTable(
                migrationTableCtx.tableName.value,
                isMigration: true,
              );
            }

            // Promote-to-PK: backfill old -> shadow via upsert; never
            // in-place rewrite the old working table.
            if (currentTask.isPromotePrimaryKeyTask &&
                currentTask.shadowTableUid != null &&
                !shouldDropTable) {
              await _backfillPromoteSpace(
                migrationInstance: migrationInstance,
                currentTask: currentTask,
                space: space,
                oldSchema: oldSchema,
                oldFieldLayout: oldFieldLayout,
                migrationController: migrationController,
                onTaskUpdated: (updated) async {
                  currentTask = updated;
                  await _saveMigrationTask(currentTask);
                  _updatePendingTaskInMemory(currentTask);
                },
              );
              currentTask = currentTask.removePendingSpace(space);
              await _saveMigrationTask(currentTask);
              _updatePendingTaskInMemory(currentTask);
              return;
            }

            // Process data migration in place after schema cutover.
            if (needDataMigration) {
              Logger.info(
                'Data migration required for table [${migrationTableCtx.tableName}] '
                'in space [$space] (task ${currentTask.taskId})',
              );
              final decodeFieldStructureOverride = oldFieldLayout == null
                  ? null
                  : _dataStore.tableMetaManager
                      ?.buildStorageFieldStructureFromLayout(oldFieldLayout);

              final int writeBatchSize =
                  max(1, migrationInstance.config.writeBatchSize);

              final sourceSchema = oldSchema ??
                  await migrationInstance.tableMetaManager
                      ?.getTableSchema(migrationTableCtx.tableUid);
              if (sourceSchema == null) {
                throw DbException([
                  GeneralStatus(
                    type: ResultType.engError,
                    message:
                        'Missing source schema for migration task ${currentTask.taskId} on table ${migrationTableCtx.tableName}',
                  ),
                ]);
              }

              final sourcePkName = sourceSchema.primaryKey;
              final targetPkName =
                  currentTask.targetSchemaSnapshot?.primaryKey ??
                      migrationTableCtx.schema.primaryKey;

              final tableDataMeta = await migrationInstance.tableDataManager
                  .getTableDataMeta(migrationTableCtx.tableUid);
              if (tableDataMeta != null) {
                _telemetry.setCurrentSpaceExpectedRecords(
                    currentTask.taskId, tableDataMeta.totalRecordCount);
              }

              // One summary warn before rewrite - never per-record in
              // applyFieldModification (avoids UI freezes on large tables).
              if (_operationsMayAdjustFieldValues(sortedOperations)) {
                final n = tableDataMeta?.totalRecordCount;
                Logger.debug(
                  'Table "${migrationTableCtx.tableName}" will adjust row values '
                  'for field type/constraint changes'
                  '${n != null ? ' (approximately $n records)' : ''}; '
                  'per-record details omitted.',
                );
              }

              final startCursor = currentTask.checkpointKeyForSpace(space);
              final isMemoryMode = migrationInstance.config.persistenceMode ==
                  PersistenceMode.memory;
              final memoryShouldUpdateTableRecords = isMemoryMode &&
                  (currentTask.writeMode != MigrationWriteMode.indexOnly ||
                      sortedOperations
                          .any((op) => _extractFieldRenamePair(op) != null));

              final writeMode =
                  currentTask.writeMode ?? MigrationWriteMode.tableAndIndex;
              final specificIndexUids = currentTask.specificIndexUids != null &&
                      currentTask.specificIndexUids!.isNotEmpty
                  ? currentTask.specificIndexUids
                  : null;

              // Initialize index locks (isBuilding = true) only when this space
              // has persisted records. Empty tables never own isBuilding=true.
              if (migrationInstance.indexManager != null &&
                  currentTask.specificIndexUids != null &&
                  currentTask.specificIndexUids!.isNotEmpty) {
                final isResume = startCursor != null && startCursor.isNotEmpty;
                final spaceRecordCount = isMemoryMode
                    ? await migrationInstance.tableDataManager
                        .getTableRecordCount(migrationTableCtx)
                    : (tableDataMeta?.totalRecordCount ?? 0);
                final targetSchema = await migrationInstance.tableMetaManager
                    ?.getTableSchema(migrationTableCtx.tableUid);
                final liveIndexes = <IndexSchema>[
                  if (targetSchema != null) ...targetSchema.getAllIndexes(),
                  if (targetSchema != null)
                    ...?migrationInstance.indexManager
                        ?.getEngineManagedBtreeIndexes(
                            migrationTableCtx, targetSchema),
                ];
                for (final indexField in currentTask.specificIndexUids!) {
                  // Prefer live schema; fall back to task snapshots so a later
                  // schema cutover does not skip begin for engine rebuilds.
                  final idxSchema = _resolveSpecificIndexSchemaForTask(
                    currentTask,
                    liveIndexes,
                    indexField,
                  );
                  final indexUid = idxSchema.indexUid;
                  if (indexUid.isEmpty) continue;

                  if (spaceRecordCount <= 0) {
                    if (!isResume) {
                      if (idxSchema.type == IndexType.vector) {
                        await migrationInstance.vectorIndexManager
                            ?.resetEmptyIndexMeta(
                          migrationTableCtx,
                          idxSchema,
                        );
                      } else {
                        await migrationInstance.indexManager!
                            .deletePhysicalIndexArtifacts(
                          migrationTableCtx,
                          indexUid,
                        );
                        await migrationInstance.indexManager!.updateIndexMeta(
                          table: migrationTableCtx,
                          indexUid: indexUid,
                          updatedMeta: IndexMeta.createEmpty(
                            indexUid: indexUid,
                            tableUid: migrationTableCtx.tableUid,
                            isUnique: idxSchema.unique,
                            isBuilding: false,
                          ),
                        );
                      }
                    }
                    continue;
                  }

                  if (!isResume) {
                    await migrationInstance.indexManager!.beginIndexBuild(
                      migrationTableCtx,
                      idxSchema,
                    );
                  } else if (idxSchema.type == IndexType.vector) {
                    // Btree getIndexMeta/updateIndexMeta cannot see NGH meta.
                    await migrationInstance.vectorIndexManager
                        ?.ensureIndexBuilding(migrationTableCtx, idxSchema);
                  } else {
                    final existingMeta =
                        await migrationInstance.indexManager!.getIndexMeta(
                      migrationTableCtx.tableUid,
                      indexUid,
                    );
                    if (existingMeta == null || !existingMeta.isBuilding) {
                      await migrationInstance.indexManager!.updateIndexMeta(
                        table: migrationTableCtx,
                        indexUid: indexUid,
                        updatedMeta: (existingMeta != null)
                            ? existingMeta.copyWith(isBuilding: true)
                            : IndexMeta.createEmpty(
                                indexUid: indexUid,
                                tableUid: migrationTableCtx.tableUid,
                                isUnique: idxSchema.unique,
                                isBuilding: true,
                              ),
                      );
                    }
                  }
                }
              }

              final bool memNeedsIndexUpdate = isMemoryMode &&
                  (writeMode == MigrationWriteMode.indexOnly ||
                      writeMode == MigrationWriteMode.tableAndIndex) &&
                  migrationInstance.indexManager != null;
              TableSchema? memIndexTargetSchema;
              List<IndexSchema> memBtreeIndexes = const <IndexSchema>[];
              List<IndexSchema> memNonBtreeIndexes = const <IndexSchema>[];
              if (memNeedsIndexUpdate) {
                memIndexTargetSchema = await migrationInstance.tableMetaManager
                    ?.getTableSchema(migrationTableCtx.tableUid);
                if (memIndexTargetSchema != null) {
                  final resolvedMemIndexes = migrationInstance.indexManager!
                      .resolveMemoryMigrationIndexes(
                    migrationTableCtx,
                    memIndexTargetSchema,
                    specificIndexUids: specificIndexUids,
                  );
                  memBtreeIndexes = resolvedMemIndexes.btree;
                  memNonBtreeIndexes = resolvedMemIndexes.nonBtree;
                }
              }

              await migrationInstance.queryExecutor.queryEachBatch(
                migrationTableCtx,
                batchSize: 1000,
                checkpointCursor: startCursor,
                cancellationToken: migrationController,
                decodeSchema: oldSchema,
                decodeFieldStructureOverride: decodeFieldStructureOverride,
                onBatch: (records, currentCursor, nextCursor) async {
                  if (nextCursor != null) {
                    _activeReadCursors[migrationTableCtx.tableUid] = nextCursor;
                  }

                  if (migrationController.isCancelled) {
                    return false;
                  }

                  // Resource-status backpressure (file mode warning/critical only)
                  await migrationInstance.backgroundWriteScheduler
                      .waitIfCongested(
                    writeBatchSize: writeBatchSize,
                    normalQueueLength:
                        migrationInstance.writeBufferManager.queueLength,
                    isMemoryMode: migrationInstance.config.persistenceMode ==
                        PersistenceMode.memory,
                    getMemoryStatus: () =>
                        migrationInstance.resourceManager?.memoryStatus ??
                        ResourceStatus.normal,
                    refreshResourceStatus: () =>
                        migrationInstance.resourceManager
                            ?.triggerImmediateCheck() ??
                        Future<void>.value(),
                    cancellationToken: migrationController,
                  );

                  if (migrationController.isCancelled) {
                    return false;
                  }

                  if (records.isEmpty) return true;

                  final migratedRecords = await _applyMigrationOperations(
                    records,
                    sortedOperations,
                    oldSchema: oldSchema,
                    targetSchemaVersion:
                        currentTask.targetSchemaSnapshot?.schemaVersion ?? '',
                  );

                  if (migratedRecords.isNotEmpty) {
                    if (isMemoryMode) {
                      if (memoryShouldUpdateTableRecords) {
                        await migrationInstance.tableDataManager
                            .applyInMemoryMigratedRecords(
                          migrationTableCtx,
                          migratedRecords,
                          sourcePkName: sourcePkName,
                          targetPkName: targetPkName,
                        );
                      }
                      if (memNeedsIndexUpdate && memIndexTargetSchema != null) {
                        if (memBtreeIndexes.isNotEmpty) {
                          await migrationInstance.indexManager!
                              .applyInMemoryMigratedBtreeIndexes(
                            migrationTableCtx,
                            memIndexTargetSchema,
                            migratedRecords,
                            btreeIndexes: memBtreeIndexes,
                          );
                        }
                        if (memNonBtreeIndexes.isNotEmpty) {
                          await migrationInstance.indexManager!.writeChanges(
                            table: migrationTableCtx,
                            inserts: [
                              for (final be in migratedRecords) be.data
                            ],
                            schemaOverride: memIndexTargetSchema,
                            targetIndexesOverride: memNonBtreeIndexes,
                          );
                        }
                      }
                    } else {
                      final yieldController = YieldController(
                          'MigrationManager.toBackgroundScheduler',
                          checkInterval: 64);

                      for (int i = 0; i < migratedRecords.length; i++) {
                        if (migrationController.isCancelled) {
                          return false;
                        }
                        final y3 = yieldController.maybeYield();
                        if (y3 != null) await y3;
                        final be = migratedRecords[i];
                        final pk =
                            (be.data[targetPkName] ?? be.data[sourcePkName])
                                    ?.toString() ??
                                '';

                        final bgEntry = BackgroundWriteEntry(
                          taskId: currentTask.taskId,
                          tableUid: migrationTableCtx.tableUid,
                          primaryKey: pk,
                          type: BackgroundWriteType.schemaMigration,
                          mode: writeMode,
                          entry: be,
                          specificIndexUids: specificIndexUids,
                          currentCursor: currentCursor,
                          nextCursor: nextCursor,
                        );

                        migrationInstance.backgroundWriteScheduler
                            .addEntry(bgEntry, pk);
                      }

                      migrationInstance.parallelJournalManager
                          .scheduleFlushIfNeeded();
                    }
                  }

                  return true;
                },
              );

              if (migrationController.isCancelled) {
                throw DbClosedException('Migration stopped for space [$space]');
              }

              // Ensure all migration data is physically persisted before marking complete.
              // flushCompletely() waits until the PJM queue is fully drained to disk.
              if (!isMemoryMode) {
                await migrationInstance.parallelJournalManager
                    .flushCompletely();
              }

              // Unlock isBuilding = false after this space's rebuild finishes.
              // Use task-snapshot type when live schema no longer lists the uid
              // (IndexManager.endIndexBuild types from live schema only).
              if (migrationInstance.indexManager != null &&
                  currentTask.specificIndexUids != null &&
                  currentTask.specificIndexUids!.isNotEmpty) {
                final unlockSchema = await migrationInstance.tableMetaManager
                    ?.getTableSchema(migrationTableCtx.tableUid);
                final unlockIndexes = <IndexSchema>[
                  if (unlockSchema != null) ...unlockSchema.getAllIndexes(),
                  if (unlockSchema != null)
                    ...?migrationInstance.indexManager
                        ?.getEngineManagedBtreeIndexes(
                            migrationTableCtx, unlockSchema),
                ];
                for (final indexField in currentTask.specificIndexUids!) {
                  final idxSchema = _resolveSpecificIndexSchemaForTask(
                    currentTask,
                    unlockIndexes,
                    indexField,
                  );
                  final indexUid = idxSchema.indexUid.isNotEmpty
                      ? idxSchema.indexUid
                      : indexField;
                  if (indexUid.isEmpty) continue;
                  if (idxSchema.type == IndexType.vector) {
                    await migrationInstance.vectorIndexManager
                        ?.endIndexBuild(migrationTableCtx, indexUid);
                  } else {
                    await migrationInstance.indexManager!
                        .endIndexBuild(migrationTableCtx, indexUid);
                  }
                }
              }

              // After persistence, perform a spot check validation of the actual physical data.
              if ((_dataStore.config.migrationConfig?.validateAfterMigrate ??
                      false) &&
                  _dataStore.integrityChecker != null) {
                final schema = await migrationInstance.tableMetaManager
                    ?.getTableSchema(migrationTableCtx.tableUid);
                if (schema != null) {
                  final isValid = await _dataStore.integrityChecker!
                      .validateMigration(migrationTableCtx, schema);
                  if (!isValid &&
                      (_dataStore.config.migrationConfig?.strictMode ??
                          false)) {
                    Logger.error(
                      'Background migration validation failed for space [$space] in table [${currentTask.tableName}]. '
                      'Stopping migration for safety.',
                    );
                    // Throwing here will be caught by the outer try-finally, releasing the lease.
                    throw DbException([
                      GeneralStatus(
                        type: ResultType.sysIoDataCorrupted,
                        message:
                            'Migration data corruption detected for table ${currentTask.tableName}',
                      ),
                    ]);
                  }
                }
              }
            }

            // update task status
            currentTask = currentTask.removePendingSpace(space);
            await _saveMigrationTask(currentTask);
            _updatePendingTaskInMemory(currentTask);
          } catch (e) {
            rethrow;
          }
        }();

        _activeSpaceMigrationTasks[space] = spaceMigrationFuture;

        try {
          CrontabManager.acquireBackgroundWorkLease('migration_$space');
          await spaceMigrationFuture;
        } finally {
          CrontabManager.releaseBackgroundWorkLease('migration_$space');
          if (!reusePrimaryInstance) {
            await migrationInstance.close();
            _activeMigrationInstances.remove(space);
          }
          _activeControllers.remove(space);
          _activeSpaceMigrationTasks.remove(space);
          // Map is keyed by tableUid (see queryEachBatch above).
          _activeReadCursors.remove(currentTask.tableUid);
        }

        spaceStopwatch.stop();
        Logger.info(
          'Space [$space] migration completed, time taken: ${spaceStopwatch.elapsedMilliseconds}ms',
        );
      }

      // calculate and print total time
      taskStopwatch.stop();
      _telemetry.recordTaskCompletion(currentTask, taskStopwatch.elapsed);

      // If we've processed all spaces, the task is finished
      if (currentTask.pendingMigrationSpaces.isEmpty) {
        if (currentTask.isPromotePrimaryKeyTask &&
            currentTask.shadowTableUid != null) {
          currentTask = await _finalizePromoteSwap(currentTask);
        }

        // Record task completion stats
        final duration = taskStopwatch.elapsed;
        _telemetry.recordTaskCompletion(currentTask, duration);

        if (!SystemTable.isSystemTable(currentTask.tableName)) {
          Logger.info(
            'Migration task finished successfully: ${currentTask.taskId}, table: ${currentTask.tableName}. '
            'Summary: ${_telemetry.getTaskSummary(currentTask.taskId)}',
          );
        }

        // After successful migration, clean up the pre-migration backup to save space
        if (currentTask.backupPath != null &&
            currentTask.backupPath!.isNotEmpty) {
          _cleanupMigrationBackup(currentTask.backupPath!);
        }

        if (_activeTaskProgressCallback != null) {
          _activeTaskProgressCallback!(1.0);
        }
      }
    } catch (e) {
      if (e is DbClosedException) {
        // Cooperative pause/close -- silent; rethrow for outer single-flight.
        rethrow;
      }
      _telemetry.recordTaskFailure(task.taskId, e.toString());
      Logger.critical(GeneralStatus(
        type: ResultType.sysMigrationBatchExecutionFailed,
        message: 'Execute migration task failed: $e',
      ));

      // If a backup was made, inform the user that it has been preserved
      if (currentTask.backupPath != null) {
        Logger.critical(GeneralStatus(
          type: ResultType.sysMigrationBatchExecutionFailed,
          message:
              'CRITICAL: Migration for table [${currentTask.tableName}] failed during background data movement. '
              'To prevent overwriting new data written during migration, NO automatic restoration was performed. '
              'A safety snapshot of the state BEFORE migration is preserved at: ${currentTask.backupPath}. '
              'If you decide to restore manually using this backup, be aware that any data written after the migration started will be LOST.',
        ));
      }
      rethrow;
    } finally {
      _activeTaskProgressCallback = null;
    }
  }

  /// Wait until WAL [checkpoint] has caught up to [cutover], actively draining
  /// queues so idle databases cannot poll forever.
  Future<void> _waitForWalCutover({
    required WalPointer cutover,
    required String spaceName,
    required CancellationToken migrationController,
  }) async {
    final wal = _dataStore.walManager;

    // Journal disabled: cutover/currentPointer stay on in-memory seq space while
    // checkpoints are not advanced -- waiting is meaningless.
    if (!_dataStore.config.enableJournal) {
      await _forceDrainWalAndJournal();
      return;
    }

    // Pseudo cutover should not block.
    if (cutover.partitionIndex < 0) {
      await _forceDrainWalAndJournal();
      return;
    }

    // Meta may still claim a pending checkpoint/batch after a crash that never
    // durably wrote WAL partition files. Do not poll until timeout.
    if (!await wal.hasReadablePartitionLogs()) {
      Logger.debug(
        'WAL cutover wait: no readable partition logs in space [$spaceName]; '
        'skipping wait',
      );
      await _forceDrainWalAndJournal();
      return;
    }

    // Heal in-memory poisoned checkpoint (legacy bg-only flush sentinel).
    if (wal.meta.checkpoint.partitionIndex < 0) {
      Logger.warn(
        'Healing poisoned WAL checkpoint ${wal.meta.checkpoint} before '
        'cutover wait in space [$spaceName]',
      );
      await _forceDrainWalAndJournal();
      final healTo = wal.currentPointer.partitionIndex >= 0
          ? wal.currentPointer
          : const WalPointer(partitionIndex: 0, entrySeq: 0);
      await wal.advanceCheckpoint(healTo);
    }

    if (wal.isAtOrBefore(cutover, wal.meta.checkpoint)) {
      return;
    }

    final timeout = _dataStore.config.migrationConfig?.stopTimeout ??
        const Duration(seconds: 60);
    final deadline = DateTime.now().add(timeout);

    while (!wal.isAtOrBefore(cutover, wal.meta.checkpoint)) {
      if (migrationController.isCancelled || !_dataStore.isBaseInitialized) {
        throw DbClosedException(
          'Migration stopped while waiting for WAL cutover in space [$spaceName]',
        );
      }

      if (DateTime.now().isAfter(deadline)) {
        Logger.warn(
          'WAL cutover wait timed out in space [$spaceName]: '
          'cutover=$cutover checkpoint=${wal.meta.checkpoint}. '
          'Proceeding after final force flush (buffers idle gap).',
        );
        await _forceDrainWalAndJournal();
        break;
      }

      await _forceDrainWalAndJournal();

      if (wal.isAtOrBefore(cutover, wal.meta.checkpoint)) {
        break;
      }

      // Nothing left in WAL / pending batches but checkpoint still behind:
      // yield briefly then retry until timeout forces progress.
      final idle =
          !wal.hasPendingParallelBatches && wal.pendingQueueLength == 0;
      await Future.delayed(
        Duration(milliseconds: idle ? 50 : 20),
      );
    }

    if (!wal.isAtOrBefore(cutover, wal.meta.checkpoint)) {
      Logger.warn(
        'WAL cutover not confirmed in space [$spaceName] after wait: '
        'cutover=$cutover checkpoint=${wal.meta.checkpoint}',
      );
    }
  }

  Future<void> _forceDrainWalAndJournal() async {
    try {
      await _dataStore.walManager
          .flushQueueCompletely()
          .timeout(const Duration(seconds: 15));
    } on TimeoutException {
      Logger.warn('WAL queue drain timed out during cutover wait');
    } catch (e) {
      Logger.warn('WAL queue drain failed during cutover wait', rawError: e);
    }
    try {
      await _dataStore.parallelJournalManager
          .flushCompletely()
          .timeout(const Duration(seconds: 15));
    } on TimeoutException {
      Logger.warn('Journal flush timed out during cutover wait');
    } catch (e) {
      Logger.warn('Journal flush failed during cutover wait', rawError: e);
    }
  }

  /// Sort operations to ensure they are executed in correct order
  Future<void> _reconcilePhysicalIndexesAfterSchemaCutover(
    DataStoreImpl migrationInstance,
    TableContext table, {
    required TableSchema? oldSchema,
    required TableSchema targetSchema,
    required List<MigrationOperation> operations,
  }) async {
    if (oldSchema == null || migrationInstance.tableMetaManager == null) {
      return;
    }

    // Use TableSchema.getAllIndexes() directly here. tableMetaManager caches by
    // table name, and during cutover that cache may already contain the target
    // schema for the same name; this reconciliation must compare the real old
    // snapshot against the real target schema.
    final oldIndexes = oldSchema.getAllIndexes();
    final targetIndexes = targetSchema.getAllIndexes();
    if (oldIndexes.isEmpty && targetIndexes.isEmpty) {
      return;
    }

    final fieldRenames = _buildFieldRenameHints(operations);
    final targetByUid = <IndexUid, IndexSchema>{
      for (final index in targetIndexes)
        if (index.indexUid.isNotEmpty) index.indexUid: index,
    };
    final handledOldUids = <IndexUid>{};
    final updatedUids = <IndexUid>{};

    if (fieldRenames.isNotEmpty) {
      for (final oldIndex in oldIndexes) {
        final usesRenamedField =
            oldIndex.fields.any((field) => fieldRenames.containsKey(field));
        if (!usesRenamedField) {
          continue;
        }

        final targetIndex =
            _findIndexAfterFieldRename(oldIndex, targetIndexes, fieldRenames);
        if (targetIndex == null) {
          continue;
        }

        if (oldIndex.indexUid.isNotEmpty) {
          handledOldUids.add(oldIndex.indexUid);
        }
        bool typeChanged = false;
        for (final oldFieldName in oldIndex.fields) {
          final newFieldName = fieldRenames[oldFieldName] ?? oldFieldName;
          final oldIsPk = oldFieldName == oldSchema.primaryKey;
          final newIsPk = newFieldName == targetSchema.primaryKey;
          if (oldIsPk || newIsPk) {
            if (oldIsPk != newIsPk ||
                oldSchema.primaryKeyConfig.type !=
                    targetSchema.primaryKeyConfig.type) {
              typeChanged = true;
              break;
            }
            continue;
          }
          FieldSchema? oldField;
          for (final f in oldSchema.fields) {
            if (f.name == oldFieldName) {
              oldField = f;
              break;
            }
          }
          FieldSchema? targetField;
          for (final f in targetSchema.fields) {
            if (f.name == newFieldName) {
              targetField = f;
              break;
            }
          }
          if (oldField != null &&
              targetField != null &&
              oldField.type != targetField.type) {
            typeChanged = true;
            break;
          }
        }

        if (_sameIndexBuildDefinition(oldIndex, targetIndex,
                ignoreFields: true) &&
            !typeChanged) {
          await migrationInstance.indexManager
              ?.reconcileIndexAfterLogicalRename(
            table,
            indexUid: oldIndex.indexUid,
            legacyLogicalName: oldIndex.actualIndexName,
          );
          if (targetIndex.indexUid.isNotEmpty) {
            updatedUids.add(targetIndex.indexUid);
          }
        } else {
          await migrationInstance.indexManager
              ?.deleteIndexArtifactsForMigration(
            table,
            indexUid: oldIndex.indexUid,
          );
        }
      }
    }

    for (final oldIndex in oldIndexes) {
      final oldUid = oldIndex.indexUid;
      if (oldUid.isNotEmpty && handledOldUids.contains(oldUid)) {
        continue;
      }

      final targetIndex = oldUid.isNotEmpty
          ? targetByUid[oldUid]
          : targetIndexes.cast<IndexSchema?>().firstWhere(
                (t) => t!.actualIndexName == oldIndex.actualIndexName,
                orElse: () => null,
              );
      if (targetIndex == null) {
        if (oldUid.isNotEmpty) {
          await migrationInstance.indexManager
              ?.deleteIndexArtifactsForMigration(
            table,
            indexUid: oldUid,
          );
        }
        continue;
      }

      if (oldUid.isNotEmpty && updatedUids.contains(oldUid)) {
        continue;
      }

      bool typeChanged = false;
      for (final fieldName in oldIndex.fields) {
        FieldSchema? oldField;
        for (final f in oldSchema.fields) {
          if (f.name == fieldName) {
            oldField = f;
            break;
          }
        }
        FieldSchema? targetField;
        for (final f in targetSchema.fields) {
          if (f.name == fieldName) {
            targetField = f;
            break;
          }
        }
        if (oldField != null &&
            targetField != null &&
            oldField.type != targetField.type) {
          typeChanged = true;
          break;
        }
      }

      if (!_sameIndexBuildDefinition(oldIndex, targetIndex) || typeChanged) {
        await migrationInstance.indexManager?.deleteIndexArtifactsForMigration(
          table,
          indexUid: oldIndex.indexUid,
        );
      }
    }
  }

  Future<void> _reconcileSchemaSideEffectsAfterSchemaCutover(
    DataStoreImpl migrationInstance,
    TableContext table, {
    required TableSchema? oldSchema,
    required TableSchema? targetSchema,
    required List<MigrationOperation> operations,
    required MigrationTask task,
  }) async {
    if (targetSchema == null) {
      return;
    }

    await _reconcilePhysicalIndexesAfterSchemaCutover(
      migrationInstance,
      table,
      oldSchema: oldSchema,
      targetSchema: targetSchema,
      operations: operations,
    );

    // Clean physical indexes for referencing child tables in this space
    final droppedChildIndexes = task.referencingChildIndexesToDrop;
    if (droppedChildIndexes != null && droppedChildIndexes.isNotEmpty) {
      final schemaMgr = migrationInstance.tableMetaManager;
      if (schemaMgr != null) {
        for (final entry in droppedChildIndexes.entries) {
          final childTableUid = entry.key;
          final childSchema = await schemaMgr.getTableSchema(childTableUid);
          if (childSchema != null) {
            // Prefer uid -- child may have been renamed since the task was created.
            final childTableCtx =
                await schemaMgr.getTableContext(childTableUid);
            if (childTableCtx == null) continue;
            for (final indexUid in entry.value) {
              await migrationInstance.indexManager
                  ?.deletePhysicalIndexArtifacts(
                childTableCtx,
                indexUid,
              );
            }
          }
        }
      }
    }
  }

  Future<void> _syncReferencingForeignKeysMetadata(
    TableContext parentTable, {
    required TableSchema targetSchema,
    required List<MigrationOperation> operations,
    Set<String>? parentTableNames,
    Map<TableUid, List<IndexUid>>? outDroppedChildIndexes,
  }) async {
    final currentParentName = parentTable.tableName.value;
    final parentNames = <String>{
      currentParentName,
      ...?parentTableNames,
    };
    final schemaMgr = _dataStore.tableMetaManager;
    final fkManager = _dataStore.foreignKeyManager;
    if (fkManager == null || schemaMgr == null) {
      return;
    }

    final referencingTables =
        await fkManager.findReferencingTables(parentTable);
    if (referencingTables.isEmpty) {
      return;
    }

    final fieldOps = operations.where((op) {
      return _extractFieldRenamePair(op) != null ||
          op.type == MigrationType.removeField;
    }).toList(growable: false);

    for (final entry in referencingTables.entries) {
      final childTableUid = entry.key;
      final childSchema = await schemaMgr.getTableSchema(childTableUid);
      if (childSchema == null) {
        continue;
      }

      var updatedChildSchema = childSchema;
      var childChanged = false;

      for (final op in fieldOps) {
        final renamePair = _extractFieldRenamePair(op);
        if (renamePair != null) {
          final renamed = _applyParentFieldRenameToChildSchema(
            updatedChildSchema,
            parentNames,
            renamePair.oldName,
            renamePair.newName,
          );
          if (renamed != null) {
            updatedChildSchema = renamed;
            childChanged = true;
          }
        } else if (op.type == MigrationType.removeField &&
            op.fieldName != null) {
          final removed = _applyParentFieldRemovalToChildSchema(
            updatedChildSchema,
            parentNames,
            op.fieldName!,
          );
          if (removed != null) {
            updatedChildSchema = removed;
            childChanged = true;
          }
        }
      }

      final childFksOnParent = updatedChildSchema.foreignKeys
          .where((fk) => parentNames.contains(fk.referencedTable))
          .toList(growable: false);
      final childTableName = childSchema.name;
      for (final fk in childFksOnParent) {
        if (!updatedChildSchema.validateForeignKeyWithReferencedTable(
          fk,
          targetSchema,
        )) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaForeignKey,
              message:
                  'Foreign key ${fk.actualName} in table $childTableName is no longer compatible with the migrated table $currentParentName.',
              tableName: childTableName,
              field: fk.fields.join(','),
              wrongValue: {
                'fkName': fk.actualName,
                'referencedTable': currentParentName,
              },
            )
          ]);
        }
      }

      if (!childChanged) {
        continue;
      }

      final childTableCtx = await schemaMgr.getTableContext(childTableUid);
      if (childTableCtx == null) continue;

      if (outDroppedChildIndexes != null) {
        // Regenerate auto indexes to reflect the foreign key changes in newChildIndexes
        final updatedChildSchemaWithAuto =
            updatedChildSchema.generateAutoIndexes(oldSchema: childSchema);

        final oldChildIndexes = childSchema.getAllIndexes();
        final newChildIndexes = updatedChildSchemaWithAuto.getAllIndexes();
        final droppedUids = <IndexUid>[];

        for (final oldIdx in oldChildIndexes) {
          final stillExists = oldIdx.indexUid.isNotEmpty
              ? newChildIndexes
                  .any((newIdx) => newIdx.indexUid == oldIdx.indexUid)
              : newChildIndexes.any(
                  (newIdx) => newIdx.actualIndexName == oldIdx.actualIndexName,
                );
          if (!stillExists && oldIdx.indexUid.isNotEmpty) {
            droppedUids.add(oldIdx.indexUid);
          }
        }

        if (droppedUids.isNotEmpty) {
          outDroppedChildIndexes[childTableUid] = droppedUids;
        }
      }

      final childUid = updatedChildSchema.tableUid;
      final childSchemaToSave = updatedChildSchema.copyWith(
        tableUid: childUid,
        schemaVersion: GlobalIdGenerator.generate("s"),
      );
      await schemaMgr.updateTableMeta(
        childTableCtx.tableUid,
        schema: childSchemaToSave,
      );
      await fkManager.updateSystemTableForTable(
        childTableCtx,
        updatedChildSchema,
      );
    }
  }

  TableSchema? _applyParentFieldRenameToChildSchema(
    TableSchema childSchema,
    Set<String> parentTableNames,
    String oldFieldName,
    String newFieldName,
  ) {
    var changed = false;
    final updatedForeignKeys = childSchema.foreignKeys.map((fk) {
      if (!parentTableNames.contains(fk.referencedTable) ||
          !fk.referencedFields.contains(oldFieldName)) {
        return fk;
      }
      changed = true;
      return fk.copyWith(
        referencedFields: fk.referencedFields
            .map((field) => field == oldFieldName ? newFieldName : field)
            .toList(growable: false),
      );
    }).toList(growable: false);

    if (!changed) {
      return null;
    }
    return childSchema.copyWith(foreignKeys: updatedForeignKeys);
  }

  TableSchema? _applyParentFieldRemovalToChildSchema(
    TableSchema childSchema,
    Set<String> parentTableNames,
    String removedFieldName,
  ) {
    var changed = false;
    final updatedForeignKeys = <ForeignKeySchema>[];
    for (final fk in childSchema.foreignKeys) {
      if (parentTableNames.contains(fk.referencedTable) &&
          fk.referencedFields.contains(removedFieldName)) {
        changed = true;
        continue;
      }
      updatedForeignKeys.add(fk);
    }

    if (!changed) {
      return null;
    }
    return childSchema.copyWith(foreignKeys: updatedForeignKeys);
  }

  IndexSchema? _findIndexAfterFieldRename(
    IndexSchema oldIndex,
    List<IndexSchema> targetIndexes,
    Map<String, String> fieldRenames,
  ) {
    if (oldIndex.indexUid.isNotEmpty) {
      for (final target in targetIndexes) {
        if (target.indexUid == oldIndex.indexUid) {
          return target;
        }
      }
    }

    final expectedFields = oldIndex.fields
        .map((field) => fieldRenames[field] ?? field)
        .toList(growable: false);

    for (final target in targetIndexes) {
      final sameNamedExplicitIndex = oldIndex.indexName != null &&
          target.indexName != null &&
          oldIndex.indexName == target.indexName;
      if (sameNamedExplicitIndex &&
          _sameFieldList(target.fields, expectedFields)) {
        return target;
      }

      if (oldIndex.indexName == null &&
          target.indexName == null &&
          _sameFieldList(target.fields, expectedFields)) {
        return target;
      }
    }
    return null;
  }

  bool _sameIndexBuildDefinition(
    IndexSchema a,
    IndexSchema b, {
    bool ignoreFields = false,
  }) {
    if (a.unique != b.unique || a.type != b.type) {
      return false;
    }
    if ((a.vectorConfig == null) != (b.vectorConfig == null)) {
      return false;
    }
    if (a.vectorConfig != b.vectorConfig) {
      return false;
    }
    return ignoreFields || _sameFieldList(a.fields, b.fields);
  }

  bool _sameFieldList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// True when [schema] already enforces single-field uniqueness on [fieldName]
  /// via [FieldSchema.unique] or a single-column unique index (explicit/auto).
  ///
  /// [fieldName] may be the **new** name after renames; [fieldRenames] is
  /// `oldName -> newName` so old schema fields/indexes can still match.
  bool _hasSingleFieldUniqueConstraint(
    TableSchema schema,
    String fieldName, {
    Map<String, String> fieldRenames = const {},
  }) {
    bool matches(String schemaFieldName) =>
        schemaFieldName == fieldName ||
        fieldRenames[schemaFieldName] == fieldName;

    for (final field in schema.fields) {
      if (matches(field.name) && field.unique) {
        return true;
      }
    }
    for (final idx in schema.getAllIndexes()) {
      if (idx.unique && idx.fields.length == 1 && matches(idx.fields.first)) {
        return true;
      }
    }
    return false;
  }

  /// Early-exit scan -- prefer over repeated `.any` on hot migration paths.
  bool _containsMigrationType(
    List<MigrationOperation> operations,
    MigrationType type,
  ) {
    for (final op in operations) {
      if (op.type == type) return true;
    }
    return false;
  }

  bool _containsPromotePrimaryKeyOp(List<MigrationOperation> operations) =>
      _containsMigrationType(
        operations,
        MigrationType.promoteFieldToPrimaryKey,
      );

  /// Pre-lock emptiness probe for promote shadow-path selection.
  ///
  /// Checks **all** migration scopes for non-global tables (shared meta +
  /// per-space data). Current-space-only probes would falsely take the empty
  /// cutover path and corrupt other spaces that still hold old-PK records.
  ///
  /// Relies on persisted/buffer record counts -- no query scan.
  Future<bool> _probePromoteNonEmptyHint(
    TableUid tableUid, {
    TableSchema? schema,
  }) async {
    try {
      final scopes = await _getMigrationScopesForSchema(schema);
      for (final space in scopes) {
        if (await _probePromoteNonEmptyInSpace(tableUid, space)) {
          return true;
        }
      }
      return false;
    } catch (_) {
      // Fail safe: prefer shadow path when probe is unreliable.
      return true;
    }
  }

  /// True when [tableUid] has committed or buffered records in [space].
  Future<bool> _probePromoteNonEmptyInSpace(
    TableUid tableUid,
    String space,
  ) async {
    final isGlobal = space == _globalMigrationScope;
    final reusePrimary = isGlobal || _dataStore.currentSpaceName == space;
    final instance = reusePrimary
        ? _dataStore
        : DataStoreImpl(
            dbPath: _dataStore.config.dbPath,
            dbName: _dataStore.config.dbName,
            config: _dataStore.config.copyWith(spaceName: space),
            modules: _dataStore.modules,
            isMigrationInstance: true,
          );
    try {
      if (!reusePrimary) {
        await instance.initialize();
      }
      final probeCtx =
          await instance.tableMetaManager?.getTableContext(tableUid);
      if (probeCtx == null) {
        // Meta missing in this space -- treat as empty for data dirs.
        return false;
      }
      final diskCount =
          await instance.tableDataManager.getTableRecordCount(probeCtx);
      if (diskCount > 0) return true;
      return instance.writeBufferManager
          .hasPendingWritesForUid(probeCtx.tableUid);
    } finally {
      if (!reusePrimary) {
        await instance.close();
      }
    }
  }

  /// Resolve [SchemaBuilder.renamePrimaryKey] shorthand and fill missing
  /// [MigrationOperation.oldPrimaryKeyConfig] on [setPrimaryKeyConfig] and
  /// [promoteFieldToPrimaryKey] ops from [oldSchema].
  /// Returns the original list when nothing needs normalization.
  List<MigrationOperation> _normalizeAndEnrichPrimaryKeyOps(
    List<MigrationOperation> operations,
    TableSchema oldSchema,
  ) {
    var needsEnrich = false;
    for (final op in operations) {
      if ((op.type == MigrationType.setPrimaryKeyConfig &&
              (op.primaryKeyConfig == null ||
                  op.oldPrimaryKeyConfig == null)) ||
          (op.type == MigrationType.promoteFieldToPrimaryKey &&
              op.oldPrimaryKeyConfig == null)) {
        needsEnrich = true;
        break;
      }
    }
    if (!needsEnrich) return operations;

    var currentPk = oldSchema.primaryKeyConfig;
    return [
      for (final op in operations)
        if (op.type == MigrationType.setPrimaryKeyConfig &&
            (op.primaryKeyConfig == null || op.oldPrimaryKeyConfig == null))
          () {
            final oldPk = op.oldPrimaryKeyConfig ?? currentPk;
            final PrimaryKeyConfig? newPk = op.primaryKeyConfig ??
                (op.newName != null
                    ? currentPk.copyWith(name: op.newName!)
                    : null);
            if (newPk != null) {
              currentPk = newPk;
            }
            return MigrationOperation(
              type: op.type,
              newName: op.newName,
              primaryKeyConfig: newPk,
              oldPrimaryKeyConfig: oldPk,
            );
          }()
        else if (op.type == MigrationType.setPrimaryKeyConfig)
          () {
            if (op.primaryKeyConfig != null) {
              currentPk = op.primaryKeyConfig!;
            }
            return op;
          }()
        else if (op.type == MigrationType.promoteFieldToPrimaryKey &&
            op.oldPrimaryKeyConfig == null)
          () {
            final updated = MigrationOperation(
              type: op.type,
              fieldName: op.fieldName,
              sourceFieldId: op.sourceFieldId,
              primaryKeyConfig: op.primaryKeyConfig,
              oldPrimaryKeyConfig: currentPk,
              discardOldPrimaryKey: op.discardOldPrimaryKey ?? true,
            );
            if (op.primaryKeyConfig != null) {
              currentPk = op.primaryKeyConfig!;
            }
            return updated;
          }()
        else
          op,
    ];
  }

  /// Sort operations to ensure they are executed in correct order
  List<MigrationOperation> _sortOperations(
      List<MigrationOperation> operations) {
    // Define operation type priority
    final typePriority = {
      MigrationType.promoteFieldToPrimaryKey: 0,
      MigrationType.setPrimaryKeyConfig: 1,
      MigrationType.setTableTtlConfig: 2,
      MigrationType.setTableCapacityConfig: 3,
      MigrationType.addIndex: 4,
      MigrationType.modifyIndex: 5,
      MigrationType.renameIndex: 6,
      MigrationType.removeIndex: 7,
      MigrationType.addField: 8,
      MigrationType.modifyField: 9,
      MigrationType.renameField: 10,
      MigrationType.removeField: 11,
      MigrationType.renameTable: 12,
      MigrationType.dropTable: 13,
    };

    // Sort operations by priority
    operations.sort((a, b) =>
        (typePriority[a.type] ?? 99).compareTo(typePriority[b.type] ?? 99));

    // When a PK rename targets a name freed in the same batch (via
    // removeField/renameField), move those freeing operations ahead of
    // setPrimaryKeyConfig so target names never collide mid-batch.
    final pkTargetNames = <String>{};
    for (final op in operations) {
      if (op.type == MigrationType.setPrimaryKeyConfig) {
        final newPkName = op.primaryKeyConfig?.name ?? op.newName;
        final oldPkName = op.oldPrimaryKeyConfig?.name;
        if (newPkName != null &&
            (oldPkName == null || oldPkName != newPkName)) {
          pkTargetNames.add(newPkName);
        }
      }
    }
    if (pkTargetNames.isEmpty) {
      return operations;
    }

    final namesToFree = Set<String>.from(pkTargetNames);
    final prePkIndicesReversed = <int>[];
    final prePkSet = <int>{};
    var progress = true;
    while (progress) {
      progress = false;
      for (var i = 0; i < operations.length; i++) {
        if (prePkSet.contains(i)) continue;
        final op = operations[i];
        if ((op.type == MigrationType.removeField ||
                op.type == MigrationType.renameField) &&
            op.fieldName != null &&
            namesToFree.contains(op.fieldName)) {
          prePkSet.add(i);
          prePkIndicesReversed.add(i);
          if (op.type == MigrationType.renameField && op.newName != null) {
            namesToFree.add(op.newName!);
          }
          progress = true;
        }
      }
    }
    if (prePkSet.isEmpty) {
      return operations;
    }

    final reordered = <MigrationOperation>[];
    for (var i = prePkIndicesReversed.length - 1; i >= 0; i--) {
      final op = operations[prePkIndicesReversed[i]];
      if (op.type == MigrationType.removeField) {
        reordered.add(op);
      }
    }
    for (var i = prePkIndicesReversed.length - 1; i >= 0; i--) {
      final op = operations[prePkIndicesReversed[i]];
      if (op.type == MigrationType.renameField) {
        reordered.add(op);
      }
    }
    for (var i = 0; i < operations.length; i++) {
      if (!prePkSet.contains(i)) {
        reordered.add(operations[i]);
      }
    }
    return reordered;
  }

  /// Backfill one space for promoteFieldToPrimaryKey (old -> shadow via upsert).
  ///
  /// Old table is the source of truth. Concurrent online dual-writes already
  /// upsert the shadow; this scan catches remaining records. Uses batchUpsert
  /// (idempotent) instead of point-query skip + batchInsert.
  Future<void> _backfillPromoteSpace({
    required DataStoreImpl migrationInstance,
    required MigrationTask currentTask,
    required String space,
    required TableSchema? oldSchema,
    required FieldStorageLayout? oldFieldLayout,
    required CancellationToken migrationController,
    required Future<void> Function(MigrationTask updated) onTaskUpdated,
  }) async {
    final shadowUid = currentTask.shadowTableUid;
    final targetSchema = currentTask.targetSchemaSnapshot;
    if (shadowUid == null || targetSchema == null || oldSchema == null) {
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message: 'Promote backfill missing shadow/target/old schema for task '
              '${currentTask.taskId}',
        ),
      ]);
    }

    final oldCtx = await migrationInstance.tableMetaManager?.getTableContext(
          currentTask.tableUid,
        ) ??
        await _requireTableContextByUid(currentTask.tableUid);
    final shadowCtx =
        await migrationInstance.tableMetaManager?.getTableContext(shadowUid);
    if (shadowCtx == null) {
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message: 'Promote shadow table meta not found: ${shadowUid.value} '
              '(task ${currentTask.taskId})',
        ),
      ]);
    }

    final decodeFieldStructureOverride = oldFieldLayout == null
        ? null
        : _dataStore.tableMetaManager
            ?.buildStorageFieldStructureFromLayout(oldFieldLayout);

    final startCursor = currentTask.checkpointKeyForSpace(space);
    final writeBatchSize = max(1, migrationInstance.config.writeBatchSize);
    final targetPk = targetSchema.primaryKey;
    final shadowTableName = shadowCtx.tableName.value;
    final promoteDesc = getPromoteRuntime(currentTask.tableUid);
    if (promoteDesc == null) {
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message: 'Promote runtime missing during backfill for task '
              '${currentTask.taskId}',
        ),
      ]);
    }

    Logger.info(
      'Promote backfill start: table=${oldCtx.tableName} space=$space '
      'task=${currentTask.taskId}',
    );

    Future<bool> processRecords(List<Map<String, dynamic>> records) async {
      if (migrationController.isCancelled) return false;
      if (records.isEmpty) return true;

      await migrationInstance.backgroundWriteScheduler.waitIfCongested(
        writeBatchSize: writeBatchSize,
        normalQueueLength: migrationInstance.writeBufferManager.queueLength,
        isMemoryMode:
            migrationInstance.config.persistenceMode == PersistenceMode.memory,
        getMemoryStatus: () =>
            migrationInstance.resourceManager?.memoryStatus ??
            ResourceStatus.normal,
        refreshResourceStatus: () =>
            migrationInstance.resourceManager?.triggerImmediateCheck() ??
            Future<void>.value(),
        cancellationToken: migrationController,
      );
      if (migrationController.isCancelled) return false;

      final yieldController = YieldController(
        'MigrationManager.promoteBackfill',
        checkInterval: 64,
      );

      // Old-working records already include sibling ops; promote PK reshape only
      // (same as online dual-write mirror).
      final isKvTable = SystemTable.isKeyValueTable(currentTask.tableName);
      final toUpsert = <Map<String, dynamic>>[];
      for (final raw in records) {
        final y4 = yieldController.maybeYield();
        if (y4 != null) await y4;
        if (migrationController.isCancelled) return false;
        final transformed = Map<String, dynamic>.from(raw);
        transformPromoteOldToNewInPlace(transformed, promoteDesc);
        if (isKvTable) {
          transformed[SystemTable.keyValueValueField] = LegacyKvDecoder.decode(
              transformed[SystemTable.keyValueValueField]);
        }
        final pkValue = transformed[targetPk]?.toString();
        if (pkValue == null || pkValue.isEmpty) continue;
        toUpsert.add(transformed);
      }

      if (toUpsert.isNotEmpty) {
        try {
          final upsertResult = await migrationInstance.batchUpsert(
            shadowTableName,
            toUpsert,
            allowPartialErrors: true,
            returnResultDetails: false,
            enablePromoteDualWrite: false,
          );
          // Business-only: tolerate (often dual-write race). Otherwise throw
          // with the original statuses -- never synthesize a generic type.
          if (upsertResult.hasErrors) {
            final statuses = upsertResult.statuses;
            final businessOnly = statuses.isNotEmpty &&
                statuses.every((s) =>
                    s.type == ResultType.success || s.type.isBusinessError);
            if (!businessOnly && statuses.isNotEmpty) {
              throw DbException(statuses);
            }
          }
        } on DbClosedException {
          // Shutdown / cooperative cancel -- stop without wrapping.
          return false;
        }
      }
      return true;
    }

    await migrationInstance.queryExecutor.queryEachBatch(
      oldCtx,
      batchSize: 1000,
      checkpointCursor: startCursor,
      cancellationToken: migrationController,
      decodeSchema: oldSchema,
      decodeFieldStructureOverride: decodeFieldStructureOverride,
      onBatch: (records, currentCursor, nextCursor) async {
        final ok = await processRecords(records);
        if (!ok) return false;
        // Advance checkpoint when the batch did not hard-fail. Business-only
        // upsert conflicts are tolerated; DbClosed stops without advancing
        // further batches (ok == false above).
        if (nextCursor != null) {
          await onTaskUpdated(currentTask.copyWith(
            spaceCheckpointKeys: {
              ...currentTask.spaceCheckpointKeys,
              space: nextCursor,
            },
          ));
        }
        return true;
      },
    );

    if (migrationController.isCancelled) {
      throw DbClosedException('Promote backfill stopped for space [$space]');
    }
    await migrationInstance.parallelJournalManager.flushCompletely();
  }

  /// Discard in-memory work for the doomed old (logical) table before its
  /// directory is deleted. Key-migration / large-op BWS entries on the old
  /// tree must not block promote swap -- those files are going away.
  Future<void> _discardDoomedPromoteLogicalBuffers(
    DataStoreImpl instance,
    TableUid logicalUid,
  ) async {
    await instance.writeBufferManager.clearTableByUid(logicalUid);
    await instance.backgroundWriteScheduler.clearEntriesForTableUid(logicalUid);
  }

  /// Swap one space's shadow directory onto the logical table path.
  ///
  /// Idempotent for crash restart:
  /// - shadow gone + logical present -> already swapped; no-op
  /// - both gone -> empty space never materialized dirs (or already cleaned); no-op
  /// - shadow present -> delete logical (if any) then move shadow -> logical
  Future<void> _swapPromoteDirectoriesForInstance({
    required DataStoreImpl instance,
    required TableUid logicalUid,
    required TableUid shadowUid,
    required String space,
    required String taskId,
  }) async {
    // Prefer sync path when TableContext is already warm; fall back to uid
    // resolve for cold promote swap / crash restart.
    final logicalCtx =
        await instance.tableMetaManager?.getTableContext(logicalUid);
    final shadowCtx =
        await instance.tableMetaManager?.getTableContext(shadowUid);
    final logicalPath = logicalCtx != null
        ? instance.pathManager.getTablePathByContext(logicalCtx)
        : await instance.pathManager.getTablePathByUid(logicalUid);
    final shadowPath = shadowCtx != null
        ? instance.pathManager.getTablePathByContext(shadowCtx)
        : await instance.pathManager.getTablePathByUid(shadowUid);

    final shadowExists = await instance.storage.existsDirectory(shadowPath);
    final logicalExists = await instance.storage.existsDirectory(logicalPath);

    if (!shadowExists) {
      if (logicalExists) {
        Logger.info(
          'Promote swap space=$space task=$taskId: shadow already applied '
          '(logical present at $logicalPath); skipping',
        );
        return;
      }
      // No dirs: space had no persisted records / never created trees. First write
      // after meta cutover will create the logical directory.
      Logger.info(
        'Promote swap space=$space task=$taskId: no shadow/logical dirs at '
        'shadow=$shadowPath logical=$logicalPath; skipping',
      );
      return;
    }

    if (logicalExists) {
      await instance.storage.deleteDirectory(logicalPath);
    }
    await instance.storage.moveDirectory(shadowPath, logicalPath);
    Logger.info(
      'Promote swap moved shadow -> logical for space=$space task=$taskId',
    );
  }

  /// Atomically swap shadow files onto the logical tableUid and drop shadow meta.
  ///
  /// Locking rule: never call [ParallelJournalManager.flushCompletely] while
  /// holding the logical/shadow table exclusive locks -- PJM re-acquires those
  /// locks and would deadlock (LockManager is not reentrant).
  ///
  /// Space rule: process spaces strictly one-by-one (open -> flush -> swap ->
  /// close). Keeping many migration [DataStoreImpl] instances open at once
  /// retains file handles across spaces and can fail delete/move with sharing
  /// violations (especially on Windows).
  Future<MigrationTask> _finalizePromoteSwap(MigrationTask task) async {
    final shadowUid = task.shadowTableUid;
    final targetSchema = task.targetSchemaSnapshot;
    final targetLayout = task.targetFieldLayoutSnapshot;
    if (shadowUid == null || targetSchema == null) {
      return task;
    }

    var updated = task.copyWith(promotePhase: PromotePhase.swapping);
    await _saveMigrationTask(updated);
    _updatePendingTaskInMemory(updated);

    final scopes = await _getMigrationScopesForSchema(targetSchema);
    final lockMgr = _dataStore.lockManager;
    // Stable order avoids ABBA with any other dual-lock path.
    final lockResources = <String>[
      _tableLockResource(task.tableUid),
      _tableLockResource(shadowUid),
    ]..sort();

    // Only retry when shadow business buffers raced into the flush->lock gap.
    const maxAttempts = 3;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      // Quiesce primary writers before touching directories.
      await _dataStore.parallelJournalManager.flushCompletely();

      final heldLocks = <String, String>{}; // resource -> opId
      var retryForShadow = false;
      try {
        if (lockMgr != null) {
          for (final resource in lockResources) {
            final opId = GlobalIdGenerator.generate('promote_swap_');
            final locked = await lockMgr.acquireExclusiveLock(resource, opId);
            if (!locked) {
              throw DbException([
                GeneralStatus(
                  type: ResultType.sysTimeoutLockAcquisition,
                  message:
                      'Timed out acquiring exclusive lock for promote swap on '
                      '${task.tableName}',
                ),
              ]);
            }
            heldLocks[resource] = opId;
          }
        }

        for (final space in scopes) {
          final isGlobal = space == _globalMigrationScope;
          final reusePrimary = isGlobal || _dataStore.currentSpaceName == space;
          final instance = reusePrimary
              ? _dataStore
              : DataStoreImpl(
                  dbPath: _dataStore.config.dbPath,
                  dbName: _dataStore.config.dbName,
                  config: _dataStore.config.copyWith(spaceName: space),
                  modules: _dataStore.modules,
                  isMigrationInstance: true,
                );
          try {
            if (!reusePrimary) {
              await instance.initialize();
              await instance.parallelJournalManager.flushCompletely();
            }

            await _discardDoomedPromoteLogicalBuffers(
              instance,
              task.tableUid,
            );

            // Shadow must be durable. Table lock blocks new primary writers;
            // secondary spaces are migration-only. Retry only on shadow WBM dirt.
            if (instance.writeBufferManager.hasPendingWritesForUid(shadowUid)) {
              Logger.info(
                'Promote swap retry ${attempt + 1}/$maxAttempts for '
                '${task.tableName} space=$space: shadow write buffer dirty',
              );
              retryForShadow = true;
              break;
            }

            await _swapPromoteDirectoriesForInstance(
              instance: instance,
              logicalUid: task.tableUid,
              shadowUid: shadowUid,
              space: space,
              taskId: task.taskId,
            );
          } finally {
            if (!reusePrimary) {
              // Release this space's file handles before opening the next.
              await instance.close();
            }
          }
        }

        if (retryForShadow) {
          continue;
        }

        final logicalName = task.oldSchemaSnapshot?.name ?? targetSchema.name;
        final finalSchema = targetSchema.copyWith(
          name: logicalName,
          tableUid: task.tableUid,
          primaryKeyConfig:
              targetSchema.primaryKeyConfig.copyWith(clearFromFieldId: true),
        );
        // Prefer live shadow layout; after crash it may already be deleted --
        // fall back to task snapshot so meta cutover stays idempotent.
        final shadowMeta =
            await _dataStore.tableMetaManager?.getTableMeta(shadowUid);
        final shadowLayout = shadowMeta?.fieldLayout ??
            await _dataStore.tableMetaManager?.getTableFieldLayout(shadowUid);
        final layoutToApply =
            (shadowLayout != null && shadowLayout.totalSlots > 0)
                ? shadowLayout
                : (targetLayout?.compactDeletedSlots() ?? targetLayout);
        await _dataStore.tableMetaManager?.updateTableMeta(
          task.tableUid,
          schema: finalSchema,
          layoutOverride: layoutToApply,
        );

        if (shadowMeta != null) {
          await _dataStore.tableMetaManager?.deleteTableMeta(shadowUid);
        }

        _clearPromoteRuntime(task.tableUid);
        final logicalCtx = await _tableContextForUid(task.tableUid);
        if (logicalCtx != null) {
          await _dataStore.cacheManager.invalidateCache(logicalCtx);
        }

        updated = updated.copyWith(
          promotePhase: PromotePhase.done,
          clearShadowTableUid: true,
          targetSchemaSnapshot: finalSchema,
          targetFieldLayoutSnapshot: layoutToApply,
        );
        await _saveMigrationTask(updated);
        _updatePendingTaskInMemory(updated);

        Logger.info(
          'Promote swap completed for table [$logicalName] '
          '(task ${task.taskId})',
        );
        return updated;
      } finally {
        if (lockMgr != null) {
          for (final entry in heldLocks.entries) {
            lockMgr.releaseExclusiveLock(entry.key, entry.value);
          }
        }
      }
    }

    throw DbException([
      GeneralStatus(
        type: ResultType.engError,
        message: 'Promote swap gave up after $maxAttempts attempts for '
            'table [${task.tableName}] (task ${task.taskId}): '
            'shadow write buffer stayed dirty across flush/lock.',
      ),
    ]);
  }

  /// Apply migration operations to records
  Future<List<BufferEntry>> _applyMigrationOperations(
      List<Map<String, dynamic>> records, List<MigrationOperation> operations,
      {TableSchema? oldSchema, required String targetSchemaVersion}) async {
    if (records.isEmpty || operations.isEmpty) {
      final timestamp = DateTime.now();
      return records
          .map((r) => BufferEntry(
                operation: BufferOperationType.update,
                data: r,
                timestamp: timestamp,
                walPointer: const WalPointer(partitionIndex: -1, entrySeq: 0),
                schemaVersion: targetSchemaVersion,
              ))
          .toList();
    }
    // Get max concurrent
    final maxConcurrent = _dataStore.config.maxConcurrency;

    // Batch size
    final int batchSize = (records.length / maxConcurrent).ceil();

    // Create batches
    final batches = <List<Map<String, dynamic>>>[];
    for (int i = 0; i < records.length; i += batchSize) {
      final end = min(i + batchSize, records.length);
      batches.add(records.sublist(i, end));
    }

    // Parallel processing all batches
    final batchResults =
        await Future.wait(batches.map((batch) => ComputeManager.run(
              ComputeTask(
                function: processMigrationRecords,
                message: MigrationRecordProcessRequest(
                  records: batch,
                  operations: operations,
                  oldSchema: oldSchema,
                  yieldDurationMs: _dataStore.config.yieldDurationMs,
                  targetSchemaVersion: targetSchemaVersion,
                ),
              ),
              useIsolate: records.length > 500,
            )));

    // Merge results
    final allProcessedEntries = <BufferEntry>[];
    for (final batchResult in batchResults) {
      if (batchResult.success) {
        allProcessedEntries.addAll(batchResult.migratedEntries);
      } else {
        // Critical error: fail the entire migration task to prevent data loss
        throw DbException([
          GeneralStatus(
            type: ResultType.sysMigrationBatchExecutionFailed,
            message: 'Batch migration failed: ${batchResult.errorMessage}',
          )
        ]);
      }
    }

    return allProcessedEntries;
  }

  /// Cleanup task files after completion.
  ///
  /// Order matters for concurrent [queryTaskStatus] / recovery:
  /// remove mapping first (source of truth that the task is gone), then delete
  /// the file. Mapping persist must succeed before delete -- otherwise a failed
  /// meta write would leave "in mapping / file missing". Crash after mapping
  /// removal may leave an orphan file (harmless GC later).
  Future<void> _cleanupTask(MigrationTask task) async {
    try {
      final mappingRemoved = await _runMigrationMetaWrite(() async {
        final meta = await _getOrLoadMigrationMeta();
        if (meta.directoryMapping.getDirIndex(task.taskId) == null) {
          return true;
        }
        final updatedMapping = meta.directoryMapping.removeId(task.taskId);
        return await _saveMigrationMeta(
          meta.copyWith(directoryMapping: updatedMapping),
        );
      });

      if (!mappingRemoved) {
        Logger.warn(
          'Skip deleting migration task file because mapping update failed: '
          'taskId[${task.taskId}]',
        );
        return;
      }

      final taskPath = _dataStore.pathManager
          .getMigrationTaskPath(task.dirIndex, task.taskId);
      if (await _dataStore.storage.existsFile(taskPath)) {
        await _dataStore.storage.deleteFile(taskPath);
      }
    } catch (e) {
      if (e is DbClosedException) return;
      Logger.error('Cleanup migration task failed', rawError: e);
    }
  }

  /// initialize migration manager, recover unfinished tasks and sort conflict tasks to the front
  Future<void> initialize({
    List<TableSchema> userSchemas = const [],
    List<TableSchema> systemSchemas = const [],
  }) async {
    try {
      _runtimeMigrations.clear();
      await _recoverPendingSchemaTasksFromDisk(
        userSchemas: userSchemas,
        systemSchemas: systemSchemas,
      );

      await syncHasMigrationTask();
    } catch (e) {
      Logger.error('Failed to initialize migration manager', rawError: e);
    }
  }

  /// Returns a map of pending table renames: oldTableName -> newTableName
  Map<String, String> getPendingTableRenames() {
    final renames = <String, String>{};
    for (final task in _pendingTasks) {
      final renameOp = _findRenameOperation(task.operations);
      if (renameOp != null && renameOp.newTableName != null) {
        renames[task.tableName] = renameOp.newTableName!;
      }
    }
    return renames;
  }

  /// Load unfinished schema migration tasks from disk into [_pendingTasks].
  Future<void> _recoverPendingSchemaTasksFromDisk({
    List<TableSchema> userSchemas = const [],
    List<TableSchema> systemSchemas = const [],
  }) async {
    final meta = await _getOrLoadMigrationMeta();
    if (meta.directoryMapping.idToDir.isEmpty) return;

    final tasksToRemove = <String>[];

    for (final entry in meta.directoryMapping.idToDir.entries) {
      final taskId = entry.key;
      final dirIndex = entry.value;

      try {
        final taskPath =
            _dataStore.pathManager.getMigrationTaskPath(dirIndex, taskId);
        final fileExists = await _dataStore.storage.existsFile(taskPath);

        if (!fileExists) {
          Logger.info(
            'Task file not found but exists in mapping: taskId[$taskId], dirIndex[$dirIndex], cleaning up mapping',
          );
          tasksToRemove.add(taskId);
          continue;
        }

        final taskBytes = await _dataStore.storage.readAsBytes(taskPath);

        if (taskBytes.isNotEmpty) {
          final task = MigrationTaskCodec.decodeFile(
            taskBytes,
            encryptionManager: _dataStore.encryptionManager,
          );

          // Promote swap may leave pendingMigrationSpaces empty while
          // shadowTableUid is still set (crash between last-space drain and
          // finalize). Keep those tasks queued until finalize clears shadow.
          final awaitingPromoteFinalize = task.shadowTableUid != null;
          if (task.pendingMigrationSpaces.isNotEmpty ||
              awaitingPromoteFinalize) {
            if (_pendingTasks.any((t) => t.taskId == task.taskId)) continue;
            Logger.info(
              awaitingPromoteFinalize && task.pendingMigrationSpaces.isEmpty
                  ? 'Found promote task awaiting finalize: taskId[${task.taskId}], '
                      'table[${task.tableName}], shadow=${task.shadowTableUid!.value}'
                  : 'Found unfinished migration task: taskId[${task.taskId}], '
                      'table[${task.tableName}], remaining spaces[${task.pendingMigrationSpaces.length}]',
            );
            _pendingTasks.add(task);
          } else {
            Logger.info(
              'Task completed but still in mapping: taskId[$taskId], cleaning up mapping',
            );
            tasksToRemove.add(taskId);
          }
        } else {
          Logger.info(
            'Task file is empty: taskId[$taskId], dirIndex[$dirIndex], cleaning up mapping',
          );
          tasksToRemove.add(taskId);
        }
      } catch (e) {
        Logger.warn('Failed to load task: taskId[$taskId], cleaning up mapping',
            rawError: e);
        tasksToRemove.add(taskId);
      }
    }

    if (tasksToRemove.isNotEmpty) {
      await _cleanupOrphanedMappings(tasksToRemove);
    }

    if (_pendingTasks.isNotEmpty) {
      registerSchemaVersionsFromTasks(_pendingTasks);

      // Reconcile by stable tableUid (name may be stale after rename / cold cache).
      final seenTableUids = <String>{};
      for (final task in List<MigrationTask>.from(_pendingTasks)) {
        final uid = task.tableUid;
        if (uid.isEmpty || !seenTableUids.add(uid.value)) continue;
        try {
          final table = await _tableContextForUid(uid);
          if (table == null) {
            // Meta gone: drop-only tasks still need to drain other spaces'
            // data dirs via the space loop (exists -> skip / uid path). Non-drop
            // orphans cannot cut over - remove them so startup does not loop
            // on "Table unknown does not exist".
            final dropOnly = task.operations.isNotEmpty &&
                task.operations
                    .every((op) => op.type == MigrationType.dropTable);
            if (!dropOnly) {
              Logger.debug(
                'Removing orphaned migration taskId[${task.taskId}]: '
                'tableUid[${uid.value}] meta not found (tableName[${task.tableName}])',
              );
              await _removePendingTaskCompletely(
                task,
                reason: 'table meta not found',
              );
            } else {
              Logger.debug(
                'Skip reconcile for pending migration taskId[${task.taskId}]: '
                'tableUid[${uid.value}] meta not found (tableName[${task.tableName}])',
              );
            }
            continue;
          }
          await _reconcilePendingTasksForTable(table);
        } catch (e) {
          Logger.warn(
            'Failed to reconcile pending migration for tableUid[${uid.value}] '
            '(tableName[${task.tableName}])',
            rawError: e,
          );
        }
      }

      _rebuildRuntimeMigrations();
      for (final task in _pendingTasks) {
        if (task.isPromotePrimaryKeyTask && task.shadowTableUid != null) {
          _registerPromoteRuntime(task);
        }
      }
    }
  }

  /// Find unfinished schema task ids; when [tableUid] is null, match any table.
  Future<List<String>> _findUnfinishedSchemaTaskIdsForTableUid(
    String? tableUid,
  ) async {
    final found = <String>[];

    for (final task in _pendingTasks) {
      if (!_isUnfinishedSchemaTask(task)) continue;
      if (tableUid != null && task.tableUid != tableUid) continue;
      found.add(task.taskId);
    }
    if (tableUid != null && found.isNotEmpty) return found;

    final meta = await _getOrLoadMigrationMeta();
    if (meta.directoryMapping.idToDir.isEmpty) return found;

    final tasksToRemove = <String>[];
    for (final entry in meta.directoryMapping.idToDir.entries) {
      final taskId = entry.key;
      if (found.contains(taskId)) continue;

      try {
        final dirIndex = entry.value;
        final taskPath =
            _dataStore.pathManager.getMigrationTaskPath(dirIndex, taskId);
        final fileExists = await _dataStore.storage.existsFile(taskPath);
        if (!fileExists) {
          tasksToRemove.add(taskId);
          continue;
        }

        final content = await _dataStore.storage.readAsBytes(taskPath);
        if (content.isNotEmpty) {
          final task = MigrationTaskCodec.decodeFile(
            content,
            encryptionManager: _dataStore.encryptionManager,
          );
          if (!_isUnfinishedSchemaTask(task)) {
            continue;
          }
          if (tableUid != null && task.tableUid != tableUid) continue;
          found.add(taskId);
        } else {
          tasksToRemove.add(taskId);
        }
      } catch (e) {
        tasksToRemove.add(taskId);
      }
    }

    if (tasksToRemove.isNotEmpty) {
      await _cleanupOrphanedMappings(tasksToRemove);
    }

    return found;
  }

  /// Clean up orphaned task mappings (tasks that no longer exist)
  Future<void> _cleanupOrphanedMappings(List<String> taskIds) async {
    try {
      await _runMigrationMetaWrite(() async {
        final meta = await _getOrLoadMigrationMeta();
        var updatedMapping = meta.directoryMapping;

        for (final taskId in taskIds) {
          updatedMapping = updatedMapping.removeId(taskId);
        }

        if (updatedMapping.idToDir.length !=
            meta.directoryMapping.idToDir.length) {
          final saved = await _saveMigrationMeta(
            meta.copyWith(directoryMapping: updatedMapping),
          );
          if (saved) {
            Logger.info(
              'Cleaned up ${taskIds.length} orphaned task mapping(s)',
            );
          }
        }
      });
    } catch (e) {
      Logger.error('Failed to cleanup orphaned mappings', rawError: e);
    }
  }

  /// check if specified space is being migrated
  Future<bool> isSpaceBeingMigrated(String spaceName) async {
    for (final task in _pendingTasks) {
      if (task.pendingMigrationSpaces.contains(spaceName)) {
        return true;
      }
    }
    return false;
  }

  /// wait for migration of specified space to complete
  Future<bool> waitForSpaceMigration(String spaceName,
      {Duration? timeout}) async {
    // create a completer to handle asynchronous waiting
    final completer = Completer<bool>();

    // create a timer to check migration status
    Timer? checkTimer;
    Timer? timeoutTimer;

    // set timeout
    if (timeout != null) {
      timeoutTimer = Timer(timeout, () {
        if (!completer.isCompleted) {
          checkTimer?.cancel();
          completer.complete(false);
        }
      });
    }

    // check migration status periodically
    checkTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      final isStillMigrating = await isSpaceBeingMigrated(spaceName);
      if (!isStillMigrating && !completer.isCompleted) {
        timer.cancel();
        timeoutTimer?.cancel();
        completer.complete(true);
      }
    });

    return completer.future;
  }

  /// query migration task status
  ///
  /// [taskId] task ID
  /// return task details, null if task does not exist
  Future<MigrationStatus?> queryTaskStatus(String taskId) async {
    try {
      // load migration meta data
      final meta = await _getOrLoadMigrationMeta();
      final dirIndex = meta.directoryMapping.getDirIndex(taskId);

      if (dirIndex == null) {
        // task completed or not exist
        return MigrationStatus(
          taskId: taskId,
          isCompleted: true, // task ID not in mapping, consider as completed
          createTime: DateTime.now(),
          pendingSpaces: const [],
          processedSpacesCount: 0,
          totalSpacesCount: 0,
          errors: const [],
          writeMode: MigrationWriteMode.none,
        );
      }

      // read task file
      final taskPath =
          _dataStore.pathManager.getMigrationTaskPath(dirIndex, taskId);

      // Check if file exists
      final fileExists = await _dataStore.storage.existsFile(taskPath);
      if (!fileExists) {
        // File doesn't exist but mapping has it - cleanup mapping
        Logger.info(
          'Task file not found but exists in mapping: taskId[$taskId], dirIndex[$dirIndex], cleaning up mapping',
        );
        await _cleanupOrphanedMappings([taskId]);
        return MigrationStatus(
          taskId: taskId,
          isCompleted: true,
          createTime: DateTime.now(),
          pendingSpaces: const [],
          processedSpacesCount: 0,
          totalSpacesCount: 0,
          errors: const [],
          writeMode: MigrationWriteMode.none,
        );
      }

      final taskBytes = await _dataStore.storage.readAsBytes(taskPath);

      if (taskBytes.isEmpty) {
        // File exists but is empty - cleanup mapping
        Logger.info(
          'Task file is empty: taskId[$taskId], dirIndex[$dirIndex], cleaning up mapping',
        );
        await _cleanupOrphanedMappings([taskId]);
        return null;
      }

      // parse task information
      final task = MigrationTaskCodec.decodeFile(
        taskBytes,
        encryptionManager: _dataStore.encryptionManager,
      );

      // get processed and pending spaces information
      final allSpaces = await _getAllSpaces();
      final pendingSpaces = task.pendingMigrationSpaces;
      final processedSpaces =
          allSpaces.where((space) => !pendingSpaces.contains(space)).length;

      // Get telemetry stats
      final stats = _telemetry._stats[taskId];

      return MigrationStatus(
        taskId: taskId,
        isCompleted: pendingSpaces.isEmpty,
        createTime: task.createTime,
        pendingSpaces: pendingSpaces,
        processedSpacesCount: processedSpaces,
        totalSpacesCount: allSpaces.length,
        totalRecordsProcessed: stats?.totalRecordCount ?? 0,
        throughput: stats?.calculateThroughput() ?? 0.0,
        currentSpaceProgress: stats?.calculateCurrentSpaceProgress() ?? 0.0,
        errors: task.errors ?? const [],
        writeMode: task.writeMode,
      );
    } catch (e) {
      Logger.error('Failed to query task status', rawError: e);
      return null;
    }
  }

  /// Whether deleted-slot compaction should run for this cutover.
  ///
  /// Requires removeField, deletedSlotsRatio >= 30%, deletedSlotsCount >= 50,
  /// and no selectable layout version (this cutover's source layout or any
  /// same-table pending old/target snapshot) whose totalSlots equals the
  /// compacted slot count -- otherwise fieldCount-based version selection
  /// would be ambiguous.
  bool _shouldCompactDeletedSlots({
    required TableUid tableUid,
    required String tableName,
    required FieldStorageLayout evolvedLayout,
    required List<MigrationOperation> operations,
    FieldStorageLayout? sourceLayout,
    String? excludeTaskId,
  }) {
    var hasRemoveField = false;
    for (final op in operations) {
      if (op.type == MigrationType.removeField) {
        hasRemoveField = true;
        break;
      }
    }
    if (!hasRemoveField) {
      return false;
    }
    if (evolvedLayout.totalSlots == 0) {
      return false;
    }

    final deletedCount = evolvedLayout.deletedSlotsCount;
    final targetCompactedSlotsCount = evolvedLayout.totalSlots - deletedCount;
    final hasRatioPass = evolvedLayout.deletedSlotsRatio >= 0.30;
    final hasCountPass = deletedCount >= 50;
    if (!hasRatioPass || !hasCountPass) {
      return false;
    }

    // Source layout is what unre-written records still use (same totalSlots as
    // pre-cutover meta for typical remove-only evolves). Compact must not
    // collapse to that count or Tier2 cannot tell old records from new ones.
    if (sourceLayout != null &&
        sourceLayout.totalSlots == targetCompactedSlotsCount) {
      Logger.debug(
        'Compaction of table [$tableName] deferred because target compacted '
        'slots count ($targetCompactedSlotsCount) collides with this cutover '
        'source layout totalSlots.',
      );
      return false;
    }

    for (final t in _pendingTasks) {
      if (t.tableUid != tableUid) continue;

      final oldSlots = t.oldFieldLayoutSnapshot?.totalSlots;
      if (oldSlots != null && oldSlots == targetCompactedSlotsCount) {
        Logger.debug(
          'Compaction of table [$tableName] deferred because target compacted '
          'slots count ($targetCompactedSlotsCount) collides with pending task '
          '${t.taskId} oldFieldLayoutSnapshot.totalSlots.',
        );
        return false;
      }

      // Skip self target while it is being (re)computed for late cutover.
      if (excludeTaskId != null && t.taskId == excludeTaskId) continue;

      final targetSlots = t.targetFieldLayoutSnapshot?.totalSlots;
      if (targetSlots != null && targetSlots == targetCompactedSlotsCount) {
        Logger.debug(
          'Compaction of table [$tableName] deferred because target compacted '
          'slots count ($targetCompactedSlotsCount) collides with pending task '
          '${t.taskId} targetFieldLayoutSnapshot.totalSlots.',
        );
        return false;
      }
    }

    return true;
  }

  /// check if the migration operations require data migration.
  Future<bool> _requiresDataMigration(
      List<MigrationOperation> operations, TableSchema oldSchema,
      {TableSchema? targetSchema, bool isAllowed = false}) async {
    final recordCount = await _dataStore.tableDataManager.getTableRecordCount(
      await _requireTableContextByUid(oldSchema.tableUid),
    );

    // Check for unique index tightening (both explicit and implicit unique properties).
    // Field renames must be applied before comparing index field lists; otherwise a
    // rename of a field that already had a unique index is misclassified as adding
    // a new unique constraint (e.g. uniq_email -> uniq_email2).
    if (targetSchema != null) {
      final oldIndexes = oldSchema.getAllIndexes();
      final targetIndexes = targetSchema.getAllIndexes();
      final fieldRenames = _buildFieldRenameHints(operations);

      for (final newIdx in targetIndexes) {
        if (newIdx.unique) {
          // Single-field: also accept old FieldSchema.unique / unique index under
          // the pre-rename name (Index <-> Field unique representation swaps).
          final hasEquivalentOldUnique = (newIdx.fields.length == 1 &&
                  _hasSingleFieldUniqueConstraint(
                    oldSchema,
                    newIdx.fields.first,
                    fieldRenames: fieldRenames,
                  )) ||
              oldIndexes.any((oldIdx) {
                if (!oldIdx.unique) return false;
                // Same physical index after schema evolution.
                if (oldIdx.indexUid.isNotEmpty &&
                    newIdx.indexUid.isNotEmpty &&
                    oldIdx.indexUid == newIdx.indexUid) {
                  return true;
                }
                final mappedOldFields = oldIdx.fields
                    .map((f) => fieldRenames[f] ?? f)
                    .toList(growable: false);
                return _sameFieldList(mappedOldFields, newIdx.fields);
              });

          if (!hasEquivalentOldUnique) {
            if (recordCount > 0 && !isAllowed) {
              throw DbException([
                SchemaValidationStatus(
                  type: ResultType.devMigrationUniqueTighteningNotAllowed,
                  message:
                      'Adding or modifying unique index "${newIdx.actualIndexName}" is not allowed on non-empty table "${oldSchema.name}" '
                      'without explicit data migration allowance, as it may cause duplicate key errors.',
                  tableName: oldSchema.name,
                  field: newIdx.fields.join(','),
                  wrongValue: newIdx.actualIndexName,
                )
              ]);
            }
            Logger.warn(
              'Data migration required: adding or modifying unique index "${newIdx.actualIndexName}" on table "${oldSchema.name}".',
            );
            return true;
          }
        }
      }
    }

    bool isNumericType(DataType type) {
      return type == DataType.integer ||
          type == DataType.bigInt ||
          type == DataType.double;
    }

    for (final op in operations) {
      switch (op.type) {
        case MigrationType.addField:
          final field = op.field!;
          if (!field.nullable &&
              field.defaultValue == null &&
              field.defaultValueType == DefaultValueType.none) {
            if (recordCount > 0) {
              throw DbException([
                SchemaValidationStatus(
                  type: ResultType.devMigrationCannotAddNonNullField,
                  message:
                      'Cannot add non-nullable field "${field.name}" without a default value to non-empty table "${oldSchema.name}". '
                      'This operation is physically impossible and would fail during data write.',
                  tableName: oldSchema.name,
                  field: field.name,
                  wrongValue: {
                    'nullable': field.nullable,
                    'defaultValue': field.defaultValue,
                  },
                )
              ]);
            }
            Logger.warn(
              'Data migration required: adding non-nullable field "${field.name}" without a default value.',
            );
            return true;
          }
          break;
        case MigrationType.modifyField:
          final fieldUpdate = op.fieldUpdate!;
          FieldSchema? oldField;
          for (final f in oldSchema.fields) {
            if (f.name == fieldUpdate.name) {
              oldField = f;
              break;
            }
          }

          if (oldField != null) {
            // Check text to numeric high risk conversion
            if (oldField.type == DataType.text &&
                fieldUpdate.type != null &&
                isNumericType(fieldUpdate.type!)) {
              if (recordCount > 0 && !isAllowed) {
                throw DbException([
                  SchemaValidationStatus(
                    type: ResultType.devMigrationUnsafeTypeConversion,
                    message:
                        'Changing field "${fieldUpdate.name}" type from text to numeric is not allowed on non-empty table "${oldSchema.name}" '
                        'without explicit data migration allowance, as it may cause parsing errors for non-numeric data.',
                    tableName: oldSchema.name,
                    field: fieldUpdate.name,
                    wrongValue: {
                      'oldType': 'text',
                      'newType': fieldUpdate.type?.name,
                    },
                  )
                ]);
              }
            }

            // from nullable to non-nullable
            if (oldField.nullable && (fieldUpdate.nullable == false)) {
              if (recordCount > 0 && !isAllowed) {
                throw DbException([
                  SchemaValidationStatus(
                    type: ResultType.devMigrationNullableToNonNullNotAllowed,
                    message:
                        'Changing field "${fieldUpdate.name}" from nullable to non-nullable is not allowed on non-empty table "${oldSchema.name}" '
                        'without explicit data migration allowance.',
                    tableName: oldSchema.name,
                    field: fieldUpdate.name,
                    wrongValue: {
                      'oldNullable': true,
                      'newNullable': false,
                    },
                  )
                ]);
              }
              Logger.warn(
                'Data migration required: changing field "${fieldUpdate.name}" from nullable to non-nullable.',
              );
              return true;
            }
            // Type change requires migration
            if (fieldUpdate.type != null && oldField.type != fieldUpdate.type) {
              // Conversion TO DataType.dynamic is always safe and non-destructive
              if (fieldUpdate.type == DataType.dynamic) {
                Logger.info(
                  'Field "${fieldUpdate.name}" widened to dynamic on table "${oldSchema.name}".',
                );
              } else {
                if (recordCount > 0 && !isAllowed) {
                  throw DbException([
                    SchemaValidationStatus(
                      type: ResultType.devMigrationUnsafeTypeConversion,
                      message:
                          'Changing field "${fieldUpdate.name}" type from ${oldField.type} to ${fieldUpdate.type} '
                          'is not allowed on non-empty table "${oldSchema.name}" without explicit data migration allowance.',
                      tableName: oldSchema.name,
                      field: fieldUpdate.name,
                      wrongValue: {
                        'oldType': oldField.type.name,
                        'newType': fieldUpdate.type?.name,
                      },
                    )
                  ]);
                }
                Logger.warn(
                  'Data migration required: changing field "${fieldUpdate.name}" type from ${oldField.type} to ${fieldUpdate.type}.',
                );
                return true;
              }
            }
            // from non-unique to unique on FieldSchema.
            // Unique may already exist via IndexSchema(unique: true) on the same
            // single field - moving uniqueness between FieldSchema and IndexSchema
            // is not a real tightening.
            if (!oldField.unique && (fieldUpdate.unique == true)) {
              final alreadyUniqueViaIndex = _hasSingleFieldUniqueConstraint(
                oldSchema,
                fieldUpdate.name,
              );
              if (!alreadyUniqueViaIndex) {
                if (recordCount > 0 && !isAllowed) {
                  throw DbException([
                    SchemaValidationStatus(
                      type: ResultType.devMigrationUniqueTighteningNotAllowed,
                      message:
                          'Changing field "${fieldUpdate.name}" from non-unique to unique is not allowed on non-empty table "${oldSchema.name}" '
                          'without explicit data migration allowance.',
                      tableName: oldSchema.name,
                      field: fieldUpdate.name,
                      wrongValue: {
                        'oldUnique': false,
                        'newUnique': true,
                      },
                    )
                  ]);
                }
                Logger.warn(
                  'Data migration required: changing field "${fieldUpdate.name}" from non-unique to unique.',
                );
                return true;
              }
            }
          }
          break;
        case MigrationType.setPrimaryKeyConfig:
          final newConfig = op.primaryKeyConfig;
          final oldConfig =
              op.oldPrimaryKeyConfig ?? oldSchema.primaryKeyConfig;
          if (newConfig != null &&
              _isPrimaryKeyDataRewriteRequired(oldConfig, newConfig)) {
            if (recordCount > 0 && !isAllowed) {
              throw DbException([
                SchemaValidationStatus(
                  type: ResultType.devInvalidSchemaPrimaryKey,
                  message:
                      'Changing primary key config is not allowed on non-empty table "${oldSchema.name}" '
                      'without explicit data migration allowance.',
                  tableName: oldSchema.name,
                  field: oldSchema.primaryKey,
                  wrongValue: {
                    'oldPrimaryKey': oldSchema.primaryKey,
                    'newPrimaryKey': newConfig.name,
                  },
                )
              ]);
            }
            Logger.warn(
              'Data migration required: changing primary key type or ordering.',
            );
            return true;
          }
          break;
        case MigrationType.promoteFieldToPrimaryKey:
          final sourceName = op.fieldName;
          final targetPk = op.primaryKeyConfig;
          if (sourceName == null || targetPk == null) {
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devInvalidSchemaPrimaryKey,
                message:
                    'promoteFieldToPrimaryKey operation is missing source field '
                    'or target primary key config for table "${oldSchema.name}".',
                tableName: oldSchema.name,
              ),
            ]);
          }
          // Emptiness for validation must be all-scope aware (shared meta).
          var promoteRecordCount = recordCount;
          if (promoteRecordCount == 0) {
            final anyData = await _probePromoteNonEmptyHint(
              oldSchema.tableUid,
              schema: oldSchema,
            );
            if (anyData) promoteRecordCount = 1;
          }
          final parentCtx = await _requireTableContextByUid(oldSchema.tableUid);
          final referencingSchemas =
              await _collectPromoteReferencingSchemas(parentCtx);
          validatePromoteFieldToPrimaryKey(
            oldSchema: oldSchema,
            sourceFieldName: sourceName,
            targetPk: targetPk,
            recordCount: promoteRecordCount,
            referencingSchemas: referencingSchemas,
          );
          // Promote is an explicit data-migration declaration; no allowAfterDataMigration.
          if (promoteRecordCount > 0) {
            Logger.debug(
              'Data migration required: promoteFieldToPrimaryKey '
              '"$sourceName" -> PK "${targetPk.name}" on "${oldSchema.name}".',
            );
            return true;
          }
          break;
        default:
          break;
      }
    }
    return false;
  }

  Future<void> _invalidatePrimaryInstanceCachesForMigration({
    required TableUid tableUid,
    required List<MigrationOperation> operations,
    required MigrationOperation? renameOp,
    required bool needDataMigration,
    bool applyInMemoryTransforms = true,
  }) async {
    // Always resolve by stable tableUid: rename cutover drops the old name
    // from inventory, and cache keys are uid-based.
    // Drop tasks are enqueued after current-space meta is already deleted -
    // there is nothing left to invalidate (same guard as addMigrationTask).
    final table = await _tableContextForUid(tableUid);
    if (table == null) {
      return;
    }

    final shouldInvalidateIdGen = operations.any((op) {
      if (op.type == MigrationType.promoteFieldToPrimaryKey) {
        return true;
      }
      if (op.type == MigrationType.setPrimaryKeyConfig &&
          op.primaryKeyConfig != null &&
          op.oldPrimaryKeyConfig != null) {
        final newPk = op.primaryKeyConfig!;
        final oldPk = op.oldPrimaryKeyConfig!;
        return !_arePrimaryKeyConfigsEqual(
          oldPk.copyWith(name: newPk.name),
          newPk,
        );
      }
      return false;
    });
    if (shouldInvalidateIdGen) {
      _dataStore.tableDataManager.invalidateIdGeneratorForTable(table.tableUid);
    }

    if (applyInMemoryTransforms &&
        !needDataMigration &&
        _dataStore.config.persistenceMode == PersistenceMode.memory) {
      final orderedRenames = _buildOrderedFieldRenames(operations);
      if (orderedRenames.isNotEmpty) {
        await _dataStore.tableDataManager.applyInMemoryRecordRenames(
          table,
          orderedRenames,
        );
      }
    }

    if (renameOp != null || needDataMigration) {
      // Physical identity unchanged on rename; drop read-side caches. Keep the
      // freshly updated schema when data rewrite is pending or name changed.
      await _dataStore.cacheManager.invalidateCache(
        table,
        invalidateSchema: false,
      );
      return;
    }

    final invalidateRecordViews =
        _requiresRecordViewInvalidationWithoutDataRewrite(operations);
    final invalidateIndexCaches =
        _requiresIndexCacheInvalidationWithoutDataRewrite(operations);

    if (invalidateRecordViews || invalidateIndexCaches) {
      await _dataStore.cacheManager.invalidateCache(
        table,
        invalidateSchema: false,
        invalidateQuery: invalidateRecordViews,
        invalidateRecords: invalidateRecordViews,
        invalidateRecordCount: false,
        invalidateTableDataMeta: false,
        invalidateTablePages: false,
        invalidateIndexData: invalidateIndexCaches,
        invalidateIndexMeta: invalidateIndexCaches,
        invalidateIndexPages: invalidateIndexCaches,
        invalidateVectorCache: invalidateIndexCaches,
      );
    }
  }

  bool _requiresRecordViewInvalidationWithoutDataRewrite(
    List<MigrationOperation> operations,
  ) {
    for (final op in operations) {
      switch (op.type) {
        case MigrationType.addField:
        case MigrationType.removeField:
        case MigrationType.renameField:
        case MigrationType.modifyField:
        case MigrationType.setPrimaryKeyConfig:
          return true;
        default:
          break;
      }
    }
    return false;
  }

  bool _requiresIndexCacheInvalidationWithoutDataRewrite(
    List<MigrationOperation> operations,
  ) {
    for (final op in operations) {
      switch (op.type) {
        case MigrationType.addField:
        case MigrationType.removeField:
        case MigrationType.renameField:
        case MigrationType.addIndex:
        case MigrationType.removeIndex:
        case MigrationType.modifyIndex:
        case MigrationType.setTableTtlConfig:
        case MigrationType.setTableCapacityConfig:
        case MigrationType.addForeignKey:
        case MigrationType.removeForeignKey:
        case MigrationType.modifyForeignKey:
          return true;
        default:
          break;
      }
    }
    return false;
  }

  /// Predict the resulting TableSchema after applying operations
  TableSchema _predictTargetSchema(
      TableSchema oldSchema, List<MigrationOperation> operations,
      {bool isAutoGenerated = false}) {
    var result = oldSchema;
    for (final op in operations) {
      switch (op.type) {
        case MigrationType.addField:
          if (op.field != null) {
            result = result.copyWith(fields: [...result.fields, op.field!]);
          }
          break;
        case MigrationType.removeField:
          if (op.fieldName != null) {
            final fieldName = op.fieldName!;
            result = result.copyWith(
              fields: result.fields.where((f) => f.name != fieldName).toList(),
              // Also remove indexes and foreign keys that depend on this field
              indexes: result.indexes
                  .where((idx) => !idx.fields.contains(fieldName))
                  .toList(),
              foreignKeys: result.foreignKeys
                  .where((fk) => !fk.fields.contains(fieldName))
                  .toList(),
              // Disable TTL / capacity if the source field is removed.
              // Must use clearTtlConfig - copyWith(ttlConfig: null) is a no-op.
              clearTtlConfig: result.ttlConfig?.sourceField == fieldName,
              clearCapacityConfig:
                  result.capacityConfig?.sourceField == fieldName,
            );
          }
          break;
        case MigrationType.renameField:
          if (op.fieldName != null && op.newName != null) {
            final oldName = op.fieldName!;
            final newName = op.newName!;

            result = result.copyWith(
              fields: result.fields.map((f) {
                if (f.name == oldName) {
                  return f.copyWith(name: newName);
                }
                return f;
              }).toList(),
            );

            // Smart propagation for manual (imperative) updates:
            // Auto-update metadata that references this field.
            // For auto-generated (mobile) tasks, we stay strict as the user's
            // declarative definition is expected to be complete and consistent.
            if (!isAutoGenerated) {
              result = _propagateFieldRenameInSchema(result, oldName, newName);
            }
          }
          break;
        case MigrationType.modifyField:
          if (op.fieldUpdate != null) {
            final update = op.fieldUpdate!;
            result = result.copyWith(
                fields: result.fields.map((f) {
              if (f.name == update.name) {
                return f.copyWith(
                  type: update.type ?? f.type,
                  nullable: update.nullable ?? f.nullable,
                  defaultValue: update.isExplicitlySet('defaultValue')
                      ? update.defaultValue
                      : f.defaultValue,
                  unique: update.unique ?? f.unique,
                  createIndex: update.isExplicitlySet('createIndex')
                      ? (update.unique == true ? false : true)
                      : f.createIndex,
                  comment: update.isExplicitlySet('comment')
                      ? update.comment
                      : f.comment,
                  minLength: update.isExplicitlySet('minLength')
                      ? update.minLength
                      : f.minLength,
                  maxLength: update.isExplicitlySet('maxLength')
                      ? update.maxLength
                      : f.maxLength,
                  minValue: update.isExplicitlySet('minValue')
                      ? update.minValue
                      : f.minValue,
                  maxValue: update.isExplicitlySet('maxValue')
                      ? update.maxValue
                      : f.maxValue,
                  defaultValueType:
                      update.defaultValueType ?? f.defaultValueType,
                  vectorConfig: update.vectorConfig ?? f.vectorConfig,
                );
              }
              return f;
            }).toList());
          }
          break;
        case MigrationType.addIndex:
          if (op.index != null) {
            result = result.copyWith(indexes: [...result.indexes, op.index!]);
          }
          break;
        case MigrationType.removeIndex:
          if (op.indexName != null) {
            result = result.copyWith(
              indexes: result.indexes
                  .where((idx) => idx.actualIndexName != op.indexName)
                  .toList(),
            );
          }
          break;
        case MigrationType.renameIndex:
          if (op.indexName != null && op.newName != null) {
            result = result.copyWith(
              indexes: result.indexes.map((idx) {
                if (idx.actualIndexName == op.indexName) {
                  // IndexSchema renaming usually involves updating indexName property
                  return idx.copyWith(indexName: op.newName);
                }
                return idx;
              }).toList(),
            );
          }
          break;
        case MigrationType.modifyIndex:
          if (op.indexName != null && op.index != null) {
            result = result.copyWith(
              indexes: result.indexes.map((idx) {
                if (idx.actualIndexName == op.indexName) {
                  return op.index!;
                }
                return idx;
              }).toList(),
            );
          }
          break;
        case MigrationType.addForeignKey:
          if (op.foreignKey != null) {
            result = result
                .copyWith(foreignKeys: [...result.foreignKeys, op.foreignKey!]);
          }
          break;
        case MigrationType.removeForeignKey:
          final fkName = op.foreignKeyName ?? op.indexName;
          if (fkName != null) {
            result = result.copyWith(
              foreignKeys: result.foreignKeys
                  .where((fk) => fk.actualName != fkName)
                  .toList(),
            );
          }
          break;
        case MigrationType.modifyForeignKey:
          final fkName =
              op.foreignKeyName ?? op.foreignKey?.actualName ?? op.indexName;
          if (fkName != null && op.foreignKey != null) {
            result = result.copyWith(
              foreignKeys: result.foreignKeys.map((fk) {
                if (fk.actualName == fkName) {
                  final update = op.foreignKey!;
                  return fk.copyWith(
                    onDelete: update.onDelete,
                    onUpdate: update.onUpdate,
                    enabled: update.enabled,
                    autoCreateIndex: update.autoCreateIndex,
                    comment: update.comment,
                  );
                }
                return fk;
              }).toList(),
            );
          }
          break;
        case MigrationType.dropTable:
          // This would effectively clear the schema, but typically we just
          // let it pass as the table will be deleted anyway.
          break;
        case MigrationType.renameTable:
          if (op.newTableName != null) {
            result = result.copyWith(name: op.newTableName!);
          }
          break;
        case MigrationType.setPrimaryKeyConfig:
          if (op.primaryKeyConfig != null) {
            final oldPkName = op.oldPrimaryKeyConfig?.name ?? result.primaryKey;
            result = result.copyWith(primaryKeyConfig: op.primaryKeyConfig);
            if (!isAutoGenerated && oldPkName != op.primaryKeyConfig!.name) {
              result = _propagateFieldRenameInSchema(
                result,
                oldPkName,
                op.primaryKeyConfig!.name,
              );
            }
          }
          break;
        case MigrationType.setTableTtlConfig:
          result = op.ttlConfig == null
              ? result.copyWith(clearTtlConfig: true)
              : result.copyWith(ttlConfig: op.ttlConfig);
          break;
        case MigrationType.setTableCapacityConfig:
          result = op.capacityConfig == null
              ? result.copyWith(clearCapacityConfig: true)
              : result.copyWith(capacityConfig: op.capacityConfig);
          break;
        case MigrationType.promoteFieldToPrimaryKey:
          final sourceName = op.fieldName;
          final targetPk = op.primaryKeyConfig;
          if (sourceName != null && targetPk != null) {
            result = result.copyWith(
              primaryKeyConfig: targetPk,
              fields: result.fields
                  .where((f) => f.name != sourceName)
                  .toList(growable: false),
              indexes: result.indexes
                  .where((idx) => !(idx.fields.length == 1 &&
                      idx.fields.first == sourceName))
                  .toList(growable: false),
            );
          }
          break;
      }
    }
    return result;
  }

  /// Estimate migration duration based on writeMode and recordCount
  Duration _estimateMigrationDuration(
      MigrationWriteMode writeMode, int recordCount) {
    if (writeMode == MigrationWriteMode.none) {
      return const Duration(milliseconds: 5); // Base schema write overhead
    }
    double msPerRecord = 0.0;
    switch (writeMode) {
      case MigrationWriteMode.indexOnly:
        msPerRecord = 0.03;
        break;
      case MigrationWriteMode.tableOnly:
        msPerRecord = 0.08;
        break;
      case MigrationWriteMode.tableAndIndex:
        msPerRecord = 0.12;
        break;
      case MigrationWriteMode.none:
        msPerRecord = 0.0;
        break;
    }
    final calculatedMs = (recordCount * msPerRecord).round() + 5;
    return Duration(milliseconds: calculatedMs);
  }

  /// Same resource key as table CRUD writes (`table_data_manager`).
  String _tableLockResource(TableUid tableUid) =>
      _dataStore.getScopedResourceKey('table_${tableUid.value}');

  /// Resolve a user-visible table name for error messages (never expose raw uid).
  Future<String> _resolveTableDisplayName(
    TableUid tableUid, {
    TableSchema? schemaHint,
  }) async {
    if (schemaHint != null && schemaHint.name.isNotEmpty) {
      return schemaHint.name;
    }
    final routed = await _dataStore.tableMetaManager?.getNameByUid(tableUid);
    if (routed != null && routed.isNotEmpty) {
      return routed.value;
    }
    final schema = await _dataStore.tableMetaManager?.getTableSchema(tableUid);
    if (schema != null && schema.name.isNotEmpty) {
      return schema.name;
    }
    return 'unknown';
  }

  /// Remove operations already satisfied by storage state.
  ///
  /// For runtime [updateSchema] ([isAutoGenerated] false), conflicts with the
  /// effective schema (e.g. duplicate addField) throw semantic errors.
  ///
  /// For mobile/startup declarative migrations ([isAutoGenerated] true), only
  /// the caller-provided [declaredTargetSchema] is treated as the source of
  /// truth. Partial cutover from a prior crash must be idempotent: if storage
  /// already reflects the declared target, ops are silently dropped and startup
  /// must never fail with "already exists" style errors.
  Future<List<MigrationOperation>> _foldRedundantMigrationOperations({
    required TableSchema effectiveSchema,
    required List<MigrationOperation> operations,
    required TableUid tableUid,
    required TableContext table,
    required String tableName,
    required bool isAutoGenerated,
    TableSchema? declaredTargetSchema,
  }) async {
    final folded = <MigrationOperation>[];
    var currentTableName = effectiveSchema.name;
    var tableBeforeLastConsecutiveRename = currentTableName;
    var currentPkConfig = effectiveSchema.primaryKeyConfig;
    var pkBeforeLastConsecutiveSet = currentPkConfig;

    for (final op in operations) {
      if (op.type != MigrationType.renameTable) {
        tableBeforeLastConsecutiveRename = currentTableName;
      }
      if (op.type != MigrationType.setPrimaryKeyConfig) {
        pkBeforeLastConsecutiveSet = currentPkConfig;
      }
      switch (op.type) {
        case MigrationType.addField:
          final field = op.field;
          if (field == null) {
            folded.add(op);
            break;
          }
          final existingField = _findFieldByName(effectiveSchema, field.name);
          if (existingField == null) {
            folded.add(op);
            break;
          }
          if (_areFieldDefinitionsEqual(existingField, field)) {
            break;
          }
          if (isAutoGenerated) {
            final declaredField =
                _findFieldByName(declaredTargetSchema, field.name);
            if (declaredField != null &&
                _areFieldDefinitionsEqual(existingField, declaredField)) {
              break;
            }
            _warnAutoGeneratedStorageDrift(
              'Table [$tableName] field [${field.name}] is already present in storage after a partial migration; '
              'skipping redundant addField so startup can continue.',
            );
            break;
          }
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devSchemaFieldExists,
              message:
                  'Cannot add field [${field.name}] to table [$tableName]: field already exists.',
              tableName: tableName,
              field: field.name,
            ),
          ]);

        case MigrationType.removeField:
          final fieldName = op.fieldName;
          if (fieldName == null) {
            folded.add(op);
            break;
          }
          if (_findFieldByName(effectiveSchema, fieldName) == null) {
            break;
          }
          folded.add(op);
          break;

        case MigrationType.renameField:
          final fromName = op.fieldName;
          final toName = op.newName;
          if (fromName == null || toName == null) {
            folded.add(op);
            break;
          }
          if (!isAutoGenerated && fromName == effectiveSchema.primaryKey) {
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devInvalidSchemaPrimaryKey,
                message:
                    'Cannot rename primary key field [$fromName] using renameField on table [$tableName]. '
                    'Please use renamePrimaryKey() or setPrimaryKeyConfig() instead.',
                tableName: tableName,
                field: fromName,
              ),
            ]);
          }
          if (_findFieldByName(effectiveSchema, fromName) == null) {
            if (_findFieldByName(effectiveSchema, toName) != null) {
              break;
            }
            if (isAutoGenerated) {
              break;
            }
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devInvalidSchemaFieldName,
                message:
                    'Cannot rename field [$fromName] in table [$tableName]: field does not exist.',
                tableName: tableName,
                field: fromName,
              ),
            ]);
          }
          if (_findFieldByName(effectiveSchema, toName) != null) {
            break;
          }
          folded.add(op);
          break;

        case MigrationType.modifyField:
          final update = op.fieldUpdate;
          if (update == null) {
            folded.add(op);
            break;
          }
          final existingField = _findFieldByName(effectiveSchema, update.name);
          if (existingField == null) {
            if (isAutoGenerated) {
              final declaredField =
                  _findFieldByName(declaredTargetSchema, update.name);
              if (declaredField != null &&
                  _areFieldDefinitionsEqual(
                    declaredField,
                    _applyFieldSchemaUpdate(declaredField, update),
                  )) {
                break;
              }
              _warnAutoGeneratedStorageDrift(
                'Table [$tableName] modifyField [${update.name}] skipped because the field is absent in storage after a partial migration.',
              );
              break;
            }
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devInvalidSchemaFieldName,
                message:
                    'Cannot modify field [${update.name}] in table [$tableName]: field does not exist.',
                tableName: tableName,
                field: update.name,
              ),
            ]);
          }
          if (_areFieldDefinitionsEqual(
            existingField,
            _applyFieldSchemaUpdate(existingField, update),
          )) {
            break;
          }
          if (isAutoGenerated) {
            final declaredField =
                _findFieldByName(declaredTargetSchema, update.name);
            if (declaredField != null &&
                _areFieldDefinitionsEqual(existingField, declaredField)) {
              break;
            }
          }
          folded.add(op);
          break;

        case MigrationType.addIndex:
          final index = op.index;
          if (index == null) {
            folded.add(op);
            break;
          }
          final existingIndex =
              _findMatchingIndexInSchema(effectiveSchema, index, table);
          if (existingIndex == null) {
            folded.add(op);
            break;
          }
          if (!_isIndexModified(existingIndex, index)) {
            break;
          }
          if (isAutoGenerated) {
            final declaredIndex = _findMatchingIndexInDeclarativeTarget(
              declaredTargetSchema,
              index,
            );
            if (declaredIndex != null &&
                !_isIndexModified(existingIndex, declaredIndex)) {
              break;
            }
            _warnAutoGeneratedStorageDrift(
              'Table [$tableName] index [${index.actualIndexName}] is already present in storage after a partial migration; '
              'skipping redundant addIndex so startup can continue.',
            );
            break;
          }
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devSchemaIndexExists,
              message:
                  'Index [${index.actualIndexName}] on table [$tableName] already exists.',
              tableName: tableName,
              field: index.fields.join(','),
              wrongValue: index.actualIndexName,
            ),
          ]);

        case MigrationType.removeIndex:
          final resolvedName = op.indexName;
          if (resolvedName == null &&
              (op.fields == null || op.fields!.isEmpty)) {
            folded.add(op);
            break;
          }
          if (_resolveIndexInSchema(
                effectiveSchema,
                indexName: resolvedName,
                fields: op.fields,
                table: table,
              ) ==
              null) {
            break;
          }
          folded.add(op);
          break;

        case MigrationType.modifyIndex:
          final indexName = op.indexName;
          final index = op.index;
          if (indexName == null || index == null) {
            folded.add(op);
            break;
          }
          final existingIndex = _resolveIndexInSchema(
            effectiveSchema,
            indexName: indexName,
            fields: op.fields ?? index.fields,
            table: table,
          );
          if (existingIndex == null) {
            if (isAutoGenerated) {
              break;
            }
            folded.add(op);
            break;
          }
          if (!_isIndexModified(existingIndex, index)) {
            break;
          }
          if (isAutoGenerated) {
            final declaredIndex = _resolveIndexInDeclarativeTarget(
              declaredTargetSchema,
              indexName: indexName,
              fields: op.fields ?? index.fields,
            );
            if (declaredIndex != null &&
                !_isIndexModified(existingIndex, declaredIndex)) {
              break;
            }
          }
          folded.add(op);
          break;

        case MigrationType.renameIndex:
          final fromName = op.indexName;
          final toName = op.newName;
          if (fromName == null || toName == null) {
            folded.add(op);
            break;
          }
          final existingIndex = _resolveIndexInSchema(
            effectiveSchema,
            indexName: fromName,
            fields: op.fields,
            table: table,
          );
          if (existingIndex == null) {
            final targetIndex = _resolveIndexInSchema(
              effectiveSchema,
              indexName: toName,
              fields: op.fields,
              table: table,
            );
            if (targetIndex != null) {
              break;
            }
            if (isAutoGenerated) {
              break;
            }
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devInvalidSchemaIndexField,
                message:
                    'Cannot rename index [$fromName] in table [$tableName]: index does not exist.',
                tableName: tableName,
                field: fromName,
              ),
            ]);
          }
          if (existingIndex.actualIndexName == toName ||
              existingIndex.indexName == toName) {
            break;
          }
          folded.add(op);
          break;

        case MigrationType.addForeignKey:
          final fk = op.foreignKey;
          if (fk == null) {
            folded.add(op);
            break;
          }
          final existingFk = _findForeignKeyInSchema(effectiveSchema, fk);
          if (existingFk == null) {
            folded.add(op);
            break;
          }
          if (_areForeignKeyDefinitionsEqual(existingFk, fk)) {
            break;
          }
          if (isAutoGenerated) {
            final declaredFk = declaredTargetSchema != null
                ? _findForeignKeyInSchema(declaredTargetSchema, fk)
                : null;
            if (declaredFk != null &&
                _areForeignKeyDefinitionsEqual(existingFk, declaredFk)) {
              break;
            }
            _warnAutoGeneratedStorageDrift(
              'Table [$tableName] foreign key [${fk.actualName}] is already present in storage after a partial migration; '
              'skipping redundant addForeignKey so startup can continue.',
            );
            break;
          }
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaForeignKey,
              message:
                  'Foreign key [${fk.actualName}] already exists in table [$tableName] with a different definition.',
              tableName: tableName,
              field: fk.fields.join(','),
            ),
          ]);

        case MigrationType.removeForeignKey:
          final fkName = op.foreignKeyName;
          if (fkName == null) {
            folded.add(op);
            break;
          }
          if (_findForeignKeyByName(effectiveSchema, fkName) == null) {
            break;
          }
          folded.add(op);
          break;

        case MigrationType.modifyForeignKey:
          final fkName = op.foreignKeyName ?? op.foreignKey?.actualName;
          final update = op.foreignKey;
          if (fkName == null || update == null) {
            folded.add(op);
            break;
          }
          final existingFk = _findForeignKeyByName(effectiveSchema, fkName);
          if (existingFk == null) {
            if (isAutoGenerated) {
              break;
            }
            folded.add(op);
            break;
          }
          final merged = existingFk.copyWith(
            onDelete: update.onDelete,
            onUpdate: update.onUpdate,
            enabled: update.enabled,
            autoCreateIndex: update.autoCreateIndex,
            comment: update.comment,
          );
          if (_areForeignKeyDefinitionsEqual(existingFk, merged)) {
            break;
          }
          if (isAutoGenerated) {
            final declaredFk =
                _findForeignKeyByName(declaredTargetSchema, fkName);
            if (declaredFk != null &&
                _areForeignKeyDefinitionsEqual(existingFk, declaredFk)) {
              break;
            }
          }
          folded.add(op);
          break;

        case MigrationType.renameTable:
          final newName = op.newTableName;
          if (newName == null) {
            folded.add(op);
            break;
          }
          if (currentTableName == newName) {
            break;
          }
          if (folded.isNotEmpty &&
              folded.last.type == MigrationType.renameTable) {
            if (tableBeforeLastConsecutiveRename == newName) {
              folded.removeLast();
              currentTableName = tableBeforeLastConsecutiveRename;
              break;
            }
            folded[folded.length - 1] = op;
            currentTableName = newName;
            break;
          }
          tableBeforeLastConsecutiveRename = currentTableName;
          currentTableName = newName;
          folded.add(op);
          break;

        case MigrationType.setPrimaryKeyConfig:
          final newConfig = op.primaryKeyConfig;
          if (newConfig == null) {
            folded.add(op);
            break;
          }
          if (_arePrimaryKeyConfigsEqual(currentPkConfig, newConfig)) {
            break;
          }
          if (folded.isNotEmpty &&
              folded.last.type == MigrationType.setPrimaryKeyConfig) {
            if (_arePrimaryKeyConfigsEqual(
                pkBeforeLastConsecutiveSet, newConfig)) {
              folded.removeLast();
              currentPkConfig = pkBeforeLastConsecutiveSet;
              break;
            }
            folded[folded.length - 1] = op;
            currentPkConfig = newConfig;
            break;
          }
          if (isAutoGenerated &&
              declaredTargetSchema != null &&
              _arePrimaryKeyConfigsEqual(
                currentPkConfig,
                declaredTargetSchema.primaryKeyConfig,
              )) {
            break;
          }
          pkBeforeLastConsecutiveSet = currentPkConfig;
          currentPkConfig = newConfig;
          folded.add(op);
          break;

        case MigrationType.setTableTtlConfig:
          if (_areTtlConfigsEqual(effectiveSchema.ttlConfig, op.ttlConfig)) {
            break;
          }
          if (isAutoGenerated &&
              declaredTargetSchema != null &&
              _areTtlConfigsEqual(
                effectiveSchema.ttlConfig,
                declaredTargetSchema.ttlConfig,
              )) {
            break;
          }
          folded.add(op);
          break;

        case MigrationType.setTableCapacityConfig:
          if (_areCapacityConfigsEqual(
              effectiveSchema.capacityConfig, op.capacityConfig)) {
            break;
          }
          if (isAutoGenerated &&
              declaredTargetSchema != null &&
              _areCapacityConfigsEqual(
                effectiveSchema.capacityConfig,
                declaredTargetSchema.capacityConfig,
              )) {
            break;
          }
          folded.add(op);
          break;

        case MigrationType.promoteFieldToPrimaryKey:
          // Promote is never folded away: physical rewrite is required whenever
          // the op is still pending (empty-table fast path is handled earlier).
          folded.add(op);
          break;

        case MigrationType.dropTable:
          if (_hasPendingDropTaskForTable(tableUid)) {
            break;
          }
          folded.add(op);
          break;
      }
    }

    return _sortOperations(folded);
  }

  void _warnAutoGeneratedStorageDrift(String message) {
    Logger.warn(message);
  }

  FieldSchema? _findFieldByName(TableSchema? schema, String name) {
    if (schema == null) return null;
    for (final field in schema.fields) {
      if (field.name == name) {
        return field;
      }
    }
    return null;
  }

  IndexSchema? _findMatchingIndexInDeclarativeTarget(
    TableSchema? schema,
    IndexSchema candidate,
  ) {
    if (schema == null) return null;
    for (final idx in schema.getAllIndexes()) {
      if (candidate.indexUid.isNotEmpty && idx.indexUid == candidate.indexUid) {
        return idx;
      }
      if (_areIndexesSame(idx, candidate)) {
        return idx;
      }
    }
    return null;
  }

  IndexSchema? _resolveIndexInDeclarativeTarget(
    TableSchema? schema, {
    String? indexName,
    List<String>? fields,
  }) {
    if (schema == null) return null;
    final indexes = schema.getAllIndexes();
    if (indexName != null) {
      for (final idx in indexes) {
        if (idx.actualIndexName == indexName || idx.indexName == indexName) {
          return idx;
        }
      }
    }
    if (fields != null && fields.isNotEmpty) {
      for (final idx in indexes) {
        if (_areIndexFieldsEqual(idx.fields, fields)) {
          return idx;
        }
      }
    }
    return null;
  }

  ForeignKeySchema? _findForeignKeyByName(
    TableSchema? schema,
    String foreignKeyName,
  ) {
    if (schema == null) return null;
    for (final fk in schema.foreignKeys) {
      if (fk.actualName == foreignKeyName) {
        return fk;
      }
    }
    return null;
  }

  bool _areFieldDefinitionsEqual(FieldSchema a, FieldSchema b) {
    return a.type == b.type &&
        a.nullable == b.nullable &&
        a.defaultValue == b.defaultValue &&
        a.unique == b.unique &&
        a.createIndex == b.createIndex &&
        a.maxLength == b.maxLength &&
        a.minLength == b.minLength &&
        a.minValue == b.minValue &&
        a.maxValue == b.maxValue &&
        a.defaultValueType == b.defaultValueType &&
        a.vectorConfig == b.vectorConfig;
  }

  FieldSchema _applyFieldSchemaUpdate(
    FieldSchema existing,
    FieldSchemaUpdate update,
  ) {
    return existing.copyWith(
      type: update.type ?? existing.type,
      nullable: update.nullable ?? existing.nullable,
      defaultValue: update.isExplicitlySet('defaultValue')
          ? update.defaultValue
          : existing.defaultValue,
      unique: update.unique ?? existing.unique,
      comment:
          update.isExplicitlySet('comment') ? update.comment : existing.comment,
      minLength: update.isExplicitlySet('minLength')
          ? update.minLength
          : existing.minLength,
      maxLength: update.isExplicitlySet('maxLength')
          ? update.maxLength
          : existing.maxLength,
      minValue: update.isExplicitlySet('minValue')
          ? update.minValue
          : existing.minValue,
      maxValue: update.isExplicitlySet('maxValue')
          ? update.maxValue
          : existing.maxValue,
      defaultValueType: update.defaultValueType ?? existing.defaultValueType,
      vectorConfig: update.vectorConfig ?? existing.vectorConfig,
    );
  }

  List<IndexSchema> _allIndexesForSchema(
      TableSchema schema, TableContext table) {
    return <IndexSchema>[
      ...schema.getAllIndexes(),
      ...?_dataStore.indexManager?.getEngineManagedBtreeIndexes(table, schema),
    ];
  }

  IndexSchema? _findMatchingIndexInSchema(
    TableSchema schema,
    IndexSchema candidate,
    TableContext table,
  ) {
    final indexes = _allIndexesForSchema(schema, table);
    if (candidate.indexUid.isNotEmpty) {
      for (final idx in indexes) {
        if (idx.indexUid == candidate.indexUid) {
          return idx;
        }
      }
    }
    for (final idx in indexes) {
      if (_areIndexesSame(idx, candidate)) {
        return idx;
      }
    }
    return null;
  }

  IndexSchema? _resolveIndexInSchema(
    TableSchema schema, {
    String? indexName,
    List<String>? fields,
    required TableContext table,
  }) {
    final indexes = _allIndexesForSchema(schema, table);
    if (indexName != null) {
      for (final idx in indexes) {
        if (idx.actualIndexName == indexName || idx.indexName == indexName) {
          return idx;
        }
      }
      final byField = _dataStore.tableMetaManager?.findIndexSchemaByField(
        schema,
        indexName,
      );
      if (byField != null) {
        return byField;
      }
    }
    if (fields != null && fields.isNotEmpty) {
      for (final idx in indexes) {
        if (_areIndexFieldsEqual(idx.fields, fields)) {
          return idx;
        }
      }
    }
    return null;
  }

  ForeignKeySchema? _findForeignKeyInSchema(
    TableSchema? schema,
    ForeignKeySchema candidate,
  ) {
    if (schema == null) return null;
    final byName = _findForeignKeyByName(schema, candidate.actualName);
    if (byName != null) {
      return byName;
    }
    for (final fk in schema.foreignKeys) {
      if (_areFieldListsEqual(fk.fields, candidate.fields) &&
          fk.referencedTable == candidate.referencedTable &&
          _areFieldListsEqual(
              fk.referencedFields, candidate.referencedFields)) {
        return fk;
      }
    }
    return null;
  }

  bool _areForeignKeyDefinitionsEqual(
    ForeignKeySchema a,
    ForeignKeySchema b,
  ) {
    return _areFieldListsEqual(a.fields, b.fields) &&
        a.referencedTable == b.referencedTable &&
        _areFieldListsEqual(a.referencedFields, b.referencedFields) &&
        a.onDelete == b.onDelete &&
        a.onUpdate == b.onUpdate &&
        a.enabled == b.enabled &&
        a.autoCreateIndex == b.autoCreateIndex &&
        a.comment == b.comment;
  }

  bool _arePrimaryKeyConfigsEqual(
    PrimaryKeyConfig a,
    PrimaryKeyConfig b,
  ) {
    if (a.name != b.name || a.type != b.type || a.isOrdered != b.isOrdered) {
      return false;
    }
    if (a.type == PrimaryKeyType.sequential) {
      final ac = a.sequentialConfig;
      final bc = b.sequentialConfig;
      final aInit = ac?.initialValue ?? 1;
      final bInit = bc?.initialValue ?? 1;
      final aInc = ac?.increment ?? 1;
      final bInc = bc?.increment ?? 1;
      final aRand = ac?.useRandomIncrement ?? false;
      final bRand = bc?.useRandomIncrement ?? false;
      if (aInit != bInit || aInc != bInc || aRand != bRand) {
        return false;
      }
    }
    return true;
  }

  bool _areTtlConfigsEqual(TableTtlConfig? a, TableTtlConfig? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return a == b;
    return a.ttlMs == b.ttlMs && a.sourceField == b.sourceField;
  }

  bool _areCapacityConfigsEqual(
    TableCapacityConfig? a,
    TableCapacityConfig? b,
  ) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return a == b;
    return a.maxEntries == b.maxEntries &&
        a.maxBytes == b.maxBytes &&
        a.policy == b.policy &&
        a.evictRatio == b.evictRatio &&
        a.sourceField == b.sourceField;
  }

  bool _hasPendingDropTaskForTable(TableUid tableUid) {
    for (final task in _pendingTasks) {
      if (task.tableUid != tableUid) continue;
      if (task.operations.any((op) => op.type == MigrationType.dropTable)) {
        return true;
      }
    }
    return false;
  }

  Future<void> _applyPendingTaskIndexReconcile(
    MigrationTask task, {
    required List<IndexUid> updatedSpecificIndexes,
    required String cancelReason,
    TableContext? table,
  }) async {
    var updatedTask = task.copyWith(specificIndexUids: updatedSpecificIndexes);

    if (updatedSpecificIndexes.isEmpty) {
      if (updatedTask.writeMode == MigrationWriteMode.indexOnly) {
        updatedTask = updatedTask.copyWith(writeMode: MigrationWriteMode.none);
      } else if (updatedTask.writeMode == MigrationWriteMode.tableAndIndex) {
        updatedTask =
            updatedTask.copyWith(writeMode: MigrationWriteMode.tableOnly);
      }
    }

    final isTaskStarted = await _isMigrationTaskPhysicallyStarted(task);
    if (updatedTask.writeMode == MigrationWriteMode.none &&
        !updatedTask.forceDataMigration &&
        updatedTask.isSchemaUpdated) {
      // Even if physically started: caller cancels cooperative rewrite when
      // IndexUids were trimmed to empty (e.g. removeIndex supersede).
      if (isTaskStarted && task.taskId == _activeExecutingTaskId) {
        await _abortExecutingTaskForTableUid(
          TableUid(task.tableUid),
          waitForExit: false,
        );
      }
      await _removePendingTaskCompletely(task, reason: cancelReason);
      // Drop already-buffered index/table writes from the cancelled task so a
      // late PJM flush cannot resurrect deleted-index dirty data.
      final ctx = table ?? await _tableContextForUid(TableUid(task.tableUid));
      if (ctx != null) {
        await _purgeSchemaMigrationBackgroundWrites(ctx);
      }
      return;
    }

    // IndexUid set shrunk: invalidate buffered writes that still target the
    // removed indexes (entries freeze specificIndexUids at enqueue time).
    if (updatedSpecificIndexes.length !=
        (task.specificIndexUids?.length ?? 0)) {
      final ctx = table ?? await _tableContextForUid(TableUid(task.tableUid));
      if (ctx != null) {
        await _purgeSchemaMigrationBackgroundWrites(ctx);
      }
    }

    await _saveMigrationTask(updatedTask);
    _updatePendingTaskInMemory(updatedTask);
  }

  /// Whether background data migration has started (checkpoints or partial spaces).
  Future<bool> _isMigrationTaskPhysicallyStarted(MigrationTask task) async {
    if (task.taskId == _activeExecutingTaskId) {
      return true;
    }
    if (task.spaceCheckpointKeys.isNotEmpty) {
      return true;
    }
    final scopes = await _getMigrationScopesForSchema(
      task.targetSchemaSnapshot ?? task.oldSchemaSnapshot,
    );
    return task.pendingMigrationSpaces.length < scopes.length;
  }

  /// Reconcile already-queued pending tasks for one table.
  ///
  /// Unlike [_foldRedundantMigrationOperations] (ingress filter for a new task),
  /// this mutates existing tasks after enqueue or disk recovery:
  /// - dropTable trigger: remove all sibling tasks and purge all BWS types
  /// - trim redundant / removed index builds (including started tasks after abort)
  /// - fold older table-rewrite responsibility into the newest table rewrite
  /// - invalidate older table rewrites on removeField/renameField (record shape)
  /// - invalidate indexOnly tasks when PK layout changes
  /// - merge chained table renames
  ///
  /// Whenever older rewrite ownership or index builds are cancelled/downgraded,
  /// buffered [BackgroundWriteType.schemaMigration] entries for the table are
  /// purged so PJM cannot flush stale frozen writeMode/index targets.
  Future<void> _reconcilePendingTasksForTable(
    TableContext table, {
    MigrationTask? triggerTask,
  }) async {
    final pending = <MigrationTask>[..._pendingTasks];
    if (pending.isEmpty) return;

    // Prefer tableUid for conflict matching (rename-safe).
    MigrationTask? seed;
    for (final task in pending) {
      if (task.tableUid == table.tableUid) {
        seed = task;
        break;
      }
    }
    seed ??= () {
      for (final task in pending) {
        if (_taskMatchesTable(task, table, '')) return task;
      }
      return null;
    }();
    if (seed == null) return;

    // dropTable supersedes every other task for this tableUid.
    final triggerIsDrop = triggerTask != null &&
        triggerTask.operations.any((op) => op.type == MigrationType.dropTable);
    if (triggerIsDrop) {
      await _abortExecutingTaskForTableUid(table.tableUid, waitForExit: false);
      // Clear all write types: siblings may have left key/large entries too.
      await _dataStore.backgroundWriteScheduler
          .clearEntriesForTableUid(table.tableUid);
      final siblings = _pendingTasks
          .where((t) =>
              t.tableUid == table.tableUid && t.taskId != triggerTask.taskId)
          .toList(growable: false);
      for (final sibling in siblings) {
        await _removePendingTaskCompletely(
          sibling,
          reason: 'dropTable supersede',
        );
      }
      _activeReadCursors.remove(table.tableUid);
      _rebuildRuntimeMigrations(table.tableUid);
      return;
    }

    var component = _collectLinkedPendingTasks(pending, seed);
    // Also include same-tableUid tasks that alias linking might miss.
    final byUid = <String, MigrationTask>{};
    for (final task in component) {
      byUid[task.taskId] = task;
    }
    for (final task in pending) {
      if (task.tableUid == table.tableUid) {
        byUid[task.taskId] = task;
      }
    }
    component = byUid.values.toList();
    if (component.length < 2 && triggerTask == null) return;

    // Sort by createTime
    component.sort((a, b) {
      final c = a.createTime.compareTo(b.createTime);
      if (c != 0) return c;
      return a.taskId.compareTo(b.taskId);
    });

    // 1. Index builds across chained tasks (newest wins), including started tasks
    //    after cooperative abort when an IndexUid is removed or reclaimed.
    final removedIndexes = <String>{};
    final explicitlyRemovedIndexes = <String>{};
    final claimedIndexUids = <String>{};
    for (int i = component.length - 1; i >= 0; i--) {
      final taskId = component[i].taskId;
      final pendingIndex = _pendingTasks.indexWhere((t) => t.taskId == taskId);
      if (pendingIndex < 0) continue;
      var task = _pendingTasks[pendingIndex];

      if (task.specificIndexUids != null &&
          task.specificIndexUids!.isNotEmpty) {
        final protectEngineIndexOnly = task.isAutoGenerated &&
            task.writeMode == MigrationWriteMode.indexOnly;
        final filtered = task.specificIndexUids!.where((idx) {
          if (claimedIndexUids.contains(idx.value)) return false;
          if (explicitlyRemovedIndexes.contains(idx.value)) return false;
          if (protectEngineIndexOnly) return true;
          return !removedIndexes.contains(idx.value);
        }).toList();

        if (filtered.length != task.specificIndexUids!.length) {
          final isTaskStarted = await _isMigrationTaskPhysicallyStarted(task);
          if (isTaskStarted && task.taskId == _activeExecutingTaskId) {
            await _abortExecutingTaskForTableUid(table.tableUid,
                waitForExit: false);
            final refreshed =
                _pendingTasks.indexWhere((t) => t.taskId == taskId);
            if (refreshed < 0) continue;
            task = _pendingTasks[refreshed];
          }

          await _applyPendingTaskIndexReconcile(
            task,
            updatedSpecificIndexes: filtered,
            cancelReason: 'index reconciliation',
            table: table,
          );
          final after = _pendingTasks.indexWhere((t) => t.taskId == taskId);
          if (after >= 0) {
            task = _pendingTasks[after];
          } else {
            // Task deleted; still harvest removeIndex / schema-diff markers.
            _collectRemovedIndexesFromTask(
              component[i],
              removedIndexes,
              explicitOnly: explicitlyRemovedIndexes,
            );
            continue;
          }
        }

        if (task.specificIndexUids != null) {
          claimedIndexUids.addAll(
            task.specificIndexUids!.map((uid) => uid.value),
          );
        }
      }

      _collectRemovedIndexesFromTask(
        task,
        removedIndexes,
        explicitOnly: explicitlyRemovedIndexes,
      );
    }

    // 2. Fold older table-rewrite / invalidate indexOnly on PK change.
    // Only when a new task just enqueued -- never on disk-recovery reconcile,
    // otherwise the newest pending task would incorrectly supersede siblings.
    if (triggerTask != null) {
      await _reconcileDataRewriteOwnership(
        table: table,
        triggerTask: triggerTask,
      );
    }

    // Refresh component after rewrite ownership changes
    final refreshedPending = <MigrationTask>[..._pendingTasks];
    MigrationTask? refreshedSeed;
    for (final task in refreshedPending) {
      if (task.tableUid == table.tableUid) {
        refreshedSeed = task;
        break;
      }
    }
    if (refreshedSeed == null) {
      _rebuildRuntimeMigrations(table.tableUid);
      return;
    }

    final refreshedComponent =
        _collectLinkedPendingTasks(refreshedPending, refreshedSeed)
          ..sort((a, b) {
            final c = a.createTime.compareTo(b.createTime);
            if (c != 0) return c;
            return a.taskId.compareTo(b.taskId);
          });

    // 3. Chained table rename merging
    for (int i = 0; i < refreshedComponent.length - 1; i++) {
      final taskAId = refreshedComponent[i].taskId;
      final idxA = _pendingTasks.indexWhere((t) => t.taskId == taskAId);
      if (idxA < 0) continue;
      final taskA = _pendingTasks[idxA];
      final renameOpA = _findRenameOperation(taskA.operations);
      if (renameOpA == null || renameOpA.newTableName == null) continue;

      final isTaskAStarted = await _isMigrationTaskPhysicallyStarted(taskA);
      if (isTaskAStarted) continue;

      for (int j = i + 1; j < refreshedComponent.length; j++) {
        final taskBId = refreshedComponent[j].taskId;
        final idxB = _pendingTasks.indexWhere((t) => t.taskId == taskBId);
        if (idxB < 0) continue;
        final taskB = _pendingTasks[idxB];
        final renameOpB = _findRenameOperation(taskB.operations);
        if (renameOpB == null || renameOpB.newTableName == null) continue;

        final isTaskBStarted = await _isMigrationTaskPhysicallyStarted(taskB);
        if (isTaskBStarted) continue;

        if (renameOpA.newTableName == taskB.tableName) {
          final finalNewName = renameOpB.newTableName!;

          // Update taskA rename operation and schema snapshot
          final updatedOpsA = taskA.operations.map((op) {
            if (op.type == MigrationType.renameTable) {
              return MigrationOperation(
                type: MigrationType.renameTable,
                newTableName: finalNewName,
              );
            }
            return op;
          }).toList();

          TableSchema? updatedTargetSchemaA = taskA.targetSchemaSnapshot;
          if (updatedTargetSchemaA != null) {
            updatedTargetSchemaA =
                updatedTargetSchemaA.copyWith(name: finalNewName);
          }

          final updatedTaskA = taskA.copyWith(
            operations: updatedOpsA,
            targetSchemaSnapshot: updatedTargetSchemaA,
          );

          await _saveMigrationTask(updatedTaskA);
          _updatePendingTaskInMemory(updatedTaskA);

          // Update/Remove taskB rename operation
          final updatedOpsB = taskB.operations
              .where((op) => op.type != MigrationType.renameTable)
              .toList();

          if (updatedOpsB.isEmpty) {
            await _removePendingTaskCompletely(
              taskB,
              reason: 'chained rename merge',
            );
          } else {
            final updatedOldSchemaB =
                taskB.oldSchemaSnapshot?.copyWith(name: finalNewName);
            final updatedTaskB = taskB.copyWith(
              oldSchemaSnapshot: updatedOldSchemaB,
              operations: updatedOpsB,
            );
            await _saveMigrationTask(updatedTaskB);
            _updatePendingTaskInMemory(updatedTaskB);
          }

          Logger.info(
              'Merged chained rename tasks for table [${taskA.tableName}]: rename directly to $finalNewName');
          break;
        }
      }
    }

    _rebuildRuntimeMigrations(table.tableUid);
  }

  void _collectRemovedIndexesFromTask(
    MigrationTask task,
    Set<String> removedIndexes, {
    Set<String>? explicitOnly,
  }) {
    for (final op in task.operations) {
      if (op.type == MigrationType.removeIndex && op.indexName != null) {
        removedIndexes.add(op.indexName!);
        explicitOnly?.add(op.indexName!);
        // Prefer old snapshot (still contains the index) then target.
        final schemas = <TableSchema?>[
          task.oldSchemaSnapshot,
          task.targetSchemaSnapshot,
        ];
        for (final schema in schemas) {
          if (schema == null) continue;
          final idx = _dataStore.tableMetaManager
              ?.findIndexSchemaByField(schema, op.indexName!);
          if (idx != null) {
            _markIndexRemoved(removedIndexes, idx);
            if (explicitOnly != null) {
              _markIndexRemoved(explicitOnly, idx);
            }
            break;
          }
        }
        // Also match by fields if provided on the op.
        if (op.fields != null && op.fields!.isNotEmpty) {
          for (final schema in schemas) {
            if (schema == null) continue;
            for (final idx in schema.getAllIndexes()) {
              if (_areIndexFieldsEqual(idx.fields, op.fields!)) {
                _markIndexRemoved(removedIndexes, idx);
                if (explicitOnly != null) {
                  _markIndexRemoved(explicitOnly, idx);
                }
              }
            }
          }
        }
      }
    }
    if (task.targetSchemaSnapshot != null && task.oldSchemaSnapshot != null) {
      final targetIdxNames = task.targetSchemaSnapshot!
          .getAllIndexes()
          .map((idx) => idx.actualIndexName)
          .toSet();
      final targetIdxUids = task.targetSchemaSnapshot!
          .getAllIndexes()
          .map((idx) => idx.indexUid.value)
          .toSet();
      for (final oldIdx in task.oldSchemaSnapshot!.getAllIndexes()) {
        if (!targetIdxNames.contains(oldIdx.actualIndexName) &&
            !targetIdxUids.contains(oldIdx.indexUid.value)) {
          // Schema-diff disappearance only -- not an explicit removeIndex.
          _markIndexRemoved(removedIndexes, oldIdx);
        }
      }
    }
  }

  /// Newest table-rewrite owns final physical consistency; older table rewrites
  /// are stripped (or deleted). PK name/type changes also invalidate indexOnly.
  ///
  /// [removeField] / [renameField] always supersede older table rewrites even
  /// without deleted-slot compaction -- otherwise an older rewrite can enqueue
  /// stale table/index shapes that PJM would flush after the field is gone.
  Future<void> _reconcileDataRewriteOwnership({
    required TableContext table,
    required MigrationTask triggerTask,
  }) async {
    // Promote replaces physical table data via shadow swap (writeMode stays
    // none) -- still supersedes older in-place table rewrites.
    final triggerIsPromote = triggerTask.isPromotePrimaryKeyTask;
    final triggerNeedsTableWrite = triggerIsPromote ||
        _taskHasTableWrite(triggerTask) ||
        _needDataMigration(
          triggerTask.operations,
          triggerTask.oldSchemaSnapshot,
          targetSchema: triggerTask.targetSchemaSnapshot,
        );

    final triggerIsPkChange = triggerTask.operations.any((op) {
      if (op.type == MigrationType.promoteFieldToPrimaryKey) {
        return true;
      }
      if (op.type == MigrationType.setPrimaryKeyConfig) {
        final oldPk = op.oldPrimaryKeyConfig;
        final newPk = op.primaryKeyConfig;
        return oldPk == null ||
            newPk == null ||
            _isPrimaryKeyDataRewriteRequired(oldPk, newPk);
      }
      return false;
    });

    final triggerChangesRecordShape = triggerTask.operations.any(
      (op) =>
          op.type == MigrationType.removeField ||
          op.type == MigrationType.renameField ||
          (op.type == MigrationType.setPrimaryKeyConfig &&
              op.oldPrimaryKeyConfig?.name != op.primaryKeyConfig?.name),
    );

    if (!triggerNeedsTableWrite &&
        !triggerIsPkChange &&
        !triggerChangesRecordShape) {
      return;
    }

    final older = _pendingTasks
        .where((t) =>
            t.tableUid == table.tableUid && t.taskId != triggerTask.taskId)
        .toList(growable: false);

    var didMutateOlder = false;

    for (final task in older) {
      final stillPending = _pendingTasks.any((t) => t.taskId == task.taskId);
      if (!stillPending) continue;

      var current = task;
      final isStarted = await _isMigrationTaskPhysicallyStarted(current);

      if (triggerIsPkChange &&
          current.writeMode == MigrationWriteMode.indexOnly) {
        if (isStarted && current.taskId == _activeExecutingTaskId) {
          await _abortExecutingTaskForTableUid(table.tableUid,
              waitForExit: false);
        }
        final idx = _pendingTasks.indexWhere((t) => t.taskId == task.taskId);
        if (idx < 0) continue;
        await _removePendingTaskCompletely(
          _pendingTasks[idx],
          reason: 'primary key change invalidated index-only rewrite',
        );
        didMutateOlder = true;
        continue;
      }

      // Record-shape changes and newer table rewrites both invalidate older
      // table-data ownership. Index-only older tasks are left to index reconcile.
      final shouldSupersedeTableWrite =
          triggerNeedsTableWrite || triggerChangesRecordShape;
      if (!shouldSupersedeTableWrite || !_taskHasTableWrite(current)) {
        continue;
      }

      if (isStarted && current.taskId == _activeExecutingTaskId) {
        await _abortExecutingTaskForTableUid(table.tableUid,
            waitForExit: false);
      }
      final idx = _pendingTasks.indexWhere((t) => t.taskId == task.taskId);
      if (idx < 0) continue;
      current = _pendingTasks[idx];

      final indexes = current.specificIndexUids ?? const <IndexUid>[];
      if (indexes.isEmpty) {
        await _removePendingTaskCompletely(
          current,
          reason: triggerChangesRecordShape && !triggerNeedsTableWrite
              ? 'record-shape change superseded older table rewrite'
              : 'newer table rewrite superseded older table rewrite',
        );
        didMutateOlder = true;
        continue;
      }

      // Keep still-valid index builds; drop table rewrite responsibility.
      // Buffered entries freeze writeMode at enqueue -- purge scheduler below.
      final downgraded = current.copyWith(
        writeMode: MigrationWriteMode.indexOnly,
        forceDataMigration: false,
      );
      await _saveMigrationTask(downgraded);
      _updatePendingTaskInMemory(downgraded);
      didMutateOlder = true;
      Logger.info(
        'Downgraded migration task [${current.taskId}] on table '
        '[${current.tableName}] from table rewrite to indexOnly '
        '(newer table rewrite owns data consistency)',
      );
    }

    if (didMutateOlder) {
      await _purgeSchemaMigrationBackgroundWrites(table);
    }
  }
}

/// table rename detection result
class RenamedTableResult {
  /// rename table mapping {old table name: new table structure}
  final Map<String, TableSchema> renamedTables;

  /// tables to create
  final List<String> tablesToCreate;

  /// tables to drop
  final List<String> tablesToDrop;

  const RenamedTableResult({
    required this.renamedTables,
    required this.tablesToCreate,
    required this.tablesToDrop,
  });
}

class _MigrationTelemetry {
  final Map<String, _TaskStats> _stats = {};

  double getTaskProgress(String taskId, int totalSpaces, int remainingSpaces) {
    final s = _stats[taskId];
    if (s == null || totalSpaces <= 0) return 0.0;
    final completedSpaces = totalSpaces - remainingSpaces;
    final double currentSpaceProgress = s.calculateCurrentSpaceProgress();
    return ((completedSpaces + currentSpaceProgress) / totalSpaces)
        .clamp(0.0, 1.0);
  }

  void recordTaskStart(String taskId) {
    _stats.putIfAbsent(taskId, () => _TaskStats(taskId)).startTime =
        DateTime.now();
  }

  void setCurrentSpaceExpectedRecords(String taskId, int expected) {
    final s = _stats.putIfAbsent(taskId, () => _TaskStats(taskId));
    s.currentSpaceExpectedRecords = expected;
    s.currentSpaceProcessedRecords = 0;
  }

  void recordRecordsProcessed(String taskId, int count) {
    final s = _stats.putIfAbsent(taskId, () => _TaskStats(taskId));
    s.totalRecordCount += count;
    s.currentSpaceProcessedRecords += count;
  }

  void recordTaskCompletion(MigrationTask task, Duration duration) {
    final s = _stats.putIfAbsent(task.taskId, () => _TaskStats(task.taskId));
    s.duration = duration;
    s.success = true;
    s.endTime = DateTime.now();
  }

  void recordTaskFailure(String taskId, String error) {
    final s = _stats.putIfAbsent(taskId, () => _TaskStats(taskId));
    s.success = false;
    s.lastError = error;
    s.endTime = DateTime.now();
  }

  String getTaskSummary(String taskId) {
    final s = _stats[taskId];
    if (s == null) return 'No stats';
    final throughput = s.calculateThroughput();
    return 'Duration: ${s.duration?.inMilliseconds ?? 0}ms, '
        'Records: ${s.totalRecordCount}, '
        'Throughput: ${throughput.toStringAsFixed(1)} rec/s, '
        'Success: ${s.success}';
  }
}

class _TaskStats {
  final String taskId;
  Duration? duration;
  bool success = false;
  String? lastError;
  DateTime? endTime;
  DateTime? startTime;
  int totalRecordCount = 0;
  int currentSpaceExpectedRecords = 0;
  int currentSpaceProcessedRecords = 0;

  _TaskStats(this.taskId);

  double calculateThroughput() {
    final start = startTime;
    if (start == null) return 0.0;
    final end = endTime ?? DateTime.now();
    final elapsedMs = end.difference(start).inMilliseconds;
    if (elapsedMs <= 0) return 0.0;
    return (totalRecordCount / (elapsedMs / 1000.0));
  }

  double calculateCurrentSpaceProgress() {
    if (currentSpaceExpectedRecords <= 0) return 0.0;
    return (currentSpaceProcessedRecords / currentSpaceExpectedRecords)
        .clamp(0.0, 1.0);
  }
}

class _RuntimeMigrationDescriptor {
  final String taskId;
  final TableUid tableUid;
  final String canonicalTableName;
  final Set<String> tableAliases;
  final TableSchema oldSchema;
  final List<MigrationOperation> operations;
  final List<MigrationTask> orderedTasks;
  final List<FieldStructure> oldFieldStruct;
  final WalPointer? cutoverPointer;
  final Uint8List? currentSpaceCheckpointKey;

  const _RuntimeMigrationDescriptor({
    required this.taskId,
    required this.tableUid,
    required this.canonicalTableName,
    required this.tableAliases,
    required this.oldSchema,
    required this.operations,
    required this.orderedTasks,
    required this.oldFieldStruct,
    required this.cutoverPointer,
    required this.currentSpaceCheckpointKey,
  });
}

class BgTaskProgress {
  final String? checkpointKey;
  final int count;

  BgTaskProgress({this.checkpointKey, required this.count});
}

class MigrationTasksResult {
  final bool success;
  final List<dynamic> errors;

  MigrationTasksResult({required this.success, this.errors = const []});
}

/// Result of resolving a field storage layout by on-disk fieldCount (slot total).
class ResolvedFieldLayoutBySlotCount {
  final FieldStorageLayout layout;
  final TableSchema? schema;

  const ResolvedFieldLayoutBySlotCount({
    required this.layout,
    this.schema,
  });
}

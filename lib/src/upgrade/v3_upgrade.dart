import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import '../core/codec/meta_binary_codec.dart';
import '../core/codec/table_meta_codec.dart';
import '../core/engine/data_store_impl.dart';
import '../core/storage/store_page.dart';
import '../core/txn/wal_manager.dart';
import '../handler/logger.dart';
import '../model/db_exception.dart';
import '../model/global_config.dart';
import '../model/id_generator.dart';
import '../model/meta_info.dart';
import '../model/migration_task.dart';
import '../model/migration_write_mode.dart';
import '../model/parallel_journal_entry.dart';
import '../model/result_status.dart';
import '../model/result_type.dart';
import '../model/system_table.dart';
import '../model/table_identity.dart';
import '../model/table_meta.dart';
import '../model/table_schema.dart';
import 'applied_encryption_bootstrap.dart';
import 'config_format_migration.dart';
import 'legacy_model/pre_v3.dart';
import 'meta_format_migration.dart';
import 'migration_format_migration.dart';
import 'transaction_log_migration.dart';
import 'weight_format_migration.dart';

Object? _v3JsonFallback(Object? object) => object?.toString();

const JsonEncoder _v3JsonEncoder = JsonEncoder(_v3JsonFallback);

/// Version 3 upgrade:
/// - Bootstraps `_system_table_meta` + internal KV + `_system_fk_references` +
///   `_system_key_migration`; migrates 3.1.2 schema partitions (user + existing
///   system tables) into `TableMeta` records via memory + durable writeChanges,
///   then renames directories to stable UIDs (no SchemaMeta/routes rewrite).
/// - Restructures storage directory names from physical table/index names to stable UIDs.
/// - Primes [GlobalConfig.pageSize] (sample legacy meta.json / default) before
///   bootstrap so index page0 writes never see pageSize=0.
/// - Reads legacy meta.json once, writes TableDataMeta/IndexMeta into
///   partition-0 page0, then deletes the JSON files (no intermediate JSON rewrite).
/// - Vector indexes: algorithm layout changed -- skip name/uid relocate and NGH
///   meta->page0; delete legacy vector roots (`index/{name|uid}`, `__nid2pk` /
///   `__pk2nid`) and enqueue one [MigrationWriteMode.indexOnly] addIndex task
///   per table (schema is global; spaces rebuild independently).
/// - Migrates pending parallel-batch `tablePlan` out of A/B journal into WalMeta,
///   then deletes `journal_a.log` / `journal_b.log` (interim JSON; converted below).
/// - Migrates legacy NDJSON transaction logs to binary ToTX.
/// - Blocking [MetaFormatMigration]: WAL/Txn `meta.json` -> `meta.tobf` (same V3
///   pass, before version bump; KeyManager primed for EncryptionScope.full).
/// - Blocking [MigrationFormatMigration]: `migration_meta` / `task_*` JSON ->
///   `.tobf` (after WAL/Txn meta; before version bump; accepts v1 dirUsage/taskIndex
///   via [MigrationMeta.fromJson]).
/// - Enqueues vector rebuild tasks after migration format migration and before
///   version bump so crash mid-upgrade re-runs V3 with a rebuild plan.
/// - Bumps version config markers last (after format migrations) for crash resume.
/// - Async [WeightFormatMigration]: `cache_weights.json` -> `access_weights.tobf`
///   (non-blocking; loss acceptable; not WAL-backed).
/// - Cleans up legacy map properties.
class V3Upgrade {
  final DataStoreImpl _dataStore;

  /// Sampled once from legacy table/index meta.json during page0 migration.
  int? _discoveredPageSize;

  /// Legacy artifact paths removed after upgrade completes (non-blocking).
  final List<String> _pendingLegacyFileDeletes = [];
  final List<String> _pendingLegacyDirectoryDeletes = [];

  V3Upgrade(this._dataStore);

  void _scheduleLegacyFileDelete(String filePath) {
    if (filePath.isEmpty) return;
    _pendingLegacyFileDeletes.add(filePath);
  }

  void _scheduleLegacyDirectoryDelete(String dirPath) {
    if (dirPath.isEmpty) return;
    _pendingLegacyDirectoryDeletes.add(dirPath);
  }

  Future<void> _runLegacyArtifactCleanupAsync() async {
    for (final filePath in _pendingLegacyFileDeletes) {
      try {
        if (await _dataStore.storage.existsFile(filePath)) {
          await _dataStore.storage.deleteFile(filePath);
        }
      } catch (e) {
        Logger.warn(
          'v3: async legacy file cleanup failed: $filePath',
          rawError: e,
        );
      }
    }
    for (final dirPath in _pendingLegacyDirectoryDeletes) {
      try {
        if (await _dataStore.storage.existsDirectory(dirPath)) {
          await _dataStore.storage.deleteDirectory(dirPath);
        }
      } catch (e) {
        Logger.warn(
          'v3: async legacy directory cleanup failed: $dirPath',
          rawError: e,
        );
      }
    }
    _pendingLegacyFileDeletes.clear();
    _pendingLegacyDirectoryDeletes.clear();
  }

  String _getLegacySchemaMetaPath(String instancePath) {
    return path.join(instancePath, 'schemas', 'schema_meta.json');
  }

  String _getLegacySchemaPartitionFilePath(
      String instancePath, int partitionIndex, int dirIndex) {
    return path.join(instancePath, 'schemas', 'dir_$dirIndex',
        'schema_p$partitionIndex.json');
  }

  Future<void> execute(GlobalConfig oldGlobalConfig,
      {bool skipVersionBump = false}) async {
    Logger.info(
      'Starting database upgrade to version 3',
    );

    final schemaMetaPath = _getLegacySchemaMetaPath(_dataStore.instancePath!);
    final schemaMetaPathOld = '$schemaMetaPath.old';

    // Recovery from previous crash: restore old schema_meta if present
    if (await _dataStore.storage.existsFile(schemaMetaPathOld)) {
      Logger.info(
          'Recovering schema metadata from previous crashed v3 upgrade run');
      if (await _dataStore.storage.existsFile(schemaMetaPath)) {
        await _dataStore.storage.deleteFile(schemaMetaPath);
      }
      await _dataStore.storage.copyFile(schemaMetaPathOld, schemaMetaPath);
    }

    Map<String, int> tablePartitionMap = {};
    Map<int, int> partitionToDir = {};
    String? userSchemaHash;
    String? systemSchemaHash;
    DateTime? legacySchemaMetaCreatedAt;

    if (await _dataStore.storage.existsFile(schemaMetaPath)) {
      final content = await _dataStore.storage.readAsString(schemaMetaPath);
      if (content != null && content.isNotEmpty) {
        final legacy = LegacySchemaMetaJson.tryParse(content);
        if (legacy != null) {
          tablePartitionMap = Map<String, int>.from(legacy.tablePartitionMap);
          partitionToDir = Map<int, int>.from(legacy.partitionToDir);
          userSchemaHash = legacy.userSchemaHash;
          systemSchemaHash = legacy.systemSchemaHash;
          legacySchemaMetaCreatedAt = legacy.createdAt;
        } else {
          Logger.warn('Failed to parse old schema meta in v3 upgrade');
        }
      }
      // Backup old schema_meta.json before mutating so we can recover on crash
      if (!await _dataStore.storage.existsFile(schemaMetaPathOld)) {
        await _dataStore.storage.copyFile(schemaMetaPath, schemaMetaPathOld);
      }
    }

    // Read legacy JSON config mappings before bootstrap (needed to sample
    // btreePageSize). Maps must stay on disk until finalize.
    // Hot-path GlobalConfig model no longer carries tableDirectoryMap - read raw JSON.
    final globalJson =
        await LegacyConfigBootstrap.readGlobalJsonMap(_dataStore);
    final globalTableDirMap = globalJson != null
        ? (globalJson['tableDirectoryMap'] as Map<String, dynamic>?)
        : null;

    final spaces = oldGlobalConfig.spaceNames.isNotEmpty
        ? oldGlobalConfig.spaceNames.toList()
        : <String>['default'];

    final spaceTableDirMaps = <String, Map<String, dynamic>>{};
    for (final spaceName in spaces) {
      final spaceJson = await LegacyConfigBootstrap.readSpaceJsonMap(
        _dataStore,
        spaceName: spaceName,
      );
      if (spaceJson != null && spaceJson.containsKey('tableDirectoryMap')) {
        spaceTableDirMaps[spaceName] =
            spaceJson['tableDirectoryMap'] as Map<String, dynamic>;
      }
    }

    // Lock pageSize before createTable writes system-table index page0.
    // Legacy GlobalConfig.pageSize is 0 (unset); configuredPageSize alone would
    // fall back to default, but custom btreePageSize must be sampled first.
    await _primePageSizeBeforeBootstrap(
      oldGlobalConfig: oldGlobalConfig,
      globalTableDirMap: globalTableDirMap,
      spaceTableDirMaps: spaceTableDirMaps,
      spaces: spaces,
    );

    // Bootstrap only brand-new engine tables (not present in 3.1.2).
    await _ensureBootstrapSystemTables();

    // Map to keep track of generated tableUid and indexUids per tableName
    final tableUidMap = <String, String>{};
    final tableIndexUidMap = <String, Map<String, String>>{};
    final tableIsGlobalMap = <String, bool>{};
    final tableDirIndexMap = <String, int>{};

    /// Upgraded schemas (post generateAutoIndexes) for vector rebuild enqueue.
    final tableSchemaMap = <String, TableSchema>{};

    /// Legacy actualIndexName of vector indexes per table (skip relocate / delete).
    final tableVectorIndexNames = <String, Set<String>>{};

    // Seed from GlobalConfig (bootstrap createTable may already have advanced it).
    final seedCfg = await _dataStore.getGlobalConfig() ?? GlobalConfig();
    var lastGlobalDirIndex = seedCfg.lastGlobalDirIndex;
    var lastGlobalDirEntries = seedCfg.lastGlobalDirEntries;
    var lastNonGlobalDirIndex = seedCfg.lastNonGlobalDirIndex;
    var lastNonGlobalDirEntries = seedCfg.lastNonGlobalDirEntries;
    final maxPerDir = _dataStore.maxEntriesPerDir;

    int allocateDirIndex(bool isGlobal) {
      if (isGlobal) {
        if (lastGlobalDirEntries >= maxPerDir) {
          lastGlobalDirIndex += 1;
          lastGlobalDirEntries = 1;
        } else {
          lastGlobalDirEntries += 1;
        }
        return lastGlobalDirIndex;
      }
      if (lastNonGlobalDirEntries >= maxPerDir) {
        lastNonGlobalDirIndex += 1;
        lastNonGlobalDirEntries = 1;
      } else {
        lastNonGlobalDirEntries += 1;
      }
      return lastNonGlobalDirIndex;
    }

    final schemaMgr = _dataStore.tableMetaManager!;
    final schemaMetaCreatedAt = legacySchemaMetaCreatedAt;

    // 3. Ingest ALL legacy schema tables (user + existing system) into
    // `_system_table_meta`. Read each partition file once.
    final tablesByPartition = <int, List<String>>{};
    for (final tableName in tablePartitionMap.keys) {
      // Brand-new bootstrap tables are not in 3.1.2 partitions.
      if (SystemTable.isTableMetaTable(tableName) ||
          SystemTable.isInternalKeyValueTable(tableName) ||
          SystemTable.isFkReferencesTable(tableName) ||
          tableName == SystemTable.keyMigrationProgressTableName) {
        continue;
      }
      final partitionIndex = tablePartitionMap[tableName]!;
      tablesByPartition
          .putIfAbsent(partitionIndex, () => <String>[])
          .add(tableName);
    }

    final pendingIngestMetas = <TableMeta>[];
    final pendingFkMetas = <TableMeta>[];
    for (final entry in tablesByPartition.entries) {
      final partitionIndex = entry.key;
      final tableNames = entry.value;
      final dirIndex = partitionToDir[partitionIndex] ??
          (partitionIndex ~/ _dataStore.maxEntriesPerDir);
      final partitionPath = _getLegacySchemaPartitionFilePath(
          _dataStore.instancePath!, partitionIndex, dirIndex);

      if (!await _dataStore.storage.existsFile(partitionPath)) {
        continue;
      }
      final content = await _dataStore.storage.readAsString(partitionPath);
      if (content == null || content.isEmpty) {
        continue;
      }

      final partitionSnap = LegacySchemaPartitionJson.tryParse(content);
      if (partitionSnap == null) {
        continue;
      }
      final tableCreatedAt =
          partitionSnap.createdAt ?? schemaMetaCreatedAt ?? DateTime.now();

      for (final tableName in tableNames) {
        final schemaJson = partitionSnap.tableSchemas[tableName];
        if (schemaJson == null) {
          continue;
        }

        try {
          final schema = TableSchema.fromJson(schemaJson);
          final tableUid = TableUid(GlobalIdGenerator.generate('t'));
          tableUidMap[tableName] = tableUid.value;
          tableIsGlobalMap[tableName] = schema.isGlobal;

          final isSys = SystemTable.isSystemTable(tableName);
          var upgradedSchema = schema.generateAutoIndexes();
          upgradedSchema = upgradedSchema.copyWith(
            tableUid: tableUid,
            schemaVersion:
                schema.schemaVersion ?? GlobalIdGenerator.generate('s'),
            isSystemTable: isSys,
          );

          final idxUidMap = <String, String>{};
          final vectorNames = <String>{};
          for (final idx in upgradedSchema.getAllIndexes()) {
            if (idx.indexUid.isNotEmpty) {
              idxUidMap[idx.actualIndexName] = idx.indexUid.value;
            }
            if (idx.type == IndexType.vector && idx.indexUid.isNotEmpty) {
              vectorNames.add(idx.actualIndexName);
            }
          }
          tableIndexUidMap[tableName] = idxUidMap;
          tableSchemaMap[tableName] = upgradedSchema;
          if (vectorNames.isNotEmpty) {
            tableVectorIndexNames[tableName] = vectorNames;
          }

          final finalDirIndex = allocateDirIndex(schema.isGlobal);
          tableDirIndexMap[tableName] = finalDirIndex;

          final layout =
              schemaMgr.evolveFieldStorageLayout(nextSchema: upgradedSchema);
          final now = DateTime.now();
          final saved = await schemaMgr.saveTableMeta(
            TableMeta(
              tableUid: tableUid,
              tableName: TableName(tableName),
              isGlobal: upgradedSchema.isGlobal,
              schema: upgradedSchema,
              fieldLayout: layout,
              dirIndex: finalDirIndex,
              createdAt: tableCreatedAt,
              updatedAt: now,
            ),
            memoryOnly: true,
            dirIndex: finalDirIndex,
            layoutOverride: layout,
          );
          pendingIngestMetas.add(saved);
          if (!isSys && upgradedSchema.foreignKeys.isNotEmpty) {
            pendingFkMetas.add(saved);
          }
        } catch (e) {
          Logger.error(
              'Failed to upgrade schema for table $tableName in v3 upgrade',
              rawError: e);
        }
      }
    }
    await _durablyPersistTableMetaRecords(pendingIngestMetas);
    if (pendingFkMetas.isNotEmpty) {
      await _durablyPersistFkReferencesRecords(pendingFkMetas);
    }

    // Dir high-water is folded into the single GlobalConfig write below.
    final resolvedSystemHash = systemSchemaHash ??
        TableSchema.generateSchemasHash(SystemTable.gettableSchemas);

    // 4. Move physical folders; migrate legacy meta.json -> partition-0 page0.
    // Vector indexes: delete artifacts (algorithm incompatible) -- rebuild later.
    for (final tableName in tableUidMap.keys) {
      final tableUid = tableUidMap[tableName]!;
      final isGlobal = tableIsGlobalMap[tableName] ?? false;
      final finalDirIndex = tableDirIndexMap[tableName] ?? 0;
      final indexUidMap = tableIndexUidMap[tableName] ?? {};
      final vectorIndexNames =
          tableVectorIndexNames[tableName] ?? const <String>{};

      if (isGlobal) {
        // Move global table directory
        int? oldGlobalDirIndex;
        if (globalTableDirMap != null) {
          oldGlobalDirIndex =
              _legacyDirIndex(globalTableDirMap['global:$tableName']);
        }
        final actualOldGlobalDirIndex = oldGlobalDirIndex ?? 0;

        await _migrateTableDirectory(
          _globalTableRoot(actualOldGlobalDirIndex, tableName),
          _globalTableRoot(finalDirIndex, tableUid),
          tableUid,
          indexUidMap,
          vectorIndexNames: vectorIndexNames,
        );
      } else {
        // Move space table directories across all spaces
        for (final spaceName in spaces) {
          final spaceTableDirMap = spaceTableDirMaps[spaceName];
          int? oldSpaceDirIndex;
          if (spaceTableDirMap != null) {
            oldSpaceDirIndex =
                _legacyDirIndex(spaceTableDirMap['$spaceName:$tableName']);
          }
          final actualOldDirIndex = oldSpaceDirIndex ?? 0;

          await _migrateTableDirectory(
            _spaceTableRoot(spaceName, actualOldDirIndex, tableName),
            _spaceTableRoot(spaceName, finalDirIndex, tableUid),
            tableUid,
            indexUidMap,
            vectorIndexNames: vectorIndexNames,
          );
        }
      }
    }

    final resolvedPageSize =
        _discoveredPageSize ?? _dataStore.configuredPageSize;

    // 5. Schedule legacy schema artifact cleanup (async after version bump).
    for (final partitionIndex in tablePartitionMap.values.toSet()) {
      final dirIndex = partitionToDir[partitionIndex] ??
          (partitionIndex ~/ _dataStore.maxEntriesPerDir);
      _scheduleLegacyFileDelete(_getLegacySchemaPartitionFilePath(
          _dataStore.instancePath!, partitionIndex, dirIndex));
    }

    _scheduleLegacyFileDelete(schemaMetaPath);
    _scheduleLegacyFileDelete(schemaMetaPathOld);
    _scheduleLegacyDirectoryDelete(
        path.join(_dataStore.instancePath!, 'schemas'));

    // Migrate in-flight parallel batch plans from A/B journal into WalMeta,
    // then delete legacy journal files.
    for (final spaceName in spaces) {
      await _migrateParallelJournalIntoWalMeta(spaceName);
    }

    // Migrate legacy NDJSON transaction logs to binary ToTX format.
    // Must finish before version bump so crash mid-migration re-runs V3.
    await TransactionLogMigration(_dataStore).migrateAllSpaces(spaces);

    // Harvest SpaceConfig keyrings into GlobalConfig.appliedEncryption before
    // KeyManager init / JSON deletion (deviceBinding path KEK tried as fallback).
    await AppliedEncryptionBootstrap.ensureAppliedEncryption(_dataStore);

    // WAL/Txn meta JSON -> TOBF (blocking, before version bump).
    // KeyManager must be primed so EncryptionScope.full uses EncryptionManager.
    await _dataStore.keyManager.initialize();
    await MetaFormatMigration.migrateAllSpaces(
      _dataStore,
      spaceNames: spaces,
    );

    // Migration meta / tasks JSON -> TOBF (blocking, before version bump).
    await MigrationFormatMigration.migrate(_dataStore);

    // Vector algorithm changed: enqueue one indexOnly rebuild task per table
    // (schema global; pendingMigrationSpaces covers all spaces). Before bump so
    // a crash re-runs V3 and still leaves a durable rebuild plan.
    await _enqueueVectorIndexRebuildTasks(
      tableUidMap: tableUidMap,
      tableSchemaMap: tableSchemaMap,
    );

    // Single GlobalConfig write: schema hashes + pageSize + dir high-water + version.
    final applied = (await _dataStore.getGlobalConfig())?.appliedEncryption;
    var updatedGlobal = oldGlobalConfig.copyWith(
      userSchemaHash: userSchemaHash,
      systemSchemaHash: resolvedSystemHash,
      pageSize: resolvedPageSize,
      lastGlobalDirIndex: lastGlobalDirIndex,
      lastGlobalDirEntries: lastGlobalDirEntries,
      lastNonGlobalDirIndex: lastNonGlobalDirIndex,
      lastNonGlobalDirEntries: lastNonGlobalDirEntries,
      appliedEncryption: applied,
      hasLegacyJsonKv: true,
    );
    if (!skipVersionBump) {
      updatedGlobal = updatedGlobal.copyWith(
        version: InternalConfig.engineVersion,
      );
    }
    await _dataStore.saveGlobalConfig(
      updatedGlobal,
      propagateErrors: true,
    );

    // After tableDirectoryMap has been consumed: verify GlobalConfig TOBF,
    // then delete legacy space JSON (stats move to InternalKv post-init).
    await ConfigFormatMigration.finalizeTobfAndDeleteJson(
      _dataStore,
      spaceNames: spaces,
    );

    Logger.info(
      'Database upgrade to version 3 completed',
    );

    // Non-blocking: legacy weight JSON - internal KV (formal path never reads JSON).
    unawaited(
      WeightFormatMigration.migrateAsync(
        _dataStore,
        spaceNames: spaces,
      ).catchError((Object e) {
        Logger.warn('WeightFormatMigration async failed', rawError: e);
      }),
    );

    // Non-blocking: schemas/, schema partitions, per-table maxid.txt, etc.
    unawaited(
      _runLegacyArtifactCleanupAsync().catchError((Object e) {
        Logger.warn('v3: legacy artifact async cleanup failed', rawError: e);
      }),
    );
  }

  /// Create engine bootstrap system tables that must exist before remaining
  /// system/user tables (meta store, internal KV, FK reverse index, key migration).
  Future<void> _ensureBootstrapSystemTables() async {
    await _dataStore.keyManager.initialize();

    final pendingDurable = <TableMeta>[];
    for (final schema in [
      SystemTable.tableMetaTable(),
      SystemTable.internalKVTable(false),
      SystemTable.internalKVTable(true),
      SystemTable.fkReferencesTable(),
      SystemTable.keyMigrationProgressTable(),
    ]) {
      final created = await _bootstrapSystemTableMemoryAndShells(schema);
      if (created != null) {
        pendingDurable.add(created);
      }
    }

    await _durablyPersistTableMetaRecords(pendingDurable);
  }

  /// Memory-only [TableMeta] + empty index page0. Returns meta when newly
  /// created in this pass (caller must durably write); `null` if already exists.
  Future<TableMeta?> _bootstrapSystemTableMemoryAndShells(
    TableSchema schema,
  ) async {
    if (await _dataStore.tableExists(schema.name)) {
      return null;
    }

    final schemaMgr = _dataStore.tableMetaManager;
    if (schemaMgr == null) {
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message: 'tableMetaManager unavailable during v3 bootstrap',
        ),
      ]);
    }

    final tableSchema = schema.materializeForCreate(isSystemTable: true);
    final isTableMeta = SystemTable.isTableMetaTable(tableSchema.name);
    final dirIndex = isTableMeta
        ? SystemTable.tableMetaDirIndex
        : await schemaMgr.allocateDirIndex(tableSchema.isGlobal);
    final layout = schemaMgr.evolveFieldStorageLayout(nextSchema: tableSchema);
    final now = DateTime.now();
    final saved = await schemaMgr.saveTableMeta(
      TableMeta(
        tableUid: tableSchema.tableUid,
        tableName: TableName(tableSchema.name),
        isGlobal: tableSchema.isGlobal,
        schema: tableSchema,
        fieldLayout: layout,
        dirIndex: dirIndex,
        createdAt: now,
        updatedAt: now,
      ),
      memoryOnly: true,
      dirIndex: dirIndex,
      layoutOverride: layout,
    );

    // Index files/meta are created lazily on first write via writeChanges.
    return saved;
  }

  /// Insert missing `_system_table_meta` records (+ secondary indexes) on disk.
  ///
  /// Idempotent: skips UIDs already present in partition files (crash resume).
  /// Does not touch WriteBuffer (avoids double-apply after journal starts).
  Future<void> _durablyPersistTableMetaRecords(List<TableMeta> metas) async {
    if (metas.isEmpty) return;

    final schemaMgr = _dataStore.tableMetaManager;
    if (schemaMgr == null) return;

    final ctx = schemaMgr.bootstrapTableMetaContext();
    final pks = metas.map((m) => m.tableUid.value).toList(growable: false);
    final existing = await _dataStore.tableDataManager.queryRecordsBatch(
      ctx,
      pks,
      readFromFileOnly: true,
    );
    final existingKeys = <String>{};
    for (final row in existing.records) {
      final uid = row[SystemTable.tableMetaUidField]?.toString();
      if (uid != null && uid.isNotEmpty) {
        existingKeys.add(uid);
      }
    }

    final inserts = <Map<String, dynamic>>[];
    for (final meta in metas) {
      if (existingKeys.contains(meta.tableUid.value)) continue;
      inserts.add(TableMetaCodec.encodeRow(meta));
    }
    if (inserts.isEmpty) return;

    await _dataStore.tableDataManager.writeChanges(
      table: ctx,
      inserts: inserts,
      recordCountInsertDelta: inserts.length,
    );
    await _dataStore.indexManager?.writeChanges(
      table: ctx,
      inserts: inserts,
    );
  }

  /// Insert missing `_system_fk_references` records (+ secondary indexes) on disk.
  ///
  /// Idempotent: skips foreign keys already present in the system table (crash resume).
  Future<void> _durablyPersistFkReferencesRecords(
      List<TableMeta> fkMetas) async {
    if (fkMetas.isEmpty) return;

    final schemaMgr = _dataStore.tableMetaManager;
    if (schemaMgr == null) return;

    final fkTableName = SystemTable.getFkReferencesName();
    final fkTableUid = await schemaMgr.getUidByName(TableName(fkTableName));
    if (fkTableUid == null) return;

    final fkCtx = await schemaMgr.getTableContext(fkTableUid);
    if (fkCtx == null) return;

    final existingRecords = await _dataStore.tableTreePartitionManager
            ?.scanRecordsByPrimaryKeyRange(
          table: fkCtx,
          startKeyInclusive: Uint8List(0),
          endKeyExclusive: Uint8List(0),
          reverse: false,
          limit: null,
          readFromFileOnly: true,
        ) ??
        const <Map<String, dynamic>>[];

    final existingKeys = <String>{};
    for (final row in existingRecords) {
      final ref = row['referenced_table']?.toString() ?? '';
      final citing = row['referencing_table']?.toString() ?? '';
      final name = row['fk_name']?.toString() ?? '';
      if (ref.isNotEmpty && citing.isNotEmpty && name.isNotEmpty) {
        existingKeys.add('$ref|$citing|$name');
      }
    }

    final inserts = <Map<String, dynamic>>[];
    var currentId = existingRecords.length + 1;
    for (final meta in fkMetas) {
      for (final fk in meta.schema.foreignKeys) {
        final key =
            '${fk.referencedTable}|${meta.tableName.value}|${fk.actualName}';
        if (existingKeys.contains(key)) continue;
        existingKeys.add(key);

        inserts.add({
          fkCtx.schema.primaryKey: (currentId++).toString(),
          'referenced_table': fk.referencedTable,
          'referencing_table': meta.tableName.value,
          'fk_name': fk.actualName,
          'fk_fields': _v3JsonEncoder.convert(fk.fields),
          'ref_fields': _v3JsonEncoder.convert(fk.referencedFields),
          'on_delete': fk.onDelete.toString().split('.').last,
          'on_update': fk.onUpdate.toString().split('.').last,
          'enabled': fk.enabled,
        });
      }
    }

    if (inserts.isEmpty) return;

    await _dataStore.tableDataManager.writeChanges(
      table: fkCtx,
      inserts: inserts,
      recordCountInsertDelta: inserts.length,
    );
    await _dataStore.indexManager?.writeChanges(
      table: fkCtx,
      inserts: inserts,
    );

    _dataStore.foreignKeyManager?.invalidateCache();
  }

  /// Lift `BatchStart.tablePlan` from remnant A/B journals into
  /// [PendingParallelBatch.tablePlans], then delete `journal_a/b.log`.
  ///
  /// Remnant-only: `journalFile` / `recoverStartOffset` are read from the raw
  /// WAL meta JSON (not fields on [PendingParallelBatch]). Paths are built
  /// under [PathManager.getPageRedoRootPath] -- no A/B helpers in PathManager.
  Future<void> _migrateParallelJournalIntoWalMeta(String spaceName) async {
    // V3 mid-upgrade still writes legacy JSON WAL meta; MetaFormatMigration
    // converts to .tobf later in the same V3 pass (before version bump).
    final walRoot = _dataStore.pathManager.getWalRootPath(spaceName: spaceName);
    final walMetaPath = path.join(walRoot, 'meta.json');
    WalMeta? meta;
    Map<String, dynamic>? metaJson;
    if (await _dataStore.storage.existsFile(walMetaPath)) {
      try {
        final content = await _dataStore.storage.readAsString(walMetaPath);
        if (content != null && content.isNotEmpty) {
          metaJson = jsonDecode(content) as Map<String, dynamic>;
          meta = WalMeta.fromJson(metaJson);
        }
      } catch (e) {
        Logger.warn('v3: failed to parse WAL meta for space $spaceName',
            rawError: e);
      }
    }

    if (meta != null && meta.pendingBatches.isNotEmpty) {
      final rawPending =
          (metaJson?['pendingBatches'] as List?) ?? const <dynamic>[];
      final legacyByBatchId = <String, Map<String, dynamic>>{};
      for (final item in rawPending) {
        if (item is! Map) continue;
        final raw = Map<String, dynamic>.from(item);
        final id = raw['batchId'] as String?;
        if (id != null && id.isNotEmpty) {
          legacyByBatchId[id] = raw;
        }
      }

      final migrated = <PendingParallelBatch>[];
      var changed = false;
      for (final batch in meta.pendingBatches) {
        var plans = Map<TableUid, BatchTablePlan>.from(batch.tablePlans);
        final raw = legacyByBatchId[batch.batchId];
        final journalFile = raw?['journalFile'] as String?;
        final recoverStartOffset =
            (raw?['recoverStartOffset'] as num?)?.toInt() ?? 0;
        final hadLegacyKeys = raw != null &&
            (raw.containsKey('journalFile') ||
                raw.containsKey('recoverStartOffset') ||
                raw.containsKey('tables') ||
                raw.containsKey('indexIds'));

        final needsPlan = plans.isEmpty ||
            plans.values.every((p) =>
                p.baseTotalRecordCount == null && p.baseTotalSizeBytes == null);
        if (needsPlan && journalFile != null && journalFile.isNotEmpty) {
          final fromJournal = await _readLegacyBatchStartTablePlans(
            spaceName: spaceName,
            journalFile: journalFile,
            recoverStartOffset: recoverStartOffset,
            batchId: batch.batchId,
          );
          if (fromJournal.isNotEmpty) {
            plans = fromJournal;
            changed = true;
          }
        }
        if (hadLegacyKeys) changed = true;
        migrated.add(batch.copyWith(tablePlans: plans));
      }
      if (changed && metaJson != null) {
        metaJson['pendingBatches'] = [
          for (final b in migrated)
            {
              'batchId': b.batchId,
              'batchType': b.batchType.value,
              'start': {
                'partitionIndex': b.start.partitionIndex,
                'entrySeq': b.start.entrySeq,
              },
              'end': {
                'partitionIndex': b.end.partitionIndex,
                'entrySeq': b.end.entrySeq,
              },
              'tablePlans': {
                for (final e in b.tablePlans.entries)
                  e.key.value: {
                    'willUpdateTableDataMeta': e.value.willUpdateTableDataMeta,
                    'indexes': [for (final idx in e.value.indexes) idx.value],
                    'willUpdateIndexMeta': e.value.willUpdateIndexMeta,
                    if (e.value.baseTotalRecordCount != null)
                      'baseTotalRecordCount': e.value.baseTotalRecordCount,
                    if (e.value.baseTotalSizeBytes != null)
                      'baseTotalSizeBytes': e.value.baseTotalSizeBytes,
                    if (e.value.baseIndexTotalEntryCount != null)
                      'baseIndexTotalEntryCount': {
                        for (final ie
                            in e.value.baseIndexTotalEntryCount!.entries)
                          ie.key.value: ie.value,
                      },
                    if (e.value.baseIndexTotalSizeBytes != null)
                      'baseIndexTotalSizeBytes': {
                        for (final ie
                            in e.value.baseIndexTotalSizeBytes!.entries)
                          ie.key.value: ie.value,
                      },
                  },
              },
              'createdAt': b.createdAt,
            },
        ];
        try {
          await _dataStore.storage.writeAsString(
            walMetaPath,
            _v3JsonEncoder.convert(metaJson),
            flush: true,
          );
          Logger.info(
              'v3: migrated pending parallel batch tablePlans for space $spaceName');
        } catch (e) {
          Logger.warn(
              'v3: failed to write migrated WAL meta for space $spaceName',
              rawError: e);
        }
      }
    }

    // Remnant A/B files only - page_redo_* stays under the same root.
    final redoRoot =
        _dataStore.pathManager.getParallelJournalRootPath(spaceName: spaceName);
    try {
      for (final name in const ['journal_a.log', 'journal_b.log']) {
        final p = path.join(redoRoot, name);
        if (await _dataStore.storage.existsFile(p)) {
          await _dataStore.storage.deleteFile(p);
        }
      }
    } catch (e) {
      Logger.warn(
          'v3: failed to delete legacy parallel journals for space $spaceName',
          rawError: e);
    }
  }

  /// Remnant path: `parallel_journal/journal_a.log` or `journal_b.log`.
  String _legacyAbJournalPath(String spaceName, String journalFile) {
    final root =
        _dataStore.pathManager.getParallelJournalRootPath(spaceName: spaceName);
    final isB = journalFile == 'B' ||
        journalFile == 'journal_b.log' ||
        journalFile.endsWith('journal_b.log');
    return path.join(root, isB ? 'journal_b.log' : 'journal_a.log');
  }

  /// Parse remnant JSONL A/B journal for this batch's `batchStart.tablePlan`.
  Future<Map<TableUid, BatchTablePlan>> _readLegacyBatchStartTablePlans({
    required String spaceName,
    required String journalFile,
    required int recoverStartOffset,
    required String batchId,
  }) async {
    final journalPath = _legacyAbJournalPath(spaceName, journalFile);
    final result = <TableUid, BatchTablePlan>{};
    try {
      if (!await _dataStore.storage.existsFile(journalPath)) return result;
      final stream = _dataStore.storage
          .readLinesStream(journalPath, offset: recoverStartOffset);
      await for (final line in stream) {
        if (line.isEmpty) continue;
        try {
          final json = jsonDecode(line);
          if (json is! Map) continue;
          final map = json.cast<String, dynamic>();
          if (map['type'] != 'batchStart') continue;
          if ((map['batchId'] as String?) != batchId) continue;
          final rawPlan = (map['tablePlan'] as Map?) ??
              (map['tablePlans'] as Map?) ??
              const {};
          rawPlan.forEach((k, v) {
            result[TableUid(k.toString())] = BatchTablePlan.fromJson(
                ((v as Map?) ?? const {}).cast<String, dynamic>());
          });
          if (result.isNotEmpty) break;
        } catch (_) {}
      }
    } catch (e) {
      Logger.warn(
          'v3: failed to read legacy BatchStart tablePlan from $journalPath',
          rawError: e);
    }
    return result;
  }

  Future<void> _migrateTableDirectory(
    String oldPath,
    String newPath,
    String tableUid,
    Map<String, String> indexUidMap, {
    Set<String> vectorIndexNames = const {},
  }) async {
    final oldExists = await _dataStore.storage.existsDirectory(oldPath);
    final newExists = await _dataStore.storage.existsDirectory(newPath);
    if (!oldExists && !newExists) {
      return;
    }

    // Rename/move the table directory (name -> stable tableUid).
    // Resume-safe: if already under [newPath], only finish meta migration.
    if (oldExists && !newExists) {
      await _dataStore.storage.moveDirectory(oldPath, newPath);
    } else if (oldExists && newExists) {
      // Partial prior run left both trees; keep [newPath], drop leftover [oldPath].
      await _dataStore.storage.deleteDirectory(oldPath);
    }

    final uid = TableUid(tableUid);
    final indexDirPath = path.join(newPath, 'index');

    // B+Tree: rename to stable indexUid. Vector: delete roots (algorithm rebuild).
    // Meta is migrated once: legacy meta.json -> partition-0 page0 -> delete JSON.
    if (await _dataStore.storage.existsDirectory(indexDirPath)) {
      for (final indexName in indexUidMap.keys) {
        final indexUid = indexUidMap[indexName]!;
        if (vectorIndexNames.contains(indexName)) {
          await _deleteVectorIndexArtifacts(
            indexDirPath,
            legacyIndexName: indexName,
            indexUid: indexUid,
          );
          continue;
        }

        final oldIndexFilePath = path.join(indexDirPath, indexName);
        final newIndexFilePath = path.join(indexDirPath, indexUid);
        final oldIdxExists =
            await _dataStore.storage.existsDirectory(oldIndexFilePath);
        final newIdxExists =
            await _dataStore.storage.existsDirectory(newIndexFilePath);

        if (oldIdxExists && !newIdxExists) {
          await _dataStore.storage
              .moveDirectory(oldIndexFilePath, newIndexFilePath);
        } else if (oldIdxExists && newIdxExists) {
          await _dataStore.storage.deleteDirectory(oldIndexFilePath);
        }
      }
    }

    await _migrateTableTreeMetaToPage0(uid, tableRoot: newPath);
    await _migrateIndexMetasToPage0(
      tableUid: uid,
      indexDirPath: indexDirPath,
      tableRoot: newPath,
      indexUidMap: indexUidMap,
      skipIndexNames: vectorIndexNames,
    );

    // Legacy sidecar unused by btree maxAutoIncrementId - async delete after bump.
    _scheduleLegacyFileDelete(path.join(newPath, 'maxid.txt'));
  }

  /// Delete legacy/stable vector index roots and nodeId<->PK mapping trees.
  ///
  /// Paths match pre-v3 layout constructed elsewhere in this file:
  /// `{indexDir}/{name|uid}/` (contains `ngh/`) and `{name|uid}__nid2pk|__pk2nid`.
  Future<void> _deleteVectorIndexArtifacts(
    String indexDirPath, {
    required String legacyIndexName,
    required String indexUid,
  }) async {
    final bases = <String>{
      if (legacyIndexName.isNotEmpty) legacyIndexName,
      if (indexUid.isNotEmpty) indexUid,
    };
    for (final base in bases) {
      await _deleteDirectoryIfExists(path.join(indexDirPath, base));
      for (final suffix in const ['__nid2pk', '__pk2nid']) {
        await _deleteDirectoryIfExists(path.join(indexDirPath, '$base$suffix'));
      }
    }
  }

  Future<void> _deleteDirectoryIfExists(String dirPath) async {
    if (await _dataStore.storage.existsDirectory(dirPath)) {
      await _dataStore.storage.deleteDirectory(dirPath);
    }
  }

  /// One [MigrationWriteMode.indexOnly] task per table with vector indexes.
  ///
  /// Schema already contains the vector indexes in TableMeta; [oldSchemaSnapshot]
  /// strips them so fold keeps [MigrationType.addIndex] and rebuild runs across
  /// all [MigrationTask.pendingMigrationSpaces].
  Future<void> _enqueueVectorIndexRebuildTasks({
    required Map<String, String> tableUidMap,
    required Map<String, TableSchema> tableSchemaMap,
  }) async {
    final migrationManager = _dataStore.migrationManager;
    if (migrationManager == null) return;

    for (final entry in tableSchemaMap.entries) {
      final tableName = entry.key;
      final schema = entry.value;
      final tableUidValue = tableUidMap[tableName];
      if (tableUidValue == null || tableUidValue.isEmpty) continue;

      final vectorIndexes = <IndexSchema>[];
      for (final idx in schema.getAllIndexes()) {
        if (idx.type == IndexType.vector && idx.indexUid.isNotEmpty) {
          vectorIndexes.add(idx);
        }
      }
      if (vectorIndexes.isEmpty) continue;

      final tableUid = TableUid(tableUidValue);
      final wantUids = {
        for (final idx in vectorIndexes) idx.indexUid,
      };
      final alreadyQueued = migrationManager.pendingTasks.any((task) {
        if (task.tableUid != tableUid) return false;
        if (task.writeMode != MigrationWriteMode.indexOnly) return false;
        final specific = task.specificIndexUids;
        if (specific == null || specific.isEmpty) return false;
        if (specific.length != wantUids.length) return false;
        for (final uid in specific) {
          if (!wantUids.contains(uid)) return false;
        }
        return true;
      });
      if (alreadyQueued) continue;

      final operations = <MigrationOperation>[
        for (final idx in vectorIndexes)
          MigrationOperation(type: MigrationType.addIndex, index: idx),
      ];

      try {
        await migrationManager.addMigrationTask(
          tableUid,
          operations,
          startProcessing: false,
          isAutoGenerated: true,
          writeMode: MigrationWriteMode.indexOnly,
          specificIndexUids: [
            for (final idx in vectorIndexes) idx.indexUid,
          ],
          targetSchemaSnapshot: schema,
          oldSchemaSnapshot: _schemaWithoutVectorIndexes(schema),
        );
        Logger.info(
          'v3: enqueued vector index rebuild for table $tableName '
          '(${vectorIndexes.length} index(es), indexOnly)',
        );
      } catch (e) {
        Logger.error(
          'v3: failed to enqueue vector index rebuild for table $tableName',
          rawError: e,
        );
        rethrow;
      }
    }
  }

  /// Schema snapshot used only so fold treats vector [addIndex] as new.
  TableSchema _schemaWithoutVectorIndexes(TableSchema schema) {
    return schema.copyWith(
      indexes: [
        for (final idx in schema.indexes)
          if (idx.type != IndexType.vector) idx,
      ],
      autoIndexes: schema.autoIndexes == null
          ? null
          : [
              for (final idx in schema.autoIndexes!)
                if (idx.type != IndexType.vector) idx,
            ],
    );
  }

  /// Resolve and persist [GlobalConfig.pageSize] before bootstrap createTable.
  ///
  /// Order: already-configured cache [oldGlobalConfig] sample legacy
  /// meta.json (rename--> paths via directory maps) -> [InternalConfig.defaultPageSize].
  /// Persists only while unset (`copyWith` refuses to change a set pageSize).
  Future<void> _primePageSizeBeforeBootstrap({
    required GlobalConfig oldGlobalConfig,
    required Map<String, dynamic>? globalTableDirMap,
    required Map<String, Map<String, dynamic>> spaceTableDirMaps,
    required List<String> spaces,
  }) async {
    if (_dataStore.hasConfiguredPageSize) {
      _discoveredPageSize = _dataStore.configuredPageSize;
      return;
    }

    int? sampled;
    if (oldGlobalConfig.hasConfiguredPageSize) {
      sampled = oldGlobalConfig.pageSize;
    } else {
      sampled = await _samplePageSizeFromLegacyMeta(
        globalTableDirMap: globalTableDirMap,
        spaceTableDirMaps: spaceTableDirMaps,
        spaces: spaces,
      );
    }

    final resolved = sampled ?? InternalConfig.defaultPageSize;
    _discoveredPageSize = resolved;

    final cfg = await _dataStore.getGlobalConfig() ?? oldGlobalConfig;
    if (!cfg.hasConfiguredPageSize) {
      await _dataStore.saveGlobalConfig(
        cfg.copyWith(pageSize: resolved),
        propagateErrors: true,
      );
      Logger.info(
          'v3: primed GlobalConfig.pageSize=$resolved before bootstrap');
    }
  }

  /// Sample btreePageSize from the first available legacy table/index meta.json.
  /// Map-driven only (no full FS walk); stops at first valid value.
  Future<int?> _samplePageSizeFromLegacyMeta({
    required Map<String, dynamic>? globalTableDirMap,
    required Map<String, Map<String, dynamic>> spaceTableDirMaps,
    required List<String> spaces,
  }) async {
    if (_dataStore.instancePath == null) return null;

    if (globalTableDirMap != null) {
      for (final entry in globalTableDirMap.entries) {
        final key = entry.key;
        if (!key.startsWith('global:')) continue;
        final tableName = key.substring('global:'.length);
        if (tableName.isEmpty) continue;
        final dirIndex = _legacyDirIndex(entry.value) ?? 0;
        final sampled = await _samplePageSizeFromTableRoot(
          _globalTableRoot(dirIndex, tableName),
        );
        if (sampled != null) return sampled;
      }
    }

    for (final spaceName in spaces) {
      final map = spaceTableDirMaps[spaceName];
      if (map == null) continue;
      final prefix = '$spaceName:';
      for (final entry in map.entries) {
        final key = entry.key;
        if (!key.startsWith(prefix)) continue;
        final tableName = key.substring(prefix.length);
        if (tableName.isEmpty) continue;
        final dirIndex = _legacyDirIndex(entry.value) ?? 0;
        final sampled = await _samplePageSizeFromTableRoot(
          _spaceTableRoot(spaceName, dirIndex, tableName),
        );
        if (sampled != null) return sampled;
      }
    }
    return null;
  }

  String _globalTableRoot(int dirIndex, String leaf) {
    return path.join(
      _dataStore.instancePath!,
      'global',
      'tables_$dirIndex',
      leaf,
    );
  }

  String _spaceTableRoot(String spaceName, int dirIndex, String leaf) {
    return path.join(
      _dataStore.instancePath!,
      'spaces',
      spaceName,
      'tables_$dirIndex',
      leaf,
    );
  }

  Future<int?> _samplePageSizeFromTableRoot(String tableRoot) async {
    final fromData = await _readBtreePageSizeFromMetaJson(
      path.join(tableRoot, 'data', 'meta.json'),
    );
    if (fromData != null) return fromData;

    final indexDir = path.join(tableRoot, 'index');
    if (!await _dataStore.storage.existsDirectory(indexDir)) return null;

    final children =
        await _dataStore.storage.listDirectory(indexDir, recursive: false);
    for (final child in children) {
      final indexName = path.basename(child);
      if (indexName.isEmpty || indexName.startsWith('.')) continue;
      final fromIndex = await _readBtreePageSizeFromMetaJson(
        path.join(indexDir, indexName, 'meta.json'),
      );
      if (fromIndex != null) return fromIndex;
    }
    return null;
  }

  Future<int?> _readBtreePageSizeFromMetaJson(String metaPath) async {
    if (!await _dataStore.storage.existsFile(metaPath)) return null;
    try {
      final content = await _dataStore.storage.readAsString(metaPath);
      if (content == null || content.isEmpty) return null;
      final json = jsonDecode(content);
      if (json is! Map) return null;
      final sampled = (json['btreePageSize'] as num?)?.toInt();
      if (sampled != null && sampled > 0) return sampled;
    } catch (_) {
      // Ignore corrupt / unreadable meta during sampling.
    }
    return null;
  }

  int get _upgradePageSize =>
      _discoveredPageSize ??
      (_dataStore.hasConfiguredPageSize
          ? _dataStore.configuredPageSize
          : InternalConfig.defaultPageSize);

  String _tablePart0Path(String tableRoot) =>
      path.join(tableRoot, 'data', 'btree', 'dir_0', 'p0.dat');

  String _indexPart0Path(String tableRoot, String indexUid) => path.join(
        tableRoot,
        'index',
        indexUid,
        'btree',
        'dir_0',
        'p0.idx',
      );

  Future<void> _migrateTableTreeMetaToPage0(
    TableUid tableUid, {
    required String tableRoot,
  }) async {
    final metaPath = path.join(tableRoot, 'data', 'meta.json');
    if (!await _dataStore.storage.existsFile(metaPath)) {
      return;
    }
    try {
      final content = await _dataStore.storage.readAsString(metaPath);
      if (content == null || content.isEmpty) return;
      final json = jsonDecode(content) as Map<String, dynamic>;
      if (_discoveredPageSize == null) {
        final sampled = (json['btreePageSize'] as num?)?.toInt();
        if (sampled != null && sampled > 0) {
          _discoveredPageSize = sampled;
        }
      }
      final meta = TableDataMeta.fromJson(
        json,
        tableUidFallback: tableUid,
      );

      // Only partition 0 page0 (global TableDataMeta + local). Other partitions
      // keep legacy page0; runtime tries TMP1 first, legacy only on magic miss.
      PartitionLocalStats local = PartitionLocalStats(partitionNo: 0);
      final part0Path = _tablePart0Path(tableRoot);
      if (await _dataStore.storage.existsFile(part0Path)) {
        local = await _dataStore.treeMetaPageService.readPartitionLocal(
              path: part0Path,
              partitionNo: 0,
              pageType: StorePageType.meta,
            ) ??
            local;
      }

      await _dataStore.treeMetaPageService.writePartitionPage0(
        path: part0Path,
        pageSize: _upgradePageSize,
        partitionNo: 0,
        pageType: StorePageType.meta,
        partitionLocal: local,
        treeGlobalMeta: TreeGlobalMetaBlobCodec.encode(
          TreeGlobalMetaKind.table,
          TableDataMetaCodec.encode(meta),
        ),
        flush: true,
      );
      await _dataStore.storage.deleteFile(metaPath);
    } catch (e) {
      Logger.warn('v3: failed to migrate table meta to page 0 for $tableUid',
          rawError: e);
    }
  }

  Future<void> _migrateIndexMetasToPage0({
    required TableUid tableUid,
    required String indexDirPath,
    required String tableRoot,
    required Map<String, String> indexUidMap,
    Set<String> skipIndexNames = const {},
  }) async {
    if (indexUidMap.isEmpty ||
        !await _dataStore.storage.existsDirectory(indexDirPath)) {
      return;
    }
    for (final entry in indexUidMap.entries) {
      final legacyIndexName = entry.key;
      if (skipIndexNames.contains(legacyIndexName)) {
        // Vector roots already deleted; do not relocate or write NGH page0.
        continue;
      }
      final indexUid = IndexUid(entry.value);

      var metaPath = path.join(indexDirPath, indexUid.value, 'meta.json');

      if (!await _dataStore.storage.existsFile(metaPath)) {
        final legacyMetaPath =
            path.join(indexDirPath, legacyIndexName, 'meta.json');
        if (await _dataStore.storage.existsFile(legacyMetaPath)) {
          metaPath = legacyMetaPath;
        } else {
          continue;
        }
      }

      try {
        final content = await _dataStore.storage.readAsString(metaPath);
        if (content == null || content.isEmpty) continue;
        final json = jsonDecode(content) as Map<String, dynamic>;
        if (_discoveredPageSize == null) {
          final sampled = (json['btreePageSize'] as num?)?.toInt();
          if (sampled != null && sampled > 0) {
            _discoveredPageSize = sampled;
          }
        }
        final meta = IndexMeta.fromJson(
          json,
          tableUidFallback: tableUid,
          indexUidFallback: indexUid,
        );

        PartitionLocalStats local = PartitionLocalStats(partitionNo: 0);
        final part0Path = _indexPart0Path(tableRoot, indexUid.value);
        if (await _dataStore.storage.existsFile(part0Path)) {
          local = await _dataStore.treeMetaPageService.readPartitionLocal(
                path: part0Path,
                partitionNo: 0,
                pageType: StorePageType.meta,
              ) ??
              local;
        }

        await _dataStore.treeMetaPageService.writePartitionPage0(
          path: part0Path,
          pageSize: _upgradePageSize,
          partitionNo: 0,
          pageType: StorePageType.meta,
          partitionLocal: local,
          treeGlobalMeta: TreeGlobalMetaBlobCodec.encode(
            TreeGlobalMetaKind.indexTree,
            IndexMetaCodec.encode(meta),
          ),
          flush: true,
        );
        await _dataStore.storage.deleteFile(metaPath);
      } catch (e) {
        Logger.warn('v3: failed to migrate index meta to page 0 for $indexUid',
            rawError: e);
      }
    }
  }

  /// Parse `TableDirectoryInfo.dirIndex` from legacy JSON map values.
  ///
  /// jsonDecode nested maps are often `Map<dynamic, dynamic>`, so a strict
  /// `is Map<String, dynamic>` check would miss valid entries and fall back
  /// to dirIndex 0 - looking up the wrong table directory.
  static int? _legacyDirIndex(dynamic entry) {
    if (entry is! Map) return null;
    final raw = entry['dirIndex'];
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return null;
  }
}

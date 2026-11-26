import 'dart:convert';
import 'dart:math';

import '../core/compute/yield_controller.dart';
import '../core/engine/data_store_impl.dart';
import '../core/storage/path_manager.dart';
import '../core/storage/storage_adapter.dart';
import '../handler/logger.dart';
import '../model/id_generator.dart';
import '../model/table_identity.dart';
import '../model/table_meta.dart';
import '../model/table_schema.dart';

import 'package:path/path.dart' as p;

/// Old path structure migration handler
/// Handles the logic for migrating from the old version database path structure to the new version
/// This class can be removed after a complete migration is done
class OldStructureMigrationHandler {
  final DataStoreImpl _dataStore;
  final StorageAdapter _storage;

  OldStructureMigrationHandler({
    required DataStoreImpl dataStore,
    required PathManager pathManager,
    required StorageAdapter storage,
  })  : _dataStore = dataStore,
        _storage = storage;

  /// Check if old structure migration is needed
  /// If the version file exists in the root directory, it indicates an old structure database that needs migration
  Future<bool> needsMigration() async {
    final versionPath =
        p.join(_dataStore.config.dbPath ?? _dataStore.instancePath!, 'version');
    final exists = await _storage.existsFile(versionPath);
    return exists; // if version file exists, it indicates that the database needs migration
  }

  /// Execute migration
  /// This method will block the main thread until migration is complete
  Future<void> migrate() async {
    if (!await needsMigration()) {
      return;
    }
    try {
      // get all space names
      List<String> allSpaces = await _getAllSpaceNames();
      Logger.info(
          'Detected ${allSpaces.length} spaces need to migrate old path structure: $allSpaces');

      final yieldController =
          YieldController('migrate_old_spaces', checkInterval: 1);
      // migrate each space one by one
      for (final spaceName in allSpaces) {
        Logger.info('Starting to migrate space: $spaceName');
        final y1 = yieldController.maybeYield();
        if (y1 != null) await y1;

        // create a migration instance for a specific space
        final migrationInstance = DataStoreImpl(
            dbPath: _dataStore.config.dbPath,
            dbName: _dataStore.config.dbName,
            config: _dataStore.config.copyWith(spaceName: spaceName),
            modules: _dataStore.modules,
            isMigrationInstance: true);
        await migrationInstance.initialize();

        // check if old structure directory exists
        final oldGlobalPath = p.join(
            migrationInstance.config.dbPath ?? migrationInstance.instancePath!,
            'global');
        final oldBasesPath = p.join(
            migrationInstance.config.dbPath ?? migrationInstance.instancePath!,
            'bases');
        final oldBasePath = p.join(oldBasesPath, spaceName);

        bool hasOldStructure = false;

        // check if old global directory exists
        if (await _storage.existsDirectory(oldGlobalPath)) {
          hasOldStructure = true;
          await _migrateOldPathStructure(
              oldGlobalPath, true, migrationInstance);
        }

        // check if old base space directory exists
        if (await _storage.existsDirectory(oldBasePath)) {
          hasOldStructure = true;
          await _migrateOldPathStructure(oldBasePath, false, migrationInstance);
        }

        if (!hasOldStructure) {
          Logger.info(
              'Space $spaceName did not detect old path structure, will create initial configuration');
        } else {
          Logger.info(
              'Space $spaceName old path structure migration completed');
        }

        // close migration instance
        await migrationInstance.close();
      }

      // after all spaces migration completed, delete version file
      final versionPath = p.join(
          _dataStore.config.dbPath ?? _dataStore.instancePath!, 'version');
      if (await _storage.existsFile(versionPath)) {
        await _storage.deleteFile(versionPath);
      }

      Logger.info(
          'All space old file structure migration and cleanup completed');
    } catch (e) {
      Logger.error('Error occurred during old directory structure migration',
          rawError: e);
    }
  }

  /// Get all space names
  Future<List<String>> _getAllSpaceNames() async {
    try {
      // check if global config exists
      final globalConfig = await _dataStore.getGlobalConfig();
      if (globalConfig != null && globalConfig.spaceNames.isNotEmpty) {
        return globalConfig.spaceNames.toList();
      }

      // if no global config exists, get space names from old directory structure
      final oldBasesPath =
          p.join(_dataStore.config.dbPath ?? _dataStore.instancePath!, 'bases');
      if (await _storage.existsDirectory(oldBasesPath)) {
        final spaces = await _storage.listDirectory(oldBasesPath);
        // extract space names from path
        return spaces.map((path) {
          final parts = path.split(RegExp(r'[/\\]'));
          return parts.last;
        }).toList();
      }
    } catch (e) {
      Logger.error('Failed to get space names', rawError: e);
    }

    // if failed to get space names, return default space
    return ['default'];
  }

  /// Migrate data under the old path structure
  /// [oldPath] old path
  /// [isGlobal] whether it is a global table
  /// [dataStore] DataStore instance for migration
  Future<void> _migrateOldPathStructure(
      String oldPath, bool isGlobal, DataStoreImpl dataStore) async {
    try {
      // get all files in the directory
      final files = await _storage.listDirectory(oldPath);

      // extract table names (exclude files with extension .schema, .dat)
      final Set<String> tableNames = {};
      for (final file in files) {
        // get file name in a platform-independent way
        final parts = file.split(RegExp(r'[/\\]'));
        final fileName = parts.isNotEmpty ? parts.last : file;

        if (!fileName.contains('.')) {
          // if it is a directory, it may be a table directory
          tableNames.add(fileName);
        } else {
          // if it is a file, check the extension
          final baseName = fileName.split('.').first;
          if (fileName.endsWith('.schema') || fileName.endsWith('.dat')) {
            tableNames.add(baseName);
          }
        }
      }

      final yieldController =
          YieldController('migrate_old_tables', checkInterval: 1);
      // migrate each table one by one
      for (final tableName in tableNames) {
        final y2 = yieldController.maybeYield();
        if (y2 != null) await y2;
        await _migrateTable(tableName, oldPath, isGlobal, dataStore);

        // clean old table files and directories
        final tableDir = p.join(oldPath, tableName);

        final dirSchemaFile = p.join(tableDir, '$tableName.schema');
        final dirDataFile = p.join(tableDir, '$tableName.dat');
        final dirMaxIdFile = p.join(tableDir, '$tableName.maxid');

        // delete all possible table files
        for (final path in [dirSchemaFile, dirDataFile, dirMaxIdFile]) {
          if (await _storage.existsFile(path)) {
            await _storage.deleteFile(path);
          }
        }

        // check if table directory exists
        if (await _storage.existsDirectory(tableDir)) {
          // check if table name starts with 'tables_'
          if (!tableName.startsWith('tables_')) {
            await _storage.deleteDirectory(tableDir);
          } else {
            Logger.warn(
                'Skipping deletion of directories that may conflict with the new structure: $tableName');
          }
        }
      }
    } catch (e) {
      Logger.error('Error occurred during old path structure data migration',
          rawError: e);
    }
  }

  /// Migrate data of a single table
  /// [tableName] table name
  /// [oldPath] old path
  /// [isGlobal] whether it is a global table
  /// [dataStore] DataStore instance for migration
  Future<void> _migrateTable(String tableName, String oldPath, bool isGlobal,
      DataStoreImpl dataStore) async {
    try {
      Logger.info(
          'Starting to migrate table: $tableName (${isGlobal ? 'Global Table' : 'Normal Table'})');

      // build old file paths
      final oldTablePath = p.join(oldPath, tableName);
      final oldSchemaPath = '$oldTablePath.schema';
      final oldDataPath = '$oldTablePath.dat';
      final oldMaxIdPath = '$oldTablePath.maxid';

      // check if table structure file exists
      if (!await _storage.existsFile(oldSchemaPath)) {
        Logger.warn(
            'Table $tableName structure file does not exist, skipping migration');
        return;
      }

      // 1. Migrate table structure (.schema)
      final schemaContent = await _storage.readAsString(oldSchemaPath);
      if (schemaContent != null && schemaContent.isNotEmpty) {
        // parse table structure
        try {
          final schemaJson = jsonDecode(schemaContent);
          // create new table using tableMetaManager
          final schema = TableSchema.fromJson(schemaJson);
          final tableUid = schema.tableUid.isNotEmpty
              ? schema.tableUid
              : TableUid(GlobalIdGenerator.generate('t'));
          final upgradedSchema = schema.tableUid.isEmpty
              ? schema.copyWith(tableUid: tableUid)
              : schema;
          final schemaMgr = dataStore.tableMetaManager!;
          final dirIndex =
              await schemaMgr.allocateDirIndex(upgradedSchema.isGlobal);
          final layout =
              schemaMgr.evolveFieldStorageLayout(nextSchema: upgradedSchema);
          final now = DateTime.now();
          await schemaMgr.saveTableMeta(
            TableMeta(
              tableUid: TableUid(tableUid),
              tableName: TableName(tableName),
              isGlobal: upgradedSchema.isGlobal,
              schema: upgradedSchema,
              fieldLayout: layout,
              dirIndex: dirIndex,
              createdAt: now,
              updatedAt: now,
            ),
            dirIndex: dirIndex,
            layoutOverride: layout,
          );
          Logger.info('Table $tableName structure migration succeeded');
        } catch (e) {
          Logger.error(
              'Error occurred during parsing table $tableName structure',
              rawError: e);
          return; // if table structure migration failed, skip this table
        }
      }

      // 2. Migrate table data (.dat)
      if (await _storage.existsFile(oldDataPath)) {
        final dataContent = await _storage.readAsString(oldDataPath);
        if (dataContent != null && dataContent.isNotEmpty) {
          // parse each line of data as JSON and write to new table
          final lines = dataContent.split('\n');
          final List<Map<String, dynamic>> records = [];

          final yieldController = YieldController('migrate_table_records');
          for (final line in lines) {
            if (line.isNotEmpty) {
              try {
                final record = jsonDecode(line) as Map<String, dynamic>;
                records.add(record);
              } catch (e) {
                Logger.error(
                    'Error occurred during parsing table $tableName data line',
                    rawError: e);
                // continue to process the next line
              }
            }
            final y3 = yieldController.maybeYield();
            if (y3 != null) await y3;
          }

          // write all collected records in batch
          if (records.isNotEmpty) {
            try {
              const int batchSize = 5000;

              for (int start = 0; start < records.length; start += batchSize) {
                final end = min(start + batchSize, records.length);
                final batch = records.sublist(start, end);
                final table = await dataStore.getTableContext(tableName);

                await dataStore.tableDataManager.writeChanges(
                  table: table,
                  inserts: batch,
                );

                // Maintain indexes to keep query paths consistent after migration.
                await dataStore.indexManager?.writeChanges(
                  table: table,
                  inserts: batch,
                );

                await Future.delayed(Duration.zero);
              }
            } catch (e) {
              Logger.error(
                  'Error occurred during writing table $tableName data',
                  rawError: e);
            }
          } else {
            Logger.info('Table $tableName has no valid data to migrate');
          }
        }
      }

      // 3. Migrate auto increment ID (.maxid)
      if (await _storage.existsFile(oldMaxIdPath)) {
        final maxIdContent = await _storage.readAsString(oldMaxIdPath);
        if (maxIdContent != null && maxIdContent.isNotEmpty) {
          final maxId = int.parse(maxIdContent.trim());
          // get new table auto increment ID file path
          final table = await dataStore.getTableContext(tableName);
          final fileMeta =
              await dataStore.tableDataManager.getTableDataMeta(table.tableUid);
          if (fileMeta != null) {
            await dataStore.tableDataManager.updateTableDataMeta(
                table, fileMeta.copyWith(maxAutoIncrementId: maxId.toString()));
          }
        }
      }

      Logger.info('Table $tableName migration completed');
    } catch (e) {
      Logger.error('Error occurred during migrating table $tableName',
          rawError: e);
    }
  }
}

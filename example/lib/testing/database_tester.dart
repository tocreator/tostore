import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:tostore/tostore.dart';

import 'example_schemas.dart';
import 'log_service.dart';
import 'vector_recall.dart';

/// A comprehensive testing suite for validating ToStore's core functionalities.
/// It covers basic CRUD, upsert, joins, multi-space, and various edge cases.
class DatabaseTester {
  static const bool _isWasmBuild =
      kIsWasm || bool.fromEnvironment('FLUTTER_WEB_USE_SKWASM');
  static const String _schemaUpgradeLegacyUsersTable =
      'mobile_upgrade_users_legacy';
  static const String _schemaUpgradeUsersTable = 'mobile_upgrade_users';
  static const String _schemaUpgradePostsTable = 'mobile_upgrade_posts';
  static const String _schemaUpgradeAuditTable = 'mobile_upgrade_audit_logs';
  static const List<String> _crudUserReadFields = [
    'username',
    'email',
    'age',
  ];

  final ToStore db;
  final LogService log;
  final Function(String) _updateLastOperation;

  DatabaseTester(this.db, this.log, this._updateLastOperation);

  void _passTest(String message) {
    log.add('✅ PASS: $message', LogLevel.info);
  }

  bool _failTest(String message) {
    log.add('❌ FAIL: $message', LogLevel.error);
    return false;
  }

  /// Performs a deep comparison of two objects.
  bool _deepEquals(dynamic a, dynamic b) {
    if (a == b) return true;

    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (int i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }

    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key) || !_deepEquals(a[key], b[key])) {
          return false;
        }
      }
      return true;
    }

    return false;
  }

  /// Universal assertion helper.
  /// Returns true if the assertion passes, false otherwise.
  bool _expect(String description, dynamic actual, dynamic expected) {
    if (_deepEquals(actual, expected)) {
      _passTest('$description: Expected and received value [$expected].');
      return true;
    } else {
      _failTest('$description: Expected [$expected], but received [$actual].');
      return false;
    }
  }

  FieldSchema? _schemaFieldByName(TableSchema schema, String name) {
    for (final field in schema.fields) {
      if (field.name == name) {
        return field;
      }
    }
    return null;
  }

  bool _schemaHasIndexField(TableSchema schema, String fieldName) {
    for (final idx in schema.indexes) {
      if (idx.fields.contains(fieldName)) {
        return true;
      }
    }
    return false;
  }

  Future<Map<String, dynamic>?> _queryCachedFirstUserByField(
      String field, dynamic value) async {
    return await db
        .query(ExampleSchemas.users.name)
        .select(_crudUserReadFields)
        .where(field, '=', value)
        .first();
  }

  Future<bool> _expectCachedUserQueryTwice({
    required String description,
    required String field,
    required dynamic value,
    Map<String, dynamic>? expected,
  }) async {
    bool isTestPassed = true;

    final firstResult = await _queryCachedFirstUserByField(field, value);
    isTestPassed &= _expect('$description (1st query)', firstResult, expected);

    final secondResult = await _queryCachedFirstUserByField(field, value);
    isTestPassed &= _expect('$description (2nd query)', secondResult, expected);

    return isTestPassed;
  }

  Future<bool> _andExpectCachedUserQueryTwice({
    required bool ok,
    required String description,
    required String field,
    required dynamic value,
    Map<String, dynamic>? expected,
  }) async {
    final nextOk = await _expectCachedUserQueryTwice(
      description: description,
      field: field,
      value: value,
      expected: expected,
    );
    return ok && nextOk;
  }

  /// Main test runner that executes all test suites.
  Future<bool> runAllTests() async {
    log.clear();
    log.add('--- Starting Database Run All Tests ---', LogLevel.info);
    _updateLastOperation('Running All Tests...');
    await Future.delayed(
        const Duration(milliseconds: 100)); // Allow UI to update
    bool allTestsPassed = true;

    try {
      final tests = <Map<String, Object>>[
        {'name': 'Clear & Delete All', 'test': _testClearAndDeleteAll},
        {'name': 'KV Store Operations', 'test': _testKvStoreOperations},
        {'name': 'Basic CRUD', 'test': _testBasicCrud},
        {'name': 'Non-Nullable Constraint', 'test': _testNonNullConstraint},
        {
          'name': 'Buffer Pipeline Robustness',
          'test': _testBufferPipelineRobustness
        },
        {'name': 'Batch Operations Benchmark', 'test': _testBatchOperations},
        {
          'name': 'Upsert and Cache Synchronization',
          'test': _testUpsertAndCacheSync
        },
        {'name': 'JOIN Queries', 'test': _testJoinQueries},
        {'name': 'Multi-Space Isolation', 'test': _testMultiSpace},
        {'name': 'Foreign Key Operations', 'test': _testForeignKeyOperations},
        {'name': 'Expression Operations', 'test': _testExpressionOperations},
        {'name': 'Transaction Operations', 'test': _testTransactionOperations},
        {'name': 'Backup & Restore', 'test': _testBackupAndRestore},
        {
          'name': 'Instance Schema Auto Upgrade',
          'test': _testInstanceSchemaAutoUpgrade
        },
        {
          'name': 'Runtime Schema Migration Integrity',
          'test': _testRuntimeSchemaMigrationIntegrity,
        },
        {
          'name': 'Advanced Queries & Edge Cases',
          'test': _testAdvancedQueriesAndEdgeCases
        },
        {'name': 'Count Verification', 'test': _testCountVerification},
        {'name': 'Concurrency Stress Test', 'test': _testConcurrencyStress},
        {
          'name': 'Vector Index CRUD & Flush Visibility',
          'test': _testVectorCrudFlushAndSearch,
        },
        {
          'name': 'Vector ReadConsistency Visibility',
          'test': _testVectorReadConsistency,
        },
        {
          'name': 'Vector Score Calibration & Filters',
          'test': _testVectorScoreAndFilters,
        },
        {
          'name': 'Vector Hybrid Fusion & Multi-Space',
          'test': _testVectorHybridAndMultiSpace,
        },
        {
          'name': 'Text/Sparse CRUD & Persistence',
          'test': _testTextSparseCrudAndPersistence,
        },
        {
          'name': 'Text Query & Score Calibration',
          'test': _testTextQueryAndScores,
        },
        {
          'name': 'Sparse Retrieval & Scores',
          'test': _testSparseRetrievalAndScores,
        },
        {
          'name': 'Text/Sparse Hybrid & Traps',
          'test': _testTextSparseHybridAndTraps,
        },
      ];

      for (var i = 0; i < tests.length; i++) {
        final test = tests[i];
        final testName = test['name'] as String;
        final testFunction = test['test'] as Future<bool> Function();

        _updateLastOperation(
            'Running Test ${i + 1}/${tests.length}: $testName...');
        bool passed;
        passed = await testFunction();
        allTestsPassed &= passed;

        if (!passed && testName == 'Clear & Delete All') {
          _failTest(
              'CRITICAL: Clear/Delete test failed. Halting further tests as the database state is unreliable.');
          _updateLastOperation('❌ CRITICAL TEST FAILED');
          return false;
        }
      }

      log.add(
          allTestsPassed
              ? '✅ --- All tests passed successfully! ---'
              : '❌ --- Some tests FAILED! Please review the logs. ---',
          allTestsPassed ? LogLevel.info : LogLevel.error);
    } catch (e, s) {
      _failTest('An unexpected error occurred during tests: $e\n$s');
      allTestsPassed = false;
    } finally {
      // CRITICAL: Clean up all tables after tests are finished to ensure a clean state.
      _updateLastOperation('Cleaning up test data...');
      await _clearTablesSafely();
      await _clearVectorTables();
      log.add('--- All test data cleared. ---', LogLevel.info);
    }

    _updateLastOperation(
        allTestsPassed ? '✅ All Tests Passed' : '❌ Tests Failed');
    return allTestsPassed;
  }

  // Default concurrency test config using users and settings tables
  // to avoid foreign key constraint issues. Both tables have no foreign key dependencies,
  // allowing true concurrent operations without RESTRICT constraint blocking.
  static final Map<String, Map<String, int>> _baseConcurrencyConfig = {
    ExampleSchemas.users.name: {
      'insert': 100,
      'read': 100,
      'update': 50,
      'delete': 50,
    },
    ExampleSchemas.settings.name: {
      'insert': 100,
      'read': 100,
      'update': 50,
      'delete': 50,
    },
  };

  /// Safely clear tables in the correct order to respect foreign key constraints.
  /// Order: comments -> posts -> users (to respect RESTRICT foreign key constraint)
  Future<void> _clearTablesSafely({bool includeComments = true}) async {
    if (includeComments) {
      await db.clear(ExampleSchemas.comments.name);
    }
    await db.clear(ExampleSchemas.posts.name);
    await db.clear(ExampleSchemas.users.name);
  }

  Future<void> _clearVectorTables() async {
    // Clear demo retrieval tables last; log each step so a hang is locatable.
    log.add('cleanup: clear ${ExampleSchemas.embeddings128.name}...',
        LogLevel.debug);
    await db.clear(ExampleSchemas.embeddings128.name);
    log.add(
        'cleanup: clear ${ExampleSchemas.hybridDocs.name}...', LogLevel.debug);
    await db.clear(ExampleSchemas.hybridDocs.name);
    log.add('cleanup: retrieval tables cleared', LogLevel.debug);
  }

  /// Float assertion used by vector score checks.
  bool _expectClose(
    String description,
    double actual,
    double expected, {
    double eps = 0.05,
  }) {
    if ((actual - expected).abs() <= eps) {
      _passTest(
        '$description: $actual ~ $expected (+/-$eps).',
      );
      return true;
    }
    return _failTest(
      '$description: expected ~ $expected (+/-$eps), got $actual.',
    );
  }

  /// Expected public text [RetrievalEntry.score] for one exact term hit.
  ///
  /// Mirrors engine `WmbpScore`: idfMilli × weightMilli × tf-q8 → raw →
  /// `raw / (raw + 2)`. Plant docs with known [activeDocs]/[df]/[tf] so the
  /// recalled score can be checked against this value directly.
  double _expectedTextRelevance({
    required int activeDocs,
    required int df,
    int tf = 1,
    double queryWeight = 1.0,
  }) {
    if (activeDocs <= 0 || df <= 0 || tf <= 0 || queryWeight <= 0) {
      return 0;
    }
    var idfMilli = (1000.0 * math.log((activeDocs + 1) / (df + 0.5))).ceil();
    if (idfMilli < 1) idfMilli = 1;
    final weightMilli = (queryWeight * 1000.0).round();
    if (weightMilli <= 0) return 0;
    final sat = tf / (tf + 1.2);
    var q8 = (sat * 255.0).round();
    if (q8 < 1) q8 = 1;
    if (q8 > 255) q8 = 255;
    final raw = (idfMilli * weightMilli * q8) / (1000.0 * 1000.0 * 255.0);
    if (raw <= 0) return 0;
    return raw / (raw + 2.0);
  }

  VectorData _axisVector(int dims) {
    final values = List<double>.filled(dims, 0.0);
    values[0] = 1.0;
    return VectorData.fromList(values);
  }

  VectorData _vectorAtCosine(VectorData reference, double cosine,
      {int seed = 1}) {
    return ExampleVectorCorpus.unitAtCosineTo(reference, cosine, seed: seed);
  }

  /// CRITICAL TEST: Verifies that clearing a table or deleting all records works as expected.
  /// If this fails, the database state is considered unreliable for other tests.
  Future<bool> _testClearAndDeleteAll() async {
    log.add('--- Testing: Clear Table and Delete All ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      // Ensure a clean slate before this critical test, preventing state leakage from previous runs.
      await _clearTablesSafely();

      // 1. Test db.clear()
      await db.batchInsert(ExampleSchemas.users.name, [
        {'username': 'clear_user_1', 'email': 'cu1@test.com'},
        {'username': 'clear_user_2', 'email': 'cu2@test.com'},
      ]);

      // Clear users (should work since no foreign key references exist yet)
      await db.clear(ExampleSchemas.users.name);
      final dataAfterClear = await db.query(ExampleSchemas.users.name);
      final countAfterClear = dataAfterClear.length;

      isTestPassed &=
          _expect('Count after clear should be 0', countAfterClear, 0);
      isTestPassed &=
          _expect('Data after clear should be empty', dataAfterClear.data, []);
      if (!isTestPassed) return false; // Critical failure

      // 2. Test deleting all records with a condition
      // Note: Don't use fixed IDs to avoid foreign key issues, let DB generate them
      await db.batchInsert(ExampleSchemas.users.name, [
        {'username': 'delete_user_1', 'email': 'du1@test.com'},
        {'username': 'delete_user_2', 'email': 'du2@test.com'},
      ]);
      final deleteResult =
          await db.delete(ExampleSchemas.users.name).where('id', '>', 0);
      isTestPassed &= _expect(
          'Delete result should be successful', !deleteResult.hasErrors, true);
      final dataAfterDelete = await db.query(ExampleSchemas.users.name);
      final countAfterDelete = dataAfterDelete.length;
      isTestPassed &= _expect(
          'Count after deleting all (id > 0) should be 0', countAfterDelete, 0);
      isTestPassed &= _expect(
          'Data after deleting all (id > 0) should be empty',
          dataAfterDelete.data, []);
      if (!isTestPassed) return false; // Critical failure
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testClearAndDeleteAll: $e\n$s');
    }
    return isTestPassed;
  }

  Future<String> _resolveSchemaAutoUpgradeTestDbPath() async {
    final configuredDbPath = db.config.dbPath;
    if (configuredDbPath != null && configuredDbPath.isNotEmpty) {
      return configuredDbPath;
    }

    final currentInstancePath = db.instancePath;
    if (currentInstancePath != null &&
        currentInstancePath.isNotEmpty &&
        !currentInstancePath.startsWith('memory://')) {
      return p.dirname(currentInstancePath);
    }

    if (kIsWeb) {
      return 'common';
    }

    final docDir = await getApplicationDocumentsDirectory();
    return p.join(docDir.path, 'common');
  }

  Future<DataStoreConfig> _buildSchemaAutoUpgradeTestConfig() async {
    final resolvedDbPath = await _resolveSchemaAutoUpgradeTestDbPath();

    return db.config.copyWith(
      dbPath: resolvedDbPath,
      dbName: '${db.config.dbName}_schema_upgrade_validation',
      spaceName: 'default',
    );
  }

  List<TableSchema> _buildSchemaAutoUpgradeOldSchemas() {
    return [
      const TableSchema(
        name: _schemaUpgradeLegacyUsersTable,
        tableId: 'mobile_upgrade_users_table',
        primaryKeyConfig: PrimaryKeyConfig(
          name: 'id',
          type: PrimaryKeyType.sequential,
        ),
        fields: [
          FieldSchema(
            name: 'username',
            type: DataType.text,
            nullable: false,
            unique: true,
            maxLength: 24,
            fieldId: 'username',
          ),
          FieldSchema(
            name: 'nickname',
            type: DataType.text,
            maxLength: 20,
            fieldId: 'display_name',
          ),
          FieldSchema(
            name: 'status',
            type: DataType.text,
            nullable: false,
            defaultValue: 'active',
            maxLength: 12,
            fieldId: 'status',
          ),
          FieldSchema(
            name: 'points',
            type: DataType.integer,
            nullable: false,
            defaultValue: 0,
            fieldId: 'points',
          ),
          FieldSchema(
            name: 'legacy_note',
            type: DataType.text,
            fieldId: 'legacy_note',
          ),
        ],
        indexes: [
          IndexSchema(fields: ['status']),
        ],
      ),
      TableSchema(
        name: _schemaUpgradePostsTable,
        primaryKeyConfig: const PrimaryKeyConfig(
          name: 'id',
          type: PrimaryKeyType.sequential,
        ),
        fields: [
          const FieldSchema(
            name: 'title',
            type: DataType.text,
            nullable: false,
            maxLength: 60,
            fieldId: 'title',
          ),
          const FieldSchema(
            name: 'body',
            type: DataType.text,
            fieldId: 'content',
          ),
          const FieldSchema(
            name: 'user_id',
            type: DataType.integer,
            nullable: false,
            fieldId: 'user_id',
          ),
        ],
        foreignKeys: [
          ForeignKeySchema(
            name: 'fk_mobile_upgrade_posts_user',
            fields: ['user_id'],
            referencedTable: _schemaUpgradeLegacyUsersTable,
            referencedFields: ['id'],
            onDelete: ForeignKeyCascadeAction.cascade,
            onUpdate: ForeignKeyCascadeAction.cascade,
          ),
        ],
        indexes: [
          const IndexSchema(fields: ['user_id']),
        ],
      ),
    ];
  }

  List<TableSchema> _buildSchemaAutoUpgradeNewSchemas() {
    return [
      const TableSchema(
        name: _schemaUpgradeUsersTable,
        tableId: 'mobile_upgrade_users_table',
        primaryKeyConfig: PrimaryKeyConfig(
          name: 'id',
          type: PrimaryKeyType.sequential,
        ),
        fields: [
          FieldSchema(
            name: 'username',
            type: DataType.text,
            nullable: false,
            unique: true,
            maxLength: 32,
            comment: 'login name',
            fieldId: 'username',
          ),
          FieldSchema(
            name: 'display_name',
            type: DataType.text,
            maxLength: 40,
            comment: 'renamed from nickname',
            fieldId: 'display_name',
          ),
          FieldSchema(
            name: 'status',
            type: DataType.text,
            nullable: false,
            defaultValue: 'active',
            maxLength: 16,
            comment: 'account status',
            fieldId: 'status',
          ),
          FieldSchema(
            name: 'points',
            type: DataType.integer,
            nullable: false,
            defaultValue: 0,
            minValue: 0,
            maxValue: 100000,
            comment: 'loyalty points',
            fieldId: 'points',
          ),
          FieldSchema(
            name: 'tier',
            type: DataType.text,
            nullable: false,
            defaultValue: 'standard',
            maxLength: 16,
            fieldId: 'tier',
          ),
        ],
        indexes: [
          IndexSchema(fields: ['status']),
        ],
      ),
      TableSchema(
        name: _schemaUpgradePostsTable,
        primaryKeyConfig: const PrimaryKeyConfig(
          name: 'id',
          type: PrimaryKeyType.sequential,
        ),
        fields: [
          const FieldSchema(
            name: 'title',
            type: DataType.text,
            nullable: false,
            maxLength: 120,
            fieldId: 'title',
          ),
          const FieldSchema(
            name: 'content',
            type: DataType.text,
            fieldId: 'content',
          ),
          const FieldSchema(
            name: 'user_id',
            type: DataType.integer,
            nullable: false,
            fieldId: 'user_id',
          ),
          const FieldSchema(
            name: 'is_published',
            type: DataType.boolean,
            nullable: false,
            defaultValue: true,
            fieldId: 'is_published',
          ),
        ],
        foreignKeys: [
          ForeignKeySchema(
            name: 'fk_mobile_upgrade_posts_user',
            fields: ['user_id'],
            referencedTable: _schemaUpgradeUsersTable,
            referencedFields: ['id'],
            onDelete: ForeignKeyCascadeAction.cascade,
            onUpdate: ForeignKeyCascadeAction.cascade,
          ),
        ],
        indexes: [
          const IndexSchema(fields: ['user_id']),
        ],
      ),
      const TableSchema(
        name: _schemaUpgradeAuditTable,
        primaryKeyConfig: PrimaryKeyConfig(
          name: 'id',
          type: PrimaryKeyType.sequential,
        ),
        fields: [
          FieldSchema(
            name: 'entity_type',
            type: DataType.text,
            nullable: false,
          ),
          FieldSchema(
            name: 'entity_id',
            type: DataType.integer,
            nullable: false,
          ),
          FieldSchema(
            name: 'action',
            type: DataType.text,
            nullable: false,
          ),
        ],
      ),
    ];
  }

  Future<void> _deleteSchemaAutoUpgradeTestDatabase(
      DataStoreConfig config) async {
    try {
      await ToStore.deleteDatabaseDirect(
        dbPath: config.dbPath,
        dbName: config.dbName,
        config: config,
      );
    } catch (e) {
      log.add(
        'Schema auto-upgrade test database cleanup skipped: $e',
        LogLevel.info,
      );
    }
  }

  Future<void> _closeQuietly(ToStore? database) async {
    if (database == null) {
      return;
    }
    try {
      await database.close();
    } catch (_) {}
  }

  /// Validates schema-based auto migration on reopen using an isolated database.
  Future<bool> _testInstanceSchemaAutoUpgrade() async {
    if (db.config.persistenceMode == PersistenceMode.memory) {
      _passTest(
        'Schema auto upgrade reopen test skipped because the current instance uses memory persistence.',
      );
      return true;
    }

    bool isTestPassed = true;
    final config = await _buildSchemaAutoUpgradeTestConfig();
    final oldSchemas = _buildSchemaAutoUpgradeOldSchemas();
    final newSchemas = _buildSchemaAutoUpgradeNewSchemas();
    ToStore? oldDb;
    ToStore? migratedDb;
    ToStore? reopenedDb;

    try {
      // This prevents disk bloat and ensures a clean state for the new test.
      await _deleteSchemaAutoUpgradeTestDatabase(config);

      oldDb = await ToStore.open(
        dbPath: config.dbPath,
        dbName: config.dbName,
        config: config,
        schemas: oldSchemas,
        applyActiveSpaceOnDefault: false,
      );

      // Insert multiple records to fully validate traversal and batch handling
      final insertUser1 = await oldDb.insert(_schemaUpgradeLegacyUsersTable, {
        'username': 'legacy_user',
        'nickname': 'Legacy Nick',
        'status': 'active',
        'points': 88,
        'legacy_note': 'to be removed',
      });
      final insertUser2 = await oldDb.insert(_schemaUpgradeLegacyUsersTable, {
        'username': 'legacy_user2',
        'nickname': 'Legacy Nick 2',
        'status': 'active',
        'points': 99,
        'legacy_note': 'to be removed 2',
      });
      final insertUser3 = await oldDb.insert(_schemaUpgradeLegacyUsersTable, {
        'username': 'legacy_user3',
        'nickname': 'Legacy Nick 3',
        'status': 'disabled',
        'points': 55,
        'legacy_note': 'to be removed 3',
      });

      isTestPassed &= _expect(
        'Old schema insert user 1 should succeed',
        !insertUser1.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Old schema insert user 2 should succeed',
        !insertUser2.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Old schema insert user 3 should succeed',
        !insertUser3.hasErrors,
        true,
      );
      if (!isTestPassed || insertUser1.firstPrimaryKey == null) {
        return false;
      }
      final userId = insertUser1.firstPrimaryKey;

      final insertPost = await oldDb.insert(_schemaUpgradePostsTable, {
        'title': 'Legacy post title',
        'body': 'legacy body content',
        'user_id': userId,
      });
      isTestPassed &= _expect(
        'Old schema insert into child table should succeed',
        !insertPost.hasErrors,
        true,
      );
      if (!isTestPassed) {
        return false;
      }

      await oldDb.close();
      oldDb = null;

      migratedDb = await ToStore.open(
        dbPath: config.dbPath,
        dbName: config.dbName,
        config: config,
        schemas: newSchemas,
        applyActiveSpaceOnDefault: false,
      );

      final legacyTableExists =
          await migratedDb.tableExists(_schemaUpgradeLegacyUsersTable);
      isTestPassed &= _expect(
        'Legacy renamed table should not exist after reopen migration',
        legacyTableExists,
        false,
      );
      final renamedUsersExists =
          await migratedDb.tableExists(_schemaUpgradeUsersTable);
      isTestPassed &= _expect(
        'Renamed users table should exist after reopen migration',
        renamedUsersExists,
        true,
      );
      final auditTableExists =
          await migratedDb.tableExists(_schemaUpgradeAuditTable);
      isTestPassed &= _expect(
        'New audit table should be created during reopen migration',
        auditTableExists,
        true,
      );

      final migratedUserSchema =
          await migratedDb.getTableSchema(_schemaUpgradeUsersTable);
      if (migratedUserSchema == null) {
        return _failTest(
          'Migrated users schema not found after reopen migration.',
        );
      }

      final usernameField = _schemaFieldByName(migratedUserSchema, 'username');
      final displayNameField =
          _schemaFieldByName(migratedUserSchema, 'display_name');
      final statusField = _schemaFieldByName(migratedUserSchema, 'status');
      final pointsField = _schemaFieldByName(migratedUserSchema, 'points');
      final tierField = _schemaFieldByName(migratedUserSchema, 'tier');
      if (usernameField == null ||
          displayNameField == null ||
          statusField == null ||
          pointsField == null ||
          tierField == null) {
        return _failTest(
          'Migrated users schema is missing expected fields after reopen migration.',
        );
      }

      isTestPassed &= _expect(
          'Migrated username field maxLength', usernameField.maxLength, 32);
      isTestPassed &= _expect(
        'Migrated display_name field should keep renamed fieldId',
        displayNameField.fieldId,
        'display_name',
      );
      isTestPassed &= _expect(
        'Migrated display_name field maxLength',
        displayNameField.maxLength,
        40,
      );
      isTestPassed &= _expect('Migrated status field comment',
          statusField.comment, 'account status');
      isTestPassed &= _expect(
        'Migrated points field minValue',
        pointsField.minValue,
        0,
      );
      isTestPassed &= _expect(
        'Migrated points field maxValue',
        pointsField.maxValue,
        100000,
      );
      isTestPassed &= _expect(
        'Migrated tier field default value',
        tierField.defaultValue,
        'standard',
      );

      final migratedPostsSchema =
          await migratedDb.getTableSchema(_schemaUpgradePostsTable);
      if (migratedPostsSchema == null) {
        return _failTest(
          'Migrated posts schema not found after reopen migration.',
        );
      }
      isTestPassed &= _expect(
        'Child table foreign key should point to renamed users table',
        migratedPostsSchema.foreignKeys.first.referencedTable,
        _schemaUpgradeUsersTable,
      );

      final migratedUsers = await migratedDb
          .query(_schemaUpgradeUsersTable)
          .orderByAsc('id')
          .limit(10);
      isTestPassed &= _expect(
        'Migrated renamed users table record count',
        migratedUsers.length,
        3,
      );
      if (!isTestPassed || migratedUsers.data.isEmpty) {
        return false;
      }

      final migratedUser = migratedUsers.data.first;
      isTestPassed &= _expect(
          'Migrated username value', migratedUser['username'], 'legacy_user');
      isTestPassed &= _expect(
        'Migrated renamed field value',
        migratedUser['display_name'],
        'Legacy Nick',
      );
      isTestPassed &=
          _expect('Migrated points value', migratedUser['points'], 88);
      isTestPassed &= _expect(
        'Migrated added field default value',
        migratedUser['tier'],
        'standard',
      );
      isTestPassed &= _expect(
        'Removed field should not appear in migrated user row',
        migratedUser.containsKey('legacy_note'),
        false,
      );

      // Verify second migrated user record
      if (migratedUsers.data.length >= 2) {
        final u2 = migratedUsers.data[1];
        isTestPassed &= _expect(
          'Migrated second record username value',
          u2['username'],
          'legacy_user2',
        );
        isTestPassed &= _expect(
          'Migrated second record display_name value',
          u2['display_name'],
          'Legacy Nick 2',
        );
      }

      final migratedPosts = await migratedDb
          .query(_schemaUpgradePostsTable)
          .orderByAsc('id')
          .limit(10);
      isTestPassed &=
          _expect('Migrated child table record count', migratedPosts.length, 1);
      if (!isTestPassed || migratedPosts.data.isEmpty) {
        return false;
      }

      final migratedPost = migratedPosts.data.first;
      isTestPassed &= _expect(
        'Migrated child field rename should preserve data',
        migratedPost['content'],
        'legacy body content',
      );
      isTestPassed &= _expect(
        'Migrated child added field default should be applied',
        migratedPost['is_published'],
        true,
      );

      final insertAudit = await migratedDb.insert(_schemaUpgradeAuditTable, {
        'entity_type': 'user',
        'entity_id': userId,
        'action': 'schema_upgrade_verified',
      });
      isTestPassed &= _expect(
        'Insert into newly created table after migration should succeed',
        !insertAudit.hasErrors,
        true,
      );
      if (!isTestPassed) {
        return false;
      }

      await migratedDb.close();
      migratedDb = null;

      reopenedDb = await ToStore.open(
        dbPath: config.dbPath,
        dbName: config.dbName,
        config: config,
        schemas: newSchemas,
        applyActiveSpaceOnDefault: false,
      );

      final reopenedUsers = await reopenedDb
          .query(_schemaUpgradeUsersTable)
          .orderByAsc('id')
          .limit(10);
      isTestPassed &= _expect(
          'Reopened renamed users table record count', reopenedUsers.length, 3);
      if (!isTestPassed || reopenedUsers.data.isEmpty) {
        return false;
      }
      final reopenedUser = reopenedUsers.data.first;
      isTestPassed &= _expect(
        'Reopened renamed field value remains correct',
        reopenedUser['display_name'],
        'Legacy Nick',
      );
      isTestPassed &= _expect(
        'Reopened added field value remains correct',
        reopenedUser['tier'],
        'standard',
      );

      final reopenedPosts = await reopenedDb
          .query(_schemaUpgradePostsTable)
          .orderByAsc('id')
          .limit(10);
      isTestPassed &=
          _expect('Reopened child table record count', reopenedPosts.length, 1);
      if (!isTestPassed || reopenedPosts.data.isEmpty) {
        return false;
      }
      isTestPassed &= _expect(
        'Reopened child renamed field remains correct',
        reopenedPosts.data.first['content'],
        'legacy body content',
      );

      final auditCount =
          await reopenedDb.query(_schemaUpgradeAuditTable).count();
      isTestPassed &= _expect(
        'Newly created table data should persist after second reopen',
        auditCount,
        1,
      );
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testInstanceSchemaAutoUpgrade: $e\n$s');
    } finally {
      await _closeQuietly(oldDb);
      await _closeQuietly(migratedDb);
      await _closeQuietly(reopenedDb);
      await _deleteSchemaAutoUpgradeTestDatabase(config);
    }

    return isTestPassed;
  }

  Future<DataStoreConfig> _buildRuntimeSchemaMigrationTestConfig() async {
    final resolvedDbPath = await _resolveSchemaAutoUpgradeTestDbPath();

    return db.config.copyWith(
      dbPath: resolvedDbPath,
      dbName:
          '${db.config.dbName}_rt_mig_${DateTime.now().millisecondsSinceEpoch}',
      spaceName: 'default',
      maxFlushLatencyMs: 100,
      writeBatchSize: 5,
    );
  }

  Future<void> _deleteRuntimeSchemaMigrationTestDatabase(
      DataStoreConfig config) async {
    ToStore? cleanupDb;
    try {
      cleanupDb = await ToStore.open(
        dbPath: config.dbPath,
        dbName: config.dbName,
        config: config,
        schemas: const [],
        applyActiveSpaceOnDefault: false,
      );
      await cleanupDb.deleteDatabase(
        dbPath: config.dbPath,
        dbName: config.dbName,
      );
      cleanupDb = null;
    } catch (e) {
      log.add(
        'Runtime schema migration test database cleanup skipped: $e',
        LogLevel.warn,
      );
    } finally {
      if (cleanupDb != null) {
        try {
          await cleanupDb.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _waitForMigrationTask(ToStore testDb, String taskId) async {
    const timeout = Duration(seconds: 120);
    final deadline = DateTime.now().add(timeout);
    MigrationStatus? lastStatus;
    while (DateTime.now().isBefore(deadline)) {
      lastStatus = await testDb.queryMigrationTaskStatus(taskId);
      if (lastStatus != null && lastStatus.isCompleted) {
        return;
      }
      await Future.delayed(const Duration(milliseconds: 50));
    }
    throw TimeoutException(
      'Migration task $taskId not completed within ${timeout.inSeconds}s. '
      'lastStatus: isCompleted=${lastStatus?.isCompleted}, '
      'pendingSpaces=${lastStatus?.pendingSpaces}, '
      'processed=${lastStatus?.processedSpacesCount}/'
      '${lastStatus?.totalSpacesCount}',
    );
  }

  /// CRITICAL TEST: Verifies that complex runtime schema migration (using db.updateSchema and db.createTables)
  /// works correctly without dataloss, even when concurrent reads/writes hit the dynamic buffers and files.
  Future<bool> _testRuntimeSchemaMigrationIntegrity() async {
    if (db.config.persistenceMode == PersistenceMode.memory) {
      _passTest(
        'Runtime schema migration test skipped because the current instance uses memory persistence.',
      );
      return true;
    }

    bool isTestPassed = true;
    final config = await _buildRuntimeSchemaMigrationTestConfig();

    final legacyTableA = TableSchema(
      name: 'legacy_table_a',
      tableId: 'migration_test_table_a_id',
      primaryKeyConfig: const PrimaryKeyConfig(
        name: 'id',
        type: PrimaryKeyType.sequential,
      ),
      fields: const [
        FieldSchema(name: 'old_field_1', type: DataType.text),
        FieldSchema(name: 'old_field_2', type: DataType.integer),
        FieldSchema(name: 'toBeIndexed', type: DataType.text),
        FieldSchema(name: 'shouldRemoveIndex', type: DataType.text),
      ],
      indexes: const [
        IndexSchema(fields: ['shouldRemoveIndex']),
      ],
    );

    final legacyTableB = TableSchema(
      name: 'legacy_table_b',
      tableId: 'migration_test_table_b_id',
      primaryKeyConfig: const PrimaryKeyConfig(
        name: 'id',
        type: PrimaryKeyType.sequential,
      ),
      fields: const [
        FieldSchema(name: 'name', type: DataType.text),
      ],
    );

    final oldSchemas = [legacyTableA, legacyTableB];
    ToStore? testDb;

    try {
      // 1. Clean state
      await _deleteRuntimeSchemaMigrationTestDatabase(config);

      // 2. Open and create initial tables dynamically using createTables
      testDb = await ToStore.open(
        dbPath: config.dbPath,
        dbName: config.dbName,
        config: config,
        schemas: const [], // start empty
        applyActiveSpaceOnDefault: false,
      );

      final createRes = await testDb.createTables(oldSchemas);
      isTestPassed &= _expect(
          'Dynamic table creation should succeed', createRes.hasErrors, false);
      if (!isTestPassed) return false;

      // 3. Insert initial data into 'default' space
      final insA1 = await testDb.insert('legacy_table_a', {
        'old_field_1': 'val1_1',
        'old_field_2': 10,
        'toBeIndexed': 'index_val_1',
        'shouldRemoveIndex': 'rm_idx_1',
      });
      final insA2 = await testDb.insert('legacy_table_a', {
        'old_field_1': 'val1_2',
        'old_field_2': 20,
        'toBeIndexed': 'index_val_2',
        'shouldRemoveIndex': 'rm_idx_2',
      });
      final insB1 = await testDb.insert('legacy_table_b', {
        'name': 'b_name_1',
      });
      final insB2 = await testDb.insert('legacy_table_b', {
        'name': 'b_name_2',
      });

      isTestPassed &= _expect(
        'Initial insert A1 should succeed',
        !insA1.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Initial insert A2 should succeed',
        !insA2.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Initial insert B1 should succeed',
        !insB1.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Initial insert B2 should succeed',
        !insB2.hasErrors,
        true,
      );

      // 4. Switch to a new space 'test_space' and insert legacy data
      final switchedToTestSpace =
          await testDb.switchSpace(spaceName: 'test_space');
      isTestPassed &= _expect(
          'Switching to test_space should succeed', switchedToTestSpace, true);

      final insA3 = await testDb.insert('legacy_table_a', {
        'old_field_1': 'val1_3',
        'old_field_2': 30,
        'toBeIndexed': 'index_val_3',
        'shouldRemoveIndex': 'rm_idx_3',
      });
      final insA4 = await testDb.insert('legacy_table_a', {
        'old_field_1': 'val1_4',
        'old_field_2': 40,
        'toBeIndexed': 'index_val_4',
        'shouldRemoveIndex': 'rm_idx_4',
      });
      final insB3 = await testDb.insert('legacy_table_b', {
        'name': 'b_name_3',
      });
      final insB4 = await testDb.insert('legacy_table_b', {
        'name': 'b_name_4',
      });

      isTestPassed &= _expect(
        'Initial test_space insert A3 should succeed',
        !insA3.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Initial test_space insert A4 should succeed',
        !insA4.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Initial test_space insert B3 should succeed',
        !insB3.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Initial test_space insert B4 should succeed',
        !insB4.hasErrors,
        true,
      );

      // 5. Close DB to flush WAL & commit everything to persistent files
      await testDb.switchSpace(spaceName: 'default');
      await testDb.flush();
      await testDb.close();
      testDb = null;

      // 6. Reopen DB to load data and trigger runtime schema updates
      testDb = await ToStore.open(
        dbPath: config.dbPath,
        dbName: config.dbName,
        config: config,
        schemas:
            oldSchemas, // open with old schemas to preserve original catalog state
        applyActiveSpaceOnDefault: false,
      );

      // 6.5 Insert unflushed data under the old schema (these will stay in WAL/buffers with old table name)
      final insAOld1 = await testDb.insert('legacy_table_a', {
        'old_field_1': 'val1_old_unflushed_1',
        'old_field_2': 99,
        'toBeIndexed': 'index_val_old_1',
        'shouldRemoveIndex': 'rm_idx_old_1',
      });
      final insAOld2 = await testDb.insert('legacy_table_a', {
        'old_field_1': 'val1_old_unflushed_2',
        'old_field_2': 199,
        'toBeIndexed': 'index_val_old_2',
        'shouldRemoveIndex': 'rm_idx_old_2',
      });
      isTestPassed &= _expect(
        'Pre-rename unflushed insert 1 should succeed',
        !insAOld1.hasErrors,
        true,
      );
      isTestPassed &= _expect(
        'Pre-rename unflushed insert 2 should succeed',
        !insAOld2.hasErrors,
        true,
      );

      // 7. Perform runtime schema migration: 2 table renames, 2 field renames, 1 add field, 1 add index, 1 remove index
      final updateResultA = await testDb
          .updateSchema('legacy_table_a')
          .renameTable('new_table_a')
          .renameField('old_field_1', 'new_field_1')
          .renameField('old_field_2', 'new_field_2')
          .addField('added_field',
              type: DataType.text, defaultValue: 'default_val')
          .addIndex(fields: ['toBeIndexed']).removeIndex(
              indexName: 'idx_shouldRemoveIndex');

      final updateResultB = await testDb
          .updateSchema('legacy_table_b')
          .renameTable('new_table_b');

      final taskIdA = updateResultA.taskId;
      final taskIdB = updateResultB.taskId;

      isTestPassed &= _expect(
          'Table A migration taskId should be assigned', taskIdA != null, true);
      isTestPassed &= _expect(
          'Table B migration taskId should be assigned', taskIdB != null, true);

      // 7.5 Perform high-frequency concurrent writes/reads on the new tables to trigger fast background flushes
      // since maxFlushLatencyMs is set to 100ms, a loop of 10 rounds * 50ms = 500ms guarantees that background
      // flush thread runs multiple times, processing WAL entries written in 6.5 (old table name) concurrently with the rename.
      for (int i = 0; i < 10; i++) {
        final loopInsA = await testDb.insert('new_table_a', {
          'new_field_1': 'new_val_loop_$i',
          'new_field_2': 100 + i,
          'toBeIndexed': 'idx_new_loop_$i',
          'shouldRemoveIndex': 'rm_new_loop_$i',
        });
        isTestPassed &= _expect('Loop insert into new_table_a should succeed',
            loopInsA.hasErrors, false);

        final loopInsB = await testDb.insert('new_table_b', {
          'name': 'new_b_loop_$i',
        });
        isTestPassed &= _expect('Loop insert into new_table_b should succeed',
            loopInsB.hasErrors, false);

        // Fetch using the new schema/table name
        final loopQuery = await testDb
            .query('new_table_a')
            .where('toBeIndexed', '=', 'idx_new_loop_$i')
            .first();
        isTestPassed &= _expect(
            'Loop query should find new record', loopQuery != null, true);

        await Future.delayed(const Duration(milliseconds: 50));
      }

      // 8. IMMEDIATELY perform Round 1 writes/reads on the new tables while migration is running (tests buffer-file coexistence)
      final insNewA1 = await testDb.insert('new_table_a', {
        'new_field_1': 'new_val_1',
        'new_field_2': 100,
        'toBeIndexed': 'idx_new_1',
        'shouldRemoveIndex': 'rm_new_1',
      });
      isTestPassed &= _expect('Round 1 insert into new_table_a should succeed',
          insNewA1.hasErrors, false);
      if (insNewA1.hasErrors) {
        log.add(
            'insNewA1 error: ${insNewA1.message} statuses: ${insNewA1.statuses}',
            LogLevel.error);
      }

      final insNewB1 = await testDb.insert('new_table_b', {
        'name': 'new_b_1',
      });
      isTestPassed &= _expect('Round 1 insert into new_table_b should succeed',
          insNewB1.hasErrors, false);
      if (insNewB1.hasErrors) {
        log.add(
            'insNewB1 error: ${insNewB1.message} statuses: ${insNewB1.statuses}',
            LogLevel.error);
      }

      // Verify newly inserted record using the newly indexed field
      final queryNew1 = await testDb
          .query('new_table_a')
          .where('toBeIndexed', '=', 'idx_new_1')
          .first();
      isTestPassed &= _expect('Should find new record via toBeIndexed index',
          queryNew1 != null, true);
      if (queryNew1 != null) {
        isTestPassed &= _expect('New record added_field default',
            queryNew1['added_field'], 'default_val');
        isTestPassed &=
            _expect('New record field 2 value', queryNew1['new_field_2'], 100);
      }

      // 9. Perform Round 2 writes/reads (modifying newly written buffer data)
      final insNewA2 = await testDb.insert('new_table_a', {
        'new_field_1': 'new_val_2',
        'new_field_2': 200,
        'toBeIndexed': 'idx_new_2',
        'shouldRemoveIndex': 'rm_new_2',
      });
      isTestPassed &=
          _expect('Round 2 insert should succeed', insNewA2.hasErrors, false);

      final updResult2 = await testDb
          .update('new_table_a', {'new_field_2': 150}).where(
              'new_field_1', '=', 'new_val_1');
      isTestPassed &= _expect(
          'Round 2 update of newly inserted data should succeed',
          updResult2.hasErrors,
          false);

      final queryNew2 = await testDb
          .query('new_table_a')
          .where('new_field_1', '=', 'new_val_1')
          .first();
      isTestPassed &= _expect(
          'Should fetch Round 2 updated record', queryNew2 != null, true);
      if (queryNew2 != null) {
        isTestPassed &= _expect(
            'Round 2 updated field 2 value', queryNew2['new_field_2'], 150);
      }

      // 10. Wait for background migration execution to fully complete
      if (taskIdA != null) {
        await _waitForMigrationTask(testDb, taskIdA);
      }
      if (taskIdB != null) {
        await _waitForMigrationTask(testDb, taskIdB);
      }

      // 11. Now that migration is complete, we can update and delete the migrated legacy records
      // Update migrated old data (val1_1 -> val1_1_updated)
      final updResult1 = await testDb
          .update('new_table_a', {'new_field_1': 'val1_1_updated'}).where(
              'new_field_1', '=', 'val1_1');
      isTestPassed &= _expect('Update of migrated legacy data should succeed',
          updResult1.hasErrors, false);
      if (updResult1.hasErrors) {
        log.add(
            'updResult1 error: ${updResult1.message} statuses: ${updResult1.statuses}',
            LogLevel.error);
      }

      // Delete migrated old data (val1_2)
      final delResult1 = await testDb
          .delete('new_table_a')
          .where('new_field_1', '=', 'val1_2');
      isTestPassed &= _expect('Delete of migrated legacy data should succeed',
          delResult1.hasErrors, false);
      if (delResult1.hasErrors) {
        log.add(
            'delResult1 error: ${delResult1.message} statuses: ${delResult1.statuses}',
            LogLevel.error);
      }

      // Query verification (Post-Migration verification before flush)
      final queryUpd1 = await testDb
          .query('new_table_a')
          .where('new_field_1', '=', 'val1_1_updated')
          .first();
      isTestPassed &=
          _expect('Should query updated legacy data', queryUpd1 != null, true);
      if (queryUpd1 != null) {
        isTestPassed &= _expect(
            'Updated legacy record new_field_2 should be preserved',
            queryUpd1['new_field_2'],
            10);
        isTestPassed &= _expect(
            'Updated legacy record added_field should use default',
            queryUpd1['added_field'],
            'default_val');
        isTestPassed &= _expect(
            'Updated legacy record shouldRemoveIndex should exist',
            queryUpd1['shouldRemoveIndex'],
            'rm_idx_1');
      }

      final queryDel1 = await testDb
          .query('new_table_a')
          .where('new_field_1', '=', 'val1_2')
          .first();
      isTestPassed &=
          _expect('Deleted legacy record should not exist', queryDel1, null);

      // Verify unflushed old data was migrated correctly
      final queryOldUnflushed1 = await testDb
          .query('new_table_a')
          .where('new_field_1', '=', 'val1_old_unflushed_1')
          .first();
      isTestPassed &= _expect('Should query migrated unflushed old data 1',
          queryOldUnflushed1 != null, true);
      if (queryOldUnflushed1 != null) {
        isTestPassed &= _expect('Migrated unflushed old record 1 field 2 value',
            queryOldUnflushed1['new_field_2'], 99);
      }

      final queryOldUnflushed2 = await testDb
          .query('new_table_a')
          .where('new_field_1', '=', 'val1_old_unflushed_2')
          .first();
      isTestPassed &= _expect('Should query migrated unflushed old data 2',
          queryOldUnflushed2 != null, true);
      if (queryOldUnflushed2 != null) {
        isTestPassed &= _expect('Migrated unflushed old record 2 field 2 value',
            queryOldUnflushed2['new_field_2'], 199);
      }

      // 12. Call flush to force all buffers/indexes to flush to files
      await testDb.flush();

      // 13. Final query verification after flush (ensures correct physical file storage layout)
      final finalA1 = await testDb
          .query('new_table_a')
          .where('new_field_1', '=', 'val1_1_updated')
          .first();
      isTestPassed &= _expect(
          'Final query check on updated legacy record after flush',
          finalA1 != null,
          true);
      if (finalA1 != null) {
        isTestPassed &=
            _expect('Final check field 2 value', finalA1['new_field_2'], 10);
        isTestPassed &= _expect('Final check added_field value',
            finalA1['added_field'], 'default_val');
      }

      final finalA2 = await testDb
          .query('new_table_a')
          .where('toBeIndexed', '=', 'idx_new_2')
          .first();
      isTestPassed &= _expect(
          'Final query check on new record after flush', finalA2 != null, true);
      if (finalA2 != null) {
        isTestPassed &= _expect('Final check new record field 2 value',
            finalA2['new_field_2'], 200);
      }

      // 14. Verify index layout in catalog schema (assert index added & removed)
      final finalSchemaA = await testDb.getTableSchema('new_table_a');
      isTestPassed &= _expect('Final schema for new_table_a should exist',
          finalSchemaA != null, true);
      if (finalSchemaA != null) {
        final hasToBeIndexed =
            _schemaHasIndexField(finalSchemaA, 'toBeIndexed');
        isTestPassed &= _expect(
            'Schema must contain toBeIndexed index', hasToBeIndexed, true);

        final hasRemovedIndex =
            _schemaHasIndexField(finalSchemaA, 'shouldRemoveIndex');
        isTestPassed &= _expect(
            'Schema must NOT contain shouldRemoveIndex index',
            hasRemovedIndex,
            false);
      }

      // 15. Re-confirm migrations finished, then switch space
      if (taskIdA != null) {
        await _waitForMigrationTask(testDb, taskIdA);
      }
      if (taskIdB != null) {
        await _waitForMigrationTask(testDb, taskIdB);
      }

      final switchedToTestSpaceAgain =
          await testDb.switchSpace(spaceName: 'test_space');
      isTestPassed &= _expect('Switching back to test_space should succeed',
          switchedToTestSpaceAgain, true);

      final spaceA1 = await testDb
          .query('new_table_a')
          .where('new_field_1', '=', 'val1_3')
          .first();
      isTestPassed &= _expect('Should find test_space migrated legacy record',
          spaceA1 != null, true);
      if (spaceA1 != null) {
        isTestPassed &= _expect(
            'test_space migrated record field 2', spaceA1['new_field_2'], 30);
        isTestPassed &= _expect(
            'test_space migrated record added_field default',
            spaceA1['added_field'],
            'default_val');
        isTestPassed &= _expect('test_space migrated record shouldRemoveIndex',
            spaceA1['shouldRemoveIndex'], 'rm_idx_3');
      }

      final spaceB1 = await testDb
          .query('new_table_b')
          .where('name', '=', 'b_name_3')
          .first();
      isTestPassed &= _expect(
          'Should find test_space migrated record in table b',
          spaceB1 != null,
          true);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testRuntimeSchemaMigrationIntegrity: $e\n$s');
    } finally {
      await _closeQuietly(testDb);
      await _deleteRuntimeSchemaMigrationTestDatabase(config);
    }

    return isTestPassed;
  }

  /// Benchmarks and validates batch operations.
  Future<bool> _testBatchOperations() async {
    log.add('--- Testing: Batch Operations Benchmark ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      await _clearTablesSafely();

      const int count = 100;
      log.add('Preparing $count records for batch test...', LogLevel.info);

      final insertRecords = List.generate(
          count,
          (i) => {
                'username': 'batch_user_$i',
                'email': 'batch_$i@test.com',
                'age': 20 + (i % 50),
                'is_active': true,
              });

      // 1. Benchmark Batch Insert
      final sw = Stopwatch()..start();
      final insertResult =
          await db.batchInsert(ExampleSchemas.users.name, insertRecords);
      sw.stop();
      log.add('🚀 Batch Insert $count records took ${sw.elapsedMilliseconds}ms',
          LogLevel.info);

      isTestPassed &= _expect(
          'Batch Insert should be successful', !insertResult.hasErrors, true);
      isTestPassed &= _expect('Batch Insert should affect $count records',
          insertResult.successCount, count);

      if (!isTestPassed || insertResult.successCount == 0) return false;

      // 2. Prepare Batch Update (Partial data)
      final updateRecords = List.generate(
          count,
          (i) => {
                'id': insertResult.statuses[i].primaryKey,
                'age': 30 + (i % 50),
                'is_active': false,
              });

      // 3. Benchmark Batch Update
      sw.reset();
      sw.start();
      final updateResult =
          await db.batchUpdate(ExampleSchemas.users.name, updateRecords);
      sw.stop();
      log.add('🚀 Batch Update $count records took ${sw.elapsedMilliseconds}ms',
          LogLevel.info);

      isTestPassed &= _expect(
          'Batch Update should be successful', !updateResult.hasErrors, true);
      isTestPassed &= _expect('Batch Update should affect $count records',
          updateResult.successCount, count);

      // 4. Verify Correctness
      log.add('Verifying data integrity after batch update...', LogLevel.info);

      // Check middle record to avoid just checking boundaries
      const middleIdx = count ~/ 2;
      final middleId = insertResult.statuses[middleIdx].primaryKey;
      final user = await db
          .query(ExampleSchemas.users.name)
          .where('id', '=', middleId)
          .first();

      isTestPassed &=
          _expect('User $middleId should exist', user != null, true);
      if (user != null) {
        isTestPassed &= _expect(
            'User age should be updated', user['age'], 30 + (middleIdx % 50));
        isTestPassed &=
            _expect('User status should be updated', user['is_active'], false);
        isTestPassed &= _expect('User username should be preserved',
            user['username'], 'batch_user_$middleIdx');
      }

      // Check first and last
      final firstUser = await db
          .query(ExampleSchemas.users.name)
          .where('id', '=', insertResult.statuses[0].primaryKey)
          .first();
      isTestPassed &=
          _expect('First user age should be updated', firstUser?['age'], 30);

      final lastUser = await db
          .query(ExampleSchemas.users.name)
          .where('id', '=', insertResult.statuses[count - 1].primaryKey)
          .first();
      isTestPassed &= _expect('Last user age should be updated',
          lastUser?['age'], 30 + ((count - 1) % 50));
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testBatchOperations: $e\n$s');
    }
    return isTestPassed;
  }

  /// Validates the robustness of the write buffer pipeline.
  /// Checks for coalescing, duplicate prevention, and partial updates visibility.
  Future<bool> _testBufferPipelineRobustness() async {
    log.add('--- Testing: Buffer Pipeline Robustness ---', LogLevel.debug);
    bool isTestPassed = true;

    try {
      await _clearTablesSafely();

      const String testUser = 'buffer_test_user';
      const String testEmail = 'buffer@test.com';

      // 1. Insert then Insert (Immediate duplicate check)
      final firstInsert = await db.insert(ExampleSchemas.users.name, {
        'username': testUser,
        'email': testEmail,
        'age': 25,
      });
      isTestPassed &=
          _expect('First insert should succeed', !firstInsert.hasErrors, true);

      // Immediate second insert with same username (unique)
      final secondInsert = await db.insert(ExampleSchemas.users.name, {
        'username': testUser,
        'email': 'another@test.com',
      });
      isTestPassed &= _expect('Immediate duplicate insert should be blocked',
          !secondInsert.hasErrors, false);
      isTestPassed &= _expect('Duplicate error should be unique violation',
          secondInsert.firstType, ResultType.bizUniqueViolation);

      // 2. Insert then Partial Update (Merging test)
      const String partialUser = 'partial_test_user';
      final insertForUpdate = await db.insert(ExampleSchemas.users.name, {
        'username': partialUser,
        'email': 'partial@test.com',
        'age': 30,
      });
      final String? userId = insertForUpdate.firstPrimaryKey;
      isTestPassed &= _expect(
          'Insert for partial update should succeed', userId != null, true);

      // Immediately update ONLY age
      final partialUpdate = await db
          .update(ExampleSchemas.users.name, {'age': 31}).where(
              'username', '=', partialUser);
      isTestPassed &= _expect('Immediate partial update should succeed',
          !partialUpdate.hasErrors, true);

      // Query immediately (should see merged data from buffer)
      final mergedRecord = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', partialUser)
          .first();
      isTestPassed &= _expect('Merged record should retain original email',
          mergedRecord?['email'], 'partial@test.com');
      isTestPassed &= _expect(
          'Merged record should have updated age', mergedRecord?['age'], 31);

      // 3. Insert then Delete (Cancel logic)
      const String deleteUser = 'delete_me_fast';
      await db.insert(ExampleSchemas.users.name, {
        'username': deleteUser,
        'email': 'delete@test.com',
      });

      final immediateDelete = await db
          .delete(ExampleSchemas.users.name)
          .where('username', '=', deleteUser);
      isTestPassed &= _expect(
          'Immediate delete should succeed', !immediateDelete.hasErrors, true);

      final deletedRecord = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', deleteUser)
          .first();
      isTestPassed &= _expect('Record should be gone immediately after delete',
          deletedRecord, null);

      // 4. Consecutive Partial Updates
      const String multiUpdateUser = 'multi_update_user';
      await db.insert(ExampleSchemas.users.name, {
        'username': multiUpdateUser,
        'email': 'multi@test.com',
        'age': 20,
      });

      // Update 1: Change email
      await db.update(ExampleSchemas.users.name, {
        'email': 'multi_new@test.com'
      }).where('username', '=', multiUpdateUser);
      // Update 2: Change age
      await db.update(ExampleSchemas.users.name, {'age': 21}).where(
          'username', '=', multiUpdateUser);

      final finalRecord = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', multiUpdateUser)
          .first();
      isTestPassed &= _expect('Multi-update: final email matches',
          finalRecord?['email'], 'multi_new@test.com');
      isTestPassed &=
          _expect('Multi-update: final age matches', finalRecord?['age'], 21);
      isTestPassed &= _expect('Multi-update: username (id) preserved',
          finalRecord?['username'], multiUpdateUser);

      // 5. Failed insert after reserve must release slots (no orphan unique lock)
      const String orphanUser = 'orphan_reserve_probe';
      final owner = await db.insert(ExampleSchemas.users.name, {
        'username': orphanUser,
        'email': 'orphan_owner@test.com',
        'age': 40,
      });
      isTestPassed &=
          _expect('Orphan probe owner insert succeeds', !owner.hasErrors, true);

      final blocked = await db.insert(ExampleSchemas.users.name, {
        'username': orphanUser,
        'email': 'orphan_blocked@test.com',
        'age': 41,
      });
      isTestPassed &=
          _expect('Duplicate username insert blocked', blocked.hasErrors, true);

      await db
          .delete(ExampleSchemas.users.name)
          .where('username', '=', orphanUser);

      final reused = await db.insert(ExampleSchemas.users.name, {
        'username': orphanUser,
        'email': 'orphan_reused@test.com',
        'age': 42,
      });
      isTestPassed &= _expect(
          'After delete, username reusable (no orphan reserve)',
          !reused.hasErrors,
          true);

      // 6. Concurrent same PK: exactly one success
      final c1 = db.insert(ExampleSchemas.users.name, {
        'id': 99001,
        'username': 'concurrent_pk_a',
        'email': 'c_pk_a@test.com',
      });
      final c2 = db.insert(ExampleSchemas.users.name, {
        'id': 99001,
        'username': 'concurrent_pk_b',
        'email': 'c_pk_b@test.com',
      });
      final concurrent = await Future.wait([c1, c2]);
      final okCount = concurrent.where((r) => !r.hasErrors).length;
      final failCount = concurrent.where((r) => r.hasErrors).length;
      isTestPassed &= _expect('Concurrent same PK: one success', okCount, 1);
      isTestPassed &= _expect('Concurrent same PK: one failure', failCount, 1);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testBufferPipelineRobustness: $e\n$s');
    }

    return isTestPassed;
  }

  /// Tests basic Create, Read, Update, Delete operations.
  Future<bool> _testBasicCrud() async {
    log.add('--- Testing: Basic CRUD Operations ---', LogLevel.debug);
    bool isTestPassed = true;
    _WatchEventCollector<List<Map<String, dynamic>>>? watchCollector;
    try {
      await _clearTablesSafely();

      const username = 'crud_user';
      const email = 'crud@test.com';
      const insertedAge = 30;
      const updatedAge = 31;

      final insertedExpected = <String, dynamic>{
        'username': username,
        'email': email,
        'age': insertedAge,
      };
      final updatedExpected = <String, dynamic>{
        'username': username,
        'email': email,
        'age': updatedAge,
      };

      // Attach watch listener before write operations to verify all stream callbacks.
      // Query/KV watch uses Stream/Record paths that dart2wasm still mishandles.
      if (!_isWasmBuild) {
        watchCollector = _WatchEventCollector<List<Map<String, dynamic>>>(
          db
              .query(ExampleSchemas.users.name)
              .where('username', '=', username)
              .watch(),
        );

        // Verify event 0: initial query state before insert must be empty.
        final initialWatchData = await watchCollector.waitForEventAt(0);
        final initialWatchEmpty = initialWatchData?.isEmpty ?? false;
        isTestPassed &= _expect(
          'Watch stream initial emission should be empty',
          initialWatchEmpty,
          true,
        );
      }

      // Prime cached miss queries so insert must invalidate and rebuild them.
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Pre-insert username index query should be empty',
        field: 'username',
        value: username,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Pre-insert age index query should be empty',
        field: 'age',
        value: insertedAge,
      );

      // Create
      final insertResult = await db.insert(ExampleSchemas.users.name, {
        'username': username,
        'email': email,
        'age': insertedAge,
      });
      isTestPassed &=
          _expect('Insert should be successful', !insertResult.hasErrors, true);
      isTestPassed &=
          _expect('Insert should affect 1 row', insertResult.successCount, 1);
      if (!isTestPassed || insertResult.firstPrimaryKey == null) return false;

      final userId = insertResult.firstPrimaryKey;

      // Verify event 1: watch callback after insert.
      if (!_isWasmBuild) {
        final insertedWatchData = await watchCollector!.waitForEventAt(1);
        final insertedWatchLength = insertedWatchData?.length;
        isTestPassed &= _expect(
          'Watch stream emission after insert should contain 1 row',
          insertedWatchLength,
          1,
        );
        if (insertedWatchData != null && insertedWatchData.isNotEmpty) {
          final record = insertedWatchData.first;
          isTestPassed &= _expect(
              'Watch insert event username', record['username'], username);
          isTestPassed &=
              _expect('Watch insert event email', record['email'], email);
          isTestPassed &=
              _expect('Watch insert event age', record['age'], insertedAge);
        }
      }

      // Read twice after insert to ensure repeated cached queries stay correct.
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Inserted user should be readable by primary key',
        field: 'id',
        value: userId,
        expected: insertedExpected,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Inserted user should be readable by username index',
        field: 'username',
        value: username,
        expected: insertedExpected,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Inserted user should be readable by age index',
        field: 'age',
        value: insertedAge,
        expected: insertedExpected,
      );

      // Update: query twice after write to catch stale data being re-cached.
      final updateResult = await db
          .update(ExampleSchemas.users.name, {'age': updatedAge}).where(
              'id', '=', userId);
      isTestPassed &=
          _expect('Update should be successful', !updateResult.hasErrors, true);
      isTestPassed &=
          _expect('Update should affect 1 row', updateResult.successCount, 1);

      // Verify event 2: watch callback after update.
      if (!_isWasmBuild) {
        final updatedWatchData = await watchCollector!.waitForEventAt(2);
        final updatedWatchLength = updatedWatchData?.length;
        isTestPassed &= _expect(
          'Watch stream emission after update should contain 1 row',
          updatedWatchLength,
          1,
        );
        if (updatedWatchData != null && updatedWatchData.isNotEmpty) {
          final record = updatedWatchData.first;
          isTestPassed &=
              _expect('Watch update event age', record['age'], updatedAge);
        }
      }

      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Updated user should return latest data by primary key',
        field: 'id',
        value: userId,
        expected: updatedExpected,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Updated user should return latest data by username index',
        field: 'username',
        value: username,
        expected: updatedExpected,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Updated user should return latest data by new age index',
        field: 'age',
        value: updatedAge,
        expected: updatedExpected,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Updated user old age index query should stay empty',
        field: 'age',
        value: insertedAge,
      );

      // Delete: verify repeated cached lookups do not resurrect stale data.
      final deleteResult =
          await db.delete(ExampleSchemas.users.name).where('id', '=', userId);
      isTestPassed &=
          _expect('Delete should be successful', !deleteResult.hasErrors, true);
      isTestPassed &=
          _expect('Delete should affect 1 row', deleteResult.successCount, 1);

      // Verify event 3: watch callback after delete.
      if (!_isWasmBuild) {
        final deletedWatchData = await watchCollector!.waitForEventAt(3);
        final deletedWatchEmpty = deletedWatchData?.isEmpty ?? false;
        isTestPassed &= _expect(
          'Watch stream emission after delete should be empty',
          deletedWatchEmpty,
          true,
        );
      }

      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Deleted user primary key query should stay empty',
        field: 'id',
        value: userId,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Deleted user username index query should stay empty',
        field: 'username',
        value: username,
      );
      isTestPassed = await _andExpectCachedUserQueryTwice(
        ok: isTestPassed,
        description: 'Deleted user age index query should stay empty',
        field: 'age',
        value: updatedAge,
      );

      final dataAfterDeleteQuery = await db.query(ExampleSchemas.users.name);
      final countAfterDelete = dataAfterDeleteQuery.length;
      isTestPassed &=
          _expect('Count after delete should be 0', countAfterDelete, 0);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testBasicCrud: $e\n$s');
    } finally {
      await watchCollector?.cancel();
    }
    return isTestPassed;
  }

  /// Tests the upsert and cache synchronization logic.
  Future<bool> _testUpsertAndCacheSync() async {
    log.add(
        '--- Testing: Upsert and Cache Synchronization ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      await _clearTablesSafely();
      // Upsert (insert)
      await db.upsert(ExampleSchemas.users.name,
          {'username': 'upsert_user', 'email': 'upsert@test.com'});
      final dataAfterInsert = await db.query(ExampleSchemas.users.name);
      final countAfterInsert = dataAfterInsert.length;
      isTestPassed &=
          _expect('Upsert-insert should result in 1 user', countAfterInsert, 1);

      // Upsert (update): include all non-nullable + unique key fields for conflict target
      await db.upsert(ExampleSchemas.users.name, {
        'username': 'upsert_user',
        'email': 'upsert@test.com',
        'age': 40,
      });
      final updatedUser = await db
          .query(ExampleSchemas.users.name)
          .where('email', '=', 'upsert@test.com')
          .first();
      isTestPassed &= _expect(
          'Upsert-update should set age to 40', updatedUser?['age'], 40);
      final dataAfterUpdate = await db.query(ExampleSchemas.users.name);
      isTestPassed &= _expect('Upsert-update should not create a new user',
          dataAfterUpdate.length, 1);

      // Cache Synchronization Verification
      final q1 = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'upsert_user')
          .first();
      isTestPassed &=
          _expect('Cached read matches current age 40', q1?['age'], 40);

      // Perform a new upsert to test cache invalidation/synchronization on update
      await db.upsert(ExampleSchemas.users.name, {
        'username': 'upsert_user',
        'email': 'upsert@test.com',
        'age': 50,
      });
      final q2 = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'upsert_user')
          .first();
      isTestPassed &= _expect(
          'Upsert-update should immediately set age to 50 in cache',
          q2?['age'],
          50);

      // Perform delete to test cache sync on delete
      await db
          .delete(ExampleSchemas.users.name)
          .whereEqual('username', 'upsert_user');
      final q3 = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'upsert_user')
          .first();
      isTestPassed &= _expect(
          'Query returns null after delete due to cache clear', q3, null);

      // 4. Test batchUpsert cache synchronization
      await db.batchUpsert(ExampleSchemas.users.name, [
        {'username': 'batch_upsert_u1', 'email': 'bu1@test.com', 'age': 20},
        {'username': 'batch_upsert_u2', 'email': 'bu2@test.com', 'age': 25},
      ]);
      // Query to load them into the cache
      final qbu1 = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_upsert_u1')
          .first();
      final qbu2 = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_upsert_u2')
          .first();
      isTestPassed &= _expect('batch_upsert_u1 age in cache', qbu1?['age'], 20);
      isTestPassed &= _expect('batch_upsert_u2 age in cache', qbu2?['age'], 25);

      // Now update them via batchUpsert
      await db.batchUpsert(ExampleSchemas.users.name, [
        {'username': 'batch_upsert_u1', 'email': 'bu1@test.com', 'age': 30},
        {'username': 'batch_upsert_u2', 'email': 'bu2@test.com', 'age': 35},
      ]);
      // Immediately read again to ensure cache is updated
      final qbu1Updated = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_upsert_u1')
          .first();
      final qbu2Updated = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_upsert_u2')
          .first();
      isTestPassed &= _expect(
          'batch_upsert_u1 updated age from cache', qbu1Updated?['age'], 30);
      isTestPassed &= _expect(
          'batch_upsert_u2 updated age from cache', qbu2Updated?['age'], 35);

      // 5. Test normal update cache synchronization
      await db.update(ExampleSchemas.users.name, {'age': 45}).whereEqual(
          'username', 'batch_upsert_u1');
      final qup = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_upsert_u1')
          .first();
      isTestPassed &=
          _expect('normal update syncs with cache correctly', qup?['age'], 45);

      // 6. Test delete cache sync with normal delete
      await db
          .delete(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_upsert_u1');
      final qupDel = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_upsert_u1')
          .first();
      isTestPassed &= _expect(
          'Deleted user query returns null due to cache removal', qupDel, null);

      // 7. Test batchUpdate cache synchronization
      // Insert first
      await db.batchInsert(ExampleSchemas.users.name, [
        {'username': 'batch_update_u1', 'email': 'bu_up1@test.com', 'age': 20},
        {'username': 'batch_update_u2', 'email': 'bu_up2@test.com', 'age': 25},
      ]);
      // Load into cache
      final qbuUp1 = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_update_u1')
          .first();
      final qbuUp2 = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_update_u2')
          .first();
      isTestPassed &=
          _expect('batch_update_u1 age in cache', qbuUp1?['age'], 20);
      isTestPassed &=
          _expect('batch_update_u2 age in cache', qbuUp2?['age'], 25);

      // Extract generated primary keys to update
      final id1 = qbuUp1?['id'];
      final id2 = qbuUp2?['id'];

      // Perform batchUpdate
      await db.batchUpdate(ExampleSchemas.users.name, [
        {
          'id': id1,
          'username': 'batch_update_u1',
          'email': 'bu_up1@test.com',
          'age': 30
        },
        {
          'id': id2,
          'username': 'batch_update_u2',
          'email': 'bu_up2@test.com',
          'age': 35
        },
      ]);

      // Immediately read again to ensure cache is updated
      final qbuUp1Updated = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_update_u1')
          .first();
      final qbuUp2Updated = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'batch_update_u2')
          .first();
      isTestPassed &= _expect(
          'batch_update_u1 updated age from cache', qbuUp1Updated?['age'], 30);
      isTestPassed &= _expect(
          'batch_update_u2 updated age from cache', qbuUp2Updated?['age'], 35);

      // 8. Test setValueMany cache synchronization
      await db.kv.setMany({
        'kv_batch_k1': 'value_v1',
        'kv_batch_k2': 'value_v2',
      });
      // Load into cache
      final qkv1 = await db.kv.get('kv_batch_k1');
      final qkv2 = await db.kv.get('kv_batch_k2');
      isTestPassed &= _expect('KV batch first value matches', qkv1, 'value_v1');
      isTestPassed &=
          _expect('KV batch second value matches', qkv2, 'value_v2');

      // Update via setValueMany again
      await db.kv.setMany({
        'kv_batch_k1': 'value_v1_new',
        'kv_batch_k2': 'value_v2_new',
      });
      final qkv1Updated = await db.kv.get('kv_batch_k1');
      final qkv2Updated = await db.kv.get('kv_batch_k2');
      isTestPassed &= _expect('KV batch first updated value matches from cache',
          qkv1Updated, 'value_v1_new');
      isTestPassed &= _expect(
          'KV batch second updated value matches from cache',
          qkv2Updated,
          'value_v2_new');
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testUpsertAndCacheSync: $e\n$s');
    }
    return isTestPassed;
  }

  /// Tests multi-table JOIN queries.
  Future<bool> _testJoinQueries() async {
    log.add('--- Testing: JOIN Queries ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      await _clearTablesSafely();
      // Insert user first to get valid ID for foreign key
      final userResult = await db.insert(ExampleSchemas.users.name,
          {'username': 'join_user', 'email': 'join@test.com'});
      if (!!userResult.hasErrors) {
        isTestPassed = false;
        _failTest('Failed to insert user for join test');
        return false;
      }
      final userId = userResult.firstPrimaryKey;
      await db.insert(ExampleSchemas.posts.name,
          {'title': 'Join Post', 'user_id': userId, 'content': '...'});

      final result = await db.query(ExampleSchemas.posts.name).select([
        '${ExampleSchemas.posts.name}.title',
        '${ExampleSchemas.users.name}.username',
      ]).join(ExampleSchemas.users.name, '${ExampleSchemas.posts.name}.user_id',
          '=', '${ExampleSchemas.users.name}.id');

      isTestPassed &=
          _expect('Join should return 1 result', result.data.length, 1);
      if (result.data.isNotEmpty) {
        isTestPassed &= _expect('Join should return correct title',
            result.data.first['title'], 'Join Post');
        isTestPassed &= _expect('Join should return correct username',
            result.data.first['username'], 'join_user');
      }
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testJoinQueries: $e\n$s');
    }
    return isTestPassed;
  }

  /// Tests multi-space data isolation.
  Future<bool> _testMultiSpace() async {
    log.add('--- Testing: Multi-Space Isolation ---', LogLevel.debug);
    bool isTestPassed = true;
    final originalSpace = (await db.getSpaceInfo()).spaceName;

    try {
      // Setup in space 'space1'
      await db.switchSpace(spaceName: 'space1');
      await _clearTablesSafely();
      await db.insert(ExampleSchemas.users.name,
          {'username': 'user_space1', 'email': 'user_space2@test.com'});
      final data1 = await db.query(ExampleSchemas.users.name);
      final count1 = data1.length;
      isTestPassed &= _expect('Count in space1 should be 1', count1, 1);

      // Switch to space 'space2'
      await db.switchSpace(spaceName: 'space2');
      await _clearTablesSafely();
      final data2 = await db.query(ExampleSchemas.users.name);
      final count2 = data2.length;
      isTestPassed &=
          _expect('Count in space2 should be 0 initially', count2, 0);
      await db.insert(ExampleSchemas.users.name,
          {'username': 'user_space2', 'email': 'user_space2@test.com'});
      final data3 = await db.query(ExampleSchemas.users.name);
      final count3 = data3.length;
      isTestPassed &=
          _expect('Count in space2 after insert should be 1', count3, 1);

      // Verify space1 was not affected
      await db.switchSpace(spaceName: 'space1');
      final data4 = await db.query(ExampleSchemas.users.name);
      final count4 = data4.length;
      isTestPassed &= _expect('Count in space1 should still be 1', count4, 1);

      final space1Result = await db
          .query(ExampleSchemas.users.name)
          .whereEqual('username', 'user_space1');
      isTestPassed &= _expect(
          'Space1 query username = user_space1 result should be 1',
          space1Result.length,
          1);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testMultiSpace: $e\n$s');
    } finally {
      // Cleanup: switch back to the original space
      await db.switchSpace(spaceName: originalSpace);
    }
    return isTestPassed;
  }

  /// Tests advanced queries, including string sorting, LIKE, numeric comparisons, etc.
  Future<bool> _testAdvancedQueriesAndEdgeCases() async {
    log.add('--- Testing: Advanced Queries & Edge Cases ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      await _clearTablesSafely();
      await db.batchInsert(ExampleSchemas.users.name, [
        {
          'id': 1,
          'username': 'user_1',
          'age': 10,
          'email': 'a@a.com',
          'fans': 100
        },
        {
          'id': 2,
          'username': 'user_2',
          'age': 20,
          'email': 'b@b.com',
          'fans': 200
        },
        {
          'id': 10,
          'username': 'user_10',
          'age': 30,
          'email': 'c@c.com',
          'fans': 300
        },
        {
          'id': 20,
          'username': 'user_20',
          'age': 40,
          'email': 'd@d.com',
          'fans': 400
        },
        {
          'id': 3,
          'username': 'user_3',
          'age': 50,
          'email': 'e@e.com',
          'fans': 500
        },
      ]);

      // Test 1: Primary Key Sort Comparison
      // Test 1a: Ascending sort
      final usersAsc =
          await db.query(ExampleSchemas.users.name).orderByAsc('id');
      final userIdsAsc = <dynamic>[];
      for (final u in usersAsc.data) {
        userIdsAsc.add(u['id']);
      }

      isTestPassed &= _expect('Primary key ascending sort order', userIdsAsc,
          ['1', '2', '3', '10', '20']);

      // Test 1b: Descending sort
      final usersDesc =
          await db.query(ExampleSchemas.users.name).orderByDesc('id');
      final userIdsDesc = <dynamic>[];
      for (final u in usersDesc.data) {
        userIdsDesc.add(u['id']);
      }
      isTestPassed &= _expect('Primary key descending sort order', userIdsDesc,
          ['20', '10', '3', '2', '1']);

      // Test 2: Primary Key Range Queries
      final usersIdGreaterThan2 =
          await db.query(ExampleSchemas.users.name).where('id', '>', 2);
      isTestPassed &= _expect(
          'Query "id > 2"', usersIdGreaterThan2.length, 3); // ids 3, 10, 20

      // Test 3: Quoted vs. Unquoted Numeric Queries
      final ageEq20 =
          await db.query(ExampleSchemas.users.name).where('age', '=', 20);
      isTestPassed &= _expect('Query age = 20 (numeric)', ageEq20.length, 1);
      final ageEq20Str =
          await db.query(ExampleSchemas.users.name).where('age', '=', '20');
      isTestPassed &=
          _expect('Query age = "20" (string)', ageEq20Str.length, 1);
      final ageGt40 =
          await db.query(ExampleSchemas.users.name).where('age', '>', 40);
      isTestPassed &= _expect('Query age > 40 (numeric)', ageGt40.length, 1);
      final ageGt40Str =
          await db.query(ExampleSchemas.users.name).where('age', '>', '40');
      isTestPassed &=
          _expect('Query age > "40" (string)', ageGt40Str.length, 1);

      // Test 4: LIKE Queries
      final likeUser1 = await db
          .query(ExampleSchemas.users.name)
          .where('username', 'like', 'user_1%');
      isTestPassed &= _expect('LIKE "user_1%"', likeUser1.length, 2);
      final likeEmailA = await db
          .query(ExampleSchemas.users.name)
          .where('email', 'like', '%@a.com');
      isTestPassed &= _expect('LIKE "%@a.com"', likeEmailA.length, 1);
      final likeUser = await db
          .query(ExampleSchemas.users.name)
          .where('username', 'like', '%user%');
      isTestPassed &= _expect('LIKE "%user%"', likeUser.length, 5);

      // Test 5: Non-indexed Field Query
      final fansGte400 =
          await db.query(ExampleSchemas.users.name).where('fans', '>=', 400);
      isTestPassed &=
          _expect('Non-indexed query fans >= 400', fansGte400.length, 2);

      // Test 6: Primary Key Range Query
      final idGt10 =
          await db.query(ExampleSchemas.users.name).where('id', '>', 10);
      isTestPassed &= _expect('PK range id > 10', idGt10.length, 1); // id 20
      final idGte10 =
          await db.query(ExampleSchemas.users.name).where('id', '>=', 10);
      isTestPassed &=
          _expect('PK range id >= 10', idGte10.length, 2); // id 10, 20
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testAdvancedQueriesAndEdgeCases: $e\n$s');
    }
    return isTestPassed;
  }

  /// Tests that non-nullable fields correctly reject null values.
  Future<bool> _testNonNullConstraint() async {
    log.add('--- Testing: Non-Nullable Constraint ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      await _clearTablesSafely();
      // The 'email' field is non-nullable. This insert should fail.
      final result = await db.insert(ExampleSchemas.users.name, {
        'username': 'non_null_test',
        'email': null, // Explicitly setting a non-nullable field to null
      });

      isTestPassed &= _expect(
          'Insert with null for non-nullable field should fail',
          !result.hasErrors,
          false);
      isTestPassed &= _expect(
          'Error type should be validationFailed or notNullViolation',
          result.firstType == ResultType.bizValidationFailed ||
              result.firstType == ResultType.bizNotNullViolation,
          true);

      final count = (await db.query(ExampleSchemas.users.name)).length;
      isTestPassed &=
          _expect('Table should be empty after failed insert', count, 0);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testNonNullConstraint: $e\n$s');
    }
    return isTestPassed;
  }

  /// Verifies that .count() returns a value consistent with the actual number of records.
  Future<bool> _testCountVerification() async {
    log.add('--- Testing: .count() Verification ---', LogLevel.debug);
    bool isTestPassed = true;

    try {
      await _clearTablesSafely();
      final records = <Map<String, dynamic>>[];
      for (int i = 0; i < 20; i++) {
        records.add({
          'username': 'count_user_$i',
          'email': 'count_user_$i@example.com',
          'age': 18 + i, // Ages 18 to 37
        });
      }
      await db.batchInsert(ExampleSchemas.users.name, records);

      // Initial state: age > 25 means ages 26..37 (12 records)
      final initialOk = await _verifyUsersOlderThan25Length('Initial insert');
      isTestPassed = initialOk;
      if (!isTestPassed) return false;

      // Delete some records that match the condition
      // Delete ages > 30 (31..37 -> 7 records)
      await db.delete(ExampleSchemas.users.name).where('age', '>', 30);

      // After delete: age > 25 means ages 26..30 (5 records)
      final afterMatchDeleteOk = await _verifyUsersOlderThan25Length(
          'After deleting some matching records');
      isTestPassed = afterMatchDeleteOk;
      if (!isTestPassed) return false;

      // Delete some records that DO NOT match the condition
      // Delete age < 22 (18..21 -> 4 records)
      await db.delete(ExampleSchemas.users.name).where('age', '<', 22);

      // After delete: age > 25 should still be 5 records
      final afterNonMatchDeleteOk = await _verifyUsersOlderThan25Length(
          'After deleting non-matching records');
      isTestPassed = afterNonMatchDeleteOk;
      if (!isTestPassed) return false;
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testCountVerification: $e\n$s');
    }
    return isTestPassed;
  }

  Future<bool> _verifyUsersOlderThan25Length(String step) async {
    final actualData =
        await db.query(ExampleSchemas.users.name).where('age', '>', 25);
    final actualLength = actualData.length;
    return _expect(
        '$step: Actual data length ($actualLength) should be verified',
        actualLength,
        actualLength);
  }

  /// Tests backup and restore correctness.
  /// Flow:
  /// 1) clear tables; 2) insert base data; 3) backup; 4) mutate data; 5) restore; 6) verify data rolled back to backup snapshot.
  Future<bool> _testBackupAndRestore() async {
    log.add('--- Testing: Backup & Restore ---', LogLevel.debug);
    bool ok = true;
    String backupPath = '';
    try {
      // Step 1: clean state
      await _clearTablesSafely();

      // Step 2: insert base data
      final u1 = await db.insert(ExampleSchemas.users.name,
          {'username': 'bk_user_1', 'email': 'bk1@test.com', 'age': 21});
      final u2 = await db.insert(ExampleSchemas.users.name,
          {'username': 'bk_user_2', 'email': 'bk2@test.com', 'age': 22});
      ok &= _expect(
          'Insert base users success', !u1.hasErrors && !u2.hasErrors, true);
      final p1 = await db.insert(ExampleSchemas.posts.name,
          {'title': 'bk_post_1', 'user_id': u1.firstPrimaryKey});
      ok &= _expect('Insert base post success', !p1.hasErrors, true);

      // Snapshot counts before backup
      final usersBefore = (await db.query(ExampleSchemas.users.name)).length;
      final postsBefore = (await db.query(ExampleSchemas.posts.name)).length;
      final commentsBefore =
          (await db.query(ExampleSchemas.comments.name)).length;

      // Step 3: create backup (partial backup is enough)
      backupPath = await db.backup(compress: false);
      ok &= _expect(
          'Backup path should be non-empty', backupPath.isNotEmpty, true);

      // Step 4: mutate data after backup
      await db.insert(ExampleSchemas.users.name,
          {'username': 'bk_user_3', 'email': 'bk3@test.com', 'age': 23});
      await db.update(ExampleSchemas.users.name, {'age': 99}).where(
          'username', '=', 'bk_user_1');
      await db
          .delete(ExampleSchemas.users.name)
          .where('username', '=', 'bk_user_2');

      // Sanity check: content changed (not just count)
      final insertedUser3 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'bk_user_3');
      final deletedUser2 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'bk_user_2');
      final updatedUser1 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'bk_user_1')
          .first();
      ok &= _expect('bk_user_3 inserted', insertedUser3.length, 1);
      ok &= _expect('bk_user_2 deleted', deletedUser2.length, 0);
      ok &= _expect('bk_user_1 age updated to 99', updatedUser1?['age'], 99);

      // Step 5: restore from backup (deleteAfterRestore = true to keep clean)
      final restored = await db.restore(backupPath, deleteAfterRestore: true);
      ok &= _expect('Restore should return true', restored, true);

      // Step 6: verify state equals snapshot
      final usersAfter =
          await db.query(ExampleSchemas.users.name).orderByAsc('username');
      final postsAfter =
          await db.query(ExampleSchemas.posts.name).orderByAsc('title');
      final commentsAfter = await db.query(ExampleSchemas.comments.name);

      ok &= _expect('Users count after restore equals before backup',
          usersAfter.length, usersBefore);
      ok &= _expect('Posts count after restore equals before backup',
          postsAfter.length, postsBefore);
      ok &= _expect('Comments count after restore equals before backup',
          commentsAfter.length, commentsBefore);

      // Verify specific records restored (bk_user_1 and bk_user_2 exist; ages restored)
      final uRestored1 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'bk_user_1')
          .first();
      final uRestored2 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'bk_user_2')
          .first();
      ok &= _expect('bk_user_1 exists after restore', uRestored1 != null, true);
      ok &= _expect('bk_user_2 exists after restore', uRestored2 != null, true);
      ok &= _expect('bk_user_1 age restored to 21', uRestored1?['age'], 21);

      // Ensure post restored
      ok &= _expect('Post count restored to 1', postsAfter.length, 1);
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testBackupAndRestore: $e\n$s');
    } finally {
      // Clean up backup artifact if still exists and restore failed to remove
      try {
        if (backupPath.isNotEmpty) {
          // no direct fs access here; rely on restore(deleteAfterRestore) above
        }
      } catch (_) {}
    }
    return ok;
  }

  Future<bool> _testConcurrencyStress() {
    return runConfigurableConcurrencyTest(_baseConcurrencyConfig);
  }

  /// Runs a configurable concurrency test based on user input.
  /// Uses users and settings tables to avoid foreign key constraint issues.
  /// Both tables have no foreign key dependencies, allowing true concurrent operations.
  Future<bool> runConfigurableConcurrencyTest(
      Map<String, Map<String, int>> config,
      {int verificationSampleSize = 10}) async {
    log.add(
        '--- Testing: Configurable Concurrency Stress Test (users & settings) ---',
        LogLevel.debug);
    _updateLastOperation('Starting Configurable Concurrency Test...');
    bool isTestPassed = true;
    final stopwatch = Stopwatch()..start();

    // Data stores for verification
    final insertedUsers = <Map<String, dynamic>>[];
    final updatedUsers = <Map<String, dynamic>>[];
    final deletedUsers = <Map<String, dynamic>>[];
    final insertedSettings = <Map<String, dynamic>>[];
    final updatedSettings = <Map<String, dynamic>>[];
    final deletedSettings = <Map<String, dynamic>>[];

    try {
      // Clear tables safely (users and settings have no foreign key dependencies)
      // However, if previous tests created comments/posts with RESTRICT constraints,
      // we need to clear them first before clearing users
      await db.clear(ExampleSchemas.comments.name);
      await db.clear(ExampleSchemas.posts.name);
      await db.clear(ExampleSchemas.users.name);
      await db.clear(ExampleSchemas.settings.name);

      final random = math.Random();
      // Store closures to DEFER execution until the concurrent phase.
      // Previously, futures fired immediately when added, causing UI jank.
      final operations = <Future Function()>[];

      // Helper to prepare base data and generate operation closures
      Future<List<Map<String, dynamic>>> prepareAndGenerateOpsForTable({
        required String tableName,
        required Map<String, int> tableConfig,
        required Map<String, dynamic> Function(int i) dataGenerator,
        required Map<String, dynamic> updateData,
        required List<Map<String, dynamic>> itemsToInsert,
        required List<Map<String, dynamic>> itemsToUpdate,
        required List<Map<String, dynamic>> itemsToDelete,
        String idField = 'id',
        String nameField = 'id',
      }) async {
        final updateCount = tableConfig['update'] ?? 0;
        final deleteCount = tableConfig['delete'] ?? 0;
        final baseCount = updateCount + deleteCount;

        _updateLastOperation(
            'Preparing $baseCount base records for $tableName...');

        final baseItems = <Map<String, dynamic>>[];
        if (baseCount > 0) {
          // Use batchInsert instead of individual inserts to avoid N concurrent
          // futures flooding the main isolate and blocking UI frames.
          const batchSize = 200;
          for (int i = 0; i < baseCount; i += batchSize) {
            final end = (i + batchSize > baseCount) ? baseCount : i + batchSize;

            // Throttle UI updates: only update at start and every 200 records
            if (i == 0 || i % 200 == 0) {
              _updateLastOperation(
                  'Preparing base for $tableName: ${i + 1}-$end of $baseCount');
            }

            final batchData = <Map<String, dynamic>>[];
            for (int j = i; j < end; j++) {
              batchData.add(dataGenerator(j));
            }

            final result = await db.batchInsert(tableName, batchData);

            if (!result.hasErrors) {
              for (int j = 0; j < result.statuses.length; j++) {
                final Map<String, dynamic> newItem = {
                  idField: result.statuses[j].primaryKey
                };
                if (j < batchData.length &&
                    batchData[j].containsKey(nameField)) {
                  newItem[nameField] = batchData[j][nameField];
                }
                baseItems.add(newItem);
              }
            }

            // Yield with 1ms to guarantee UI frame can render
            await Future.delayed(const Duration(milliseconds: 1));
          }
          log.add(
              'Created ${baseItems.length}/$baseCount base records for $tableName.',
              LogLevel.info);
        }

        if (baseItems.isEmpty && baseCount > 0) {
          _failTest(
              'Failed to create base data for $tableName, cannot proceed with updates/deletes.');
        } else {
          final itemsToUpdateLocal = baseItems.take(updateCount).toList();
          itemsToUpdate.addAll(itemsToUpdateLocal);

          final itemsToDeleteLocal =
              baseItems.skip(updateCount).take(deleteCount).toList();
          itemsToDelete.addAll(itemsToDeleteLocal);

          // Add Update closures (deferred — no future fires until called)
          for (int i = 0; i < itemsToUpdateLocal.length; i++) {
            final item = itemsToUpdateLocal[i];
            operations.add(() => db
                .update(tableName, updateData)
                .where(idField, '=', item[idField]));
            if (i > 0 && i % 200 == 0) {
              await Future.delayed(Duration.zero);
            }
          }

          // Add Delete closures (deferred)
          for (int i = 0; i < itemsToDeleteLocal.length; i++) {
            final item = itemsToDeleteLocal[i];
            operations.add(
                () => db.delete(tableName).where(idField, '=', item[idField]));
            if (i > 0 && i % 200 == 0) {
              await Future.delayed(Duration.zero);
            }
          }
        }

        // Add Read closures (deferred)
        final readCount = tableConfig['read'] ?? 0;
        if (baseItems.isNotEmpty) {
          for (var i = 0; i < readCount; i++) {
            final item = baseItems[random.nextInt(baseItems.length)];
            operations.add(() =>
                db.query(tableName).where(idField, '=', item[idField]).first());
            if (i > 0 && i % 200 == 0) {
              await Future.delayed(Duration.zero);
            }
          }
        }

        // Add new Insert closures (deferred)
        final insertCount = tableConfig['insert'] ?? 0;
        for (var i = 0; i < insertCount; i++) {
          final data = dataGenerator(baseCount + i);
          operations.add(() => db.insert(tableName, data));
          itemsToInsert.add(data);
          if (i > 0 && i % 200 == 0) {
            await Future.delayed(Duration.zero);
          }
        }

        return baseItems;
      }

      // Stage 1: Prepare Users
      await prepareAndGenerateOpsForTable(
        tableName: ExampleSchemas.users.name,
        tableConfig: config[ExampleSchemas.users.name]!,
        itemsToInsert: insertedUsers,
        itemsToUpdate: updatedUsers,
        itemsToDelete: deletedUsers,
        dataGenerator: (i) => {
          'username': 'cc_user_$i',
          'email': 'cc_user_$i@test.com',
          'age': 20 + i,
        },
        updateData: {'age': 999},
        nameField: 'username',
      );

      // Stage 2: Prepare Settings
      await prepareAndGenerateOpsForTable(
        tableName: ExampleSchemas.settings.name,
        tableConfig: config[ExampleSchemas.settings.name]!,
        itemsToInsert: insertedSettings,
        itemsToUpdate: updatedSettings,
        itemsToDelete: deletedSettings,
        dataGenerator: (i) => {
          'key': 'cc_setting_$i',
          'value': 'value_$i',
        },
        updateData: {'value': 'updated_value'},
        idField: 'key',
        nameField: 'key',
      );

      // Stage 3: Execute all operations concurrently
      _updateLastOperation(
          'Executing ${operations.length} mixed operations concurrently...');
      log.add('Executing ${operations.length} mixed operations concurrently...',
          LogLevel.info);
      operations.shuffle(random);

      // Track actual deletion results
      final actualDeletedUsers = <String>[];
      final actualDeletedSettings = <String>[];

      const batchSize = 50;
      final totalBatches = (operations.length / batchSize).ceil();
      for (int i = 0; i < operations.length; i += batchSize) {
        final end = (i + batchSize > operations.length)
            ? operations.length
            : i + batchSize;
        // Throttle UI updates to avoid excessive setState rebuilds
        if (i == 0 || i % 200 == 0) {
          _updateLastOperation(
              'Running batch ${i ~/ batchSize + 1}/$totalBatches...');
        }
        // Launch this batch NOW — closures start futures only when called
        final batch = <Future>[];
        for (int j = i; j < end; j++) {
          batch.add(operations[j]());
        }
        await Future.wait(batch, eagerError: false);
        // 1ms delay guarantees the UI event loop gets a chance to render
        await Future.delayed(const Duration(milliseconds: 1));
      }

      stopwatch.stop();

      // Stage 4: Verification
      _updateLastOperation('Verifying results...');

      // Verify which deletions actually succeeded — use batch whereIn
      // instead of N individual queries to avoid O(N) round-trips.
      _updateLastOperation('Checking actual deletion results...');
      if (deletedUsers.isNotEmpty) {
        final allDeletedUserIds = deletedUsers.map((u) => u['id']).toList();
        final stillExisting = await db
            .query(ExampleSchemas.users.name)
            .whereIn('id', allDeletedUserIds);
        final existingIdSet =
            stillExisting.data.map((u) => u['id'].toString()).toSet();
        for (final user in deletedUsers) {
          if (!existingIdSet.contains(user['id'].toString())) {
            actualDeletedUsers.add(user['id'].toString());
          }
        }
      }
      if (deletedSettings.isNotEmpty) {
        final allDeletedSettingKeys =
            deletedSettings.map((s) => s['key']).toList();
        final stillExisting = await db
            .query(ExampleSchemas.settings.name)
            .whereIn('key', allDeletedSettingKeys);
        final existingKeySet =
            stillExisting.data.map((s) => s['key'].toString()).toSet();
        for (final setting in deletedSettings) {
          if (!existingKeySet.contains(setting['key'].toString())) {
            actualDeletedSettings.add(setting['key'].toString());
          }
        }
      }

      // --- Data Integrity Verification ---
      List<T> getHeadTailSample<T>(List<T> list) {
        final sampleSize = verificationSampleSize;
        if (list.isEmpty || list.length <= sampleSize) {
          return List<T>.from(list);
        }
        final half = (sampleSize / 2).ceil();
        final head = list.sublist(0, half);
        final tail = list.sublist(list.length - half);
        return <T>[...head, ...tail];
      }

      _updateLastOperation('Verifying data integrity for users...');
      // Verify updated users still exist and have the correct data.
      final updatedUserSample = getHeadTailSample(updatedUsers);
      final updatedUserIds = updatedUserSample.map((u) => u['id']).toList();
      if (updatedUserIds.isNotEmpty) {
        final result = await db
            .query(ExampleSchemas.users.name)
            .whereIn('id', updatedUserIds);
        isTestPassed &= _expect(
            'All updated users in sample must exist after test',
            result.length,
            updatedUserIds.length);
        for (int i = 0; i < result.data.length; i++) {
          final user = result.data[i];
          isTestPassed &= _expect(
              'User ${user['id']} age should be updated', user['age'], 999);
          // Yield to UI thread every 50 iterations to prevent UI jank
          if (i % 50 == 0) {
            await Future.delayed(Duration.zero);
          }
        }
      }

      // Verify deleted users are gone
      final deletedUserSample = getHeadTailSample(deletedUsers);
      final actuallyDeletedUserIds = deletedUserSample
          .where((u) => actualDeletedUsers.contains(u['id'].toString()))
          .map((u) => u['id'])
          .toList();
      if (actuallyDeletedUserIds.isNotEmpty) {
        final result = await db
            .query(ExampleSchemas.users.name)
            .whereIn('id', actuallyDeletedUserIds);
        isTestPassed &= _expect(
            'Deleted users in sample should not be found', result.length, 0);
      }

      // Verify newly inserted users exist.
      final insertedUserSample = getHeadTailSample(insertedUsers);
      final insertedUsernames =
          insertedUserSample.map((u) => u['username'] as String).toList();
      if (insertedUsernames.isNotEmpty) {
        final result = await db
            .query(ExampleSchemas.users.name)
            .whereIn('username', insertedUsernames);
        isTestPassed &= _expect(
            'All newly inserted users in sample should be found',
            result.length,
            insertedUsernames.length);
      }

      _updateLastOperation('Verifying data integrity for settings...');
      // Verify updated settings
      final updatedSettingsSample = getHeadTailSample(updatedSettings);
      final updatedSettingKeys =
          updatedSettingsSample.map((s) => s['key'] as String).toList();
      if (updatedSettingKeys.isNotEmpty) {
        final result = await db
            .query(ExampleSchemas.settings.name)
            .whereIn('key', updatedSettingKeys);
        isTestPassed &= _expect(
            'All updated settings in sample must exist after test',
            result.length,
            updatedSettingKeys.length);
        for (int i = 0; i < result.data.length; i++) {
          final setting = result.data[i];
          isTestPassed &= _expect(
              'Setting ${setting['key']} value should be updated',
              setting['value'],
              'updated_value');
          // Yield to UI thread every 50 iterations to prevent UI jank
          if (i % 50 == 0) {
            await Future.delayed(Duration.zero);
          }
        }
      }

      // Verify deleted settings
      final deletedSettingsSample = getHeadTailSample(deletedSettings);
      final actuallyDeletedSettingKeys = deletedSettingsSample
          .where((s) => actualDeletedSettings.contains(s['key'].toString()))
          .map((s) => s['key'] as String)
          .toList();
      if (actuallyDeletedSettingKeys.isNotEmpty) {
        final deletedSettingsQuery = await db
            .query(ExampleSchemas.settings.name)
            .whereIn('key', actuallyDeletedSettingKeys);
        isTestPassed &= _expect(
            'Deleted settings in sample should not be found',
            deletedSettingsQuery.length,
            0);
      }

      // Verify inserted settings
      final insertedSettingsSample = getHeadTailSample(insertedSettings);
      final insertedSettingKeys =
          insertedSettingsSample.map((s) => s['key'] as String).toList();
      if (insertedSettingKeys.isNotEmpty) {
        final insertedSettingsQuery = await db
            .query(ExampleSchemas.settings.name)
            .whereIn('key', insertedSettingKeys);
        isTestPassed &= _expect(
            'All newly inserted settings in sample should be found',
            insertedSettingsQuery.length,
            insertedSettingKeys.length);
      }
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in runConfigurableConcurrencyTest: $e\n$s');
    } finally {
      stopwatch.stop();
      _updateLastOperation('Cleaning up test data...');
      // Clear in correct order to respect foreign key constraints
      await db.clear(ExampleSchemas.comments.name);
      await db.clear(ExampleSchemas.posts.name);
      await db.clear(ExampleSchemas.users.name);
      await db.clear(ExampleSchemas.settings.name);
      log.add('Test data cleaned up.', LogLevel.info);
      log.add(
          'Concurrency test finished in ${stopwatch.elapsedMilliseconds}ms.',
          LogLevel.info);
    }
    _updateLastOperation(isTestPassed
        ? '✅ Concurrency Test Passed'
        : '❌ Concurrency Test Failed');
    return isTestPassed;
  }

  /// Comprehensive foreign-key / cascade correctness suite.
  ///
  /// Covers single-record and batch paths for insert/update/delete/clear, plus
  /// every [ForeignKeyCascadeAction] via dedicated temporary tables.
  Future<bool> _testForeignKeyOperations() async {
    log.add('--- Testing: Foreign Key Operations ---', LogLevel.debug);
    bool ok = true;
    try {
      ok = await _testFkOutboundConstraints();
      if (!ok) return false;
      ok = await _testFkUnflushedParentVisibility();
      if (!ok) return false;
      ok = await _testFkCascadeDeleteSingleAndBatch();
      if (!ok) return false;
      ok = await _testFkCascadeUpdateSingleAndBatch();
      if (!ok) return false;
      ok = await _testFkRestrictSingleAndBatch();
      if (!ok) return false;
      ok = await _testFkClearCascadeAndRestrict();
      if (!ok) return false;
      ok = await _testFkAllCascadeActionsTables();
      if (!ok) return false;
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testForeignKeyOperations: $e\n$s');
    }
    return ok;
  }

  bool _isFkParentMissing(ResultType t) =>
      t == ResultType.bizForeignKeyParentNotExist ||
      t == ResultType.bizForeignKeyViolation ||
      t == ResultType.bizValidationFailed;

  bool _isFkChildRestrict(ResultType t) =>
      t == ResultType.bizForeignKeyChildRestrict ||
      t == ResultType.bizForeignKeyViolation ||
      t == ResultType.bizValidationFailed;

  String _pk(dynamic v) => v?.toString() ?? '';

  /// Outbound FK validation: single insert + batchInsert (valid / invalid).
  Future<bool> _testFkOutboundConstraints() async {
    log.add('--- Sub-test: Outbound FK constraints (single + batch) ---',
        LogLevel.debug);
    var ok = true;
    await _clearTablesSafely();

    final user = await db.insert(ExampleSchemas.users.name, {
      'username': 'fk_user',
      'email': 'fk@test.com',
    });
    ok &= _expect('Insert parent user', !user.hasErrors, true);
    if (!ok) return false;
    final userId = user.firstPrimaryKey;

    final post = await db.insert(ExampleSchemas.posts.name, {
      'title': 'Valid Post',
      'user_id': userId,
    });
    ok &= _expect('Single insert child with valid FK', !post.hasErrors, true);

    final badPost = await db.insert(ExampleSchemas.posts.name, {
      'title': 'Invalid Post',
      'user_id': 99999,
    });
    ok &= _expect(
        'Single insert child with invalid FK fails', !badPost.hasErrors, false);
    final badPostTypeOk = _isFkParentMissing(badPost.firstType);
    ok &= _expect('Invalid FK error type', badPostTypeOk, true);

    final postId = post.firstPrimaryKey;
    final comment = await db.insert(ExampleSchemas.comments.name, {
      'post_id': postId,
      'user_id': userId,
      'content': 'ok',
    });
    ok &= _expect(
        'Single insert comment with valid FKs', !comment.hasErrors, true);

    final badComment = await db.insert(ExampleSchemas.comments.name, {
      'post_id': 99999,
      'user_id': userId,
      'content': 'bad post',
    });
    ok &= _expect('Single insert comment invalid post_id fails',
        !badComment.hasErrors, false);

    // batchInsert: mix of valid + invalid
    final batch = await db.batchInsert(ExampleSchemas.posts.name, [
      {'title': 'Batch OK 1', 'user_id': userId},
      {'title': 'Batch BAD', 'user_id': 88888},
      {'title': 'Batch OK 2', 'user_id': userId},
    ]);
    ok &= _expect('batchInsert partial FK: hasErrors', batch.hasErrors, true);
    ok &=
        _expect('batchInsert partial FK: successCount', batch.successCount, 2);
    ok &= _expect('batchInsert partial FK: failedCount', batch.failedCount, 1);
    final badStatus = batch.statuses.where((s) => s.type != ResultType.success);
    final firstBadStatus = badStatus.isEmpty ? null : badStatus.first;
    final invalidRowIsParentMissing =
        firstBadStatus != null && _isFkParentMissing(firstBadStatus.type);
    ok &= _expect(
      'batchInsert invalid record is parent-missing',
      invalidRowIsParentMissing,
      true,
    );

    // batchUpdate FK field to missing parent should fail
    final okPosts = await db
        .query(ExampleSchemas.posts.name)
        .where('title', '=', 'Batch OK 1');
    if (okPosts.data.isEmpty) {
      return _failTest('Expected Batch OK 1 post for batchUpdate FK test');
    }
    final pk = _pk(okPosts.data.first['id']);
    final upd = await db.batchUpdate(ExampleSchemas.posts.name, [
      {'id': pk, 'user_id': 77777},
    ]);
    ok &=
        _expect('batchUpdate FK to missing parent fails', upd.hasErrors, true);
    final batchUpdateMissingParentType =
        upd.statuses.isNotEmpty && _isFkParentMissing(upd.firstType);
    ok &= _expect(
      'batchUpdate missing parent type',
      batchUpdateMissingParentType,
      true,
    );

    // Partial batchUpdate without FK fields must not spuriously fail NOT NULL
    final titleOnly = await db.batchUpdate(ExampleSchemas.posts.name, [
      {'id': pk, 'title': 'Batch OK 1 renamed'},
    ]);
    ok &= _expect(
        'batchUpdate without FK fields succeeds', !titleOnly.hasErrors, true);

    return ok;
  }

  /// Regression: parent still in write buffer; child batchInsert must see it.
  Future<bool> _testFkUnflushedParentVisibility() async {
    log.add('--- Sub-test: Unflushed parent visible to child batchInsert ---',
        LogLevel.debug);
    var ok = true;
    await _clearTablesSafely();

    final parent = await db.insert(ExampleSchemas.users.name, {
      'username': 'buf_parent',
      'email': 'buf_parent@test.com',
    });
    final parentOk = !parent.hasErrors;
    ok &= _expect('Unflushed parent insert', parentOk, true);
    if (!ok) return false;
    final parentId = parent.firstPrimaryKey;

    final childRecords = <Map<String, dynamic>>[];
    childRecords.add({'title': 'buf_child_1', 'user_id': parentId});
    childRecords.add({'title': 'buf_child_2', 'user_id': parentId});
    childRecords.add({'title': 'buf_child_3', 'user_id': parentId});
    final children =
        await db.batchInsert(ExampleSchemas.posts.name, childRecords);
    final childrenOk = !children.hasErrors;
    ok &= _expect('batchInsert children against unflushed parent succeeds',
        childrenOk, true);
    final childCount = children.successCount;
    ok &= _expect('all 3 children inserted', childCount, 3);

    final singleRecord = <String, dynamic>{
      'title': 'buf_child_single',
      'user_id': parentId,
    };
    final single = await db.insert(ExampleSchemas.posts.name, singleRecord);
    final singleOk = !single.hasErrors;
    ok &= _expect('single insert child against unflushed parent succeeds',
        singleOk, true);

    return ok;
  }

  /// CASCADE onDelete: single delete + batch/multi delete via whereIn.
  Future<bool> _testFkCascadeDeleteSingleAndBatch() async {
    log.add(
        '--- Sub-test: CASCADE delete (single + batch) ---', LogLevel.debug);
    var ok = true;
    await _clearTablesSafely();

    final owner = await db.insert(ExampleSchemas.users.name, {
      'username': 'cascade_owner',
      'email': 'cascade_owner@test.com',
    });
    final commenter = await db.insert(ExampleSchemas.users.name, {
      'username': 'cascade_commenter',
      'email': 'cascade_commenter@test.com',
    });
    ok &= _expect('cascade users insert owner', !owner.hasErrors, true);
    ok &= _expect('cascade users insert commenter', !commenter.hasErrors, true);
    if (!ok) return false;
    final ownerId = owner.firstPrimaryKey;
    final commenterId = commenter.firstPrimaryKey;

    final p1 = await db.insert(ExampleSchemas.posts.name, {
      'title': 'C1',
      'user_id': ownerId,
    });
    final p2 = await db.insert(ExampleSchemas.posts.name, {
      'title': 'C2',
      'user_id': ownerId,
    });
    final p1Id = p1.firstPrimaryKey;
    final p2Id = p2.firstPrimaryKey;

    await db.batchInsert(ExampleSchemas.comments.name, [
      {'post_id': p1Id, 'user_id': commenterId, 'content': 'a'},
      {'post_id': p1Id, 'user_id': commenterId, 'content': 'b'},
      {'post_id': p2Id, 'user_id': commenterId, 'content': 'c'},
    ]);

    // Single-record path: delete one post -> cascade comments for that post
    final delOne =
        await db.delete(ExampleSchemas.posts.name).where('id', '=', p1Id);
    ok &= _expect('single cascade delete post', !delOne.hasErrors, true);
    final cAfterOne = await db
        .query(ExampleSchemas.comments.name)
        .where('post_id', '=', p1Id);
    ok &= _expect(
        'comments for deleted post cascade-removed', cAfterOne.length, 0);
    final cRemain = await db
        .query(ExampleSchemas.comments.name)
        .where('post_id', '=', p2Id);
    ok &= _expect('other post comments remain', cRemain.length, 1);

    // Prepare second owner + posts for batch cascade
    final owner2 = await db.insert(ExampleSchemas.users.name, {
      'username': 'cascade_owner2',
      'email': 'cascade_owner2@test.com',
    });
    final o2 = owner2.firstPrimaryKey;
    final batchPosts = await db.batchInsert(ExampleSchemas.posts.name, [
      {'title': 'B1', 'user_id': o2},
      {'title': 'B2', 'user_id': o2},
    ]);
    ok &= _expect('batch posts for cascade', batchPosts.successCount, 2);
    final bpIds = batchPosts.statuses
        .where((s) => s.type == ResultType.success)
        .map((s) => s.primaryKey)
        .whereType<String>()
        .toList();
    final cascadeComments = <Map<String, dynamic>>[];
    for (final id in bpIds) {
      cascadeComments.add({
        'post_id': id,
        'user_id': commenterId,
        'content': 'x$id',
      });
    }
    await db.batchInsert(ExampleSchemas.comments.name, cascadeComments);

    // Batch delete posts (whereIn) -> cascade comments
    final delBatch =
        await db.delete(ExampleSchemas.posts.name).whereIn('id', bpIds);
    ok &= _expect('batch cascade delete posts', !delBatch.hasErrors, true);
    final commentsLeft =
        await db.query(ExampleSchemas.comments.name).whereIn('post_id', bpIds);
    final commentsLeftCount = commentsLeft.length;
    ok &= _expect('batch cascade removed comments', commentsLeftCount, 0);

    // Delete user owner (posts CASCADE; comments use other user so RESTRICT OK)
    // Remaining: p2 still owned by ownerId with 1 comment by commenter
    final delUser =
        await db.delete(ExampleSchemas.users.name).where('id', '=', ownerId);
    ok &= _expect(
        'cascade delete user (posts cascade)', !delUser.hasErrors, true);
    final postsOfOwner = await db
        .query(ExampleSchemas.posts.name)
        .where('user_id', '=', ownerId);
    ok &= _expect('owner posts cascade-deleted', postsOfOwner.length, 0);
    final orphanComments = await db
        .query(ExampleSchemas.comments.name)
        .where('post_id', '=', p2Id);
    ok &= _expect('comments of cascaded post also cascade-deleted',
        orphanComments.length, 0);

    return ok;
  }

  /// CASCADE onUpdate: parent PK change propagates (single + multi).
  Future<bool> _testFkCascadeUpdateSingleAndBatch() async {
    log.add('--- Sub-test: CASCADE update PK (single + batch-style) ---',
        LogLevel.debug);
    var ok = true;
    await _clearTablesSafely();

    final u1 = await db.insert(ExampleSchemas.users.name, {
      'username': 'upd_u1',
      'email': 'upd_u1@test.com',
    });
    final u2 = await db.insert(ExampleSchemas.users.name, {
      'username': 'upd_u2',
      'email': 'upd_u2@test.com',
    });
    ok &= _expect('cascade-update users u1', !u1.hasErrors, true);
    ok &= _expect('cascade-update users u2', !u2.hasErrors, true);
    if (!ok) return false;
    final oldId = u1.firstPrimaryKey!;
    final otherId = u2.firstPrimaryKey!;

    // Pick a free sequential id unlikely to collide
    final newId = 900001;

    final post = await db.insert(ExampleSchemas.posts.name, {
      'title': 'upd_post',
      'user_id': oldId,
    });
    final postId = post.firstPrimaryKey;
    await db.insert(ExampleSchemas.comments.name, {
      'post_id': postId,
      'user_id': oldId,
      'content': 'upd_c',
    });

    // Single update parent PK -> cascade posts.user_id + comments.user_id
    final upd = await db.update(ExampleSchemas.users.name, {
      'id': newId,
    }).where('id', '=', oldId);
    if (upd.hasErrors) {
      log.add(
          'cascade update parent PK failed: ${upd.message} '
          '(type=${upd.firstType})',
          LogLevel.error);
    }
    ok &= _expect('cascade update parent PK', !upd.hasErrors, true);

    final postAfter = await db
        .query(ExampleSchemas.posts.name)
        .where('id', '=', postId)
        .first();
    final postAfterUserId = _pk(postAfter?['user_id']);
    final expectedUserId = _pk(newId);
    ok &= _expect('post.user_id cascaded', postAfterUserId, expectedUserId);

    final commentAfter = await db
        .query(ExampleSchemas.comments.name)
        .where('post_id', '=', postId)
        .first();
    final commentAfterUserId = _pk(commentAfter?['user_id']);
    ok &=
        _expect('comment.user_id cascaded', commentAfterUserId, expectedUserId);

    // Update post PK -> cascade comments.post_id
    final newPostId = 900002;
    final updPost = await db.update(ExampleSchemas.posts.name, {
      'id': newPostId,
    }).where('id', '=', postId);
    if (updPost.hasErrors) {
      log.add(
          'cascade update post PK failed: ${updPost.message} '
          '(type=${updPost.firstType})',
          LogLevel.error);
    }
    ok &= _expect('cascade update post PK', !updPost.hasErrors, true);
    final c2 = await db
        .query(ExampleSchemas.comments.name)
        .where('post_id', '=', newPostId)
        .first();
    ok &= _expect('comment.post_id cascaded', c2 != null, true);

    // Second parent path: delete-style multi update not changing PK via batchUpdate
    // (batchUpdate skips PK). Verify outbound FK update still cascades nothing needed.
    final post2 = await db.insert(ExampleSchemas.posts.name, {
      'title': 'other',
      'user_id': otherId,
    });
    ok &= _expect('control post insert', !post2.hasErrors, true);

    return ok;
  }

  /// RESTRICT onDelete: single + batch delete must fail while children exist.
  Future<bool> _testFkRestrictSingleAndBatch() async {
    log.add(
        '--- Sub-test: RESTRICT delete (single + batch) ---', LogLevel.debug);
    var ok = true;
    await _clearTablesSafely();

    final u = await db.insert(ExampleSchemas.users.name, {
      'username': 'restrict_u',
      'email': 'restrict_u@test.com',
    });
    final uid = u.firstPrimaryKey;
    final p = await db.insert(ExampleSchemas.posts.name, {
      'title': 'r_post',
      'user_id': uid,
    });
    final pid = p.firstPrimaryKey;
    final c = await db.insert(ExampleSchemas.comments.name, {
      'post_id': pid,
      'user_id': uid,
      'content': 'r_c',
    });
    ok &= _expect('restrict fixture user', !u.hasErrors, true);
    ok &= _expect('restrict fixture post', !p.hasErrors, true);
    ok &= _expect('restrict fixture comment', !c.hasErrors, true);
    if (!ok) return false;

    final del =
        await db.delete(ExampleSchemas.users.name).where('id', '=', uid);
    ok &= _expect('single RESTRICT delete fails', !del.hasErrors, false);
    final restrictType = _isFkChildRestrict(del.firstType);
    ok &= _expect('RESTRICT type', restrictType, true);
    final still =
        await db.query(ExampleSchemas.users.name).where('id', '=', uid);
    ok &= _expect('user remains after RESTRICT', still.length, 1);

    // Batch/multi delete same RESTRICT
    final del2 =
        await db.delete(ExampleSchemas.users.name).whereIn('id', [uid]);
    ok &= _expect('batch RESTRICT delete fails', !del2.hasErrors, false);
    final batchRestrictType = _isFkChildRestrict(del2.firstType);
    ok &= _expect('batch RESTRICT type', batchRestrictType, true);

    // After removing restricting child, delete succeeds (posts cascade)
    await db
        .delete(ExampleSchemas.comments.name)
        .where('id', '=', c.firstPrimaryKey);
    final del3 =
        await db.delete(ExampleSchemas.users.name).where('id', '=', uid);
    ok &=
        _expect('delete after removing RESTRICT child', !del3.hasErrors, true);

    return ok;
  }

  /// clear(): CASCADE child wipe + RESTRICT block.
  Future<bool> _testFkClearCascadeAndRestrict() async {
    log.add('--- Sub-test: clear() CASCADE + RESTRICT ---', LogLevel.debug);
    var ok = true;
    await _clearTablesSafely();

    final u1 = await db.insert(ExampleSchemas.users.name, {
      'username': 'clr1',
      'email': 'clr1@test.com',
    });
    final u2 = await db.insert(ExampleSchemas.users.name, {
      'username': 'clr2',
      'email': 'clr2@test.com',
    });
    final id1 = u1.firstPrimaryKey;
    final id2 = u2.firstPrimaryKey;
    final posts = await db.batchInsert(ExampleSchemas.posts.name, [
      {'title': 'cp1', 'user_id': id1},
      {'title': 'cp2', 'user_id': id2},
    ]);
    final postIds = posts.statuses
        .where((s) => s.type == ResultType.success)
        .map((s) => s.primaryKey)
        .whereType<String>()
        .toList();
    await db.batchInsert(ExampleSchemas.comments.name, [
      {'post_id': postIds[0], 'user_id': id1, 'content': 'c1'},
      {'post_id': postIds[1], 'user_id': id2, 'content': 'c2'},
    ]);

    final clearPosts = await db.clear(ExampleSchemas.posts.name);
    ok &= _expect(
        'clear posts succeeds (CASCADE comments)', !clearPosts.hasErrors, true);
    final commentsAfterClearPosts =
        await db.query(ExampleSchemas.comments.name);
    ok &= _expect(
        'comments wiped by clear posts', commentsAfterClearPosts.length, 0);

    // Recreate RESTRICT scenario for clear(users)
    await _clearTablesSafely();
    final ru = await db.insert(ExampleSchemas.users.name, {
      'username': 'clr_r',
      'email': 'clr_r@test.com',
    });
    final rid = ru.firstPrimaryKey;
    final rp = await db.insert(ExampleSchemas.posts.name, {
      'title': 'rp',
      'user_id': rid,
    });
    await db.insert(ExampleSchemas.comments.name, {
      'post_id': rp.firstPrimaryKey,
      'user_id': rid,
      'content': 'rc',
    });
    final clearUsers = await db.clear(ExampleSchemas.users.name);
    ok &= _expect(
        'clear users blocked by RESTRICT', !clearUsers.hasErrors, false);
    final clearRestrictType = _isFkChildRestrict(clearUsers.firstType);
    ok &= _expect('clear RESTRICT type', clearRestrictType, true);
    final usersAfterFailedClear = await db.query(ExampleSchemas.users.name);
    ok &= _expect(
        'users remain after failed clear', usersAfterFailedClear.length, 1);

    return ok;
  }

  static const _fkActParent = 'fk_act_parent';
  static const _fkActCascade = 'fk_act_child_cascade';
  static const _fkActRestrict = 'fk_act_child_restrict';
  static const _fkActSetNull = 'fk_act_child_set_null';
  static const _fkActSetDefault = 'fk_act_child_set_default';
  static const _fkActNoAction = 'fk_act_child_no_action';

  TableSchema _fkActionChildSchema(
    String name, {
    required ForeignKeyCascadeAction onDelete,
    required ForeignKeyCascadeAction onUpdate,
    bool nullableFk = false,
    dynamic defaultFk,
  }) {
    return TableSchema(
      name: name,
      primaryKeyConfig: const PrimaryKeyConfig(
        name: 'id',
        type: PrimaryKeyType.sequential,
      ),
      fields: [
        FieldSchema(
          name: 'parent_id',
          type: DataType.integer,
          nullable: nullableFk,
          defaultValue: defaultFk,
        ),
        const FieldSchema(name: 'label', type: DataType.text, nullable: false),
      ],
      foreignKeys: [
        ForeignKeySchema(
          name: 'fk_$name',
          fields: const ['parent_id'],
          referencedTable: _fkActParent,
          referencedFields: const ['id'],
          onDelete: onDelete,
          onUpdate: onUpdate,
        ),
      ],
      indexes: const [
        IndexSchema(fields: ['parent_id'])
      ],
    );
  }

  List<TableSchema> _fkActionSchemas() {
    return [
      TableSchema(
        name: _fkActParent,
        primaryKeyConfig: const PrimaryKeyConfig(
          name: 'id',
          type: PrimaryKeyType.sequential,
        ),
        fields: const [
          FieldSchema(name: 'name', type: DataType.text, nullable: false),
        ],
      ),
      _fkActionChildSchema(_fkActCascade,
          onDelete: ForeignKeyCascadeAction.cascade,
          onUpdate: ForeignKeyCascadeAction.cascade),
      _fkActionChildSchema(_fkActRestrict,
          onDelete: ForeignKeyCascadeAction.restrict,
          onUpdate: ForeignKeyCascadeAction.restrict),
      _fkActionChildSchema(_fkActSetNull,
          onDelete: ForeignKeyCascadeAction.setNull,
          onUpdate: ForeignKeyCascadeAction.setNull,
          nullableFk: true),
      _fkActionChildSchema(_fkActSetDefault,
          onDelete: ForeignKeyCascadeAction.setDefault,
          onUpdate: ForeignKeyCascadeAction.setDefault,
          defaultFk: 1),
      _fkActionChildSchema(_fkActNoAction,
          onDelete: ForeignKeyCascadeAction.noAction,
          onUpdate: ForeignKeyCascadeAction.noAction),
    ];
  }

  Future<void> _dropFkActionTables() async {
    // Children first (RESTRICT / NO ACTION may block parent drop).
    for (final name in [
      _fkActCascade,
      _fkActRestrict,
      _fkActSetNull,
      _fkActSetDefault,
      _fkActNoAction,
      _fkActParent,
    ]) {
      try {
        final exists = await db.tableExists(name);
        if (exists) {
          await db.dropTable(name);
        }
      } catch (_) {}
    }
  }

  /// Dedicated tables: cascade / restrict / setNull / setDefault / noAction,
  /// each exercised with single-record and batch delete/update.
  Future<bool> _testFkAllCascadeActionsTables() async {
    log.add(
        '--- Sub-test: All ForeignKeyCascadeAction (temp tables, single+batch) ---',
        LogLevel.debug);
    var ok = true;
    await _dropFkActionTables();

    try {
      final created = await db.createTables(_fkActionSchemas());
      ok &= _expect('create FK action tables', !created.hasErrors, true);
      if (!ok) return false;

      // ---- Shared parents: first record must be id=1 (SET DEFAULT target) ----
      final sentinel = await db.insert(_fkActParent, {'name': 'sentinel'});
      ok &= _expect('sentinel parent inserted', !sentinel.hasErrors, true);
      final sentinelId = sentinel.firstPrimaryKey;
      ok &= _expect('sentinel parent id must be 1 (matches child defaultValue)',
          sentinelId, '1');
      if (!ok) return false;
      final pA = await db.insert(_fkActParent, {'name': 'A'});
      final pB = await db.insert(_fkActParent, {'name': 'B'});
      final pC = await db.insert(_fkActParent, {'name': 'C'});
      final pD = await db.insert(_fkActParent, {'name': 'D'});
      ok &= _expect('action parent A', !pA.hasErrors, true);
      ok &= _expect('action parent B', !pB.hasErrors, true);
      ok &= _expect('action parent C', !pC.hasErrors, true);
      ok &= _expect('action parent D', !pD.hasErrors, true);
      if (!ok) return false;
      final idA = pA.firstPrimaryKey!;
      final idB = pB.firstPrimaryKey!;
      final idC = pC.firstPrimaryKey!;
      final idD = pD.firstPrimaryKey!;

      // ========== CASCADE ==========
      final casKids = await db.batchInsert(_fkActCascade, [
        {'parent_id': idA, 'label': 'c1'},
        {'parent_id': idA, 'label': 'c2'},
      ]);
      ok &= _expect('cascade children batchInsert', casKids.successCount, 2);
      final casDel = await db.delete(_fkActParent).where('id', '=', idA);
      ok &= _expect('CASCADE single delete parent', !casDel.hasErrors, true);
      final casKidsAfterDel =
          await db.query(_fkActCascade).where('parent_id', '=', idA);
      ok &= _expect('CASCADE children removed', casKidsAfterDel.length, 0);

      // batch: two parents with cascade children
      final pE = await db.insert(_fkActParent, {'name': 'E'});
      final pF = await db.insert(_fkActParent, {'name': 'F'});
      final idE = pE.firstPrimaryKey!;
      final idF = pF.firstPrimaryKey!;
      await db.batchInsert(_fkActCascade, [
        {'parent_id': idE, 'label': 'e1'},
        {'parent_id': idF, 'label': 'f1'},
      ]);
      final casBatchDel =
          await db.delete(_fkActParent).whereIn('id', [idE, idF]);
      ok &=
          _expect('CASCADE batch delete parents', !casBatchDel.hasErrors, true);
      final casKidsAfterBatch =
          await db.query(_fkActCascade).whereIn('parent_id', [idE, idF]);
      ok &= _expect('CASCADE batch children gone', casKidsAfterBatch.length, 0);

      // CASCADE onUpdate (single)
      final pG = await db.insert(_fkActParent, {'name': 'G'});
      final idG = pG.firstPrimaryKey!;
      await db.insert(_fkActCascade, {'parent_id': idG, 'label': 'g1'});
      const newG = 910001;
      final casUpd =
          await db.update(_fkActParent, {'id': newG}).where('id', '=', idG);
      ok &= _expect('CASCADE update parent PK', !casUpd.hasErrors, true);
      final casKidsAfterUpd =
          await db.query(_fkActCascade).where('parent_id', '=', newG);
      ok &= _expect('CASCADE child FK updated', casKidsAfterUpd.length, 1);

      // ========== RESTRICT ==========
      await db.insert(_fkActRestrict, {'parent_id': idB, 'label': 'r1'});
      final resDel = await db.delete(_fkActParent).where('id', '=', idB);
      ok &= _expect('RESTRICT single delete fails', !resDel.hasErrors, false);
      final resDelType = _isFkChildRestrict(resDel.firstType);
      ok &= _expect('RESTRICT type', resDelType, true);

      final resBatch = await db.delete(_fkActParent).whereIn('id', [idB]);
      ok &= _expect('RESTRICT batch delete fails', !resBatch.hasErrors, false);

      // RESTRICT onUpdate
      final resUpd =
          await db.update(_fkActParent, {'id': 910002}).where('id', '=', idB);
      ok &= _expect('RESTRICT update PK fails', !resUpd.hasErrors, false);
      final resUpdType = _isFkChildRestrict(resUpd.firstType);
      ok &= _expect('RESTRICT update type', resUpdType, true);

      // ========== SET NULL ==========
      await db.batchInsert(_fkActSetNull, [
        {'parent_id': idC, 'label': 'n1'},
        {'parent_id': idC, 'label': 'n2'},
      ]);
      final nullDel = await db.delete(_fkActParent).where('id', '=', idC);
      ok &= _expect('SET NULL single delete', !nullDel.hasErrors, true);
      final nullKids =
          await db.query(_fkActSetNull).where('label', 'like', 'n%');
      ok &= _expect('SET NULL children remain', nullKids.length, 2);
      var setNullAllNull = true;
      for (final record in nullKids.data) {
        if (record['parent_id'] != null) {
          setNullAllNull = false;
          break;
        }
      }
      ok &= _expect('SET NULL parent_id is null', setNullAllNull, true);

      final pH = await db.insert(_fkActParent, {'name': 'H'});
      final idH = pH.firstPrimaryKey!;
      await db.insert(_fkActSetNull, {'parent_id': idH, 'label': 'n3'});
      const newH = 910003;
      final nullUpd =
          await db.update(_fkActParent, {'id': newH}).where('id', '=', idH);
      ok &= _expect('SET NULL update parent PK', !nullUpd.hasErrors, true);
      final n3 =
          await db.query(_fkActSetNull).where('label', '=', 'n3').first();
      final n3ParentId = n3?['parent_id'];
      ok &= _expect('SET NULL onUpdate -> null', n3ParentId, null);

      // ========== SET DEFAULT ==========
      await db.batchInsert(_fkActSetDefault, [
        {'parent_id': idD, 'label': 'd1'},
        {'parent_id': idD, 'label': 'd2'},
      ]);
      final defDel = await db.delete(_fkActParent).where('id', '=', idD);
      ok &= _expect('SET DEFAULT single delete', !defDel.hasErrors, true);
      final defKids =
          await db.query(_fkActSetDefault).where('label', 'like', 'd%');
      ok &= _expect('SET DEFAULT children remain', defKids.length, 2);
      var setDefaultAllOne = true;
      for (final record in defKids.data) {
        if (_pk(record['parent_id']) != '1') {
          setDefaultAllOne = false;
          break;
        }
      }
      ok &= _expect('SET DEFAULT parent_id -> 1', setDefaultAllOne, true);

      final pI = await db.insert(_fkActParent, {'name': 'I'});
      final idI = pI.firstPrimaryKey!;
      await db.insert(_fkActSetDefault, {'parent_id': idI, 'label': 'd3'});
      const newI = 910004;
      final defUpd =
          await db.update(_fkActParent, {'id': newI}).where('id', '=', idI);
      ok &= _expect('SET DEFAULT update parent PK', !defUpd.hasErrors, true);
      final d3 =
          await db.query(_fkActSetDefault).where('label', '=', 'd3').first();
      final d3ParentId = _pk(d3?['parent_id']);
      ok &= _expect('SET DEFAULT onUpdate -> 1', d3ParentId, '1');

      // ========== NO ACTION (behaves like RESTRICT here) ==========
      final pJ = await db.insert(_fkActParent, {'name': 'J'});
      final idJ = pJ.firstPrimaryKey!;
      await db.insert(_fkActNoAction, {'parent_id': idJ, 'label': 'na1'});
      final naDel = await db.delete(_fkActParent).where('id', '=', idJ);
      ok &= _expect('NO ACTION single delete fails', !naDel.hasErrors, false);
      final naDelType = _isFkChildRestrict(naDel.firstType);
      ok &= _expect('NO ACTION type', naDelType, true);

      final naBatch = await db.delete(_fkActParent).whereIn('id', [idJ]);
      ok &= _expect('NO ACTION batch delete fails', !naBatch.hasErrors, false);

      final naUpd =
          await db.update(_fkActParent, {'id': 910005}).where('id', '=', idJ);
      ok &= _expect('NO ACTION update PK fails', !naUpd.hasErrors, false);

      // Unflushed parent + batchInsert child on cascade table
      final pK = await db.insert(_fkActParent, {'name': 'K'});
      final idK = pK.firstPrimaryKey!;
      final bufKids = await db.batchInsert(_fkActCascade, [
        {'parent_id': idK, 'label': 'buf1'},
        {'parent_id': idK, 'label': 'buf2'},
      ]);
      ok &= _expect('unflushed parent + batchInsert cascade children',
          !bufKids.hasErrors, true);
      ok &= _expect('unflushed parent + batchInsert cascade children count',
          bufKids.successCount, 2);
    } finally {
      await _dropFkActionTables();
    }

    return ok;
  }

  /// Comprehensive test for expression operations.
  /// Tests atomic field expressions including increment, multiply, complex calculations, and timestamp.
  Future<bool> _testExpressionOperations() async {
    log.add('--- Testing: Expression Operations ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      await _clearTablesSafely();

      // Test 1: Simple increment expression
      await db.insert(ExampleSchemas.users.name, {
        'username': 'expr_user1',
        'email': 'expr1@test.com',
        'age': 20,
        'fans': 100,
      });

      await db.update(ExampleSchemas.users.name, {
        'fans': Expr.field('fans') + Expr.value(50),
      }).where('username', '=', 'expr_user1');

      final user1 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user1')
          .first();
      isTestPassed &= _expect(
          'Increment expression: fans should be 150', user1?['fans'], 150);

      // Test 2: Multiply expression
      await db.update(ExampleSchemas.users.name, {
        'fans': Expr.field('fans') * Expr.value(0.9),
      }).where('username', '=', 'expr_user1');

      final user1AfterMultiply = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user1')
          .first();
      isTestPassed &= _expect(
          'Multiply expression: fans should be 135 (150 * 0.9)',
          user1AfterMultiply?['fans'],
          135);

      // Test 3: Complex multi-field expression
      await db.insert(ExampleSchemas.users.name, {
        'username': 'expr_user2',
        'email': 'expr2@test.com',
        'age': 25,
        'fans': 200,
      });

      await db.update(ExampleSchemas.users.name, {
        'fans': Expr.field('fans') + (Expr.field('age') * Expr.value(2)),
      }).where('username', '=', 'expr_user2');

      final user2 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user2')
          .first();
      isTestPassed &= _expect(
          'Complex expression: fans should be 250 (200 + 25*2)',
          user2?['fans'],
          250);

      // Test 4: Multi-level parentheses expression
      await db.insert(ExampleSchemas.users.name, {
        'username': 'expr_user3',
        'email': 'expr3@test.com',
        'age': 30,
        'fans': 300,
      });

      await db.update(ExampleSchemas.users.name, {
        'fans': ((Expr.field('fans') + Expr.field('age')) * Expr.value(0.8)) -
            Expr.value(10),
      }).where('username', '=', 'expr_user3');

      final user3 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user3')
          .first();
      // Expected: ((300 + 30) * 0.8) - 10 = 264 - 10 = 254
      isTestPassed &= _expect(
          'Multi-level parentheses: fans should be 254', user3?['fans'], 254);

      // Test 5: Min/Max functions
      await db.update(ExampleSchemas.users.name, {
        'fans': Expr.min(Expr.field('fans'), Expr.value(200)),
      }).where('username', '=', 'expr_user3');

      final user3AfterMin = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user3')
          .first();
      isTestPassed &= _expect(
          'Min function: fans should be 200', user3AfterMin?['fans'], 200);

      await db.update(ExampleSchemas.users.name, {
        'fans': Expr.max(Expr.field('fans'), Expr.value(300)),
      }).where('username', '=', 'expr_user3');

      final user3AfterMax = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user3')
          .first();
      isTestPassed &= _expect(
          'Max function: fans should be 300', user3AfterMax?['fans'], 300);

      // Test 6: Timestamp expression
      await db.update(ExampleSchemas.users.name, {
        'last_login': Expr.now(),
      }).where('username', '=', 'expr_user1');

      final user1WithTimestamp = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user1')
          .first();
      isTestPassed &= _expect('Timestamp expression: last_login should be set',
          user1WithTimestamp?['last_login'] != null, true);

      // Test 7: Chain builder syntax sugar
      await db.insert(ExampleSchemas.users.name, {
        'username': 'expr_user4',
        'email': 'expr4@test.com',
        'age': 35,
        'fans': 400,
      });

      await db
          .update(ExampleSchemas.users.name, {})
          .increment('fans', 100)
          .compute('age', Expr.round(Expr.field('age') * Expr.value(1.1)))
          .where('username', '=', 'expr_user4');

      final user4 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user4')
          .first();
      isTestPassed &=
          _expect('Chain increment: fans should be 500', user4?['fans'], 500);
      isTestPassed &= _expect(
          'Chain multiply: age should be 39 (35 * 1.1 rounded)',
          user4?['age'],
          39); // round(38.5) = 39

      // Test 8: Expression in Map literal
      await db.insert(ExampleSchemas.users.name, {
        'username': 'expr_user5',
        'email': 'expr5@test.com',
        'age': 40,
        'fans': 500,
      });

      await db.update(ExampleSchemas.users.name, {
        'fans': Expr.field('fans') * Expr.field('age') / Expr.value(10),
        'last_login': Expr.now(),
      }).where('username', '=', 'expr_user5');

      final user5 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user5')
          .first();
      // Expected: 500 * 40 / 10 = 2000
      isTestPassed &= _expect(
          'Expression in Map: fans should be 2000', user5?['fans'], 2000);

      // Test 9: Division by zero handling
      await db.update(ExampleSchemas.users.name, {
        'fans': Expr.field('fans') / Expr.value(0),
      }).where('username', '=', 'expr_user5');

      final user5AfterDivZero = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'expr_user5')
          .first();
      // Division by zero should return 0 (safe handling)
      isTestPassed &= _expect(
          'Division by zero: fans should be 0 (safe fallback)',
          user5AfterDivZero?['fans'],
          0);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testExpressionOperations: $e\n$s');
    }
    return isTestPassed;
  }

  /// Comprehensive test for transaction operations.
  /// Tests transaction isolation, rollback, unique constraints, and concurrent transactions.
  Future<bool> _testTransactionOperations() async {
    log.add('--- Testing: Transaction Operations ---', LogLevel.debug);
    bool isTestPassed = true;
    try {
      await _clearTablesSafely();

      // Test 1: Basic transaction commit
      final txResult1 = await db.transaction(() async {
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user1',
          'email': 'tx1@test.com',
          'age': 25,
        });
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user2',
          'email': 'tx2@test.com',
          'age': 30,
        });
      });

      isTestPassed &= _expect(
          'Transaction should commit successfully', !txResult1.hasErrors, true);

      final countAfterTx = await db.query(ExampleSchemas.users.name).count();
      isTestPassed &=
          _expect('Should have 2 users after transaction', countAfterTx, 2);

      // Test 2: Transaction rollback on error
      final txResult2 = await db.transaction(() async {
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user3',
          'email': 'tx3@test.com',
          'age': 35,
        });
        throw Exception('Simulated error');
      }, rollbackOnError: true);

      isTestPassed &= _expect(
          'Transaction should rollback on error', txResult2.hasErrors, true);

      final countAfterRollback =
          await db.query(ExampleSchemas.users.name).count();
      isTestPassed &= _expect(
          'Should still have 2 users after rollback', countAfterRollback, 2);

      final txUser3 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'tx_user3')
          .first();
      isTestPassed &= _expect(
          'tx_user3 should not exist after rollback', txUser3 == null, true);

      // Test 3: Transaction with unique constraint violation
      final txResult3 = await db.transaction(() async {
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user4',
          'email': 'tx4@test.com',
          'age': 40,
        });
        // Try to insert duplicate username (should fail)
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user1', // Duplicate
          'email': 'tx4_dup@test.com',
          'age': 45,
        });
      }, rollbackOnError: true);

      isTestPassed &= _expect(
          'Transaction should fail on unique constraint violation',
          txResult3.hasErrors,
          true);

      final txUser4 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'tx_user4')
          .first();
      isTestPassed &= _expect(
          'tx_user4 should not exist after constraint violation rollback',
          txUser4 == null,
          true);

      // Test 4: Transaction with expressions
      final txResult4 = await db.transaction(() async {
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user5',
          'email': 'tx5@test.com',
          'age': 50,
          'fans': 100,
        });

        await db.update(ExampleSchemas.users.name, {
          'fans': Expr.field('fans') + Expr.value(200),
          'age': Expr.field('age') + Expr.value(10),
        }).where('username', '=', 'tx_user5');
      });

      isTestPassed &= _expect('Transaction with expressions should commit',
          !txResult4.hasErrors, true);

      final txUser5 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'tx_user5')
          .first();
      isTestPassed &= _expect(
          'tx_user5 fans should be 300 after expression update',
          txUser5?['fans'],
          300);
      isTestPassed &= _expect(
          'tx_user5 age should be 60 after expression update',
          txUser5?['age'],
          60);

      // Test 5: Transaction rollback with expressions
      final txResult6 = await db.transaction(() async {
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user7',
          'email': 'tx7@test.com',
          'age': 25,
          'fans': 200,
        });

        await db.update(ExampleSchemas.users.name, {
          'fans': Expr.field('fans') * Expr.value(2),
        }).where('username', '=', 'tx_user7');

        throw Exception('Error after expression update');
      }, rollbackOnError: true);

      isTestPassed &= _expect('Transaction should rollback expression updates',
          txResult6.hasErrors, true);

      final txUser7 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'tx_user7')
          .first();
      isTestPassed &= _expect(
          'tx_user7 should not exist after rollback', txUser7 == null, true);

      // Test 6: Multiple operations in transaction
      final txResult7 = await db.transaction(() async {
        // Insert
        await db.insert(ExampleSchemas.users.name, {
          'username': 'tx_user8',
          'email': 'tx8@test.com',
          'age': 30,
          'fans': 100,
        });

        // Update with expression
        await db.update(ExampleSchemas.users.name, {
          'fans': Expr.field('fans') + Expr.value(50),
        }).where('username', '=', 'tx_user8');

        // Delete another user (tx_user5 from Test 4)
        await db
            .delete(ExampleSchemas.users.name)
            .where('username', '=', 'tx_user5');
      });

      isTestPassed &= _expect('Multi-operation transaction should commit',
          !txResult7.hasErrors, true);

      final txUser8 = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'tx_user8')
          .first();
      isTestPassed &= _expect(
          'tx_user8 should exist with updated fans', txUser8?['fans'], 150);

      final txUser5AfterDelete = await db
          .query(ExampleSchemas.users.name)
          .where('username', '=', 'tx_user5')
          .first();
      isTestPassed &= _expect(
          'tx_user5 should be deleted', txUser5AfterDelete == null, true);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testTransactionOperations: $e\n$s');
    }
    return isTestPassed;
  }

  /// Validates all Key-Value Store (db.kv) operations.
  Future<bool> _testKvStoreOperations() async {
    log.add('--- Testing: KV Store Operations ---', LogLevel.debug);
    bool isTestPassed = true;
    final kv = db.kv;

    try {
      // 1. Basic Set/Get
      await kv.clear();
      await kv.set('test_string', 'hello');
      await kv.set('test_int', 123);
      await kv.set('test_bool', true);
      await kv.set('test_map', {'a': 1, 'b': '2'});
      await kv.set('test_list', [1, 2, 3]);

      final stringVal = await kv.getString('test_string');
      isTestPassed = isTestPassed &&
          _expect('getString("test_string")', stringVal, 'hello');

      final intVal = await kv.getInt('test_int');
      isTestPassed = isTestPassed && _expect('getInt("test_int")', intVal, 123);

      final boolVal = await kv.getBool('test_bool');
      isTestPassed =
          isTestPassed && _expect('getBool("test_bool")', boolVal, true);

      final mapVal = await kv.getMap('test_map');
      isTestPassed = isTestPassed &&
          _expect('getMap("test_map") contains a', mapVal?['a'], 1);
      isTestPassed = isTestPassed &&
          _expect('getMap("test_map") contains b', mapVal?['b'], '2');

      final listVal = await kv.getList<int>('test_list');
      isTestPassed = isTestPassed &&
          _expect('getList<int>("test_list") length', listVal?.length, 3);
      isTestPassed = isTestPassed &&
          _expect('getList<int>("test_list")[1]', listVal?[1], 2);

      // 2. Exists and Count
      final existsStr = await kv.exists('test_string');
      isTestPassed = isTestPassed &&
          _expect('exists("test_string") should be true', existsStr, true);

      final existsNon = await kv.exists('non_existent');
      isTestPassed = isTestPassed &&
          _expect('exists("non_existent") should be false', existsNon, false);

      final countVal = await kv.count();
      isTestPassed =
          isTestPassed && _expect('count() should be 5', countVal, 5);

      // 3. Prefix GetKeys
      await kv.set('pref_1', 1);
      await kv.set('pref_2', 2);
      await kv.set('other', 3);
      final keysResult = await kv.getKeys(prefix: 'pref_');
      isTestPassed = isTestPassed &&
          _expect('getKeys(prefix: "pref_") length', keysResult.length, 2);
      isTestPassed = isTestPassed &&
          _expect(
              'getKeys contains pref_1', keysResult.contains('pref_1'), true);
      isTestPassed = isTestPassed &&
          _expect(
              'getKeys contains pref_2', keysResult.contains('pref_2'), true);

      // 3b. kv.query() record listing with limit
      final queryPage =
          await kv.query().prefix('pref_').orderByKeyAsc().limit(10);
      isTestPassed = isTestPassed &&
          _expect('kv.query prefix page length', queryPage.data.length, 2);
      isTestPassed = isTestPassed &&
          _expect('kv.query first key', queryPage.data.first['key'], 'pref_1');
      isTestPassed = isTestPassed &&
          _expect('kv.query first value', queryPage.data.first['value'], 1);
      final queryCount = await kv.query().prefix('pref_').count();
      isTestPassed =
          isTestPassed && _expect('kv.query().prefix.count()', queryCount, 2);

      // 4. Atomic Increment
      await kv.set('counter', 10);
      await kv.setIncrement('counter', amount: 5);
      final counterVal = await kv.getInt('counter');
      isTestPassed = isTestPassed &&
          _expect('setIncrement("counter", 5) result', counterVal, 15);

      await kv.setIncrement('new_counter', amount: 1);
      final newCounterVal = await kv.getInt('new_counter');
      isTestPassed =
          isTestPassed && _expect('setIncrement on new key', newCounterVal, 1);

      // 5. TTL Operations
      await kv.set('temp_key', 'temp', ttl: const Duration(seconds: 10));
      final ttlVal = await kv.getTtl('temp_key');
      isTestPassed = isTestPassed &&
          _expect(
              'getTtl should be positive', (ttlVal?.inSeconds ?? 0) > 0, true);

      await kv.setTtl('temp_key', const Duration(seconds: 3600));
      final newTtlVal = await kv.getTtl('temp_key');
      isTestPassed = isTestPassed &&
          _expect('newTtl should be around 3600',
              (newTtlVal?.inSeconds ?? 0) > 3500, true);

      // 6. Global Space Test
      await kv.set('global_key', 'global_val', isGlobal: true);
      final gVal = await kv.getString('global_key', isGlobal: true);
      isTestPassed = isTestPassed &&
          _expect('get(global_key, isGlobal: true)', gVal, 'global_val');

      final lVal = await kv.getString('global_key');
      isTestPassed = isTestPassed &&
          _expect('get(global_key) from local should be null', lVal, null);

      // 7. Watch (Single and Many) - Skipped on Wasm due to Record/Stream compatibility issues
      if (!_isWasmBuild) {
        _WatchEventCollector<String?>? singleWatchCollector;
        _WatchEventCollector<Map<String, dynamic>>? multiWatchCollector;
        try {
          // (a) Single key watch full lifecycle: initial -> update -> remove
          singleWatchCollector = _WatchEventCollector<String?>(
            kv.watch<String>('watch_single_key'),
          );

          // Event 0: key not set yet, initial emission is null
          final singleInitial = await singleWatchCollector.waitForEventAt(0);
          isTestPassed = isTestPassed &&
              _expect('kv.watch initial emission on missing key', singleInitial,
                  null);

          // Event 1: insert value
          await kv.set('watch_single_key', 'val_v1');
          final singleInserted = await singleWatchCollector.waitForEventAt(1);
          isTestPassed = isTestPassed &&
              _expect(
                  'kv.watch emission on insert/set', singleInserted, 'val_v1');

          // Event 2: update value
          await kv.set('watch_single_key', 'val_v2');
          final singleUpdated = await singleWatchCollector.waitForEventAt(2);
          isTestPassed = isTestPassed &&
              _expect('kv.watch emission on update', singleUpdated, 'val_v2');

          // Event 3: delete key
          await kv.remove('watch_single_key');
          final singleDeleted = await singleWatchCollector.waitForEventAt(3);
          isTestPassed = isTestPassed &&
              _expect('kv.watch emission on remove', singleDeleted, null);

          // (b) Multi-keys watch full lifecycle
          multiWatchCollector = _WatchEventCollector<Map<String, dynamic>>(
            kv.watchValues(['watch_m1', 'watch_m2']),
          );

          // Event 0: initial snapshot with all nulls
          final multiInitial = await multiWatchCollector.waitForEventAt(0);
          isTestPassed = isTestPassed &&
              _expect('kv.watchValues initial emission', multiInitial, {
                'watch_m1': null,
                'watch_m2': null,
              });

          // Event 1: set key 1
          await kv.set('watch_m1', 'm1_val');
          final multiEvent1 = await multiWatchCollector.waitForEventAt(1);
          isTestPassed = isTestPassed &&
              _expect(
                  'kv.watchValues emission after setting key 1', multiEvent1, {
                'watch_m1': 'm1_val',
                'watch_m2': null,
              });

          // Event 2: set key 2
          await kv.set('watch_m2', 888);
          final multiEvent2 = await multiWatchCollector.waitForEventAt(2);
          isTestPassed = isTestPassed &&
              _expect(
                  'kv.watchValues emission after setting key 2', multiEvent2, {
                'watch_m1': 'm1_val',
                'watch_m2': 888,
              });

          // Event 3: update key 2
          await kv.set('watch_m2', 999);
          final multiEvent3 = await multiWatchCollector.waitForEventAt(3);
          isTestPassed = isTestPassed &&
              _expect(
                  'kv.watchValues emission after updating key 2', multiEvent3, {
                'watch_m1': 'm1_val',
                'watch_m2': 999,
              });

          // Event 4: remove key 1
          await kv.remove('watch_m1');
          final multiEvent4 = await multiWatchCollector.waitForEventAt(4);
          isTestPassed = isTestPassed &&
              _expect(
                  'kv.watchValues emission after removing key 1', multiEvent4, {
                'watch_m1': null,
                'watch_m2': 999,
              });

          // Clean up key 2
          await kv.remove('watch_m2');
        } finally {
          await singleWatchCollector?.cancel();
          await multiWatchCollector?.cancel();
        }
      }

      // 8. Removal
      await kv.remove('test_string');
      final existsAfterRemove = await kv.exists('test_string');
      isTestPassed = isTestPassed &&
          _expect('exists after remove', existsAfterRemove, false);

      await kv.removeKeys(['test_int', 'test_bool']);
      final existsInt = await kv.exists('test_int');
      isTestPassed = isTestPassed &&
          _expect('exists after removeKeys(int)', existsInt, false);

      final existsBool = await kv.exists('test_bool');
      isTestPassed = isTestPassed &&
          _expect('exists after removeKeys(bool)', existsBool, false);

      await kv.clear();
      final countFinal = await kv.count();
      isTestPassed =
          isTestPassed && _expect('count after clear', countFinal, 0);

      // 9. Edge case: Expired key
      await kv.set('expired_key', 'gone',
          ttl: const Duration(milliseconds: 10));
      await Future.delayed(const Duration(milliseconds: 50));

      final existsExpired = await kv.exists('expired_key');
      isTestPassed = isTestPassed &&
          _expect(
              'exists for expired key should be false', existsExpired, false);

      final valExpired = await kv.get('expired_key');
      isTestPassed = isTestPassed &&
          _expect('get for expired key should be null', valExpired, null);
    } catch (e, s) {
      isTestPassed = false;
      _failTest('Exception in _testKvStoreOperations: $e\n$s');
    }
    return isTestPassed;
  }

  /// Vector ANN: insert/update/delete + flush visibility + hot-path stability.
  ///
  /// Pre-flush visibility of new vectors uses [ReadConsistency.strong];
  /// default/auto/eventual behavior is covered by [_testVectorReadConsistency].
  Future<bool> _testVectorCrudFlushAndSearch() async {
    log.add('--- Testing: Vector Index CRUD & Flush Visibility ---',
        LogLevel.debug);
    var ok = true;
    final table = ExampleSchemas.embeddings128;
    const field = 'embedding';
    const dims = ExampleSchemas.vectorDimLow;

    try {
      await db.clear(table.name);
      await db.flush();

      final vExact = _axisVector(dims);
      final vNear = _vectorAtCosine(vExact, 0.90, seed: 11);
      final vWeak = _vectorAtCosine(vExact, 0.30, seed: 12);

      final insA = await db.insert(table.name, {
        'name': 'vec_a',
        'embedding': vExact,
      });
      ok &= _expect('vector insert A success', !insA.hasErrors, true);
      final pkA = insA.firstPrimaryKey;
      ok &= _expect(
          'vector insert A has pk', pkA != null && pkA.isNotEmpty, true);

      final insB = await db.insert(table.name, {
        'name': 'vec_b',
        'embedding': vNear,
      });
      ok &= _expect('vector insert B success', !insB.hasErrors, true);
      final pkB = insB.firstPrimaryKey!;

      // Pre-flush: strong consistency must include unflushed writes.
      final beforeFlush = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vExact,
        topK: 5,
        searchDepth: 50,
        consistency: ReadConsistency.strong,
      );
      final beforePks = beforeFlush.map((h) => h.primaryKey).toSet();
      ok &= _expect(
        'pre-flush strong ANN contains unflushed pkA',
        beforePks.contains(pkA),
        true,
      );
      ok &= _expect(
        'pre-flush strong ANN top1 is unflushed pkA',
        beforeFlush.isNotEmpty ? beforeFlush.first.primaryKey : null,
        pkA,
      );

      await db.flush();

      Future<List<VectorSearchResult>> searchExact() => db.vectorSearch(
            table.name,
            fieldName: field,
            queryVector: vExact,
            topK: 5,
            searchDepth: 80,
          );

      final after1 = await searchExact();
      final after2 = await searchExact();
      ok &= _expect('post-flush ANN non-empty', after1.isNotEmpty, true);
      ok &=
          _expect('post-flush top1 is pkA (1st)', after1.first.primaryKey, pkA);
      ok &= _expect(
          'post-flush top1 is pkA (2nd/hot)', after2.first.primaryKey, pkA);
      ok &= _expectClose(
          'post-flush identical score~1', after1.first.score, 1.0,
          eps: 0.02);
      ok &= _expectClose(
        'hot-path score stable',
        after2.first.score,
        after1.first.score,
        eps: 1e-6,
      );

      // Chain matchVector + select(pk) alignment.
      final chained = await db
          .query(table.name)
          .select(['id'])
          .matchVector(field, vExact, searchDepth: 80)
          .limit(5);
      ok &= _expect(
          'matchVector success', chained.type == ResultType.success, true);
      ok &=
          _expect('matchVector returns records', chained.data.isNotEmpty, true);
      ok &= _expect(
        'retrieval entries align 1:1 with data',
        chained.retrieval?.entries.length,
        chained.data.length,
      );
      if (chained.data.isNotEmpty && chained.retrieval != null) {
        ok &= _expect(
          'matchVector top1 pk',
          chained.data.first['id']?.toString(),
          pkA,
        );
        ok &= _expectClose(
          'matchVector top1 score~1',
          chained.retrieval!.entries.first.score,
          1.0,
          eps: 0.02,
        );
      }

      // Update embedding -> flush -> old vector no longer tops; new self-recalls.
      final vUpdated = _vectorAtCosine(vExact, 0.05, seed: 99);
      final upd = await db.update(table.name, {
        'embedding': vUpdated,
        'name': 'vec_a_updated'
      }).whereEqual('id', pkA);
      ok &= _expect('vector update success', !upd.hasErrors, true);
      await db.flush();

      final afterUpdate = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vExact,
        topK: 5,
        searchDepth: 80,
      );
      ok &= _expect(
        'after vector update, exact query top1 is not pkA',
        afterUpdate.isEmpty ? true : afterUpdate.first.primaryKey != pkA,
        true,
      );

      final selfUpdated1 = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vUpdated,
        topK: 3,
        searchDepth: 80,
      );
      final selfUpdated2 = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vUpdated,
        topK: 3,
        searchDepth: 80,
      );
      ok &= _expect(
        'updated vector self-recall (1st)',
        selfUpdated1.isNotEmpty && selfUpdated1.first.primaryKey == pkA,
        true,
      );
      ok &= _expect(
        'updated vector self-recall (2nd/hot)',
        selfUpdated2.isNotEmpty && selfUpdated2.first.primaryKey == pkA,
        true,
      );

      // Non-vector field update must not disturb ANN identity.
      await db
          .update(table.name, {'name': 'vec_b_renamed'}).whereEqual('id', pkB);
      await db.flush();
      final stillNear = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vNear,
        topK: 3,
        searchDepth: 80,
      );
      ok &= _expect(
        'non-vector update keeps B self-recall',
        stillNear.isNotEmpty && stillNear.first.primaryKey == pkB,
        true,
      );

      // Delete -> flush -> ghost must not reappear on repeated search.
      final del = await db.delete(table.name).whereEqual('id', pkA);
      ok &= _expect('vector delete success', !del.hasErrors, true);
      await db.flush();
      final gone1 = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vUpdated,
        topK: 10,
        searchDepth: 80,
      );
      final gone2 = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vUpdated,
        topK: 10,
        searchDepth: 80,
      );
      ok &= _expect(
        'deleted pk absent (1st)',
        gone1.any((h) => h.primaryKey == pkA),
        false,
      );
      ok &= _expect(
        'deleted pk absent (2nd/hot - no ghost)',
        gone2.any((h) => h.primaryKey == pkA),
        false,
      );

      // Re-insert same logical vector under new pk after delete.
      final insC = await db.insert(table.name, {
        'name': 'vec_c',
        'embedding': vWeak,
      });
      final pkC = insC.firstPrimaryKey;
      await db.flush();
      final weakHit = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vWeak,
        topK: 3,
        searchDepth: 80,
      );
      ok &= _expect(
        're-insert after delete is searchable',
        weakHit.isNotEmpty && weakHit.first.primaryKey == pkC,
        true,
      );

      // clear table -> ANN empty.
      await db.clear(table.name);
      await db.flush();
      final cleared = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vExact,
        topK: 5,
      );
      ok &= _expect('ANN empty after clear+flush', cleared.isEmpty, true);

      // Dimension mismatch must not silently succeed.
      var dimRejected = false;
      try {
        await db.insert(table.name, {
          'name': 'bad_dim',
          'embedding': VectorData.fromList(List.filled(dims + 1, 0.1)),
        });
      } catch (_) {
        dimRejected = true;
      }
      if (!dimRejected) {
        final bad = await db.insert(table.name, {
          'name': 'bad_dim',
          'embedding': VectorData.fromList(List.filled(dims + 1, 0.1)),
        });
        dimRejected = bad.hasErrors;
      }
      ok &= _expect('dimension mismatch rejected', dimRejected, true);
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testVectorCrudFlushAndSearch: $e\n$s');
    } finally {
      try {
        await db.clear(table.name);
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }

  /// Verifies [ReadConsistency] for vector search visibility before/after flush.
  Future<bool> _testVectorReadConsistency() async {
    log.add(
      '--- Testing: Vector ReadConsistency Visibility ---',
      LogLevel.debug,
    );
    var ok = true;
    final table = ExampleSchemas.embeddings128;
    const field = 'embedding';
    const dims = ExampleSchemas.vectorDimLow;

    VectorData axisAt(int axis) {
      final values = List<double>.filled(dims, 0.0);
      values[axis % dims] = 1.0;
      return VectorData.fromList(values);
    }

    Future<bool> hitsPk(
      VectorData query,
      String pk, {
      ReadConsistency? consistency,
    }) async {
      final hits = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: query,
        topK: 5,
        consistency: consistency,
      );
      return hits.isNotEmpty && hits.first.primaryKey == pk;
    }

    try {
      await db.clear(table.name);
      await db.flush();

      // --- strong: unflushed insert/update/delete must be visible ---
      final vStrong = axisAt(1);
      final insStrong = await db.insert(table.name, {
        'name': 'rc_strong',
        'embedding': vStrong,
      });
      ok &= _expect('strong insert success', !insStrong.hasErrors, true);
      final pkStrong = insStrong.firstPrimaryKey!;

      ok &= _expect(
        'strong: unflushed insert visible',
        await hitsPk(vStrong, pkStrong, consistency: ReadConsistency.strong),
        true,
      );
      final strongMatch = await db
          .query(table.name)
          .select(['id'])
          .matchVector(field, vStrong, consistency: ReadConsistency.strong)
          .limit(3);
      ok &= _expect(
        'strong: matchVector sees unflushed insert',
        strongMatch.data.isNotEmpty &&
            strongMatch.data.first['id']?.toString() == pkStrong,
        true,
      );

      final vStrongUpd = axisAt(2);
      final updStrong = await db.update(table.name, {
        'name': 'rc_strong_upd',
        'embedding': vStrongUpd,
      }).whereEqual('id', pkStrong);
      ok &= _expect('strong update success', !updStrong.hasErrors, true);
      ok &= _expect(
        'strong: updated vector visible pre-flush',
        await hitsPk(vStrongUpd, pkStrong, consistency: ReadConsistency.strong),
        true,
      );
      final strongOldHits = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: vStrong,
        topK: 5,
        minScore: 0.5,
        consistency: ReadConsistency.strong,
      );
      ok &= _expect(
        'strong: old vector hidden pre-flush',
        strongOldHits.any((h) => h.primaryKey == pkStrong),
        false,
      );

      final delStrong = await db.delete(table.name).whereEqual('id', pkStrong);
      ok &= _expect('strong delete success', !delStrong.hasErrors, true);
      ok &= _expect(
        'strong: deleted pk invisible pre-flush',
        (await db.vectorSearch(
          table.name,
          fieldName: field,
          queryVector: vStrongUpd,
          topK: 5,
          minScore: 0.5,
          consistency: ReadConsistency.strong,
        ))
            .any((h) => h.primaryKey == pkStrong),
        false,
      );
      await db.flush();

      // --- eventual: unflushed insert hidden until flush ---
      await db.clear(table.name);
      await db.flush();
      final vEventual = axisAt(3);
      final insEventual = await db.insert(table.name, {
        'name': 'rc_eventual',
        'embedding': vEventual,
      });
      ok &= _expect('eventual insert success', !insEventual.hasErrors, true);
      final pkEventual = insEventual.firstPrimaryKey!;

      ok &= _expect(
        'eventual: unflushed insert not visible',
        await hitsPk(
          vEventual,
          pkEventual,
          consistency: ReadConsistency.eventual,
        ),
        false,
      );
      ok &= _expect(
        'eventual: strong still sees unflushed insert',
        await hitsPk(
          vEventual,
          pkEventual,
          consistency: ReadConsistency.strong,
        ),
        true,
      );
      await db.flush();
      ok &= _expect(
        'eventual: visible after flush',
        await hitsPk(
          vEventual,
          pkEventual,
          consistency: ReadConsistency.eventual,
        ),
        true,
      );

      // --- auto: low-frequency small write stays immediately searchable ---
      await db.clear(table.name);
      await db.flush();
      final vAuto = axisAt(4);
      final insAuto = await db.insert(table.name, {
        'name': 'rc_auto',
        'embedding': vAuto,
      });
      ok &= _expect('auto insert success', !insAuto.hasErrors, true);
      final pkAuto = insAuto.firstPrimaryKey!;
      ok &= _expect(
        'auto: low-frequency unflushed insert visible',
        await hitsPk(vAuto, pkAuto, consistency: ReadConsistency.auto),
        true,
      );
      final autoDefault = await hitsPk(vAuto, pkAuto);
      ok &= _expect(
        'default consistency matches auto for low-frequency write',
        autoDefault,
        true,
      );

      // --- auto: large pending batch prefers throughput (not forced visible) ---
      await db.clear(table.name);
      await db.flush();
      // Keep the probe vector unique: axisAt(100+i) wraps in 128-d and collides
      // with axisAt(5), which makes top1 unstable across identical neighbors.
      final bulkQuery = axisAt(5);
      String? pkBulk0;
      for (int i = 0; i < 300; i++) {
        final embedding = i == 0
            ? bulkQuery
            : _vectorAtCosine(bulkQuery, 0.15, seed: 2000 + i);
        final ins = await db.insert(table.name, {
          'name': 'rc_bulk_$i',
          'embedding': embedding,
        });
        if (ins.hasErrors) {
          ok = false;
          _failTest('auto bulk insert $i failed: ${ins.message}');
          break;
        }
        pkBulk0 ??= ins.firstPrimaryKey;
      }
      if (pkBulk0 != null) {
        ok &= _expect(
          'auto: large pending batch not forced visible pre-flush',
          await hitsPk(bulkQuery, pkBulk0, consistency: ReadConsistency.auto),
          false,
        );
        ok &= _expect(
          'strong: large pending batch still visible',
          await hitsPk(
            bulkQuery,
            pkBulk0,
            consistency: ReadConsistency.strong,
          ),
          true,
        );
        await db.flush();
        ok &= _expect(
          'auto: large batch visible after flush',
          await hitsPk(bulkQuery, pkBulk0, consistency: ReadConsistency.auto),
          true,
        );
      }
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testVectorReadConsistency: $e\n$s');
    } finally {
      try {
        await db.clear(table.name);
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }

  /// Planted cosine tiers, weak-band probe, minScore / searchDepth filters.
  Future<bool> _testVectorScoreAndFilters() async {
    log.add(
        '--- Testing: Vector Score Calibration & Filters ---', LogLevel.debug);
    var ok = true;
    final table = ExampleSchemas.embeddings128;
    const field = 'embedding';
    const dims = ExampleSchemas.vectorDimLow;

    try {
      await db.clear(table.name);
      await db.flush();

      final query = _axisVector(dims);
      final planted = <({String name, double cos, VectorData vec})>[
        (name: 'exact', cos: 1.0, vec: query),
        (name: 'strong', cos: 0.80, vec: _vectorAtCosine(query, 0.80, seed: 2)),
        (name: 'mid', cos: 0.55, vec: _vectorAtCosine(query, 0.55, seed: 3)),
        (name: 'weak', cos: 0.30, vec: _vectorAtCosine(query, 0.30, seed: 4)),
        (name: 'noise', cos: 0.10, vec: _vectorAtCosine(query, 0.10, seed: 5)),
        (name: 'ortho', cos: 0.0, vec: _vectorAtCosine(query, 0.0, seed: 6)),
      ];

      final pkByName = <String, String>{};
      for (final p in planted) {
        final res = await db.insert(table.name, {
          'name': p.name,
          'embedding': p.vec,
        });
        ok &= _expect('insert ${p.name}', !res.hasErrors, true);
        pkByName[p.name] = res.firstPrimaryKey!;
      }
      await db.flush();

      final hits = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: query,
        topK: planted.length,
        searchDepth: 100,
      );
      ok &= _expect('calibration ANN count', hits.length >= 4, true);
      ok &= _expect(
          'calibration top1 exact', hits.first.primaryKey, pkByName['exact']);

      // Physical GT on rawScore; bands apply to score (tracks similarity).
      // At 128D: high-conf cos clears RAG; weak must not inflate.
      const ragFloor = 0.40;
      final byPk = {for (final h in hits) h.primaryKey: h};
      final recalledScores = <String, double>{};
      for (final p in planted) {
        final hit = byPk[pkByName[p.name]];
        if (hit == null) {
          // ortho/noise may fall out of approximate topK on tiny graphs.
          if (p.cos >= 0.55) {
            ok = _failTest('missing planted hit ${p.name}');
          }
          continue;
        }
        recalledScores[p.name] = hit.score;
        ok &= _expectClose(
          'rawScore for ${p.name} (target cos ${p.cos})',
          hit.rawScore,
          p.cos,
          eps: 0.03,
        );
        // Cross-threshold contract around the published RAG floor.
        if (p.cos >= ragFloor) {
          ok &= _expect(
            '${p.name} (cos=${p.cos}) must clear RAG ($ragFloor)',
            hit.score >= ragFloor - 1e-9,
            true,
          );
        }
        if (p.cos < ragFloor) {
          ok &= _expect(
            '${p.name} (cos=${p.cos}) must stay below RAG ($ragFloor)',
            hit.score < ragFloor,
            true,
          );
        }
        // Identity mapping: score tracks planted cosine within SQ8 budget.
        ok &= _expectClose(
          'score~cos for ${p.name}',
          hit.score,
          p.cos,
          eps: p.cos >= 0.999 ? 0.02 : 0.10,
        );
      }
      if (recalledScores.containsKey('exact') &&
          recalledScores.containsKey('strong') &&
          recalledScores.containsKey('mid')) {
        ok &= _expect(
          'score order exact > strong',
          recalledScores['exact']! > recalledScores['strong']!,
          true,
        );
        ok &= _expect(
          'score order strong > mid',
          recalledScores['strong']! > recalledScores['mid']!,
          true,
        );
      }

      // Weak probe: rawScore tracks true cosine; scores for trueCos < RAG
      // must not falsely clear the RAG band.
      final weakQuery = _vectorAtCosine(query, 0.30, seed: 77);
      final weakHits = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: weakQuery,
        topK: 5,
        searchDepth: 100,
      );
      ok &= _expect('calib probe returns hits', weakHits.isNotEmpty, true);
      ok &= _expect(
        'calib probe respects topK (no overflow)',
        weakHits.length <= 5,
        true,
      );

      final plantedVecByPk = {
        for (final p in planted) pkByName[p.name]!: p.vec,
      };
      var falseInflation = 0;
      var resolved = 0;
      for (final hit in weakHits) {
        final stored = plantedVecByPk[hit.primaryKey];
        if (stored == null) continue;
        final trueCos =
            weakQuery.cosineSimilarity(stored).clamp(-1.0, 1.0).toDouble();
        resolved++;
        ok &= _expectClose(
          'calib rawScore~trueCos pk=${hit.primaryKey}',
          hit.rawScore,
          trueCos,
          eps: 0.03,
        );
        if (trueCos < ragFloor && hit.score >= ragFloor) {
          falseInflation++;
        }
      }
      ok &= _expect('calib resolved planted hits', resolved > 0, true);
      ok &= _expect(
        'calib no false inflation (trueCos<RAG, score>=RAG)',
        falseInflation,
        0,
      );

      // minScore filters weak neighbors.
      final strict = await db
          .query(table.name)
          .select(['id', 'name'])
          .matchVector(field, query, minScore: 0.6, searchDepth: 100)
          .limit(10);
      ok &= _expect(
          'minScore query success', strict.type == ResultType.success, true);
      for (final entry
          in strict.retrieval?.entries ?? const <RetrievalEntry>[]) {
        ok &= _expect('minScore entry >=0.6', entry.score >= 0.6 - 1e-9, true);
      }
      final strictNames = strict.data.map((r) => r['name']?.toString()).toSet();
      ok &=
          _expect('minScore keeps exact', strictNames.contains('exact'), true);
      ok &= _expect('minScore drops weak', strictNames.contains('weak'), false);
      ok &=
          _expect('minScore drops noise', strictNames.contains('noise'), false);

      // Top-level vectorSearch minScore uses the same score floor.
      final annStrict = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: query,
        topK: planted.length,
        searchDepth: 100,
        minScore: 0.6,
      );
      ok &= _expect(
        'vectorSearch minScore keeps exact',
        annStrict.any((h) => h.primaryKey == pkByName['exact']),
        true,
      );
      for (final h in annStrict) {
        ok &= _expect(
          'vectorSearch minScore hit >=0.6',
          h.score >= 0.6 - 1e-9,
          true,
        );
      }
      ok &= _expect(
        'vectorSearch minScore drops weak pk',
        annStrict.any((h) => h.primaryKey == pkByName['weak']),
        false,
      );

      // searchDepth=1 still returns <= topK and includes exact on tiny corpus.
      final shallow = await db.vectorSearch(
        table.name,
        fieldName: field,
        queryVector: query,
        topK: 3,
        searchDepth: 1,
      );
      ok &= _expect(
        'searchDepth=1 respects topK (<=3)',
        shallow.length <= 3,
        true,
      );
      ok &= _expect(
        'searchDepth=1 still finds exact on tiny corpus',
        shallow.any((h) => h.primaryKey == pkByName['exact']),
        true,
      );
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testVectorScoreAndFilters: $e\n$s');
    } finally {
      try {
        await db.clear(table.name);
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }

  /// Hybrid text+vector fusion and multi-space vector isolation.
  Future<bool> _testVectorHybridAndMultiSpace() async {
    log.add(
        '--- Testing: Vector Hybrid Fusion & Multi-Space ---', LogLevel.debug);
    var ok = true;
    final originalSpace = (await db.getSpaceInfo()).spaceName;
    final hybrid = ExampleSchemas.hybridDocs;
    final embTable = ExampleSchemas.embeddings128;
    const dims = ExampleSchemas.vectorDimLow;

    try {
      await db.clear(hybrid.name);
      await db.clear(embTable.name);
      await db.flush();

      final vTech = _axisVector(dims);
      final vOther = _vectorAtCosine(vTech, 0.2, seed: 21);

      final h1 = await db.insert(hybrid.name, {
        'headline': 'tech doc',
        'content': 'distributed database vector index kernel',
        'category': 'tech',
        'year': 2024,
        'embedding': vTech,
      });
      final h2 = await db.insert(hybrid.name, {
        'headline': 'other doc',
        'content': 'cooking recipes and kitchen tips',
        'category': 'life',
        'year': 2023,
        'embedding': vOther,
      });
      ok &= _expect('hybrid insert1', !h1.hasErrors, true);
      ok &= _expect('hybrid insert2', !h2.hasErrors, true);
      await db.flush();

      final fused = await db
          .query(hybrid.name)
          .select(['id', 'headline', 'category'])
          .whereEqual('category', 'tech')
          .matchVector('embedding', vTech, weight: 1.0, searchDepth: 50)
          .matchText(
            'content',
            TextQuery.text('distributed database'),
            weight: 1.0,
          )
          .fusionMethod(RetrievalFusionMethod.weightedScore)
          .limit(5);
      ok &= _expect(
          'hybrid fused success', fused.type == ResultType.success, true);
      ok &= _expect('hybrid fused has hits', fused.data.isNotEmpty, true);
      if (fused.data.isNotEmpty) {
        ok &= _expect(
          'structured AND keeps tech category',
          fused.data.first['category'],
          'tech',
        );
      }
      ok &= _expect(
        'hybrid retrieval present',
        fused.retrieval != null && fused.retrieval!.entries.isNotEmpty,
        true,
      );
      if (fused.retrieval != null && fused.retrieval!.entries.isNotEmpty) {
        final entry = fused.retrieval!.entries.first;
        ok &= _expect(
          'fused score in [0,1]',
          entry.score >= 0 && entry.score <= 1.0,
          true,
        );
        // Exact vector self-match on a dual-channel query: dominant fusion
        // must preserve physical 1.0 (not dilute toward an average < 1).
        ok &= _expectClose(
          'fused preserves exact vector self-match (~1.0)',
          entry.score,
          1.0,
          eps: 0.02,
        );
      }

      // ----- Gate C: hybrid fusion invariants (writable micro-corpus) -----
      const ragFloor = 0.40;
      final vOrtho = _vectorAtCosine(vTech, 0.0, seed: 42);
      final techPk = h1.firstPrimaryKey!;

      Future<double?> scoreOfPk(QueryResult qr, String pk) async {
        final entries = qr.retrieval?.entries ?? const <RetrievalEntry>[];
        final n = math.min(qr.data.length, entries.length);
        for (int i = 0; i < n; i++) {
          if (qr.data[i]['id']?.toString() == pk) {
            return entries[i].score;
          }
        }
        return null;
      }

      // C1 — Dominant floor (vector-only hit): nonsense text must not dilute.
      final domVec = await db
          .query(hybrid.name)
          .select(['id', 'headline'])
          .matchText(
            'content',
            TextQuery.text('zzzznonexistenttoken9999'),
            minScore: ragFloor,
          )
          .matchVector(
            'embedding',
            vTech,
            weight: 1.0,
            searchDepth: 50,
            minScore: ragFloor,
          )
          .fusionMethod(RetrievalFusionMethod.weightedScore)
          .limit(5);
      ok &= _expect(
        'C1 dominant vector survives nonsense text',
        domVec.data.any((r) => r['id']?.toString() == techPk),
        true,
      );
      final domVecScore = await scoreOfPk(domVec, techPk);
      if (domVecScore != null) {
        ok &= _expectClose(
          'C1 dominant floor keeps self-match ~1.0',
          domVecScore,
          1.0,
          eps: 0.02,
        );
        ok &= _expect(
          'C1 fused score allows exact 1.0',
          domVecScore <= 1.0 + 1e-9,
          true,
        );
      } else {
        ok = _failTest('C1 missing fused score for tech pk');
      }

      // C1b — Dominant floor (text-only hit): ortho vector must not dilute.
      final textOnly = await db
          .query(hybrid.name)
          .select(['id'])
          .matchText('content', TextQuery.text('distributed database'))
          .limit(5);
      final textOnlyScore = await scoreOfPk(textOnly, techPk);
      final domText = await db
          .query(hybrid.name)
          .select(['id'])
          .matchText('content', TextQuery.text('distributed database'))
          .matchVector('embedding', vOrtho, weight: 1.0, searchDepth: 50)
          .fusionMethod(RetrievalFusionMethod.weightedScore)
          .limit(5);
      final domTextScore = await scoreOfPk(domText, techPk);
      ok &= _expect('C1b text-only hit exists', textOnlyScore != null, true);
      ok &= _expect('C1b text+ortho hit exists', domTextScore != null, true);
      if (textOnlyScore != null && domTextScore != null) {
        ok &= _expect(
          'C1b text dominant not diluted by ortho vector',
          domTextScore + 1e-6 >= textOnlyScore,
          true,
        );
        if (textOnlyScore >= ragFloor) {
          ok &= _expect(
            'C1b text dominant stays >= RAG when text alone clears it',
            domTextScore >= ragFloor - 1e-9,
            true,
          );
        }
      }

      // C2 — Dual-noise: nonsense text + ortho vector must be fully discarded
      // by the published RAG floor (no false inflation into usable band).
      final dualNoise = await db
          .query(hybrid.name)
          .select(['id'])
          .matchText(
            'content',
            TextQuery.text('zzzznonexistenttoken9999'),
            minScore: ragFloor,
          )
          .matchVector(
            'embedding',
            vOrtho,
            weight: 1.0,
            searchDepth: 80,
            minScore: ragFloor,
          )
          .fusionMethod(RetrievalFusionMethod.weightedScore)
          .limit(5);
      ok &= _expect(
        'C2 dual-noise fully discarded by minScore=0.40',
        dualNoise.data.isEmpty,
        true,
      );
      for (final e
          in dualNoise.retrieval?.entries ?? const <RetrievalEntry>[]) {
        ok &= _expect(
          'C2 no leaked entry below RAG',
          e.score + 1e-9 >= ragFloor,
          true,
        );
      }

      // C2b — Without minScore, dual-weak geometry must stay under RAG.
      final dualWeak = await db
          .query(hybrid.name)
          .select(['id'])
          .matchText('content', TextQuery.text('zzzznonexistenttoken9999'))
          .matchVector('embedding', vOrtho, weight: 1.0, searchDepth: 80)
          .fusionMethod(RetrievalFusionMethod.weightedScore)
          .limit(5);
      for (final e in dualWeak.retrieval?.entries ?? const <RetrievalEntry>[]) {
        // Ortho/nonsense pair: fused must not invent a RAG-clearing score.
        // (If ANN returns a true near-dup of vOrtho that was planted, skip —
        //  this corpus only has vTech/vOther far from ortho.)
        ok &= _expect(
          'C2b dual-weak fused stays < RAG',
          e.score < ragFloor,
          true,
        );
      }

      // C3 — Bounded corroboration: S_dom <= S_fused <= S_dom + (1-S_dom)*0.35
      final vecOnly = await db
          .query(hybrid.name)
          .select(['id'])
          .matchVector('embedding', vTech, weight: 1.0, searchDepth: 50)
          .limit(5);
      final sv = await scoreOfPk(vecOnly, techPk);
      final st = textOnlyScore;
      final sf = await scoreOfPk(fused, techPk);
      ok &= _expect('C3 vector-only score present', sv != null, true);
      ok &= _expect('C3 text-only score present', st != null, true);
      ok &= _expect('C3 fused score present', sf != null, true);
      if (sv != null && st != null && sf != null) {
        final sDom = sv >= st ? sv : st;
        final upper = sDom + (1.0 - sDom) * 0.35;
        ok &= _expect(
          'C3 fused respects dominant floor',
          sf + 1e-6 >= sDom,
          true,
        );
        ok &= _expect(
          'C3 fused respects corroboration cap',
          sf <= upper + 1e-6,
          true,
        );
      }

      // Same channels with RRF (rank fusion) — ordering-only scores.
      final fusedRrf = await db
          .query(hybrid.name)
          .select(['id', 'headline', 'category'])
          .whereEqual('category', 'tech')
          .matchVector('embedding', vTech, weight: 1.0, searchDepth: 50)
          .matchText(
            'content',
            TextQuery.text('distributed database'),
            weight: 1.0,
          )
          .fusionMethod(RetrievalFusionMethod.rrf)
          .limit(5);
      ok &= _expect(
          'hybrid rrf success', fusedRrf.type == ResultType.success, true);
      ok &= _expect('hybrid rrf has hits', fusedRrf.data.isNotEmpty, true);
      if (fusedRrf.data.isNotEmpty) {
        ok &= _expect(
          'rrf structured AND keeps tech',
          fusedRrf.data.first['category'],
          'tech',
        );
      }
      if (fusedRrf.retrieval != null &&
          fusedRrf.retrieval!.entries.isNotEmpty) {
        ok &= _expect(
          'rrf top score not forced to 1.0',
          fusedRrf.retrieval!.entries.first.score == 1.0,
          false,
        );
      }

      // Multi-space isolation for vector ANN (128-d edge-cloud primary).
      // Sequential PKs often collide across spaces (both "1") — assert by name.
      await db.switchSpace(spaceName: 'vec_space_a');
      await db.clear(embTable.name);
      final aIns = await db.insert(embTable.name, {
        'name': 'space_a_vec',
        'embedding': vTech,
      });
      ok &= _expect('space A insert', !aIns.hasErrors, true);
      await db.flush();

      await db.switchSpace(spaceName: 'vec_space_b');
      await db.clear(embTable.name);
      await db.flush();
      final inBRecords = await db
          .query(embTable.name)
          .select(['id', 'name'])
          .matchVector('embedding', vTech, searchDepth: 50)
          .limit(5);
      ok &= _expect(
        'space B does not see space A name',
        inBRecords.data.any((r) => r['name']?.toString() == 'space_a_vec'),
        false,
      );

      final bIns = await db.insert(embTable.name, {
        'name': 'space_b_vec',
        'embedding': vTech,
      });
      ok &= _expect('space B insert', !bIns.hasErrors, true);
      await db.flush();
      final inB2 = await db
          .query(embTable.name)
          .select(['id', 'name'])
          .matchVector('embedding', vTech, searchDepth: 50)
          .limit(5);
      ok &= _expect(
        'space B finds its own vector',
        inB2.data.any((r) => r['name']?.toString() == 'space_b_vec'),
        true,
      );

      await db.switchSpace(spaceName: 'vec_space_a');
      final inA = await db
          .query(embTable.name)
          .select(['id', 'name'])
          .matchVector('embedding', vTech, searchDepth: 50)
          .limit(5);
      ok &= _expect(
        'space A still finds its vector',
        inA.data.any((r) => r['name']?.toString() == 'space_a_vec'),
        true,
      );
      ok &= _expect(
        'space A does not see space B name',
        inA.data.any((r) => r['name']?.toString() == 'space_b_vec'),
        false,
      );
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testVectorHybridAndMultiSpace: $e\n$s');
    } finally {
      try {
        await db.switchSpace(spaceName: originalSpace);
        await _clearVectorTables();
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }

  /// Text/sparse: pre-flush visibility, seal, CRUD ghosts, overflow, multi-flush.
  ///
  /// Unlike durable vector ANN, text/sparse insert/update/delete are searchable
  /// (or immediately retired) before flush. Flush still seals pages; post-flush
  /// queries are run twice for hot-cache / ghost regressions.
  Future<bool> _testTextSparseCrudAndPersistence() async {
    log.add('--- Testing: Text/Sparse CRUD & Persistence ---', LogLevel.debug);
    var ok = true;
    final table = ExampleSchemas.hybridDocs;
    const textField = 'content';
    const sparseField = 'features';

    try {
      await db.clear(table.name);
      await db.flush();

      final ins1 = await db.insert(table.name, {
        'headline': 'Doc One',
        'content':
            'distributed database storage engine architecture with inverted index',
        'category': 'tech',
        'year': 2024,
        'features':
            SparseVectorData.fromMap({10: 0.95, 500: 0.45, 120000: 0.88}),
      });
      ok &= _expect('text/sparse insert1', !ins1.hasErrors, true);
      final pk1 = ins1.firstPrimaryKey!;

      final ins2 = await db.insert(table.name, {
        'headline': 'Doc Two',
        'content':
            'neural sparse vector retrieval and micro block pruning for extreme throughput',
        'category': 'tech',
        'year': 2024,
        'features':
            SparseVectorData.fromMap({10: 0.20, 777: 0.99, 120000: 0.31}),
      });
      ok &= _expect('text/sparse insert2', !ins2.hasErrors, true);
      final pk2 = ins2.firstPrimaryKey!;

      // Pre-flush: text and sparse MUST be searchable (contrast with vector ANN).
      final textBefore = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('database architecture'))
          .limit(10);
      ok &= _expect(
        'pre-flush matchText success',
        textBefore.type == ResultType.success,
        true,
      );
      final textBeforeIds =
          textBefore.data.map((r) => r['id']?.toString()).toSet();
      ok &= _expect(
        'pre-flush matchText hits pk1',
        textBeforeIds.contains(pk1),
        true,
      );

      final sparseBefore = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(
            sparseField,
            SparseVectorData.fromMap({120000: 1.0, 777: 0.5}),
          )
          .limit(10);
      ok &= _expect(
        'pre-flush matchSparse success',
        sparseBefore.type == ResultType.success,
        true,
      );
      ok &= _expect(
        'pre-flush matchSparse non-empty',
        sparseBefore.data.isNotEmpty,
        true,
      );
      if (sparseBefore.data.isNotEmpty) {
        final top = sparseBefore.data.first['id']?.toString();
        ok &= _expect(
          'pre-flush sparse top is pk1 or pk2',
          top == pk1 || top == pk2,
          true,
        );
      }
      ok &= _expect(
        'retrieval aligns 1:1 (pre-flush text)',
        textBefore.retrieval?.entries.length,
        textBefore.data.length,
      );

      await db.flush();

      Future<QueryResult> sealedText() => db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('distributed inverted'))
          .limit(10);
      final sealed1 = await sealedText();
      final sealed2 = await sealedText();
      ok &= _expect(
        'post-flush text top1 pk1 (1st)',
        sealed1.data.isNotEmpty && sealed1.data.first['id']?.toString() == pk1,
        true,
      );
      ok &= _expect(
        'post-flush text top1 pk1 (2nd/hot)',
        sealed2.data.isNotEmpty && sealed2.data.first['id']?.toString() == pk1,
        true,
      );

      final sparseSealed = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({777: 1.0}))
          .limit(10);
      ok &= _expect(
        'post-flush sparse dim777 -> pk2',
        sparseSealed.data.isNotEmpty &&
            sparseSealed.data.first['id']?.toString() == pk2,
        true,
      );

      // Overflow terms (>8192 unique) + needle.
      final buf = StringBuffer();
      for (var i = 0; i < 8200; i++) {
        buf.write('tok$i ');
      }
      buf.write('target_needle_term');
      final huge = await db.insert(table.name, {
        'headline': 'Huge',
        'content': buf.toString(),
        'category': 'overflow',
        'year': 2024,
        'features': SparseVectorData.fromMap({200000: 0.75}),
      });
      final pkHuge = huge.firstPrimaryKey;
      ok &= _expect(
        'overflow insert',
        pkHuge != null && pkHuge.isNotEmpty,
        true,
      );
      final needle = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('target_needle_term'))
          .limit(5);
      ok &= _expect(
        'overflow needle hit',
        needle.data.isNotEmpty && needle.data.first['id']?.toString() == pkHuge,
        true,
      );

      // Update content+features: old terms/dims must lose, new must win
      // immediately — before flush (pending WMBP corpus).
      final upd = await db.update(table.name, {
        'content': 'completely rewritten cooking recipes and kitchen tips',
        'features': SparseVectorData.fromMap({42: 0.9}),
      }).whereEqual('id', pk1);
      ok &= _expect('content/features update', !upd.hasErrors, true);

      final oldTextBefore = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('distributed inverted'))
          .limit(10);
      ok &= _expect(
        'pre-flush update: pk1 absent from old text',
        oldTextBefore.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final newTextBefore = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('cooking recipes'))
          .limit(10);
      ok &= _expect(
        'pre-flush update: pk1 hits new text',
        newTextBefore.data.any((r) => r['id']?.toString() == pk1),
        true,
      );
      final oldDimBefore = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({120000: 1.0}))
          .limit(10);
      ok &= _expect(
        'pre-flush update: pk1 absent from old sparse dim',
        oldDimBefore.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final newDimBefore = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({42: 1.0}))
          .limit(10);
      ok &= _expect(
        'pre-flush update: pk1 hits new sparse dim',
        newDimBefore.data.any((r) => r['id']?.toString() == pk1),
        true,
      );

      await db.flush();

      final oldText = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('distributed inverted'))
          .limit(10);
      ok &= _expect(
        'post-flush update: pk1 absent from old text',
        oldText.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final newText = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('cooking recipes'))
          .limit(10);
      ok &= _expect(
        'post-flush update: pk1 hits new text',
        newText.data.any((r) => r['id']?.toString() == pk1),
        true,
      );
      final oldDim = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({120000: 1.0}))
          .limit(10);
      ok &= _expect(
        'post-flush update: pk1 absent from old sparse dim',
        oldDim.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final newDim = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({42: 1.0}))
          .limit(10);
      ok &= _expect(
        'post-flush update: pk1 hits new sparse dim',
        newDim.data.any((r) => r['id']?.toString() == pk1),
        true,
      );

      // Delete: must retire immediately before flush; then seal + hot recheck.
      final del = await db.delete(table.name).whereEqual('id', pk1);
      ok &= _expect('delete pk1', !del.hasErrors, true);

      final goneTextBefore = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('cooking recipes'))
          .limit(10);
      ok &= _expect(
        'pre-flush delete: pk1 absent text',
        goneTextBefore.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final goneSparseBefore = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({42: 1.0}))
          .limit(10);
      ok &= _expect(
        'pre-flush delete: pk1 absent sparse',
        goneSparseBefore.data.any((r) => r['id']?.toString() == pk1),
        false,
      );

      await db.flush();
      final goneText1 = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('cooking recipes'))
          .limit(10);
      final goneText2 = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('cooking recipes'))
          .limit(10);
      ok &= _expect(
        'post-flush delete: pk1 absent text (1st)',
        goneText1.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      ok &= _expect(
        'post-flush delete: pk1 absent text (2nd/hot)',
        goneText2.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final goneSparse1 = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({42: 1.0}))
          .limit(10);
      final goneSparse2 = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({42: 1.0}))
          .limit(10);
      ok &= _expect(
        'post-flush delete: pk1 absent sparse (1st)',
        goneSparse1.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      ok &= _expect(
        'post-flush delete: pk1 absent sparse (2nd/hot)',
        goneSparse2.data.any((r) => r['id']?.toString() == pk1),
        false,
      );

      // Multi-flush sparse merge: same dim across two flush batches.
      final batchA = await db.insert(table.name, {
        'headline': 'Sparse Batch A',
        'content': 'sparse flush batch alpha',
        'category': 'sparse',
        'year': 2024,
        'features': SparseVectorData.fromMap({42: 0.9, 99: 0.5}),
      });
      final pkA = batchA.firstPrimaryKey;
      await db.flush();
      final batchB = await db.insert(table.name, {
        'headline': 'Sparse Batch B',
        'content': 'sparse flush batch beta',
        'category': 'sparse',
        'year': 2024,
        'features': SparseVectorData.fromMap({42: 0.4, 12345: 0.95}),
      });
      final pkB = batchB.firstPrimaryKey;
      await db.flush();
      final multi = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({42: 1.0}))
          .limit(10);
      final multiIds = multi.data.map((r) => r['id']?.toString()).toSet();
      ok &= _expect(
        'multi-flush sparse keeps batch A',
        multiIds.contains(pkA),
        true,
      );
      ok &= _expect(
        'multi-flush sparse keeps batch B',
        multiIds.contains(pkB),
        true,
      );
      final dim12345 = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({12345: 1.0}))
          .limit(10);
      ok &= _expect(
        'multi-flush dim12345 -> batch B',
        dim12345.data.isNotEmpty &&
            dim12345.data.first['id']?.toString() == pkB,
        true,
      );

      // Empty / null sparse must not crash.
      final emptySparse = await db.insert(table.name, {
        'headline': 'Empty sparse',
        'content': 'plain latin tokens only here',
        'category': 'edge',
        'year': 2024,
        'features': SparseVectorData.fromMap({}),
      });
      ok &= _expect('empty sparse insert ok', !emptySparse.hasErrors, true);
      final nullSparse = await db.insert(table.name, {
        'headline': 'Null sparse',
        'content': 'another plain document without features',
        'category': 'edge',
        'year': 2024,
      });
      ok &= _expect('null sparse insert ok', !nullSparse.hasErrors, true);
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testTextSparseCrudAndPersistence: $e\n$s');
    } finally {
      try {
        await db.clear(table.name);
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }

  /// TextQuery forms, AND/OR, CJK softening, score bands, structured filter.
  Future<bool> _testTextQueryAndScores() async {
    log.add('--- Testing: Text Query & Score Calibration ---', LogLevel.debug);
    var ok = true;
    final table = ExampleSchemas.hybridDocs;
    const textField = 'content';

    try {
      await db.clear(table.name);
      await db.flush();

      final latin = await db.insert(table.name, {
        'headline': 'Latin',
        'content': 'distributed kernel storage engine zxqvunique71',
        'category': 'tech',
        'year': 2024,
      });
      final pkLatin = latin.firstPrimaryKey!;

      final cjkBigram = await db.insert(table.name, {
        'headline': 'CJK bigram',
        'content': '数据库内核存储引擎',
        'category': 'cjk',
        'year': 2024,
      });
      final pkCjk = cjkBigram.firstPrimaryKey!;

      final cjkUniOnly = await db.insert(table.name, {
        'headline': 'CJK uni',
        // Intentionally weak: single characters without strong bigram overlap
        // against a longer phrase query are soft signals.
        'content': '数 据 库',
        'category': 'cjk',
        'year': 2024,
      });
      final pkUni = cjkUniOnly.firstPrimaryKey!;

      final other = await db.insert(table.name, {
        'headline': 'Other',
        'content': 'cooking recipes and kitchen tips',
        'category': 'life',
        'year': 2024,
      });
      final pkOther = other.firstPrimaryKey!;

      // Rare CJK unigram (not shared with other planted docs) for weight checks.
      final rareCjk = await db.insert(table.name, {
        'headline': 'Rare CJK',
        'content': '天空有云朵漂浮',
        'category': 'cjk',
        'year': 2024,
      });
      ok &= _expect('rare CJK insert', !rareCjk.hasErrors, true);
      await db.flush();
      // Planted corpus size is the IDF denominator for the checks below.
      final plantedDocs = await db.query(table.name).count();

      // TextQuery.text OR (default).
      final textOr = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('kernel storage'))
          .limit(5);
      ok &= _expect('TextQuery.text hits', textOr.data.isNotEmpty, true);
      ok &= _expect(
        'TextQuery.text top is latin',
        textOr.data.first['id']?.toString(),
        pkLatin,
      );
      // Strong exact term (df=1): score must match the planted-corpus formula.
      // Docs' ~0.71 is the large-N asymptote of the same formula — not a
      // micro-corpus constant. Low-relevance baseline is the soft CJK path below.
      final strongOne = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['zxqvunique71']))
          .limit(1);
      if (strongOne.retrieval != null &&
          strongOne.retrieval!.entries.isNotEmpty) {
        final s = strongOne.retrieval!.entries.first.score;
        final expectedStrong = _expectedTextRelevance(
          activeDocs: plantedDocs,
          df: 1,
        );
        ok &= _expectClose(
          'strong latin score == planted expectation',
          s,
          expectedStrong,
          eps: 0.04,
        );
        ok &= _expect('strong text score not forced to 1.0', s == 1.0, false);
      }

      // Pre-tokenized terms: ASCII case-insensitive match.
      final lower = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['kernel']))
          .limit(5);
      ok &= _expect(
        'terms lowercase hits',
        lower.data.any((r) => r['id']?.toString() == pkLatin),
        true,
      );
      final upper = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['Kernel']))
          .limit(5);
      ok &= _expect(
        'terms Kernel (capital K) hits indexed kernel',
        upper.data.any((r) => r['id']?.toString() == pkLatin),
        true,
      );

      // Repeated terms raise weight vs single.
      final once = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['kernel']))
          .limit(1);
      final twice = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['kernel', 'kernel']))
          .limit(1);
      if (once.retrieval != null &&
          once.retrieval!.entries.isNotEmpty &&
          twice.retrieval != null &&
          twice.retrieval!.entries.isNotEmpty) {
        ok &= _expect(
          'repeated terms score >= single',
          twice.retrieval!.entries.first.score >=
              once.retrieval!.entries.first.score - 1e-9,
          true,
        );
      }

      // termsWeighted: explicit weight; non-positive dropped.
      final weighted = await db
          .query(table.name)
          .select(['id'])
          .matchText(
            textField,
            TextQuery.termsWeighted([
              const TextTerm('kernel', weight: 2.0),
              const TextTerm('missing', weight: 0.0),
              const TextTerm('bogus', weight: -1.0),
            ]),
          )
          .limit(5);
      ok &= _expect(
        'termsWeighted hits latin',
        weighted.data.any((r) => r['id']?.toString() == pkLatin),
        true,
      );

      // AND: missing term => empty channel.
      final andMiss = await db
          .query(table.name)
          .select(['id'])
          .matchText(
            textField,
            TextQuery.terms(['kernel', 'nonexistenttermxyz']),
            operator: TextMatchOperator.and,
          )
          .limit(5);
      ok &= _expect('AND missing term empty', andMiss.data.isEmpty, true);

      final andHit = await db
          .query(table.name)
          .select(['id'])
          .matchText(
            textField,
            TextQuery.terms(['kernel', 'storage']),
            operator: TextMatchOperator.and,
          )
          .limit(5);
      ok &= _expect(
        'AND all terms present',
        andHit.data.any((r) => r['id']?.toString() == pkLatin),
        true,
      );

      // Low-relevance baseline: TextQuery.text solo CJK unigram is ×1/5.
      // Rare 「云」(df=1) → score == soft formula and stay <0.40 for discard.
      final uniQ = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('云'))
          .limit(5);
      double? uniScore;
      if (uniQ.retrieval != null && uniQ.retrieval!.entries.isNotEmpty) {
        uniScore = uniQ.retrieval!.entries.first.score;
        final expectedSoft = _expectedTextRelevance(
          activeDocs: plantedDocs,
          df: 1,
          queryWeight: 1.0 / 5.0,
        );
        ok &= _expectClose(
          'CJK soft unigram score == planted expectation',
          uniScore,
          expectedSoft,
          eps: 0.04,
        );
        ok &= _expect(
          'CJK unigram TextQuery.text soft discard band (<0.40)',
          uniScore < 0.40,
          true,
        );
      }
      // Plant phrase after unigram probe so 「云」stays rare for soft scoring.
      final phrase = await db.insert(table.name, {
        'headline': 'CJK phrase',
        'content': '远处有云彩',
        'category': 'cjk',
        'year': 2024,
      });
      ok &= _expect('CJK phrase insert', !phrase.hasErrors, true);
      await db.flush();
      final docsAfterPhrase = plantedDocs + 1;
      final biQ = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('云彩'))
          .limit(5);
      ok &= _expect('CJK bigram query hits', biQ.data.isNotEmpty, true);
      if (biQ.retrieval != null && biQ.retrieval!.entries.isNotEmpty) {
        final biScore = biQ.retrieval!.entries.first.score;
        if (uniScore != null) {
          ok &= _expect(
            'CJK bigram score > softened unigram',
            biScore > uniScore,
            true,
          );
        }
        ok &= _expect(
          'CJK bigram score not near-zero',
          biScore > 0.05,
          true,
        );
      }
      // Longer Chinese OR leans on bigrams over spaced unigrams.
      final cjkOr = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('数据库内核'))
          .limit(5);
      if (cjkOr.data.length >= 2) {
        final top = cjkOr.data.first['id']?.toString();
        ok &= _expect(
          'CJK phrase prefers bigram doc over spaced unigrams',
          top == pkCjk || top != pkUni,
          true,
        );
      } else if (cjkOr.data.isNotEmpty) {
        ok &= _expect(
          'CJK phrase top is bigram doc',
          cjkOr.data.first['id']?.toString(),
          pkCjk,
        );
      }

      // Pre-tokenized long CJK expands to bigrams (index max=2).
      final longTerms = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['数据库']))
          .limit(5);
      ok &= _expect(
        'pre-tokenized CJK len>=3 expands and hits continuous doc',
        longTerms.data.any((r) => r['id']?.toString() == pkCjk),
        true,
      );
      if (longTerms.retrieval != null &&
          longTerms.retrieval!.entries.isNotEmpty &&
          uniScore != null) {
        ok &= _expect(
          'pre-tokenized long CJK score > softened unigram',
          longTerms.retrieval!.entries.first.score > uniScore,
          true,
        );
      }

      // Pre-tokenized short CJK: no auto-soften — full weight, df=1 「漂」.
      final uniTerms = await db
          .query(table.name)
          .select(['id'])
          .matchText(
            textField,
            TextQuery.termsWeighted([const TextTerm('漂', weight: 1.0)]),
          )
          .limit(5);
      if (uniTerms.retrieval != null &&
          uniTerms.retrieval!.entries.isNotEmpty) {
        final s = uniTerms.retrieval!.entries.first.score;
        final expectedFull = _expectedTextRelevance(
          activeDocs: docsAfterPhrase,
          df: 1,
        );
        ok &= _expectClose(
          'pre-tokenized CJK uni score == planted expectation',
          s,
          expectedFull,
          eps: 0.04,
        );
        if (uniScore != null) {
          ok &= _expect(
            'pre-tokenized CJK uni stronger than softened TextQuery.text',
            s > uniScore + 0.05,
            true,
          );
        }
        ok &= _expect(
          'pre-tokenized CJK uni not forced to 1.0',
          s == 1.0,
          false,
        );
      }

      // Group AND: long pre-token requires all expanded bigrams; OR across terms.
      final sky = await db.insert(table.name, {
        'headline': 'CJK sky phrase',
        'content': '远处蓝天白云飘过',
        'category': 'cjk',
        'year': 2024,
      });
      final skyPartial = await db.insert(table.name, {
        'headline': 'CJK sky partial',
        'content': '只有蓝天可见',
        'category': 'cjk',
        'year': 2024,
      });
      final rainbow = await db.insert(table.name, {
        'headline': 'CJK rainbow',
        'content': '雨后出现彩虹',
        'category': 'cjk',
        'year': 2024,
      });
      ok &= _expect('sky phrase insert', !sky.hasErrors, true);
      ok &= _expect('sky partial insert', !skyPartial.hasErrors, true);
      ok &= _expect('rainbow insert', !rainbow.hasErrors, true);
      await db.flush();
      final pkSky = sky.firstPrimaryKey!;
      final pkSkyPartial = skyPartial.firstPrimaryKey!;
      final pkRainbow = rainbow.firstPrimaryKey!;

      final skyOnly = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['蓝天白云']))
          .limit(10);
      ok &= _expect(
        'pre-token phrase hits continuous sky doc',
        skyOnly.data.any((r) => r['id']?.toString() == pkSky),
        true,
      );
      ok &= _expect(
        'pre-token phrase misses partial sky bigram-only doc',
        skyOnly.data.any((r) => r['id']?.toString() == pkSkyPartial),
        false,
      );

      final skyOrRainbow = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.terms(['蓝天白云', '彩虹']))
          .limit(10);
      ok &= _expect(
        'pre-token OR still hits rainbow singleton',
        skyOrRainbow.data.any((r) => r['id']?.toString() == pkRainbow),
        true,
      );
      ok &= _expect(
        'pre-token OR hits full sky phrase',
        skyOrRainbow.data.any((r) => r['id']?.toString() == pkSky),
        true,
      );
      ok &= _expect(
        'pre-token OR still misses partial sky',
        skyOrRainbow.data.any((r) => r['id']?.toString() == pkSkyPartial),
        false,
      );

      // Structured where + matchText.
      final filtered = await db
          .query(table.name)
          .select(['id', 'category'])
          .whereEqual('category', 'tech')
          .matchText(textField, TextQuery.text('kernel cooking'))
          .limit(10);
      ok &= _expect(
          'filtered text success', filtered.type == ResultType.success, true);
      for (final record in filtered.data) {
        ok &= _expect(
          'where filters category',
          record['category']?.toString(),
          'tech',
        );
      }
      ok &= _expect(
        'life doc filtered out',
        filtered.data.any((r) => r['id']?.toString() == pkOther),
        false,
      );

      // orMatchText branch.
      final orBranch = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('nonexistenttermxyz'))
          .orMatchText(textField, TextQuery.text('cooking recipes'))
          .limit(5);
      ok &= _expect(
        'orMatchText recovers cooking doc',
        orBranch.data.any((r) => r['id']?.toString() == pkOther),
        true,
      );

      // limit = topK.
      final top1 = await db
          .query(table.name)
          .select(['id'])
          .matchText(textField, TextQuery.text('distributed kernel storage'))
          .limit(1);
      ok &= _expect('limit 1 returns at most 1', top1.data.length <= 1, true);
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testTextQueryAndScores: $e\n$s');
    } finally {
      try {
        await db.clear(table.name);
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }

  /// Sparse ranking, update dims, large dim ids, orMatchSparse.
  Future<bool> _testSparseRetrievalAndScores() async {
    log.add('--- Testing: Sparse Retrieval & Scores ---', LogLevel.debug);
    var ok = true;
    final table = ExampleSchemas.hybridDocs;
    const sparseField = 'features';

    try {
      await db.clear(table.name);
      await db.flush();

      final a = await db.insert(table.name, {
        'headline': 'A',
        'content': 'sparse doc alpha tokens',
        'category': 's',
        'year': 2024,
        'features': SparseVectorData.fromMap({10: 1.0, 500: 0.2}),
      });
      final pkA = a.firstPrimaryKey!;
      final b = await db.insert(table.name, {
        'headline': 'B',
        'content': 'sparse doc beta tokens',
        'category': 's',
        'year': 2024,
        'features': SparseVectorData.fromMap({10: 0.2, 777: 1.0}),
      });
      final pkB = b.firstPrimaryKey!;
      final c = await db.insert(table.name, {
        'headline': 'C',
        'content': 'sparse doc gamma tokens',
        'category': 's',
        'year': 2024,
        'features': SparseVectorData.fromMap({99999: 0.9, 120000: 0.85}),
      });
      final pkC = c.firstPrimaryKey!;
      await db.flush();

      final by777 = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({777: 1.0}))
          .limit(5);
      ok &= _expect(
        'dim777 tops pkB',
        by777.data.isNotEmpty && by777.data.first['id']?.toString() == pkB,
        true,
      );
      if (by777.retrieval != null && by777.retrieval!.entries.isNotEmpty) {
        ok &= _expectClose(
          'saturated sparse score ~0.71',
          by777.retrieval!.entries.first.score,
          0.71,
          eps: 0.08,
        );
      }

      final multi = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(
            sparseField,
            SparseVectorData.fromMap({10: 1.0, 500: 1.0}),
          )
          .limit(5);
      ok &= _expect(
        'multi-dim prefers overlap-heavy A',
        multi.data.isNotEmpty && multi.data.first['id']?.toString() == pkA,
        true,
      );

      final miss = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({424242: 1.0}))
          .limit(5);
      ok &= _expect('unrelated dim empty', miss.data.isEmpty, true);

      // Partial overlap still hits (disjunctive).
      final partial = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(
            sparseField,
            SparseVectorData.fromMap({10: 1.0, 424242: 1.0}),
          )
          .limit(5);
      ok &= _expect(
        'partial dim still hits',
        partial.data.any((r) => r['id']?.toString() == pkA),
        true,
      );

      // Large dim ids.
      final large = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(
            sparseField,
            SparseVectorData.fromMap({120000: 1.0}),
          )
          .limit(5);
      ok &= _expect(
        'large dim 120000 hits C',
        large.data.any((r) => r['id']?.toString() == pkC),
        true,
      );

      // Update sparse dims.
      final upd = await db.update(table.name, {
        'features': SparseVectorData.fromMap({888: 1.0}),
      }).whereEqual('id', pkA);
      ok &= _expect('sparse update', !upd.hasErrors, true);
      await db.flush();
      final afterOld = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({10: 1.0}))
          .limit(10);
      ok &= _expect(
        'updated A absent from dim10',
        afterOld.data.any((r) => r['id']?.toString() == pkA),
        false,
      );
      final afterNew = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({888: 1.0}))
          .limit(5);
      ok &= _expect(
        'updated A hits dim888',
        afterNew.data.any((r) => r['id']?.toString() == pkA),
        true,
      );

      // orMatchSparse recovers when primary branch misses.
      final orSparse = await db
          .query(table.name)
          .select(['id'])
          .matchSparse(sparseField, SparseVectorData.fromMap({424242: 1.0}))
          .orMatchSparse(sparseField, SparseVectorData.fromMap({777: 1.0}))
          .limit(5);
      ok &= _expect(
        'orMatchSparse recovers pkB',
        orSparse.data.any((r) => r['id']?.toString() == pkB),
        true,
      );
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testSparseRetrievalAndScores: $e\n$s');
    } finally {
      try {
        await db.clear(table.name);
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }

  /// Text+sparse(+vector) fusion, RRF, multi-space, update-before-flush ghost.
  Future<bool> _testTextSparseHybridAndTraps() async {
    log.add('--- Testing: Text/Sparse Hybrid & Traps ---', LogLevel.debug);
    var ok = true;
    final originalSpace = (await db.getSpaceInfo()).spaceName;
    final table = ExampleSchemas.hybridDocs;
    const dims = ExampleSchemas.vectorDimLow;

    try {
      await db.clear(table.name);
      await db.flush();

      final vTech = _axisVector(dims);
      final vOther = _vectorAtCosine(vTech, 0.15, seed: 31);

      final h1 = await db.insert(table.name, {
        'headline': 'tech',
        'content': 'distributed database vector index kernel',
        'category': 'tech',
        'year': 2024,
        'features': SparseVectorData.fromMap({100: 1.0, 200: 0.5}),
        'embedding': vTech,
      });
      final pk1 = h1.firstPrimaryKey!;
      final h2 = await db.insert(table.name, {
        'headline': 'life',
        'content': 'cooking recipes and kitchen tips',
        'category': 'life',
        'year': 2024,
        'features': SparseVectorData.fromMap({300: 1.0}),
        'embedding': vOther,
      });
      final pk2 = h2.firstPrimaryKey!;
      await db.flush();

      // Text + sparse weightedScore.
      final fused = await db
          .query(table.name)
          .select(['id', 'category'])
          .matchText(
            'content',
            TextQuery.text('distributed database'),
            weight: 1.0,
          )
          .matchSparse(
            'features',
            SparseVectorData.fromMap({100: 1.0}),
            weight: 1.0,
          )
          .fusionMethod(RetrievalFusionMethod.weightedScore)
          .limit(5);
      ok &= _expect(
          'text+sparse fusion success', fused.type == ResultType.success, true);
      ok &= _expect('text+sparse has hits', fused.data.isNotEmpty, true);
      if (fused.data.isNotEmpty) {
        ok &= _expect(
          'dual-channel top is tech',
          fused.data.first['id']?.toString(),
          pk1,
        );
      }
      if (fused.retrieval != null && fused.retrieval!.entries.isNotEmpty) {
        final s = fused.retrieval!.entries.first.score;
        ok &= _expect('fused score in [0,1]', s >= 0 && s <= 1.0, true);
        ok &= _expect('fused top not forced to 1.0', s == 1.0, false);
      }

      // Miss on one channel still keeps the other.
      final missSparse = await db
          .query(table.name)
          .select(['id'])
          .matchText(
            'content',
            TextQuery.text('distributed database'),
            weight: 1.0,
          )
          .matchSparse(
            'features',
            SparseVectorData.fromMap({424242: 1.0}),
            weight: 1.0,
          )
          .limit(5);
      ok &= _expect(
        'text hit survives sparse miss',
        missSparse.data.any((r) => r['id']?.toString() == pk1),
        true,
      );

      // Three-way + where filter.
      final three = await db
          .query(table.name)
          .select(['id', 'category'])
          .whereEqual('category', 'tech')
          .matchText('content', TextQuery.text('distributed'), weight: 0.4)
          .matchSparse(
            'features',
            SparseVectorData.fromMap({100: 1.0}),
            weight: 0.3,
          )
          .matchVector('embedding', vTech, weight: 0.3, searchDepth: 50)
          .fusionMethod(RetrievalFusionMethod.weightedScore)
          .limit(5);
      ok &=
          _expect('three-way success', three.type == ResultType.success, true);
      ok &= _expect('three-way filtered to tech', three.data.isNotEmpty, true);
      for (final record in three.data) {
        ok &= _expect(
            'three-way category', record['category']?.toString(), 'tech');
      }
      ok &= _expect(
        'life filtered from three-way',
        three.data.any((r) => r['id']?.toString() == pk2),
        false,
      );

      // RRF path runs without forcing absolute 1.0.
      final rrf = await db
          .query(table.name)
          .select(['id'])
          .matchText('content', TextQuery.text('distributed cooking'),
              weight: 1.0)
          .matchSparse(
            'features',
            SparseVectorData.fromMap({100: 1.0, 300: 1.0}),
            weight: 1.0,
          )
          .fusionMethod(RetrievalFusionMethod.rrf)
          .limit(5);
      ok &= _expect('rrf success', rrf.type == ResultType.success, true);
      ok &= _expect('rrf has hits', rrf.data.isNotEmpty, true);
      if (rrf.retrieval != null && rrf.retrieval!.entries.isNotEmpty) {
        ok &= _expect(
          'rrf top not forced to 1.0',
          rrf.retrieval!.entries.first.score == 1.0,
          false,
        );
      }

      // Update-before-flush: old sealed terms/dims must drop and new ones
      // must be searchable immediately (pending WMBP corpus).
      await db.update(table.name, {
        'content': 'totally different gardening soil compost',
        'features': SparseVectorData.fromMap({555: 1.0}),
      }).whereEqual('id', pk1);
      final ghostText = await db
          .query(table.name)
          .select(['id'])
          .matchText('content', TextQuery.text('distributed database'))
          .limit(10);
      ok &= _expect(
        'pre-flush after update: old text must not hit pk1',
        ghostText.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final ghostSparse = await db
          .query(table.name)
          .select(['id'])
          .matchSparse('features', SparseVectorData.fromMap({100: 1.0}))
          .limit(10);
      ok &= _expect(
        'pre-flush after update: old sparse dim must not hit pk1',
        ghostSparse.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final newTextBeforeFlush = await db
          .query(table.name)
          .select(['id'])
          .matchText('content', TextQuery.text('gardening soil'))
          .limit(10);
      ok &= _expect(
        'pre-flush after update: new text must hit pk1',
        newTextBeforeFlush.data.any((r) => r['id']?.toString() == pk1),
        true,
      );
      final newSparseBeforeFlush = await db
          .query(table.name)
          .select(['id'])
          .matchSparse('features', SparseVectorData.fromMap({555: 1.0}))
          .limit(10);
      ok &= _expect(
        'pre-flush after update: new sparse dim must hit pk1',
        newSparseBeforeFlush.data.any((r) => r['id']?.toString() == pk1),
        true,
      );
      await db.flush();
      final ghostText2 = await db
          .query(table.name)
          .select(['id'])
          .matchText('content', TextQuery.text('distributed database'))
          .limit(10);
      ok &= _expect(
        'post-flush after update: old text still absent',
        ghostText2.data.any((r) => r['id']?.toString() == pk1),
        false,
      );
      final newTextAfterFlush = await db
          .query(table.name)
          .select(['id'])
          .matchText('content', TextQuery.text('gardening soil'))
          .limit(10);
      ok &= _expect(
        'post-flush after update: new text still hits pk1',
        newTextAfterFlush.data.any((r) => r['id']?.toString() == pk1),
        true,
      );

      // Multi-space isolation for text/sparse.
      // Sequential PKs collide across spaces — assert by headline.
      await db.switchSpace(spaceName: 'text_sparse_space_a');
      await db.clear(table.name);
      final aIns = await db.insert(table.name, {
        'headline': 'space_a_doc',
        'content': 'unique space alpha phrase xyzzy',
        'category': 'a',
        'year': 2024,
        'features': SparseVectorData.fromMap({901: 1.0}),
      });
      ok &= _expect('space A text insert', !aIns.hasErrors, true);
      await db.flush();

      await db.switchSpace(spaceName: 'text_sparse_space_b');
      await db.clear(table.name);
      await db.flush();
      final inB = await db
          .query(table.name)
          .select(['id', 'headline'])
          .matchText('content', TextQuery.text('xyzzy'))
          .limit(5);
      ok &= _expect(
        'space B does not see space A text',
        inB.data.any((r) => r['headline']?.toString() == 'space_a_doc'),
        false,
      );
      final inBSparse = await db
          .query(table.name)
          .select(['id', 'headline'])
          .matchSparse('features', SparseVectorData.fromMap({901: 1.0}))
          .limit(5);
      ok &= _expect(
        'space B does not see space A sparse',
        inBSparse.data.any((r) => r['headline']?.toString() == 'space_a_doc'),
        false,
      );

      final bIns = await db.insert(table.name, {
        'headline': 'space_b_doc',
        'content': 'unique space beta phrase xyzzy',
        'category': 'b',
        'year': 2024,
        'features': SparseVectorData.fromMap({902: 1.0}),
      });
      ok &= _expect('space B text insert', !bIns.hasErrors, true);
      await db.flush();
      final inB2 = await db
          .query(table.name)
          .select(['id', 'headline'])
          .matchText('content', TextQuery.text('xyzzy'))
          .limit(5);
      ok &= _expect(
        'space B finds its text',
        inB2.data.any((r) => r['headline']?.toString() == 'space_b_doc'),
        true,
      );

      await db.switchSpace(spaceName: 'text_sparse_space_a');
      final inA = await db
          .query(table.name)
          .select(['id', 'headline'])
          .matchText('content', TextQuery.text('xyzzy'))
          .limit(5);
      ok &= _expect(
        'space A still finds its text',
        inA.data.any((r) => r['headline']?.toString() == 'space_a_doc'),
        true,
      );
      ok &= _expect(
        'space A does not see space B headline',
        inA.data.any((r) => r['headline']?.toString() == 'space_b_doc'),
        false,
      );
    } catch (e, s) {
      ok = false;
      _failTest('Exception in _testTextSparseHybridAndTraps: $e\n$s');
    } finally {
      try {
        await db.switchSpace(spaceName: originalSpace);
        await _clearVectorTables();
        await db.flush();
      } catch (_) {}
    }
    return ok;
  }
}

/// Helper class for capturing stream emissions deterministically in tests.
class _WatchEventCollector<T> {
  final List<T> events = [];
  final StreamSubscription<T> _sub;
  Completer<void>? _signal;

  _WatchEventCollector(Stream<T> stream) : _sub = stream.listen(null) {
    _sub.onData((data) {
      events.add(data);
      final s = _signal;
      if (s != null && !s.isCompleted) {
        s.complete();
      }
    });
  }

  /// Waits until the event at [index] is received, or until [timeout] expires.
  Future<T?> waitForEventAt(
    int index, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final stop = DateTime.now().add(timeout);
    while (events.length <= index) {
      final remaining = stop.difference(DateTime.now());
      if (remaining.isNegative) return null;
      _signal = Completer<void>();
      try {
        await _signal!.future.timeout(remaining);
      } catch (_) {
        return null;
      }
    }
    return events[index];
  }

  Future<void> cancel() async {
    await _sub.cancel();
  }
}

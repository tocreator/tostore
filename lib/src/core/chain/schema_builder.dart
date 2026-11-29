import '../../handler/platform_handler.dart';
import '../../interface/future_builder_mixin.dart';
import '../../model/db_exception.dart';
import '../../model/migration_task.dart';
import '../../model/migration_write_mode.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/schema_update_result.dart';
import '../../model/table_identity.dart';
import '../../model/table_schema.dart';
import '../engine/data_store_impl.dart';

/// Schema builder for chain operations
class SchemaBuilder with FutureBuilderMixin<SchemaUpdateResult> {
  final DataStoreImpl _dataStore;
  final String _tableName;
  final List<MigrationOperation> _operations = [];
  bool _allowAfterDataMigration = false;

  SchemaBuilder(this._dataStore, this._tableName);

  /// Add field to table
  SchemaBuilder addField(
    String name, {
    required DataType type,
    bool? nullable,
    dynamic defaultValue,
    bool? unique,
    int? maxLength,
    int? minLength,
    num? minValue,
    num? maxValue,
    String? comment,
    DefaultValueType? defaultValueType,
    VectorFieldConfig? vectorConfig,
  }) {
    _operations.add(MigrationOperation(
      type: MigrationType.addField,
      field: FieldSchema(
        name: name,
        type: type,
        nullable: nullable ?? true,
        defaultValue: defaultValue,
        unique: unique ?? false,
        maxLength: maxLength,
        minLength: minLength,
        minValue: minValue,
        maxValue: maxValue,
        comment: comment,
        defaultValueType: defaultValueType ?? DefaultValueType.none,
        vectorConfig: vectorConfig,
      ),
    ));
    return this;
  }

  /// Remove field from table
  SchemaBuilder removeField(String fieldName) {
    _operations.add(MigrationOperation(
      type: MigrationType.removeField,
      fieldName: fieldName,
    ));
    return this;
  }

  /// Rename field
  SchemaBuilder renameField(String oldName, String newName) {
    _operations.add(MigrationOperation(
      type: MigrationType.renameField,
      fieldName: oldName,
      newName: newName,
    ));
    return this;
  }

  /// Modify field
  SchemaBuilder modifyField(
    String fieldName, {
    DataType? type,
    bool? nullable,
    dynamic defaultValue,
    bool? unique,
    int? maxLength,
    int? minLength,
    num? minValue,
    num? maxValue,
    String? comment,
    DefaultValueType? defaultValueType,
    VectorFieldConfig? vectorConfig,
  }) {
    _operations.add(MigrationOperation(
      type: MigrationType.modifyField,
      fieldName: fieldName,
      fieldUpdate: FieldSchemaUpdate(
        name: fieldName,
        type: type,
        nullable: nullable,
        defaultValue: defaultValue,
        unique: unique,
        comment: comment,
        minLength: minLength,
        maxLength: maxLength,
        minValue: minValue,
        maxValue: maxValue,
        defaultValueType: defaultValueType,
        vectorConfig: vectorConfig,
      ),
    ));
    return this;
  }

  /// Add index
  SchemaBuilder addIndex({
    required List<String> fields,
    String? indexName,
    bool? unique,
    IndexType type = IndexType.btree,
    VectorIndexConfig? vectorConfig,
    TextIndexConfig? textConfig,
  }) {
    if (fields.isEmpty) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devInvalidArgumentMissing,
          message:
              'Must provide at least one field to create an index on table "$_tableName".',
          parameterName: 'fields',
        ),
      ]);
    }
    if (type == IndexType.vector ||
        type == IndexType.text ||
        type == IndexType.sparse) {
      final kind = type == IndexType.vector
          ? 'Vector'
          : type == IndexType.text
              ? 'Text'
              : 'Sparse';
      if (fields.length != 1) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                '$kind index on table "$_tableName" can only be created on a single field, but ${fields.length} fields were specified (${fields.join(', ')}).',
            tableName: _tableName,
            field: fields.join(','),
            wrongValue: fields.length,
          ),
        ]);
      }
      if (unique == true) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message: '$kind index on table "$_tableName" cannot be unique.',
            tableName: _tableName,
            field: fields.first,
            wrongValue: true,
          ),
        ]);
      }
    }
    if (type == IndexType.vector) {
      _dataStore.requireVectorEngine(
        tableName: _tableName,
        indexName: indexName ?? fields.join('_'),
        operation: 'addIndex',
      );
    } else if (type == IndexType.text || type == IndexType.sparse) {
      _dataStore.requireWmbpEngine(
        tableName: _tableName,
        indexName: indexName ?? fields.join('_'),
        operation: 'addIndex',
      );
    }
    _operations.add(MigrationOperation(
      type: MigrationType.addIndex,
      index: IndexSchema(
        indexName: indexName,
        fields: fields,
        unique: unique ?? false,
        type: type,
        vectorConfig: vectorConfig,
        textConfig: textConfig,
      ),
    ));
    return this;
  }

  /// Remove index
  SchemaBuilder removeIndex({String? indexName, List<String>? fields}) {
    if (indexName == null && (fields == null || fields.isEmpty)) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devInvalidArgumentMissing,
          message:
              'Must provide either indexName or fields to remove an index from table "$_tableName".',
          parameterName: 'indexName/fields',
        ),
      ]);
    }

    _operations.add(MigrationOperation(
      type: MigrationType.removeIndex,
      indexName: indexName,
      fields: fields,
    ));
    return this;
  }

  /// Confirms that data migration is allowed to run after this schema change.
  SchemaBuilder allowAfterDataMigration() {
    _allowAfterDataMigration = true;
    return this;
  }

  /// Rename table
  SchemaBuilder renameTable(String newTableName) {
    _operations.add(MigrationOperation(
      type: MigrationType.renameTable,
      newTableName: newTableName,
    ));
    return this;
  }

  /// Set primary key config
  SchemaBuilder setPrimaryKeyConfig(PrimaryKeyConfig config) {
    _operations.add(MigrationOperation(
      type: MigrationType.setPrimaryKeyConfig,
      primaryKeyConfig: config,
    ));
    return this;
  }

  /// Rename the primary key field without changing its key generation type or ordering.
  SchemaBuilder renamePrimaryKey(String newName) {
    if (_operations
        .any((op) => op.type == MigrationType.promoteFieldToPrimaryKey)) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaPrimaryKey,
          message:
              'Cannot call renamePrimaryKey together with promoteFieldToPrimaryKey '
              'on table "$_tableName".',
          tableName: _tableName,
          field: newName,
        ),
      ]);
    }
    _operations.add(MigrationOperation(
      type: MigrationType.setPrimaryKeyConfig,
      newName: newName,
    ));
    return this;
  }

  /// Promote a unique non-null field to primary key via async shadow-table rewrite.
  ///
  /// Does not require [allowAfterDataMigration] -- promote itself declares data migration.
  /// Must not be combined with [setPrimaryKeyConfig] in the same builder chain.
  SchemaBuilder promoteFieldToPrimaryKey({
    required String sourceFieldName,
    String? targetPrimaryKeyName,
  }) {
    if (_operations.any((op) => op.type == MigrationType.setPrimaryKeyConfig)) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaPrimaryKey,
          message:
              'Cannot call promoteFieldToPrimaryKey together with setPrimaryKeyConfig '
              'on table "$_tableName".',
          tableName: _tableName,
          field: sourceFieldName,
        ),
      ]);
    }
    _operations.add(MigrationOperation(
      type: MigrationType.promoteFieldToPrimaryKey,
      fieldName: sourceFieldName,
      primaryKeyConfig: PrimaryKeyConfig(
        name: targetPrimaryKeyName ?? sourceFieldName,
        type: PrimaryKeyType.none,
      ),
      discardOldPrimaryKey: true,
    ));
    return this;
  }

  /// Set table-level TTL config
  SchemaBuilder setTtlConfig(TableTtlConfig config) {
    _operations.add(MigrationOperation(
      type: MigrationType.setTableTtlConfig,
      ttlConfig: config,
    ));
    return this;
  }

  /// Disable table-level TTL config
  SchemaBuilder disableTtl() {
    _operations.add(const MigrationOperation(
      type: MigrationType.setTableTtlConfig,
      ttlConfig: null,
    ));
    return this;
  }

  /// Set table-level capacity eviction config (FIFO/LRU)
  SchemaBuilder setCapacityConfig(TableCapacityConfig config) {
    _operations.add(MigrationOperation(
      type: MigrationType.setTableCapacityConfig,
      capacityConfig: config,
    ));
    return this;
  }

  /// Disable table-level capacity eviction config
  SchemaBuilder disableCapacity() {
    _operations.add(const MigrationOperation(
      type: MigrationType.setTableCapacityConfig,
      capacityConfig: null,
    ));
    return this;
  }

  /// Add foreign key to table
  SchemaBuilder addForeignKey({
    String? name,
    required List<String> fields,
    required String referencedTable,
    required List<String> referencedFields,
    ForeignKeyCascadeAction onDelete = ForeignKeyCascadeAction.restrict,
    ForeignKeyCascadeAction onUpdate = ForeignKeyCascadeAction.restrict,
    bool autoCreateIndex = true,
    bool enabled = true,
    String? comment,
  }) {
    _operations.add(MigrationOperation(
      type: MigrationType.addForeignKey,
      foreignKey: ForeignKeySchema(
        name: name,
        fields: fields,
        referencedTable: referencedTable,
        referencedFields: referencedFields,
        onDelete: onDelete,
        onUpdate: onUpdate,
        autoCreateIndex: autoCreateIndex,
        enabled: enabled,
        comment: comment,
      ),
    ));
    return this;
  }

  /// Remove foreign key from table
  SchemaBuilder removeForeignKey(String foreignKeyName) {
    _operations.add(MigrationOperation(
      type: MigrationType.removeForeignKey,
      foreignKeyName: foreignKeyName,
    ));
    return this;
  }

  /// Modify foreign key properties
  ///
  /// Note: Core definitions (fields, referencedTable, referencedFields) cannot be modified.
  /// If these need to change, remove the old foreign key and add a new one.
  ///
  /// The actual modification will be done in migration manager during execution,
  /// which will load the current schema and merge old FK with new properties.
  SchemaBuilder modifyForeignKey({
    required String foreignKeyName,
    ForeignKeyCascadeAction? onDelete,
    ForeignKeyCascadeAction? onUpdate,
    bool? enabled,
    bool? autoCreateIndex,
    String? comment,
  }) {
    // Store modification parameters - will be applied during migration execution
    // The migration manager will load the current schema and merge properties
    _operations.add(MigrationOperation(
      type: MigrationType.modifyForeignKey,
      foreignKeyName: foreignKeyName,
      // Note: The new foreign key will be constructed during execution
      // by loading current schema and merging old FK with new properties
      // We store a partial FK with only the properties to modify
      foreignKey: ForeignKeySchema(
        name: foreignKeyName, // Use name to identify the FK
        fields: [], // Will be filled from old FK during execution
        referencedTable: '', // Will be filled from old FK during execution
        referencedFields: [], // Will be filled from old FK during execution
        onDelete: onDelete ??
            ForeignKeyCascadeAction.restrict, // Use provided or default
        onUpdate: onUpdate ??
            ForeignKeyCascadeAction.restrict, // Use provided or default
        enabled: enabled ?? true, // Use provided or default
        autoCreateIndex: autoCreateIndex ?? true, // Use provided or default
        comment: comment, // Use provided or null
      ),
    ));
    return this;
  }

  /// Get future result - returns schema update result model
  @override
  Future<SchemaUpdateResult> get future async {
    SchemaUpdateResult result;
    try {
      final tableUid = await _dataStore.tableMetaManager
          ?.getUidByName(TableName(_tableName));
      if (tableUid == null) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devTableNotFound,
            message: 'Table $_tableName does not exist',
            tableName: _tableName,
          )
        ]);
      }
      final task = await _dataStore.migrationManager?.addMigrationTask(
        tableUid,
        _operations,
        startProcessing: true,
        allowAfterDataMigration: _allowAfterDataMigration,
      );

      if (task == null) {
        result = SchemaUpdateResult(
          validationStatuses: const [],
          taskId: null,
          estimateDuration: Duration.zero,
          writeMode: MigrationWriteMode.none,
        );
      } else {
        final derivedWriteMode = task.writeMode ?? MigrationWriteMode.none;
        final duration = task.estimateDuration ?? Duration.zero;

        result = SchemaUpdateResult(
          validationStatuses: const [],
          taskId: task.taskId,
          estimateDuration: duration,
          writeMode: derivedWriteMode,
        );
      }
    } on DbException catch (e) {
      result = SchemaUpdateResult(
        validationStatuses: e.statuses,
        taskId: null,
        estimateDuration: Duration.zero,
        writeMode: MigrationWriteMode.none,
      );
    } catch (e) {
      if (PlatformHandler.isDebug) {
        rethrow;
      }
      result = SchemaUpdateResult(
        validationStatuses: [
          GeneralStatus(
            type: ResultType.engError,
            message: e.toString(),
          )
        ],
        taskId: null,
        estimateDuration: Duration.zero,
        writeMode: MigrationWriteMode.none,
      );
    }

    DbException.checkDeveloperError(result);
    return result;
  }
}

import 'dart:convert';
import 'dart:math' show sqrt;
import 'dart:typed_data';

import '../core/query/value_matcher.dart';
import '../handler/logger.dart';
import '../handler/memcomparable.dart';
import '../handler/sha256.dart';
import 'db_exception.dart';
import 'global_config.dart';
import 'id_generator.dart';
import 'result_status.dart';
import 'result_type.dart';
import 'sparse_vector_data.dart';
import 'table_identity.dart';

/// table schema
class TableSchema {
  /// Internal prefix reserved for engine-level/system tables and fields.
  /// Business projects may use `system_` as a prefix; only `_system_` is treated
  /// as reserved by the engine.
  static const String internalSystemPrefix = '_system_';

  /// Internal virtual field name for TTL ingest-time source.
  /// Also used as FIFO capacity order when the primary key is not monotonic.
  static const String internalTtlIngestTsMsField = '_system_ingest_ts_ms';

  /// Table name
  final String name;

  /// Primary key configuration
  final PrimaryKeyConfig primaryKeyConfig;

  /// Field list
  final List<FieldSchema> fields;

  /// Index list
  final List<IndexSchema> indexes;

  /// Foreign key constraints list
  final List<ForeignKeySchema> foreignKeys;

  /// Whether it's a global table
  final bool isGlobal;

  /// Table unique identifier, used for rename detection
  final String? tableId;

  /// Stable internal unique identifier for routing and buffers
  final TableUid tableUid;

  /// Schema structure version tracking migration tasks
  final String? schemaVersion;

  /// Whether this is a system metadata table
  final bool isSystemTable;

  /// Table-level TTL config.
  /// - null: TTL disabled
  /// Prefer an explicit [TableTtlConfig.sourceField]. Omitting it (virtual
  /// `_system_ingest_ts_ms`) is grandfathered for online tables only.
  final TableTtlConfig? ttlConfig;

  /// Table-level capacity eviction config (FIFO/LRU).
  /// - null: capacity eviction disabled
  /// May be combined with [ttlConfig]; uses independent time fields.
  final TableCapacityConfig? capacityConfig;

  /// List of automatically generated / implicit indexes
  final List<IndexSchema>? autoIndexes;

  // Public constructor
  const TableSchema({
    required this.name,
    required this.primaryKeyConfig,
    required this.fields,
    this.indexes = const [],
    this.foreignKeys = const [],
    this.isGlobal = false,
    this.tableId,
    this.ttlConfig,
    this.capacityConfig,
  })  : tableUid = TableUid.empty,
        schemaVersion = null,
        isSystemTable = false,
        autoIndexes = null;

  // Private constructor for internal copyWith / fromJson
  const TableSchema._internal({
    required this.name,
    required this.primaryKeyConfig,
    required this.fields,
    required this.indexes,
    required this.foreignKeys,
    required this.isGlobal,
    this.tableId,
    this.ttlConfig,
    this.capacityConfig,
    this.tableUid = TableUid.empty,
    this.schemaVersion,
    required this.isSystemTable,
    this.autoIndexes,
  });

  /// Reconstruct a fully persisted schema snapshot (binary codec / migration).
  factory TableSchema.rehydrate({
    required String name,
    required PrimaryKeyConfig primaryKeyConfig,
    required List<FieldSchema> fields,
    List<IndexSchema> indexes = const [],
    List<ForeignKeySchema> foreignKeys = const [],
    bool isGlobal = false,
    String? tableId,
    TableTtlConfig? ttlConfig,
    TableCapacityConfig? capacityConfig,
    TableUid tableUid = TableUid.empty,
    String? schemaVersion,
    bool isSystemTable = false,
    List<IndexSchema>? autoIndexes,
  }) {
    return TableSchema._internal(
      name: name,
      primaryKeyConfig: primaryKeyConfig,
      fields: fields,
      indexes: indexes,
      foreignKeys: foreignKeys,
      isGlobal: isGlobal,
      tableId: tableId,
      ttlConfig: ttlConfig,
      capacityConfig: capacityConfig,
      tableUid: tableUid,
      schemaVersion: schemaVersion,
      isSystemTable: isSystemTable,
      autoIndexes: autoIndexes,
    );
  }

  /// Get primary key name
  String get primaryKey => primaryKeyConfig.name;

  /// Prepare a caller-defined schema for first-time table creation.
  TableSchema materializeForCreate({bool isSystemTable = false}) {
    final schemaVersion = GlobalIdGenerator.generate('s');
    if (isSystemTable) {
      return TableSchema._internal(
        name: name,
        primaryKeyConfig: primaryKeyConfig,
        fields: fields,
        indexes: indexes,
        foreignKeys: foreignKeys,
        isGlobal: isGlobal,
        tableId: tableId,
        ttlConfig: ttlConfig,
        capacityConfig: capacityConfig,
        tableUid: tableUid.isNotEmpty
            ? tableUid
            : TableUid(GlobalIdGenerator.generate('t')),
        schemaVersion: schemaVersion,
        isSystemTable: true,
        autoIndexes: autoIndexes,
      );
    }

    final cleaned = cleanInternalFields();
    return TableSchema._internal(
      name: cleaned.name,
      primaryKeyConfig: cleaned.primaryKeyConfig,
      fields: cleaned.fields,
      indexes: cleaned.indexes,
      foreignKeys: cleaned.foreignKeys,
      isGlobal: cleaned.isGlobal,
      tableId: cleaned.tableId,
      ttlConfig: cleaned.ttlConfig,
      capacityConfig: cleaned.capacityConfig,
      tableUid: TableUid(GlobalIdGenerator.generate('t')),
      schemaVersion: schemaVersion,
      isSystemTable: false,
    );
  }

  /// Returns a clean copy of the schema with all internal/metadata fields stripped.
  /// Used at user-schema input boundaries so definitions cannot inject engine fields.
  TableSchema cleanInternalFields() {
    return TableSchema._internal(
      name: name,
      primaryKeyConfig: primaryKeyConfig,
      fields: fields,
      indexes:
          indexes.map((i) => i.copyWith(indexUid: IndexUid.empty)).toList(),
      foreignKeys: foreignKeys,
      isGlobal: isGlobal,
      tableId: tableId,
      ttlConfig: ttlConfig,
      capacityConfig: capacityConfig,
      tableUid: TableUid.empty,
      schemaVersion: null,
      isSystemTable: false,
      autoIndexes: null,
    );
  }

  /// Returns a new map with primary key first, then other fields in original order.
  /// Use when returning records from storage so display/serialization shows PK first.
  static Map<String, dynamic> recordWithPrimaryKeyFirst(
    String primaryKeyName,
    dynamic primaryKeyValue,
    Map<String, dynamic> record,
  ) {
    final out = <String, dynamic>{};
    out[primaryKeyName] = primaryKeyValue;
    for (final e in record.entries) {
      if (e.key == primaryKeyName) continue;
      out[e.key] = e.value;
    }
    return out;
  }

  /// Whether this table has any secondary indexes (explicit, unique, auto, FK, or TTL).
  bool get hasSecondaryIndexes {
    if (indexes.isNotEmpty) return true;
    final auto = autoIndexes;
    if (auto != null) return auto.isNotEmpty;
    return getAllIndexes().isNotEmpty;
  }

  /// Get all indexes (Consolidated list of Explicit, Unique, TTL, and FK indexes).
  ///
  List<IndexSchema> getAllIndexes() {
    if (autoIndexes != null) {
      // Hot path: persisted / post-generateAutoIndexes — already normalized.
      return <IndexSchema>[
        ...indexes,
        ...autoIndexes!,
      ];
    }

    Set<String>? uniqueNonPkFields;
    for (final f in fields) {
      if (f.unique && f.name != primaryKey) {
        (uniqueNonPkFields ??= <String>{}).add(f.name);
      }
    }

    final allIndexes = <IndexSchema>[];
    for (final index in indexes) {
      if (_isPrimaryKeyOnlyIndex(index)) {
        Logger.warn(
          'Table $name contains redundant primary-key index ${index.actualIndexName}; table data is already range-partitioned by PK, ignoring this index.',
        );
        continue;
      }
      // Inline Field.unique upgrade — only on declarative explicit indexes.
      if (uniqueNonPkFields != null &&
          !index.unique &&
          index.fields.length == 1 &&
          uniqueNonPkFields.contains(index.fields.first)) {
        allIndexes.add(index.copyWith(unique: true));
      } else {
        allIndexes.add(index);
      }
    }
    allIndexes.addAll(_computeRawImplicitIndexes());
    return allIndexes;
  }

  /// Dynamically generate implicit indexes and inherit indexUids from oldSchema if matches are found.
  TableSchema generateAutoIndexes({
    TableSchema? oldSchema,
    Map<String, String>? fieldRenames,
    Map<String, String>? indexRenames,
  }) {
    final usedIndexUids = <String>{};
    final claimedOldIndexUids = <String>{};

    IndexUid nextUniqueIndexUid() {
      const maxAttempts = 8;
      for (var i = 0; i < maxAttempts; i++) {
        final uid = IndexUid(GlobalIdGenerator.generate('i'));
        if (uid.isEmpty) continue;
        if (usedIndexUids.add(uid.value)) return uid;
      }
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message:
              'Failed to allocate a unique indexUid after $maxAttempts attempts',
        ),
      ]);
    }

    IndexUid claimOrAllocate(IndexUid existing) {
      if (existing.isEmpty) return nextUniqueIndexUid();
      if (usedIndexUids.add(existing.value)) return existing;
      return nextUniqueIndexUid();
    }

    // Build effective field rename map
    final effectiveFieldRenames = <String, String>{};
    if (fieldRenames != null) {
      effectiveFieldRenames.addAll(fieldRenames);
    }
    if (oldSchema != null) {
      for (final newField in fields) {
        if (effectiveFieldRenames.containsValue(newField.name)) continue;
        for (final oldField in oldSchema.fields) {
          if (oldField.name == newField.name) continue;
          if (newField.fieldId != null &&
              oldField.fieldId != null &&
              newField.fieldId == oldField.fieldId) {
            effectiveFieldRenames[oldField.name] = newField.name;
            break;
          }
        }
      }
    }

    final allOldIndexes = oldSchema != null
        ? [
            ...oldSchema.indexes,
            if (oldSchema.autoIndexes != null) ...oldSchema.autoIndexes!,
          ]
        : const <IndexSchema>[];

    IndexSchema? findMatchingOldIndex(IndexSchema candidate) {
      if (allOldIndexes.isEmpty) return null;

      // 1. Exact indexUid match (if candidate already has a non-empty indexUid)
      if (candidate.indexUid.isNotEmpty) {
        for (final oldIdx in allOldIndexes) {
          if (oldIdx.indexUid == candidate.indexUid &&
              !claimedOldIndexUids.contains(oldIdx.indexUid.value)) {
            return oldIdx;
          }
        }
      }

      // 2. Explicit index rename match via indexRenames
      if (indexRenames != null && indexRenames.isNotEmpty) {
        for (final entry in indexRenames.entries) {
          final fromOldName = entry.key;
          final toNewName = entry.value;
          if (candidate.actualIndexName == toNewName ||
              candidate.indexName == toNewName) {
            for (final oldIdx in allOldIndexes) {
              if ((oldIdx.actualIndexName == fromOldName ||
                      oldIdx.indexName == fromOldName) &&
                  oldIdx.indexUid.isNotEmpty &&
                  !claimedOldIndexUids.contains(oldIdx.indexUid.value)) {
                return oldIdx;
              }
            }
          }
        }
      }

      // 3. Exact actualIndexName match (and same index type & uniqueness)
      for (final oldIdx in allOldIndexes) {
        if (oldIdx.actualIndexName == candidate.actualIndexName &&
            oldIdx.type == candidate.type &&
            oldIdx.unique == candidate.unique &&
            oldIdx.indexUid.isNotEmpty &&
            !claimedOldIndexUids.contains(oldIdx.indexUid.value)) {
          return oldIdx;
        }
      }

      // 4. Exact fields and types match
      for (final oldIdx in allOldIndexes) {
        if (_areIndexFieldsAndTypesEqual(oldIdx, candidate) &&
            oldIdx.indexUid.isNotEmpty &&
            !claimedOldIndexUids.contains(oldIdx.indexUid.value)) {
          return oldIdx;
        }
      }

      // 5. Rename-aware fields and types match (using effectiveFieldRenames)
      if (effectiveFieldRenames.isNotEmpty) {
        for (final oldIdx in allOldIndexes) {
          if (oldIdx.type != candidate.type ||
              oldIdx.unique != candidate.unique ||
              oldIdx.indexUid.isEmpty ||
              claimedOldIndexUids.contains(oldIdx.indexUid.value)) {
            continue;
          }

          if (oldIdx.fields.length != candidate.fields.length) continue;

          var fieldsMatch = true;
          for (int i = 0; i < oldIdx.fields.length; i++) {
            final mappedName =
                effectiveFieldRenames[oldIdx.fields[i]] ?? oldIdx.fields[i];
            if (mappedName != candidate.fields[i]) {
              fieldsMatch = false;
              break;
            }
          }

          if (fieldsMatch) {
            return oldIdx;
          }
        }
      }

      return null;
    }

    // Process explicit indexes first so declared explicit indexes take priority
    final List<IndexSchema> populatedExplicitIndexes = [];
    for (final explicit in indexes) {
      IndexSchema resolvedExplicit = explicit;
      // FieldSchema.unique + IndexSchema(fields:[f], unique:false) is one
      // logical unique index. Upgrade so Index↔Field unique swaps inherit the
      // existing indexUid instead of stripping unique and building a second idx.
      if (!resolvedExplicit.unique &&
          resolvedExplicit.fields.length == 1 &&
          fields.any(
              (f) => f.name == resolvedExplicit.fields.first && f.unique)) {
        resolvedExplicit = resolvedExplicit.copyWith(unique: true);
      }
      if (oldSchema != null) {
        final matched = findMatchingOldIndex(resolvedExplicit);
        if (matched != null && matched.indexUid.isNotEmpty) {
          resolvedExplicit =
              resolvedExplicit.copyWith(indexUid: matched.indexUid);
          claimedOldIndexUids.add(matched.indexUid.value);
        }
      }
      resolvedExplicit = resolvedExplicit.copyWith(
        indexUid: claimOrAllocate(resolvedExplicit.indexUid),
      );
      populatedExplicitIndexes.add(resolvedExplicit);
    }

    // Process implicit indexes
    final implicitIndexes = _computeRawImplicitIndexes();
    final List<IndexSchema> populatedAutoIndexes = [];
    for (final implicit in implicitIndexes) {
      IndexSchema resolvedImplicit = implicit;
      if (oldSchema != null) {
        final matched = findMatchingOldIndex(resolvedImplicit);
        if (matched != null && matched.indexUid.isNotEmpty) {
          resolvedImplicit = implicit.copyWith(indexUid: matched.indexUid);
          claimedOldIndexUids.add(matched.indexUid.value);
        }
      }
      resolvedImplicit = resolvedImplicit.copyWith(
        indexUid: claimOrAllocate(resolvedImplicit.indexUid),
      );
      populatedAutoIndexes.add(resolvedImplicit);
    }

    return copyWith(
      indexes: populatedExplicitIndexes,
      autoIndexes: populatedAutoIndexes,
    );
  }

  bool _areIndexFieldsAndTypesEqual(IndexSchema a, IndexSchema b) {
    if (a.unique != b.unique || a.type != b.type) return false;
    if (a.fields.length != b.fields.length) return false;
    for (int i = 0; i < a.fields.length; i++) {
      if (a.fields[i] != b.fields[i]) return false;
    }
    return true;
  }

  List<IndexSchema> _computeRawImplicitIndexes() {
    final implicitIndexes = <IndexSchema>[];
    final existingIndexNames = <String>{};
    for (final index in indexes) {
      if (!_isPrimaryKeyOnlyIndex(index)) {
        existingIndexNames.add(index.actualIndexName);
      }
    }

    for (final field in fields) {
      if (field.name == primaryKey) continue;
      // Complex / vector columns cannot use B+Tree implicits from unique/createIndex.
      if (field.type == DataType.vector ||
          field.type == DataType.blob ||
          field.type == DataType.json ||
          field.type == DataType.array ||
          field.type == DataType.dynamic) {
        continue;
      }

      if (field.unique) {
        // Prefer a single-column explicit index on this field (unique already,
        // or non-unique that generateAutoIndexes upgrades when field.unique).
        final coveredByExplicitSingleFieldIndex = indexes
            .any((i) => i.fields.length == 1 && i.fields.first == field.name);

        if (!coveredByExplicitSingleFieldIndex) {
          final uniqueIndexSchema = IndexSchema(
            indexName: field.name,
            fields: [field.name],
            unique: true,
          );
          if (!existingIndexNames.contains(uniqueIndexSchema.actualIndexName)) {
            implicitIndexes.add(uniqueIndexSchema);
            existingIndexNames.add(uniqueIndexSchema.actualIndexName);
          }
        }
      } else if (field.createIndex) {
        final alreadyHasIndex = indexes
            .any((i) => i.fields.length == 1 && i.fields.first == field.name);

        if (!alreadyHasIndex) {
          final indexSchema = IndexSchema(
            indexName: field.name,
            fields: [field.name],
            unique: false,
          );

          if (!existingIndexNames.contains(indexSchema.actualIndexName)) {
            implicitIndexes.add(indexSchema);
            existingIndexNames.add(indexSchema.actualIndexName);
          }
        }
      }
    }

    final ttl = ttlConfig;
    final ttlField = (ttl != null)
        ? ((ttl.sourceField == null || ttl.sourceField!.isEmpty)
            ? internalTtlIngestTsMsField
            : ttl.sourceField!)
        : null;
    if (ttlField != null) {
      final alreadyCovered = indexes
              .any((i) => i.fields.isNotEmpty && i.fields.first == ttlField) ||
          implicitIndexes
              .any((i) => i.fields.isNotEmpty && i.fields.first == ttlField);
      if (!alreadyCovered) {
        final ttlIndex = IndexSchema(
          indexName: ttlField,
          fields: [ttlField],
          unique: false,
        );
        if (!existingIndexNames.contains(ttlIndex.actualIndexName)) {
          implicitIndexes.add(ttlIndex);
          existingIndexNames.add(ttlIndex.actualIndexName);
        }
      }
    }

    final capacity = capacityConfig;
    if (capacity != null) {
      // LRU, or FIFO + PrimaryKeyType.none: index the user datetime sourceField.
      // Other FIFO primary key types use primary-key order (no extra index).
      // Never create `_system_ingest_ts_ms` for capacity.
      final capacityFields = <String>[];
      final capField = capacity.sourceField;
      if (capField != null &&
          capField.isNotEmpty &&
          (capacity.policy == CapacityEvictionPolicy.lru ||
              capacity.needsFifoSourceFieldIndex(primaryKeyConfig.type))) {
        capacityFields.add(capField);
      }
      for (final capField in capacityFields) {
        final alreadyCovered = indexes.any(
                (i) => i.fields.isNotEmpty && i.fields.first == capField) ||
            implicitIndexes
                .any((i) => i.fields.isNotEmpty && i.fields.first == capField);
        if (!alreadyCovered) {
          final capIndex = IndexSchema(
            indexName: capField,
            fields: [capField],
            unique: false,
          );
          if (!existingIndexNames.contains(capIndex.actualIndexName)) {
            implicitIndexes.add(capIndex);
            existingIndexNames.add(capIndex.actualIndexName);
          }
        }
      }
    }

    for (final fk in foreignKeys) {
      if (!fk.enabled || !fk.autoCreateIndex) continue;

      bool isCovered = false;
      final candidates = [...indexes, ...implicitIndexes];
      for (final index in candidates) {
        if (index.fields.length >= fk.fields.length) {
          bool match = true;
          for (int i = 0; i < fk.fields.length; i++) {
            if (index.fields[i] != fk.fields[i]) {
              match = false;
              break;
            }
          }
          if (match) {
            isCovered = true;
            break;
          }
        }
      }

      if (!isCovered) {
        final fkIndex = IndexSchema(
          indexName: fk.actualName,
          fields: fk.fields,
          unique: false,
        );
        if (!existingIndexNames.contains(fkIndex.actualIndexName)) {
          implicitIndexes.add(fkIndex);
          existingIndexNames.add(fkIndex.actualIndexName);
        }
      }
    }

    return implicitIndexes;
  }

  /// Validate table schema
  ///
  /// [requireTtlSourceField] when true, [TableTtlConfig.sourceField] must be
  /// set (new tables / newly enabling TTL). When false, omitted sourceField
  /// remains allowed for online tables that already use the virtual ingest
  /// index (`_system_ingest_ts_ms`).
  bool validateTableSchema({
    Set<String> reservedTableNames = const <String>{},
    bool allowReservedTableNames = false,
    bool allowInternalTableNamePrefix = false,
    bool allowOtherInternalFields = false,
    bool requireTtlSourceField = false,
  }) {
    // validate name format
    final tableNameRegex = allowInternalTableNamePrefix
        ? RegExp(r'^_?[a-zA-Z][a-zA-Z0-9_]*$')
        : RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*$');
    final fieldNameRegex =
        (allowInternalTableNamePrefix || allowOtherInternalFields)
            ? RegExp(r'^_?[a-zA-Z][a-zA-Z0-9_]*$')
            : RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*$');

    // validate name format
    if (name.isEmpty || !tableNameRegex.hasMatch(name)) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTableName,
          message:
              'Invalid table name format for "$name". Table names must only contain alphanumeric characters and underscores, and must start with a letter.',
          tableName: name,
        )
      ]);
    }

    // Reserve exact table names for system tables (published names must remain stable).
    if (!allowReservedTableNames && reservedTableNames.contains(name)) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTableName,
          message:
              'Table name "$name" is reserved for system tables and cannot be used.',
          tableName: name,
        )
      ]);
    }

    // Reserve internal prefix for engine/system tables.
    if (!allowInternalTableNamePrefix &&
        name.startsWith(internalSystemPrefix)) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTableName,
          message:
              'Table name "$name" is reserved for internal tables (prefix: "$internalSystemPrefix").',
          tableName: name,
        )
      ]);
    }

    // validate primary key name format
    if (primaryKey.isEmpty || !fieldNameRegex.hasMatch(primaryKey)) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaPrimaryKey,
          message:
              'Invalid primary key name format "$primaryKey" in table "$name".',
          tableName: name,
          field: primaryKey,
        )
      ]);
    }

    // validate field name format
    for (final field in fields) {
      if (!fieldNameRegex.hasMatch(field.name)) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaFieldName,
            message:
                'Invalid field name format "${field.name}" in table "$name".',
            tableName: name,
            field: field.name,
          )
        ]);
      }

      // Reserve internal prefix for engine fields.
      if (field.name.startsWith(internalSystemPrefix)) {
        if (field.name == internalTtlIngestTsMsField) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaFieldName,
              message:
                  'Field "${field.name}" in table "$name" is reserved for internal TTL/FIFO management and cannot be user-defined.',
              tableName: name,
              field: field.name,
            )
          ]);
        }
        if (!allowOtherInternalFields) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaFieldName,
              message:
                  'Field "${field.name}" in table "$name" is reserved for internal system fields (prefix: "$internalSystemPrefix").',
              tableName: name,
              field: field.name,
            )
          ]);
        }
      }

      // Field should not have the same name as the primary key
      if (field.name == primaryKey) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaPrimaryKey,
            message:
                'Field "${field.name}" in table "$name" has the same name as the primary key. Primary key should not be defined in the field list.',
            tableName: name,
            field: field.name,
          )
        ]);
      }
    }

    if (fields.isEmpty) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchema,
          message:
              'Table "$name" has no fields. User tables must define at least one field.',
          tableName: name,
        )
      ]);
    }

    // Validate field name uniqueness
    final seenFields = <String>{};
    final duplicateFields = <String>{};
    for (final field in fields) {
      if (!seenFields.add(field.name)) {
        duplicateFields.add(field.name);
      }
    }
    if (duplicateFields.isNotEmpty) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaDuplicateFieldName,
          message:
              'Field names in table "$name" must be unique. Duplicate fields found: ${duplicateFields.join(', ')}',
          tableName: name,
          field: duplicateFields.join(','),
        )
      ]);
    }

    // Validate field types and constraints for complex types
    for (final field in fields) {
      if (field.type == DataType.vector) {
        final dims = field.vectorConfig?.dimensions;
        if (dims == null || dims <= 0) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaIndexType,
              message:
                  'Field "${field.name}" in table "$name" is DataType.vector but must define vectorConfig.dimensions > 0.',
              tableName: name,
              field: field.name,
              wrongValue: {'dimensions': dims},
            )
          ]);
        }
        if (dims > InternalConfig.maxVectorDimensions) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaIndexType,
              message:
                  'Field "${field.name}" in table "$name" vectorConfig.dimensions ($dims) exceeds the maximum of ${InternalConfig.maxVectorDimensions}.',
              tableName: name,
              field: field.name,
              wrongValue: {'dimensions': dims},
            )
          ]);
        }
      } else if (field.vectorConfig != null) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaFieldName,
            message:
                'Field "${field.name}" in table "$name" has vectorConfig but type is ${field.type.name}, not DataType.vector.',
            tableName: name,
            field: field.name,
            wrongValue: {'type': field.type.name},
          )
        ]);
      }

      if (field.type == DataType.vector ||
          field.type == DataType.blob ||
          field.type == DataType.json ||
          field.type == DataType.array ||
          field.type == DataType.dynamic) {
        if (field.unique) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaIndexType,
              message:
                  'Field "${field.name}" in table "$name" is of type ${field.type.name} and cannot have a unique constraint. Complex, binary, and vector types do not support unique constraints.',
              tableName: name,
              field: field.name,
              wrongValue: field.type.name,
            )
          ]);
        }
        if (field.createIndex) {
          throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaIndexType,
              message:
                  'Field "${field.name}" in table "$name" is of type ${field.type.name} and cannot automatically create a B-tree index. Complex, binary, and vector types do not support B-tree indexing.',
              tableName: name,
              field: field.name,
              wrongValue: field.type.name,
            )
          ]);
        }
      }
    }

    // Validate index configuration
    for (final index in indexes) {
      validateIndexFields(index);
    }

    // Validate foreign key configuration
    for (final fk in foreignKeys) {
      validateForeignKey(fk);
    }

    // Validate table TTL configuration
    final ttl = ttlConfig;
    if (ttl != null) {
      ttl.checkTtlConfig(this, requireSourceField: requireTtlSourceField);
    }

    // Validate table capacity configuration
    final capacity = capacityConfig;
    if (capacity != null) {
      capacity.checkCapacityConfig(this);
    }

    return true;
  }

  /// Validate foreign key configuration
  ///
  /// This method validates the foreign key within the current table context.
  /// For complete validation including referenced table field types, use validateForeignKeyWithReferencedTable.
  bool validateForeignKey(ForeignKeySchema fk) {
    // Validate foreign key schema itself
    if (!fk.validate()) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaForeignKey,
          message:
              'Invalid foreign key schema definition for "${fk.actualName}" in table "$name".',
          tableName: name,
          field: fk.fields.join(','),
          wrongValue: fk.referencedTable,
        )
      ]);
    }

    // Validate that foreign key fields exist in this table
    for (final fieldName in fk.fields) {
      final fieldExists = fields.any((field) => field.name == fieldName) ||
          fieldName == primaryKey;
      if (!fieldExists) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaForeignKey,
            message:
                'Foreign key "${fk.actualName}" in table "$name" references non-existent local field: "$fieldName".',
            tableName: name,
            field: fieldName,
            wrongValue: fieldName,
          )
        ]);
      }
    }

    // Validate that foreign key fields are not the same as primary key
    // (unless it's a self-referencing foreign key, which is allowed)
    if (fk.fields.length == 1 && fk.fields.first == primaryKey) {
      // Self-referencing foreign key is allowed
      return true;
    }

    return true;
  }

  /// Validate foreign key configuration with referenced table
  ///
  /// This method validates that:
  /// 1. Foreign key fields exist in this table
  /// 2. Referenced fields exist in the referenced table
  /// 3. Field types are compatible between foreign key fields and referenced fields
  ///
  /// [fk] The foreign key schema to validate
  /// [referencedSchema] The schema of the referenced table
  ///
  /// Returns true if validation passes, false otherwise
  bool validateForeignKeyWithReferencedTable(
    ForeignKeySchema fk,
    TableSchema referencedSchema,
  ) {
    // First validate within current table context
    validateForeignKey(fk);

    // Validate that referenced fields exist in the referenced table
    for (final refFieldName in fk.referencedFields) {
      final refFieldExists = referencedSchema.fields.any(
            (field) => field.name == refFieldName,
          ) ||
          refFieldName == referencedSchema.primaryKey;
      if (!refFieldExists) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaForeignKey,
            message:
                'Foreign key "${fk.actualName}" in table "$name" references non-existent field "$refFieldName" in referenced table "${fk.referencedTable}".',
            tableName: name,
            field: refFieldName,
            wrongValue: {
              'referencedTable': fk.referencedTable,
              'referencedField': refFieldName,
            },
          )
        ]);
      }
    }

    // Validate field type compatibility
    for (int i = 0; i < fk.fields.length; i++) {
      final fkFieldName = fk.fields[i];
      final refFieldName = fk.referencedFields[i];

      // Get field schemas
      FieldSchema? fkField;
      if (fkFieldName == primaryKey) {
        // Primary key field - need to check primary key type
        // For now, we'll skip type validation for primary key fields
        // as they may have special handling
        continue;
      } else {
        fkField = fields.firstWhere(
          (f) => f.name == fkFieldName,
          orElse: () => throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaForeignKey,
              message: 'Field $fkFieldName not found in table $name',
              tableName: name,
              field: fkFieldName,
            )
          ]),
        );
      }

      FieldSchema? refField;
      DataType refFieldType;
      if (refFieldName == referencedSchema.primaryKey) {
        // Referenced primary key - primary keys are always stored as text
        // Get the default data type for primary key
        refFieldType = referencedSchema.primaryKeyConfig.getDefaultDataType();
        // Create a virtual FieldSchema for type comparison
        refField = FieldSchema(
          name: refFieldName,
          type: refFieldType,
        );
      } else {
        refField = referencedSchema.fields.firstWhere(
          (f) => f.name == refFieldName,
          orElse: () => throw DbException([
            SchemaValidationStatus(
              type: ResultType.devInvalidSchemaForeignKey,
              message:
                  'Field $refFieldName not found in referenced table ${referencedSchema.name}',
              tableName: name,
              field: refFieldName,
            )
          ]),
        );
        refFieldType = refField.type;
      }

      // Validate type compatibility
      // Note: fkField and refField are guaranteed to be non-null here due to the logic above
      if (!_areTypesCompatible(fkField.type, refFieldType)) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaForeignKey,
            message:
                'Foreign key "${fk.actualName}" type mismatch: field "$fkFieldName" (${fkField.type.name}) in table "$name" is not compatible with referenced field "$refFieldName" (${refFieldType.name}) in table "${fk.referencedTable}".',
            tableName: name,
            field: fkFieldName,
            wrongValue: {
              'localFieldType': fkField.type.name,
              'referencedTable': fk.referencedTable,
              'referencedField': refFieldName,
              'referencedFieldType': refFieldType.name,
            },
          )
        ]);
      }
    }

    return true;
  }

  /// Check if two data types are compatible for foreign key relationships
  bool _areTypesCompatible(DataType fkType, DataType refType) {
    // Exact match is always compatible
    if (fkType == refType) {
      return true;
    }

    // Numeric types are compatible with each other (with some restrictions)
    final numericTypes = [
      DataType.integer,
      DataType.bigInt,
      DataType.double,
    ];

    if (numericTypes.contains(fkType) && numericTypes.contains(refType)) {
      // Integer and BigInt are compatible
      if ((fkType == DataType.integer || fkType == DataType.bigInt) &&
          (refType == DataType.integer || refType == DataType.bigInt)) {
        return true;
      }
      // Integer can be stored in Double, but not vice versa
      if (fkType == DataType.integer && refType == DataType.double) {
        return true;
      }
      // BigInt can be stored in Double (with precision loss warning)
      if (fkType == DataType.bigInt && refType == DataType.double) {
        return true;
      }
    }

    // Primary keys are stored as text, so numeric types can reference text primary keys
    // This is a common pattern: user_id (integer) -> users.id (text primary key)
    if (numericTypes.contains(fkType) && refType == DataType.text) {
      return true;
    }

    // Text can reference text (exact match already handled above)
    // But text cannot reference numeric types (would require parsing, which is error-prone)

    return false;
  }

  /// Validate index fields
  bool validateIndexFields(IndexSchema index) {
    final primaryKeyName = primaryKeyConfig.name;
    final bool usesInternalTtlSource = ttlConfig != null &&
        (ttlConfig!.sourceField == null || ttlConfig!.sourceField!.isEmpty);

    if (index.fields.isEmpty) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaIndexField,
          message:
              'Index "${index.actualIndexName}" in table "$name" must specify at least one field.',
          tableName: name,
          field: index.actualIndexName,
        )
      ]);
    }

    // Primary-key-only index is redundant:
    // table data itself is range-partitioned by primary key.
    if (_isPrimaryKeyOnlyIndex(index)) {
      Logger.warn(
        'Table $name contains redundant primary key-only index: ${index.actualIndexName}. Table data is already range-partitioned by primary key.',
      );
      // do not return false, because this is just a warning, should not block the table creation
    }

    // 1. Validate that all indexed fields exist
    for (final fieldName in index.fields) {
      // Check if the field is the primary key
      if (fieldName == primaryKeyName) {
        continue;
      }

      // Virtual TTL ingest-time field: may not exist in user field list.
      if (fieldName == internalTtlIngestTsMsField && usesInternalTtlSource) {
        continue;
      }

      // Check if the field exists in the field list
      final fieldExists = fields.any((field) => field.name == fieldName);
      if (!fieldExists) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexField,
            message:
                'Index "${index.actualIndexName}" in table "$name" references non-existent field "$fieldName".',
            tableName: name,
            field: fieldName,
            wrongValue: fieldName,
          )
        ]);
      }
    }

    // 2. Validate index type compatibility
    if (index.type == IndexType.vector) {
      if (index.fields.length != 1) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                'Vector index "${index.actualIndexName}" in table "$name" can only be created on a single field, but ${index.fields.length} fields were specified (${index.fields.join(', ')}).',
            tableName: name,
            field: index.fields.join(','),
            wrongValue: index.fields.length,
          )
        ]);
      }

      if (index.unique) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                'Vector index "${index.actualIndexName}" in table "$name" cannot be unique. Vector indices do not support unique constraints.',
            tableName: name,
            field: index.fields.first,
            wrongValue: true,
          )
        ]);
      }

      final targetFieldName = index.fields.first;
      if (targetFieldName == primaryKeyName) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                'Vector index "${index.actualIndexName}" in table "$name" cannot be built on the primary key "$targetFieldName".',
            tableName: name,
            field: targetFieldName,
            wrongValue: {'indexType': index.type.name},
          )
        ]);
      }

      FieldSchema? targetField;
      for (final f in fields) {
        if (f.name == targetFieldName) {
          targetField = f;
          break;
        }
      }
      if (targetField == null) {
        // Existence already checked above; keep defensive.
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexField,
            message:
                'Vector index "${index.actualIndexName}" in table "$name" references non-existent field "$targetFieldName".',
            tableName: name,
            field: targetFieldName,
          )
        ]);
      }

      if (targetField.type != DataType.vector) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                'Vector index "${index.actualIndexName}" in table "$name" requires field "$targetFieldName" to be of type DataType.vector, but got ${targetField.type.name}.',
            tableName: name,
            field: targetFieldName,
            wrongValue: targetField.type.name,
          )
        ]);
      }

      final fieldVectorConfig = targetField.vectorConfig;
      if (fieldVectorConfig == null || fieldVectorConfig.dimensions <= 0) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                'Vector field "$targetFieldName" in table "$name" must define valid vectorConfig with dimensions > 0 to support vector indexing.',
            tableName: name,
            field: targetFieldName,
            wrongValue: fieldVectorConfig?.dimensions,
          )
        ]);
      }

      // Index-side algorithm/metric config is mandatory for vector indexes —
      // do not silently default; callers must opt into metric/indexType.
      if (index.vectorConfig == null) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                'Vector index "${index.actualIndexName}" in table "$name" must define vectorConfig (indexType and distanceMetric).',
            tableName: name,
            field: targetFieldName,
            wrongValue: null,
          )
        ]);
      }
    } else if (index.type == IndexType.text || index.type == IndexType.sparse) {
      final kind = index.type == IndexType.text ? 'Text' : 'Sparse';
      final requiredType =
          index.type == IndexType.text ? DataType.text : DataType.sparse;
      if (index.fields.length != 1) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                '$kind index "${index.actualIndexName}" in table "$name" can only be created on a single field, but ${index.fields.length} fields were specified (${index.fields.join(', ')}).',
            tableName: name,
            field: index.fields.join(','),
            wrongValue: index.fields.length,
          )
        ]);
      }
      if (index.unique) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                '$kind index "${index.actualIndexName}" in table "$name" cannot be unique.',
            tableName: name,
            field: index.fields.first,
            wrongValue: true,
          )
        ]);
      }
      final targetFieldName = index.fields.first;
      FieldSchema? targetField;
      for (final f in fields) {
        if (f.name == targetFieldName) {
          targetField = f;
          break;
        }
      }
      if (targetField != null && targetField.type != requiredType) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaIndexType,
            message:
                '$kind index "${index.actualIndexName}" in table "$name" requires field "$targetFieldName" to be ${requiredType.name}, but got ${targetField.type.name}.',
            tableName: name,
            field: targetFieldName,
            wrongValue: targetField.type.name,
          )
        ]);
      }
    } else if (index.type == IndexType.btree) {
      for (final fieldName in index.fields) {
        if (fieldName == primaryKeyName ||
            (fieldName == internalTtlIngestTsMsField &&
                usesInternalTtlSource)) {
          continue;
        }
        FieldSchema? targetField;
        for (final f in fields) {
          if (f.name == fieldName) {
            targetField = f;
            break;
          }
        }
        if (targetField != null) {
          final t = targetField.type;
          if (t == DataType.vector ||
              t == DataType.blob ||
              t == DataType.json ||
              t == DataType.array ||
              t == DataType.dynamic ||
              t == DataType.sparse) {
            throw DbException([
              SchemaValidationStatus(
                type: ResultType.devInvalidSchemaIndexType,
                message:
                    'B-tree index "${index.actualIndexName}" in table "$name" cannot be created on field "$fieldName" of type ${t.name}. Complex, binary, and vector types do not support B-tree indexing.',
                tableName: name,
                field: fieldName,
                wrongValue: t.name,
              )
            ]);
          }
        }
      }
    }

    if (index.textConfig != null && index.type != IndexType.text) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaIndexType,
          message:
              'Index "${index.actualIndexName}" in table "$name" specifies textConfig, which is only valid for IndexType.text (got ${index.type.name}).',
          tableName: name,
          field: index.fields.join(','),
          wrongValue: index.type.name,
        )
      ]);
    }

    return true;
  }

  TableSchema copyWith({
    String? name,
    PrimaryKeyConfig? primaryKeyConfig,
    List<FieldSchema>? fields,
    List<IndexSchema>? indexes,
    List<ForeignKeySchema>? foreignKeys,
    bool? isGlobal,
    String? tableId,
    TableTtlConfig? ttlConfig,
    bool clearTtlConfig = false,
    TableCapacityConfig? capacityConfig,
    bool clearCapacityConfig = false,
    TableUid? tableUid,
    String? schemaVersion,
    bool? isSystemTable,
    List<IndexSchema>? autoIndexes,
  }) {
    return TableSchema._internal(
      name: name ?? this.name,
      primaryKeyConfig: primaryKeyConfig ?? this.primaryKeyConfig,
      fields: fields ?? this.fields,
      indexes: indexes ?? this.indexes,
      foreignKeys: foreignKeys ?? this.foreignKeys,
      isGlobal: isGlobal ?? this.isGlobal,
      tableId: tableId ?? this.tableId,
      ttlConfig: clearTtlConfig ? null : (ttlConfig ?? this.ttlConfig),
      capacityConfig:
          clearCapacityConfig ? null : (capacityConfig ?? this.capacityConfig),
      tableUid: tableUid ?? this.tableUid,
      schemaVersion: schemaVersion ?? this.schemaVersion,
      isSystemTable: isSystemTable ?? this.isSystemTable,
      autoIndexes: autoIndexes ?? this.autoIndexes,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'primaryKeyConfig': primaryKeyConfig.toJson(),
      'fields': fields.map((c) => c.toJson()).toList(),
      'indexes': indexes.map((i) => i.toJson()).toList(),
      'foreignKeys': foreignKeys.map((fk) => fk.toJson()).toList(),
      'isGlobal': isGlobal,
      if (tableId != null) 'tableId': tableId,
      if (ttlConfig != null) 'ttlConfig': ttlConfig!.toJson(),
      if (capacityConfig != null) 'capacityConfig': capacityConfig!.toJson(),
      'tableUid': tableUid,
      if (schemaVersion != null) 'schemaVersion': schemaVersion,
      if (isSystemTable) 'isSystemTable': isSystemTable,
      if (autoIndexes != null)
        'autoIndexes': autoIndexes!.map((i) => i.toJson()).toList(),
    };
  }

  bool _isPrimaryKeyOnlyIndex(IndexSchema index) {
    return index.fields.length == 1 && index.fields.first == primaryKey;
  }

  factory TableSchema.fromJson(Map<String, dynamic> json) {
    // Backward compatibility handling
    PrimaryKeyConfig getPrimaryKeyConfig() {
      if (json['primaryKeyConfig'] != null) {
        return PrimaryKeyConfig.fromJson(
            json['primaryKeyConfig'] as Map<String, dynamic>);
      }

      // Old version compatibility handling
      if (json['primaryKey'] != null) {
        final primaryKeyName = json['primaryKey'] as String;
        final autoIncrement = json['autoIncrement'] as bool? ?? true;

        return PrimaryKeyConfig(
          name: primaryKeyName,
          type: autoIncrement ? PrimaryKeyType.sequential : PrimaryKeyType.none,
          sequentialConfig: autoIncrement ? const SequentialIdConfig() : null,
        );
      }

      return const PrimaryKeyConfig();
    }

    return TableSchema._internal(
      name: json['name'] as String,
      primaryKeyConfig: getPrimaryKeyConfig(),
      fields: (json['fields'] as List)
          .map((c) => FieldSchema.fromJson(c as Map<String, dynamic>))
          .toList(),
      indexes: (json['indexes'] as List?)
              ?.map((i) => IndexSchema.fromJson(i as Map<String, dynamic>))
              .toList() ??
          [],
      foreignKeys: (json['foreignKeys'] as List?)
              ?.map(
                  (fk) => ForeignKeySchema.fromJson(fk as Map<String, dynamic>))
              .toList() ??
          [],
      isGlobal: json['isGlobal'] as bool? ?? false,
      tableId: json['tableId'] as String?,
      ttlConfig: json['ttlConfig'] is Map<String, dynamic>
          ? TableTtlConfig.fromJson(json['ttlConfig'] as Map<String, dynamic>)
          : null,
      capacityConfig: json['capacityConfig'] is Map<String, dynamic>
          ? CapacityConfig.fromJson(
              json['capacityConfig'] as Map<String, dynamic>)
          : null,
      tableUid: TableUid((json['tableUid'] as String?) ?? ''),
      schemaVersion: json['schemaVersion'] as String?,
      isSystemTable: json['isSystemTable'] as bool? ?? false,
      autoIndexes: (json['autoIndexes'] as List?)
          ?.map((i) => IndexSchema.fromJson(i as Map<String, dynamic>))
          .toList(),
    );
  }

  /// Validate data against table schema
  ///
  /// - When [applyConstraints] is true, it will modify the data to fit
  ///   constraints (e.g., truncate strings).
  /// - When [errors] is provided, detailed validation error messages will be
  ///   appended to it instead of only logging via [Logger].
  Map<String, dynamic>? validateData(
    Map<String, dynamic> data, {
    bool applyConstraints = false,
    List<String>? errors,
    bool trustedConvertedValues = false,
    Map<String, FieldSchema>? fieldMap,
    bool ignoreUnknownFields = true,

    /// When true, mutate [data] in place instead of copying.
    /// Safe only when the caller owns a freshly built map (e.g. insert prepare).
    bool mutateInPlace = false,
  }) {
    try {
      // In batch scenarios, callers can build and pass a shared fieldMap to avoid
      // reconstructing it for every record; for non-batch calls we build a local map here.
      final fieldMapLocal = fieldMap ?? {for (final f in fields) f.name: f};

      // Create a new result Map (or reuse caller's map to avoid a full copy).
      var result = mutateInPlace ? data : Map<String, dynamic>.from(data);

      // First handle primary key field
      final primaryKeyName = primaryKeyConfig.name;
      var primaryKeyValue = data[primaryKeyName];

      // Handle primary key value
      if (primaryKeyValue != null) {
        // Convert to string and handle leading/trailing spaces
        if (primaryKeyValue is int || primaryKeyValue is BigInt) {
          // Directly convert number types to string
          result[primaryKeyName] = primaryKeyValue.toString();
        } else if (primaryKeyValue is String) {
          // String type, remove leading/trailing spaces
          result[primaryKeyName] = primaryKeyValue.trim();
        } else {
          // Unsupported type
          throw DbException([
            InvalidArgumentStatus(
              type: ResultType.devInvalidPrimaryKeyFormat,
              message:
                  'Invalid primary key $primaryKeyName value type: $primaryKeyValue (should be number or string type) (table $name)',
              parameterName: primaryKeyName,
              passedValue: primaryKeyValue,
            )
          ]);
        }
      }

      // Check required (non-nullable) fields
      for (var field in fields) {
        if (!field.nullable &&
            !data.containsKey(field.name) &&
            field.name != primaryKeyName) {
          throw DbException([
            ConstraintStatus(
              type: ResultType.bizNotNullViolation,
              message:
                  'Field ${field.name} is required but not provided for table $name',
              tableName: name,
              fields: [field.name],
              conflictingKeys:
                  primaryKeyValue != null ? [primaryKeyValue] : const [],
            )
          ]);
        }
      }

      // Validate field type and constraints
      for (var entry in data.entries) {
        // If it's the primary key field, it's already validated, skip
        if (entry.key == primaryKeyName) continue;

        // Find field definition
        final fieldSchema = fieldMapLocal[entry.key];
        if (fieldSchema == null) {
          if (ignoreUnknownFields) {
            result.remove(entry.key);
            continue;
          }
          throw DbException([
            InvalidArgumentStatus(
              type: ResultType.devFieldNotFound,
              message: 'Unknown field ${entry.key} in table $name',
              parameterName: entry.key,
              passedValue: entry.value,
            )
          ]);
        }

        try {
          // Use FieldSchema's detailed validation helper to throw DbException
          fieldSchema.checkConstraints(
            entry.value,
            tableName: name,
            skipMaxLengthCheck: applyConstraints,
            trustedConvertedValue: trustedConvertedValues,
          );
        } on DbException catch (e) {
          if (primaryKeyValue != null) {
            final updatedStatuses = e.statuses.map((s) {
              if (s is ConstraintStatus) {
                return ConstraintStatus(
                  type: s.type,
                  message: s.message,
                  index: s.index,
                  tableName: s.tableName,
                  constraintName: s.constraintName,
                  fields: s.fields,
                  conflictingKeys: [primaryKeyValue],
                );
              } else if (s is InvalidArgumentStatus) {
                return InvalidArgumentStatus(
                  type: s.type,
                  message: s.message,
                  index: s.index,
                  parameterName: s.parameterName,
                  passedValue: s.passedValue,
                  primaryKey: primaryKeyValue.toString(),
                );
              }
              return s;
            }).toList();
            throw DbException(updatedStatuses);
          }
          rethrow;
        }

        // Apply constraint conditions
        if (applyConstraints && entry.value != null) {
          if (entry.value is String) {
            String stringValue = entry.value;
            if (fieldSchema.maxLength != null &&
                stringValue.length > fieldSchema.maxLength!) {
              Logger.warn(
                'Field ${fieldSchema.name} exceeds maximum length ${fieldSchema.maxLength}, will truncate',
              );
              result[entry.key] =
                  stringValue.substring(0, fieldSchema.maxLength!);
            }
          }
        }
      }

      return result;
    } on DbException catch (e) {
      if (errors != null) {
        errors.addAll(e.statuses.map((s) => s.message));
        return null;
      }
      rethrow;
    } catch (e) {
      Logger.warn('Unexpected data validation error for table $name',
          rawError: e);
      errors?.add(e.toString());
      return null;
    }
  }

  /// Validate primary key format against corresponding type requirements
  bool validatePrimaryKeyFormat(dynamic value) {
    if (value == null) return false;

    switch (primaryKeyConfig.type) {
      case PrimaryKeyType.sequential:
      case PrimaryKeyType.timestampBased:
      case PrimaryKeyType.datePrefixed:
        // Numeric format validation
        if (value is String) {
          return RegExp(r'^\d+$').hasMatch(value);
        }
        return value is int || value is BigInt;

      case PrimaryKeyType.shortCode:
        // Base62 format validation (0-9, A-Z, a-z)
        if (value is String) {
          return RegExp(r'^[0-9A-Za-z]+$').hasMatch(value);
        }
        return false;

      case PrimaryKeyType.none:
        // User-defined primary key, accept any string
        return true;
    }
  }

  /// Get MatcherType for primary key
  MatcherType getPrimaryKeyMatcherType() {
    return primaryKeyConfig.getMatcherType();
  }

  /// Get MatcherType for a field
  MatcherType getFieldMatcherType(String fieldName) {
    if (fieldName == primaryKey) {
      return getPrimaryKeyMatcherType();
    }

    // Internal TTL / FIFO ingest virtual field: datetime even when not in
    // the user field list.
    if (fieldName == internalTtlIngestTsMsField) {
      return MatcherType.datetime;
    }

    for (final f in fields) {
      if (f.name == fieldName) {
        return f.getMatcherType();
      }
    }
    Logger.warn('Field $fieldName not found, using unsupported matcher');
    return MatcherType.unsupported;
  }

  /// Encode primary key as a MemComparable component.
  ///
  /// Primary keys are treated as strings to avoid precision overflow while still
  /// supporting monotonic ordering for numeric/base62-based PKs.
  Uint8List encodePrimaryKeyComponent(String pk) {
    switch (getPrimaryKeyMatcherType()) {
      case MatcherType.pkNumericString:
      case MatcherType.pkShortCodeString:
        return MemComparableKey.encodeTextLenFirst(pk);
      case MatcherType.pkString:
      default:
        return MemComparableKey.encodeTextLex(pk);
    }
  }

  /// Encode a field value as a MemComparable component.
  ///
  /// When [truncateText] is true, long text values are truncated to 256 chars
  /// (recommended for non-unique indexes).
  Uint8List? encodeFieldComponentToMemComparable(
    String fieldName,
    dynamic value, {
    required bool truncateText,
  }) {
    if (value == null) return null;
    final mt = getFieldMatcherType(fieldName);
    switch (mt) {
      case MatcherType.pkNumericString:
      case MatcherType.pkShortCodeString:
        return MemComparableKey.encodeTextLenFirst(value.toString());
      case MatcherType.pkString:
      case MatcherType.text:
      case MatcherType.textNullable:
      case MatcherType.datetime:
      case MatcherType.datetimeNullable:
      case MatcherType.unsupported:
        var s = value.toString();
        if (truncateText && s.length > 256) {
          s = s.substring(0, 256);
        }
        return MemComparableKey.encodeTextLex(s);
      case MatcherType.integer:
      case MatcherType.integerNullable:
        final n =
            (value is num) ? value.toInt() : int.tryParse(value.toString());
        if (n == null) return MemComparableKey.encodeTextLex(value.toString());
        return MemComparableKey.encodeInt64(n);
      case MatcherType.bigInt:
      case MatcherType.bigIntNullable:
        final s = value.toString();
        // Avoid incorrect numeric ordering for negative bigints here; fall back to lex.
        if (s.startsWith('-')) {
          return MemComparableKey.encodeTextLex(s);
        }
        final asInt = int.tryParse(s);
        if (asInt != null) return MemComparableKey.encodeInt64(asInt);
        // Length-first preserves numeric order for non-negative decimal strings.
        return MemComparableKey.encodeTextLenFirst(s);
      case MatcherType.double:
      case MatcherType.doubleNullable:
        final d = (value is num)
            ? value.toDouble()
            : double.tryParse(value.toString());
        if (d == null) return MemComparableKey.encodeTextLex(value.toString());
        return MemComparableKey.encodeFloat64(d);
      case MatcherType.boolean:
      case MatcherType.booleanNullable:
        final b = (value is bool)
            ? value
            : (value.toString().toLowerCase() == 'true'
                ? true
                : (value.toString().toLowerCase() == 'false' ? false : null));
        if (b == null) return MemComparableKey.encodeTextLex(value.toString());
        return MemComparableKey.encodeBool(b);
      case MatcherType.blob:
      case MatcherType.blobNullable:
        if (value is Uint8List) return MemComparableKey.encodeBytes(value);
        return MemComparableKey.encodeTextLex(value.toString());
    }
  }

  /// Create a delimiter-free canonical key for unique refs (buffer overlay).
  ///
  /// - Does NOT truncate values (unique indexes must preserve full value).
  dynamic createCanonicalIndexKey(
    List<String> fields,
    Map<String, dynamic> record,
  ) {
    if (fields.isEmpty) return null;
    if (fields.length == 1) return record[fields[0]];
    final values = <dynamic>[];
    for (final field in fields) {
      if (!record.containsKey(field)) return null;
      final value = record[field];
      if (value == null) return null;
      values.add(value);
    }
    return values;
  }

  /// Check if primary key is ordered type
  bool isPrimaryKeyOrdered() {
    try {
      final pkConfig = primaryKeyConfig;

      // If isOrdered is explicitly set, return directly
      if (pkConfig.isOrdered != null) {
        return pkConfig.isOrdered!;
      }

      // Determine primary key type
      switch (pkConfig.type) {
        case PrimaryKeyType.timestampBased:
        case PrimaryKeyType.datePrefixed:
        case PrimaryKeyType.shortCode:
        case PrimaryKeyType.sequential:
          // These types of primary keys are ordered
          return true;
        case PrimaryKeyType.none:
          // User-defined primary key, default to unordered
          return false;
      }
    } catch (e) {
      Logger.error('Check primary key order failed', rawError: e);
      return false;
    }
  }

  /// Get default value for a field
  dynamic getDefaultValue(String fieldName) {
    // Check if it's the primary key
    if (fieldName == primaryKey) {
      // Primary key should not have a default value because it's usually generated by the system
      return null;
    }

    final field = fields.firstWhere(
      (f) => f.name == fieldName,
      orElse: () => throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devFieldNotFound,
          message: 'Unknown field $fieldName in table $name',
          parameterName: 'fieldName',
          passedValue: fieldName,
        )
      ]),
    );
    return field.getDefaultValue();
  }

  // Check if table exists
  bool isTableExists() {
    return fields.isNotEmpty;
  }

  /// Quickly generate table structure hash for judging whether table structure has changed
  /// Avoid using JSON serialization, directly calculate hash value from table structure in memory
  static String generateSchemasHash(List<TableSchema> schemas) {
    if (schemas.isEmpty) return '';

    // Use binary buffer to optimize performance
    final byteBuffer = BytesBuilder();

    // Copy and sort tables to ensure hash value consistency
    final sortedSchemas = List<TableSchema>.from(schemas)
      ..sort((a, b) => a.name.compareTo(b.name));

    for (final schema in sortedSchemas) {
      // Write table basic information
      _addStringToBuffer(byteBuffer, schema.name);

      // Write primary key configuration
      _addPrimaryKeyConfigToBuffer(byteBuffer, schema.primaryKeyConfig);

      byteBuffer.addByte(schema.isGlobal ? 1 : 0);

      // Write TTL config
      if (schema.ttlConfig != null) {
        byteBuffer.addByte(1);
        _addStringToBuffer(byteBuffer, schema.ttlConfig!.ttlMs.toString());
        if (schema.ttlConfig!.sourceField != null) {
          byteBuffer.addByte(1);
          _addStringToBuffer(byteBuffer, schema.ttlConfig!.sourceField!);
        } else {
          byteBuffer.addByte(0);
        }
      } else {
        byteBuffer.addByte(0);
      }

      // Write capacity config
      if (schema.capacityConfig != null) {
        byteBuffer.addByte(1);
        final cap = schema.capacityConfig!;
        _addStringToBuffer(byteBuffer, cap.policy.name);
        _addStringToBuffer(byteBuffer, (cap.maxEntries ?? 0).toString());
        _addStringToBuffer(byteBuffer, (cap.maxBytes ?? 0).toString());
        _addStringToBuffer(byteBuffer, cap.evictRatio.toString());
        _addStringToBuffer(byteBuffer, cap.sourceField ?? '');
      } else {
        byteBuffer.addByte(0);
      }

      // Write field information - Sort to ensure consistency
      final sortedFields = List<FieldSchema>.from(schema.fields)
        ..sort((a, b) => a.name.compareTo(b.name));

      byteBuffer.addByte(sortedFields.length);
      for (final field in sortedFields) {
        _addFieldSchemaToBuffer(byteBuffer, field);
      }

      // Write index information
      final sortedIndexes = List<IndexSchema>.from(schema.indexes)
        ..sort((a, b) => a.actualIndexName.compareTo(b.actualIndexName));

      byteBuffer.addByte(sortedIndexes.length);
      for (final index in sortedIndexes) {
        _addIndexSchemaToBuffer(byteBuffer, index);
      }

      // Write foreign key information
      final sortedForeignKeys = List<ForeignKeySchema>.from(schema.foreignKeys)
        ..sort((a, b) => a.actualName.compareTo(b.actualName));

      byteBuffer.addByte(sortedForeignKeys.length);
      for (final fk in sortedForeignKeys) {
        _addForeignKeySchemaToBuffer(byteBuffer, fk);
      }
    }

    // Calculate hash value
    final bytes = byteBuffer.toBytes();
    return SHA256.hashToHex(bytes);
  }

  /// Add primary key configuration to buffer
  static void _addPrimaryKeyConfigToBuffer(
      BytesBuilder buffer, PrimaryKeyConfig config) {
    _addStringToBuffer(buffer, config.name);
    buffer.addByte(config.type.index); // Primary key type

    if (config.isOrdered != null) {
      buffer.addByte(1);
      buffer.addByte(config.isOrdered! ? 1 : 0);
    } else {
      buffer.addByte(0); // isOrdered not set
    }

    // Check if it's the default configuration
    final isDefaultConfig = config.sequentialConfig != null &&
        config.sequentialConfig!.initialValue == 1 &&
        config.sequentialConfig!.increment == 1 &&
        !config.sequentialConfig!.useRandomIncrement;

    // If it's the default configuration or null, it's considered to have no configuration
    if (config.sequentialConfig != null && !isDefaultConfig) {
      buffer.addByte(1); // Has configuration
      final cfg = config.sequentialConfig!;
      _addInt32ToBuffer(buffer, cfg.initialValue);
      _addInt32ToBuffer(buffer, cfg.increment);
      buffer.addByte(cfg.useRandomIncrement ? 1 : 0);
    } else {
      buffer.addByte(0); // No configuration
    }
  }

  /// Add field schema to buffer
  static void _addFieldSchemaToBuffer(BytesBuilder buffer, FieldSchema field) {
    _addStringToBuffer(buffer, field.name);
    buffer.addByte(field.type.index);
    buffer.addByte(field.nullable ? 1 : 0);
    buffer.addByte(field.unique ? 1 : 0);
    buffer.addByte(field.createIndex ? 1 : 0);

    // Add defaultValueType
    buffer.addByte(field.defaultValueType.index);

    // Only check if defaultValue exists but DO NOT include its content
    buffer.addByte(field.defaultValue != null ? 1 : 0);

    // to ensure consistent hash values regardless of dynamic content

    // Special handling for BigInt type to ensure it can be recognized in table structure comparison
    if (field.type == DataType.bigInt) {
      buffer.addByte(255); // Special BigInt type marker
    }

    // Add field constraint information
    _addOptionalInt(buffer, field.maxLength);
    _addOptionalInt(buffer, field.minLength);

    // Add numeric range
    if (field.minValue != null) {
      buffer.addByte(1);
      _addStringToBuffer(buffer, field.minValue.toString());
    } else {
      buffer.addByte(0);
    }

    if (field.maxValue != null) {
      buffer.addByte(1);
      _addStringToBuffer(buffer, field.maxValue.toString());
    } else {
      buffer.addByte(0);
    }

    // Add field ID
    if (field.fieldId != null) {
      buffer.addByte(1);
      _addStringToBuffer(buffer, field.fieldId!);
    } else {
      buffer.addByte(0);
    }

    // Add comment information
    if (field.comment != null) {
      buffer.addByte(1);
      _addStringToBuffer(buffer, field.comment!);
    } else {
      buffer.addByte(0);
    }
  }

  /// Add index schema to buffer
  static void _addIndexSchemaToBuffer(BytesBuilder buffer, IndexSchema index) {
    _addStringToBuffer(buffer, index.actualIndexName);
    buffer.addByte(index.unique ? 1 : 0);
    buffer.addByte(index.type.index); // Keep original type index
    // Index fields
    final sortedIndexFields = List<String>.from(index.fields)..sort();
    buffer.addByte(sortedIndexFields.length);
    for (final fieldName in sortedIndexFields) {
      _addStringToBuffer(buffer, fieldName);
    }
    // Only fold non-default textConfig into the hash so existing schemas with
    // omitted/default textConfig preserve their exact historical schema hash.
    final textCfg = index.textConfig;
    if (textCfg != null && textCfg != TextIndexConfig.defaultConfig) {
      buffer.addByte(0x74); // 't' marker
      buffer.addByte(
          (textCfg.emitCjkUnigrams ? 1 : 0) | (textCfg.foldDiacritics ? 2 : 0));
    }
  }

  /// Add foreign key schema to buffer
  static void _addForeignKeySchemaToBuffer(
      BytesBuilder buffer, ForeignKeySchema fk) {
    _addStringToBuffer(buffer, fk.actualName);
    _addStringToBuffer(buffer, fk.referencedTable);
    buffer.addByte(fk.fields.length);
    for (final field in fk.fields) {
      _addStringToBuffer(buffer, field);
    }
    for (final field in fk.referencedFields) {
      _addStringToBuffer(buffer, field);
    }
    buffer.addByte(fk.onDelete.index);
    buffer.addByte(fk.onUpdate.index);
    buffer.addByte(fk.autoCreateIndex ? 1 : 0); // Keep original autoCreateIndex
    buffer.addByte(fk.enabled ? 1 : 0); // Keep original enabled
    if (fk.comment != null) {
      // Keep original comment
      buffer.addByte(1);
      _addStringToBuffer(buffer, fk.comment!);
    } else {
      buffer.addByte(0);
    }
  }

  /// Add string to binary buffer
  static void _addStringToBuffer(BytesBuilder buffer, String value) {
    final bytes = utf8.encode(value);
    _addInt32ToBuffer(buffer, bytes.length);
    buffer.add(bytes);
  }

  /// Add optional integer to buffer
  static void _addOptionalInt(BytesBuilder buffer, int? value) {
    if (value != null) {
      buffer.addByte(1);
      _addInt32ToBuffer(buffer, value);
    } else {
      buffer.addByte(0);
    }
  }

  /// Add 32-bit integer to buffer
  static void _addInt32ToBuffer(BytesBuilder buffer, int value) {
    buffer.addByte((value >> 24) & 0xFF);
    buffer.addByte((value >> 16) & 0xFF);
    buffer.addByte((value >> 8) & 0xFF);
    buffer.addByte(value & 0xFF);
  }

  MatcherType getMatcherTypeForIndex(String indexName) {
    final index = indexes.firstWhere((i) => i.actualIndexName == indexName,
        orElse: () => const IndexSchema(fields: []));
    if (index.fields.isNotEmpty) {
      if (index.fields.length > 1) {
        return MatcherType.text; // Composite keys are strings
      }
      if (index.fields.length == 1) {
        return getFieldMatcherType(index.fields.first);
      }
    }

    // could be an auto-unique index
    if (indexName.startsWith('uniq_')) {
      final fieldName = indexName.substring(5);
      return getFieldMatcherType(fieldName);
    }
    return MatcherType.unsupported;
  }
}

/// field schema
class FieldSchema {
  static const _unsetValue = Object();

  final String name;
  final DataType
      type; // data type, Recommend integer primary key for efficient indexing
  final bool nullable;
  final dynamic defaultValue;
  final bool unique;
  final bool createIndex; // create index for this field
  final int? maxLength; // for text fields
  final int? minLength; // for text fields
  final num? minValue; // for numeric fields (integer, double)
  final num? maxValue; // for numeric fields (integer, double)
  final String? comment; // field comment
  final String?
      fieldId; // Unique identifier for fields, used for rename detection

  /// Default value type, used for special default value processing (e.g. timestamp)
  final DefaultValueType defaultValueType;

  /// Configuration for vector fields ([dimensions]).
  ///
  /// **Required** when [type] is [DataType.vector] (`dimensions` in 1..max).
  /// Nullable only so non-vector fields can omit it; schema validation rejects
  /// `DataType.vector` without a positive [VectorFieldConfig.dimensions].
  final VectorFieldConfig? vectorConfig;

  const FieldSchema({
    required this.name,
    required this.type,
    this.nullable = true,
    this.defaultValue,
    this.unique = false,
    this.createIndex = false,
    this.maxLength,
    this.minLength,
    this.minValue,
    this.maxValue,
    this.comment,
    this.fieldId,
    this.vectorConfig,
    this.defaultValueType = DefaultValueType.none,
  });

  /// Create copy with modifications
  FieldSchema copyWith({
    String? name,
    DataType? type,
    bool? nullable,
    dynamic defaultValue = _unsetValue,
    bool? unique,
    bool? createIndex,
    int? maxLength,
    int? minLength,
    num? minValue,
    num? maxValue,
    String? comment,
    String? fieldId,
    VectorFieldConfig? vectorConfig,
    DefaultValueType? defaultValueType,
  }) {
    return FieldSchema(
      name: name ?? this.name,
      type: type ?? this.type,
      nullable: nullable ?? this.nullable,
      defaultValue:
          defaultValue == _unsetValue ? this.defaultValue : defaultValue,
      unique: unique ?? this.unique,
      createIndex: createIndex ?? this.createIndex,
      maxLength: maxLength ?? this.maxLength,
      minLength: minLength ?? this.minLength,
      minValue: minValue ?? this.minValue,
      maxValue: maxValue ?? this.maxValue,
      comment: comment ?? this.comment,
      fieldId: fieldId ?? this.fieldId,
      vectorConfig: vectorConfig ?? this.vectorConfig,
      defaultValueType: defaultValueType ?? this.defaultValueType,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'type': type.toString(),
      'nullable': nullable,
      'defaultValue': defaultValue,
      'maxLength': maxLength,
      'minLength': minLength,
      'minValue': minValue,
      'maxValue': maxValue,
      'unique': unique,
      'createIndex': createIndex,
      'comment': comment,
      if (fieldId != null) 'fieldId': fieldId,
      if (vectorConfig != null) 'vectorConfig': vectorConfig!.toJson(),
      // Only serialize if not none
      if (defaultValueType != DefaultValueType.none)
        'defaultValueType': defaultValueType.toString().split('.').last,
    };
  }

  /// Create from partial updates
  factory FieldSchema.fromJson(Map<String, dynamic> json) {
    DataType getType() {
      if (json['type'] == null) return DataType.text;
      if (json['type'] is DataType) return json['type'] as DataType;

      try {
        return DataType.values.firstWhere(
          (e) => e.toString() == json['type'],
        );
      } catch (_) {
        return DataType.text;
      }
    }

    // Parse default value type
    DefaultValueType getDefaultValueType() {
      final typeStr = json['defaultValueType'] as String?;
      if (typeStr == null) return DefaultValueType.none;

      switch (typeStr.toLowerCase()) {
        case 'currenttimestamp':
          return DefaultValueType.currentTimestamp;
        default:
          return DefaultValueType.none;
      }
    }

    final type = getType();

    // Parse vector configuration if it's a vector field
    VectorFieldConfig? vectorConfig;
    if (type == DataType.vector && json['vectorConfig'] != null) {
      vectorConfig = VectorFieldConfig.fromJson(
          json['vectorConfig'] as Map<String, dynamic>);
    }

    return FieldSchema(
      name: json['name'] as String,
      type: type,
      nullable: json['nullable'] as bool? ?? true,
      defaultValue: json['defaultValue'],
      unique: json['unique'] as bool? ?? false,
      createIndex: json['createIndex'] as bool? ?? false,
      maxLength: json['maxLength'] as int?,
      minLength: json['minLength'] as int?,
      minValue: json['minValue'] as num?,
      maxValue: json['maxValue'] as num?,
      comment: json['comment'] as String?,
      fieldId: json['fieldId'] as String?,
      vectorConfig: vectorConfig,
      defaultValueType: getDefaultValueType(),
    );
  }

  /// Get default value for this field
  dynamic getDefaultValue() {
    // handle special default value type
    if (defaultValueType == DefaultValueType.currentTimestamp) {
      if (type == DataType.datetime) {
        return DateTime.now().toIso8601String();
      }
      if (type == DataType.integer) {
        return DateTime.now().millisecondsSinceEpoch;
      }
      if (type == DataType.bigInt) {
        return BigInt.from(DateTime.now().millisecondsSinceEpoch);
      }
      return DateTime.now().toIso8601String();
    }

    // use static default value
    if (defaultValue != null) {
      return _convertValueInternal(defaultValue);
    }

    // allow null and no default value, return null
    return null;
  }

  /// Get field value: handle null value and execute type conversion
  dynamic convertValue(dynamic value) {
    // handle null value
    if (value == null) {
      return getDefaultValue();
    }

    // execute type conversion for non-null value
    return _convertValueInternal(value);
  }

  /// Type conversion (internal method).
  ///
  /// Hot path: values already in the declared Dart/storage form return immediately
  /// (no re-parse). This matters for batchInsert prepare where typed app records
  /// are the common case -- especially [DataType.datetime] strings, where
  /// `DateTime.parse` + `toIso8601String` previously dominated CPU.
  dynamic _convertValueInternal(dynamic value) {
    if (value == null) return null;

    switch (type) {
      case DataType.integer:
        if (value is int) return value;
        if (value is double) return value.round();
        if (value is String) return int.tryParse(value);
        if (value is bool) return value ? 1 : 0;
        if (value is DateTime) {
          return value.millisecondsSinceEpoch;
        }
        if (value is BigInt) {
          // Try to convert BigInt to int, return null or max value if out of range
          if (value <= BigInt.from(9007199254740991) &&
              value >= BigInt.from(-9007199254740991)) {
            return value.toInt();
          }
          return null; // Out of range
        }
        return null;
      case DataType.bigInt:
        if (value is BigInt) return value;
        if (value is int) return BigInt.from(value);
        if (value is String) {
          try {
            return BigInt.parse(value);
          } catch (_) {
            return null;
          }
        }
        if (value is bool) {
          return value ? BigInt.from(1) : BigInt.from(0);
        }
        if (value is DateTime) {
          return BigInt.from(value.millisecondsSinceEpoch);
        }
        return null;
      case DataType.double:
        if (value is double) return value;
        if (value is int) return value.toDouble();
        if (value is String) return double.tryParse(value);
        if (value is bool) return value ? 1.0 : 0.0;
        if (value is DateTime) {
          return value.millisecondsSinceEpoch.toDouble();
        }
        if (value is BigInt) {
          // Try to convert BigInt to double, may lose precision
          try {
            return value.toDouble();
          } catch (e) {
            return null;
          }
        }
        return null;
      case DataType.text:
        if (value is String) {
          if (value.isEmpty) return value;
          final int first = value.codeUnitAt(0);
          final int last = value.codeUnitAt(value.length - 1);
          if (first > 0x20 && last > 0x20) return value;
          return value.trim();
        }
        if (value is DateTime) {
          try {
            return value.toIso8601String();
          } catch (e) {
            Logger.warn('Failed to convert DateTime to string: $value',
                rawError: e);
            return null;
          }
        }
        final rawString = value.toString();
        return rawString.trim();
      case DataType.blob:
        if (value is Uint8List) return value;
        if (value is String) {
          return Uint8List.fromList(utf8.encode(value));
        }
        if (value is List<int>) return Uint8List.fromList(value);
        return null;
      case DataType.boolean:
        if (value is bool) return value;
        if (value is int) return value != 0;
        if (value is double) return value != 0.0;
        if (value is String) {
          final lower = value.toLowerCase();
          return lower == 'true' || lower == '1' || lower == 'yes';
        }
        if (value is BigInt) return value != BigInt.zero;
        return null;
      case DataType.datetime:
        // Storage form is ISO-8601 String. Trust already-string values:
        // re-parse+serialize is O(chars) per cell and dominated batchInsert
        // prepare when apps pass datetime strings (or shared batch timestamps).
        if (value is String) return value;
        if (value is DateTime) return value.toIso8601String();
        if (value is int) {
          try {
            return DateTime.fromMillisecondsSinceEpoch(value).toIso8601String();
          } catch (e) {
            Logger.warn('Failed to convert timestamp to DateTime: $value',
                rawError: e);
            return null;
          }
        }
        if (value is BigInt) {
          try {
            if (value <= BigInt.from(8640000000000000) &&
                value >= BigInt.from(-8640000000000000)) {
              return DateTime.fromMillisecondsSinceEpoch(value.toInt())
                  .toIso8601String();
            }
            return null; // Out of range
          } catch (e) {
            Logger.warn('Failed to convert BigInt to DateTime: $value',
                rawError: e);
            return null;
          }
        }
        return null;
      case DataType.array:
        if (value is List) return value;
        if (value is String) {
          try {
            return jsonDecode(value) as List?;
          } catch (_) {
            return [value];
          }
        }
        return value == null ? null : [value];
      case DataType.vector:
        if (value is VectorData) return value;
        if (value is List && value.every((v) => v is num)) {
          return VectorData.fromList(value.cast<num>());
        }
        if (value is Uint8List) {
          try {
            return VectorData.fromBytes(value);
          } catch (e) {
            Logger.warn('Failed to convert binary data to vector', rawError: e);
            return null;
          }
        }
        if (value is String) {
          try {
            final jsonList = jsonDecode(value);
            if (jsonList is List && jsonList.every((v) => v is num)) {
              return VectorData.fromList(jsonList.cast<num>());
            }
          } catch (e) {
            Logger.warn('Failed to parse vector from string: $value',
                rawError: e);
          }
        }
        return null;
      case DataType.json:
        if (value is Map) return value;
        if (value is String) {
          try {
            final decoded = jsonDecode(value);
            if (decoded is Map) {
              return decoded;
            }
            return null;
          } catch (_) {
            return null;
          }
        }
        return null;
      case DataType.dynamic:
        return value;
      case DataType.sparse:
        if (value is SparseVectorData) {
          // Copy typed lists so caller-side in-place mutations after insert/flush
          // cannot silently alias tableRecordCache snapshots.
          return SparseVectorData(
            Uint32List.fromList(value.indices),
            Float32List.fromList(value.values),
          );
        }
        if (value is Uint8List) {
          try {
            return SparseVectorData.fromBytes(value);
          } catch (_) {
            return null;
          }
        }
        if (value is Map) {
          try {
            return SparseVectorData.fromMap(value.map(
              (key, item) => MapEntry(key as Object, (item as num)),
            ));
          } catch (_) {
            return null;
          }
        }
        return null;
    }
  }

  /// Get detailed validation error message for a value.
  ///
  /// Validate field constraints and throw [DbException] on failure.
  void checkConstraints(
    dynamic value, {
    required String tableName,
    bool skipMaxLengthCheck = false,
    bool trustedConvertedValue = false,
  }) {
    if (value == null && !nullable) {
      throw DbException([
        ConstraintStatus(
          type: ResultType.bizNotNullViolation,
          message:
              'Field $name is required and cannot be null (table $tableName)',
          tableName: tableName,
          fields: [name],
        )
      ]);
    }

    if (value != null) {
      // Check data type.
      if (!trustedConvertedValue && !isValidDataType(value, type)) {
        throw DbException([
          InvalidArgumentStatus(
            type: ResultType.devInvalidArgumentType,
            message:
                'Field $name expects type $type but got ${value.runtimeType} (table $tableName)',
            parameterName: name,
            passedValue: value,
          )
        ]);
      }

      // Check string length constraints
      if (value is String) {
        if (!skipMaxLengthCheck &&
            maxLength != null &&
            value.length > maxLength!) {
          throw DbException([
            ConstraintStatus(
              type: ResultType.bizValueExceedsMaxLength,
              message:
                  'Field $name length ${value.length} exceeds maxLength $maxLength (table $tableName)',
              tableName: tableName,
              fields: [name],
              conflictingKeys: [value],
            )
          ]);
        }
        if (minLength != null && value.length < minLength!) {
          throw DbException([
            ConstraintStatus(
              type: ResultType.bizValueLessThanMinLength,
              message:
                  'Field $name length ${value.length} is less than minLength $minLength (table $tableName)',
              tableName: tableName,
              fields: [name],
              conflictingKeys: [value],
            )
          ]);
        }
      }

      // Check numeric value constraints
      if (value is num) {
        if (minValue != null && value < minValue!) {
          throw DbException([
            ConstraintStatus(
              type: ResultType.bizValueLessThanMinValue,
              message:
                  'Field $name value $value is less than minValue $minValue (table $tableName)',
              tableName: tableName,
              fields: [name],
              conflictingKeys: [value],
            )
          ]);
        }
        if (maxValue != null && value > maxValue!) {
          throw DbException([
            ConstraintStatus(
              type: ResultType.bizValueExceedsMaxValue,
              message:
                  'Field $name value $value exceeds maxValue $maxValue (table $tableName)',
              tableName: tableName,
              fields: [name],
              conflictingKeys: [value],
            )
          ]);
        }
      }

      // Vector width must match field config (insert / update).
      if (type == DataType.vector && value is VectorData) {
        final expected = vectorConfig?.dimensions;
        if (expected != null && expected > 0 && value.dimensions != expected) {
          throw DbException([
            InvalidArgumentStatus(
              type: ResultType.devVectorDimensionMismatch,
              message:
                  'Field $name expects $expected dimensions but got ${value.dimensions} (table $tableName)',
              parameterName: name,
              passedValue: value.dimensions,
            )
          ]);
        }
      }
    }
  }

  /// Whether this field has min/max length/value or vector-width constraints.
  ///
  /// Any [DataType.vector] needs the insert [checkConstraints] pass so width
  /// mismatches are rejected ([vectorConfig] is already required at schema open).
  bool get hasValueConstraints =>
      maxLength != null ||
      minLength != null ||
      minValue != null ||
      maxValue != null ||
      type == DataType.vector;

  /// Fast validation and conversion in one pass for batch update/insert paths.
  ///
  /// If the proposed value already matches the target type and satisfies constraints,
  /// returns the valid value directly without redundant type checks and duplicate conversions.
  dynamic fastValidateAndConvert(dynamic value, {required String tableName}) {
    if (value == null) {
      if (!nullable) {
        throw DbException([
          ConstraintStatus(
            type: ResultType.bizNotNullViolation,
            message:
                'Field $name is required and cannot be null (table $tableName)',
            tableName: tableName,
            fields: [name],
          )
        ]);
      }
      return null;
    }

    // Fast path: direct type match without extra conversions
    switch (type) {
      case DataType.text:
        if (value is String) {
          if (maxLength != null && value.length > maxLength!) {
            return value.substring(0, maxLength!);
          }
          if (minLength != null && value.length < minLength!) {
            throw DbException([
              ConstraintStatus(
                type: ResultType.bizValueLessThanMinLength,
                message:
                    'Field $name length ${value.length} is less than minLength $minLength (table $tableName)',
                tableName: tableName,
                fields: [name],
                conflictingKeys: [value],
              )
            ]);
          }
          return value;
        }
        break;
      case DataType.integer:
        if (value is int) {
          if (minValue != null && value < minValue!) {
            throw DbException([
              ConstraintStatus(
                type: ResultType.bizValueLessThanMinValue,
                message:
                    'Field $name value $value is less than minValue $minValue (table $tableName)',
                tableName: tableName,
                fields: [name],
                conflictingKeys: [value],
              )
            ]);
          }
          if (maxValue != null && value > maxValue!) {
            throw DbException([
              ConstraintStatus(
                type: ResultType.bizValueExceedsMaxValue,
                message:
                    'Field $name value $value exceeds maxValue $maxValue (table $tableName)',
                tableName: tableName,
                fields: [name],
                conflictingKeys: [value],
              )
            ]);
          }
          return value;
        }
        break;
      case DataType.double:
        if (value is double) {
          if (minValue != null && value < minValue!) {
            throw DbException([
              ConstraintStatus(
                type: ResultType.bizValueLessThanMinValue,
                message:
                    'Field $name value $value is less than minValue $minValue (table $tableName)',
                tableName: tableName,
                fields: [name],
                conflictingKeys: [value],
              )
            ]);
          }
          if (maxValue != null && value > maxValue!) {
            throw DbException([
              ConstraintStatus(
                type: ResultType.bizValueExceedsMaxValue,
                message:
                    'Field $name value $value exceeds maxValue $maxValue (table $tableName)',
                tableName: tableName,
                fields: [name],
                conflictingKeys: [value],
              )
            ]);
          }
          return value;
        }
        break;
      case DataType.boolean:
        if (value is bool) {
          return value;
        }
        break;
      case DataType.dynamic:
        return value;
      default:
        break;
    }

    // Fallback: convert then validate (same order as insert / update validate).
    // Checking the raw type first rejects legitimate coercions (e.g. PK String →
    // integer FK during CASCADE onUpdate).
    final converted = convertValue(value);
    if (converted == null && value != null) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devInvalidArgumentType,
          message:
              'Field $name expects type $type but cannot convert ${value.runtimeType} value $value (table $tableName)',
          parameterName: name,
          passedValue: value,
        )
      ]);
    }
    checkConstraints(
      converted,
      tableName: tableName,
      skipMaxLengthCheck: true,
      trustedConvertedValue: true,
    );
    if (converted is String &&
        maxLength != null &&
        converted.length > maxLength!) {
      return converted.substring(0, maxLength!);
    }
    return converted;
  }

  /// Returns `null` when the value is valid, otherwise returns a human-readable
  /// description of which constraint failed. This is designed for single-record
  /// validation and does not perform any table-wide scan.
  String? getValidationError(
    dynamic value, {
    bool skipMaxLengthCheck = false,
    bool trustedConvertedValue = false,
    required String tableName,
  }) {
    try {
      checkConstraints(
        value,
        tableName: tableName,
        skipMaxLengthCheck: skipMaxLengthCheck,
        trustedConvertedValue: trustedConvertedValue,
      );
      return null;
    } on DbException catch (e) {
      return e.statuses.first.message;
    }
  }

  /// Validate value against field constraints
  bool validateValue(dynamic value,
      {bool skipMaxLengthCheck = false, required String tableName}) {
    return getValidationError(
          value,
          skipMaxLengthCheck: skipMaxLengthCheck,
          tableName: tableName,
        ) ==
        null;
  }

  /// Validate value for update operation against field constraints
  bool validateUpdateValue(dynamic value, {required String tableName}) {
    try {
      checkConstraints(
        value,
        tableName: tableName,
        skipMaxLengthCheck: true,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Check if value matches data type
  bool isValidDataType(dynamic value, DataType type) {
    if (value == null) return true;
    switch (type) {
      case DataType.integer:
        return value is int;
      case DataType.bigInt:
        return value is BigInt ||
            (value is String && BigInt.tryParse(value) != null) ||
            value is int;
      case DataType.double:
        return value is double || value is int;
      case DataType.text:
        return value is String;
      case DataType.blob:
        return value is Uint8List;
      case DataType.boolean:
        return value is bool;
      case DataType.datetime:
        if (value is String) {
          try {
            DateTime.parse(value);
            return true;
          } catch (_) {
            return false;
          }
        }
        return false;
      case DataType.array:
        return value is List;
      case DataType.vector:
        // Accept VectorData, List of numbers, or byte representation
        return value is VectorData ||
            (value is List && value.every((v) => v is num)) ||
            value is Uint8List;
      case DataType.sparse:
        return value is SparseVectorData || value is Map || value is Uint8List;
      case DataType.json:
        return value is Map;
      case DataType.dynamic:
        return true;
    }
  }

  /// Get matcher type for field
  MatcherType getMatcherType() {
    switch (type) {
      case DataType.integer:
        return nullable ? MatcherType.integerNullable : MatcherType.integer;
      case DataType.bigInt:
        return nullable ? MatcherType.bigIntNullable : MatcherType.bigInt;
      case DataType.double:
        return nullable ? MatcherType.doubleNullable : MatcherType.double;
      case DataType.text:
        return nullable ? MatcherType.textNullable : MatcherType.text;
      case DataType.boolean:
        return nullable ? MatcherType.booleanNullable : MatcherType.boolean;
      case DataType.datetime:
        return nullable ? MatcherType.datetimeNullable : MatcherType.datetime;
      case DataType.blob:
        return nullable ? MatcherType.blobNullable : MatcherType.blob;
      default:
        return MatcherType.unsupported;
    }
  }
}

/// index schema
class IndexSchema {
  final String? indexName;
  final List<String> fields;
  final bool unique;
  final IndexType type;

  /// Vector index configuration.
  ///
  /// **Required** when [type] is [IndexType.vector] (algorithm + distance
  /// metric). Omitting it fails [TableSchema] validation — there is no
  /// silent default at schema open time.
  final VectorIndexConfig? vectorConfig;

  /// Optional text index configuration for [IndexType.text].
  ///
  /// When omitted (`null`), the engine uses [TextIndexConfig.defaultConfig].
  /// Updating [textConfig] takes effect on subsequent writes and queries
  /// without forcing a full-table index rebuild.
  final TextIndexConfig? textConfig;

  /// Stable unique identifier (immutable across renames).
  final IndexUid indexUid;

  const IndexSchema({
    this.indexName,
    required this.fields,
    this.unique = false,
    this.type = IndexType.btree,
    this.vectorConfig,
    this.textConfig,
  }) : indexUid = IndexUid.empty;

  const IndexSchema._internal({
    this.indexName,
    required this.fields,
    required this.unique,
    required this.type,
    this.vectorConfig,
    this.textConfig,
    this.indexUid = IndexUid.empty,
  });

  /// Reconstruct a fully persisted index snapshot (binary codec / migration).
  factory IndexSchema.rehydrate({
    String? indexName,
    required List<String> fields,
    bool unique = false,
    IndexType type = IndexType.btree,
    VectorIndexConfig? vectorConfig,
    TextIndexConfig? textConfig,
    IndexUid indexUid = IndexUid.empty,
  }) {
    return IndexSchema._internal(
      indexName: indexName,
      fields: fields,
      unique: unique,
      type: type,
      vectorConfig: vectorConfig,
      textConfig: textConfig,
      indexUid: indexUid,
    );
  }

  /// get actual index name
  String get actualIndexName {
    final prefix = unique ? 'uniq_' : 'idx_';
    // unified prefix
    final baseName = indexName ?? fields.join('_');
    return '$prefix$baseName';
  }

  factory IndexSchema.fromJson(Map<String, dynamic> json) {
    // Parse the index type
    IndexType getIndexType() {
      final typeStr = json['type'] as String?;
      if (typeStr == null) return IndexType.btree;

      // Match using lowercase to be more forgiving
      switch (typeStr.toLowerCase()) {
        case 'hash':
        case 'bitmap':
          return IndexType.btree;
        case 'vector':
          return IndexType.vector;
        case 'text':
          return IndexType.text;
        case 'sparse':
          return IndexType.sparse;
        default:
          return IndexType.btree;
      }
    }

    // Parse type
    final indexType = getIndexType();

    // Parse vector configuration if it's a vector index
    VectorIndexConfig? vectorConfig;
    if (indexType == IndexType.vector && json['vectorConfig'] != null) {
      vectorConfig = VectorIndexConfig.fromJson(
          json['vectorConfig'] as Map<String, dynamic>);
    }

    TextIndexConfig? textConfig;
    if (indexType == IndexType.text && json['textConfig'] != null) {
      textConfig =
          TextIndexConfig.fromJson(json['textConfig'] as Map<String, dynamic>);
    }

    return IndexSchema._internal(
      indexName: json['indexName'] as String?,
      fields: (json['fields'] as List).cast<String>(),
      unique: json['unique'] as bool? ?? false,
      type: indexType,
      vectorConfig: vectorConfig,
      textConfig: textConfig,
      indexUid:
          IndexUid.tryParse(json['indexUid'] as String?) ?? IndexUid.empty,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      if (indexName != null) 'indexName': indexName,
      'fields': fields,
      'unique': unique,
      'type': type.toString().split('.').last,
      if (vectorConfig != null) 'vectorConfig': vectorConfig!.toJson(),
      if (textConfig != null) 'textConfig': textConfig!.toJson(),
      if (indexUid.isNotEmpty) 'indexUid': indexUid,
    };
  }

  IndexSchema copyWith({
    String? indexName,
    List<String>? fields,
    bool? unique,
    IndexType? type,
    VectorIndexConfig? vectorConfig,
    TextIndexConfig? textConfig,
    IndexUid? indexUid,
  }) {
    return IndexSchema._internal(
      indexName: indexName ?? this.indexName,
      fields: fields ?? this.fields,
      unique: unique ?? this.unique,
      type: type ?? this.type,
      vectorConfig: vectorConfig ?? this.vectorConfig,
      textConfig: textConfig ?? this.textConfig,
      indexUid: indexUid ?? this.indexUid,
    );
  }
}

/// Table TTL configuration.
///
/// - [ttlMs] is the TTL duration in milliseconds and must be > 0.
/// - [sourceField]:
///   - **Required** for new tables and when enabling TTL on an existing table
///     that did not previously use TTL.
///   - **Optional only for online compatibility**: tables that already persist
///     TTL with a null/empty [sourceField] may keep omitting it (virtual
///     `_system_ingest_ts_ms` index). Prefer migrating to an explicit field.
///   - When set, must be a non-nullable `DataType.datetime` field with
///     `DefaultValueType.currentTimestamp`.
class TableTtlConfig {
  final int ttlMs;
  final String? sourceField;

  const TableTtlConfig({
    required this.ttlMs,
    this.sourceField,
  });

  /// Whether validation must require a non-empty [sourceField].
  ///
  /// - New table → yes.
  /// - Existing table enabling TTL for the first time → yes.
  /// - Existing table that already used omitted sourceField (virtual ingest)
  ///   → no (grandfather; avoids multi-million-row index rebuilds).
  /// - Existing table that already had an explicit sourceField → yes.
  static bool shouldRequireSourceField({
    required TableTtlConfig? oldTtl,
    required TableTtlConfig? newTtl,
    required bool isNewTable,
  }) {
    if (newTtl == null) return false;
    if (isNewTable) return true;
    if (oldTtl == null) return true;
    final oldField = oldTtl.sourceField;
    final oldImplicit = oldField == null || oldField.isEmpty;
    return !oldImplicit;
  }

  Map<String, dynamic> toJson() {
    return {
      'ttlMs': ttlMs,
      if (sourceField != null) 'sourceField': sourceField,
    };
  }

  factory TableTtlConfig.fromJson(Map<String, dynamic> json) {
    return TableTtlConfig(
      ttlMs: (json['ttlMs'] as num?)?.toInt() ?? 0,
      sourceField: json['sourceField'] as String?,
    );
  }

  TableTtlConfig copyWith({
    int? ttlMs,
    String? sourceField,
    bool clearSourceField = false,
  }) {
    return TableTtlConfig(
      ttlMs: ttlMs ?? this.ttlMs,
      sourceField: clearSourceField ? null : (sourceField ?? this.sourceField),
    );
  }

  void checkTtlConfig(
    TableSchema schema, {
    bool requireSourceField = false,
  }) {
    if (ttlMs <= 0) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTtlConfig,
          message:
              'TTL duration for table "${schema.name}" must be greater than 0.',
          tableName: schema.name,
        )
      ]);
    }

    final field = sourceField;
    if (field == null || field.isEmpty) {
      if (requireSourceField) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaTtlConfig,
            message: 'TTL sourceField is required for table "${schema.name}". '
                'Provide a non-nullable DataType.datetime field with '
                'DefaultValueType.currentTimestamp. Omitting sourceField '
                'is only allowed for tables that already used that legacy mode.',
            tableName: schema.name,
            field: 'sourceField',
          )
        ]);
      }
      return;
    }

    final matched = schema.fields.where((f) => f.name == field);
    if (matched.isEmpty) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTtlConfig,
          message:
              'TTL source field "$field" does not exist in table "${schema.name}".',
          tableName: schema.name,
          field: field,
        )
      ]);
    }

    final fieldSchema = matched.first;
    if (fieldSchema.type != DataType.datetime) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTtlConfig,
          message:
              'TTL source field "$field" must be DataType.datetime, but got ${fieldSchema.type.name} in table "${schema.name}".',
          tableName: schema.name,
          field: field,
          wrongValue: fieldSchema.type.name,
        )
      ]);
    }

    if (fieldSchema.nullable) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTtlConfig,
          message:
              'TTL source field "$field" must be non-nullable in table "${schema.name}".',
          tableName: schema.name,
          field: field,
          wrongValue: {'nullable': true},
        )
      ]);
    }

    if (fieldSchema.defaultValueType != DefaultValueType.currentTimestamp) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaTtlConfig,
          message:
              'TTL source field "$field" must use DefaultValueType.currentTimestamp to ensure automatic ingestion timestamp filling in table "${schema.name}".',
          tableName: schema.name,
          field: field,
          wrongValue: fieldSchema.defaultValueType.name,
        )
      ]);
    }
  }
}

/// User-data capacity eviction policy.
///
/// Distinct from engine-internal page/record cache eviction modes.
enum CapacityEvictionPolicy {
  /// Evict oldest insertions first.
  fifo,

  /// Evict least-recently-written records first.
  ///
  /// Tables require [CapacityConfig.sourceField]. KV does not use sourceField.
  lru,
}

/// Shared capacity eviction configuration for tables and KV stores.
///
/// - At least one of [maxEntries] / [maxBytes] must be set and > 0.
/// - High watermark = max*; low watermark = max* * (1 - [evictRatio]).
/// - Table [CapacityEvictionPolicy.lru] always requires [sourceField].
/// - Table [CapacityEvictionPolicy.fifo] requires [sourceField] **only** when
///   [PrimaryKeyType.none] (no engine-assigned primary key).
/// - FIFO with any other primary key type must leave [sourceField] null
///   (evict by primary key order).
/// - KV capacity configs must leave [sourceField] null (engine-managed).
class CapacityConfig {
  static const double defaultEvictRatio = 0.30;
  static const double minEvictRatio = 0.05;
  static const double maxEvictRatio = 0.50;

  /// Maximum record/key count. Null = not constrained by count.
  final int? maxEntries;

  /// Approximate maximum storage size in bytes. Null = not constrained by size.
  final int? maxBytes;

  /// Eviction policy. Defaults to [CapacityEvictionPolicy.fifo].
  final CapacityEvictionPolicy policy;

  /// Fraction of capacity to free when over the high watermark.
  /// Clamped to [[minEvictRatio], [maxEvictRatio]].
  final double evictRatio;

  /// Table ordering field (user `DataType.datetime`).
  ///
  /// Required only for:
  /// - [CapacityEvictionPolicy.lru]
  /// - [CapacityEvictionPolicy.fifo] when primary key type is [PrimaryKeyType.none]
  ///
  /// Must be null for KV capacity and for FIFO with engine-assigned PKs.
  final String? sourceField;

  const CapacityConfig({
    this.maxEntries,
    this.maxBytes,
    this.policy = CapacityEvictionPolicy.fifo,
    double evictRatio = defaultEvictRatio,
    this.sourceField,
  }) : evictRatio = evictRatio < minEvictRatio
            ? minEvictRatio
            : (evictRatio > maxEvictRatio ? maxEvictRatio : evictRatio);

  /// True when FIFO evicts by ascending primary key (any type except [none]).
  bool usesPrimaryKeyFifo(PrimaryKeyType pkType) {
    return policy == CapacityEvictionPolicy.fifo &&
        pkType != PrimaryKeyType.none;
  }

  /// True when FIFO + [PrimaryKeyType.none] needs a durable [sourceField] index.
  bool needsFifoSourceFieldIndex(PrimaryKeyType pkType) {
    return policy == CapacityEvictionPolicy.fifo &&
        pkType == PrimaryKeyType.none;
  }

  int? highEntries() => maxEntries;
  int? lowEntries() {
    final high = maxEntries;
    if (high == null || high <= 0) return null;
    return (high * (1.0 - evictRatio)).floor().clamp(0, high);
  }

  int? highBytes() => maxBytes;
  int? lowBytes() {
    final high = maxBytes;
    if (high == null || high <= 0) return null;
    return (high * (1.0 - evictRatio)).floor().clamp(0, high);
  }

  Map<String, dynamic> toJson() {
    return {
      if (maxEntries != null) 'maxEntries': maxEntries,
      if (maxBytes != null) 'maxBytes': maxBytes,
      'policy': policy.name,
      'evictRatio': evictRatio,
      if (sourceField != null) 'sourceField': sourceField,
    };
  }

  factory CapacityConfig.fromJson(Map<String, dynamic> json) {
    final policyName = (json['policy'] as String?) ?? 'fifo';
    final policy = CapacityEvictionPolicy.values.firstWhere(
      (e) => e.name == policyName,
      orElse: () => CapacityEvictionPolicy.fifo,
    );
    return CapacityConfig(
      maxEntries: (json['maxEntries'] as num?)?.toInt(),
      maxBytes: (json['maxBytes'] as num?)?.toInt(),
      policy: policy,
      evictRatio: (json['evictRatio'] as num?)?.toDouble() ?? defaultEvictRatio,
      sourceField: json['sourceField'] as String?,
    );
  }

  CapacityConfig copyWith({
    int? maxEntries,
    int? maxBytes,
    CapacityEvictionPolicy? policy,
    double? evictRatio,
    String? sourceField,
    bool clearMaxEntries = false,
    bool clearMaxBytes = false,
    bool clearSourceField = false,
  }) {
    return CapacityConfig(
      maxEntries: clearMaxEntries ? null : (maxEntries ?? this.maxEntries),
      maxBytes: clearMaxBytes ? null : (maxBytes ?? this.maxBytes),
      policy: policy ?? this.policy,
      evictRatio: evictRatio ?? this.evictRatio,
      sourceField: clearSourceField ? null : (sourceField ?? this.sourceField),
    );
  }

  void checkCapacityConfig(TableSchema schema) {
    final entriesOk = maxEntries != null && maxEntries! > 0;
    final bytesOk = maxBytes != null && maxBytes! > 0;
    if (!entriesOk && !bytesOk) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message:
              'Capacity config for table "${schema.name}" requires at least one of maxEntries/maxBytes > 0.',
          tableName: schema.name,
          wrongValue: {
            'maxEntries': maxEntries,
            'maxBytes': maxBytes,
          },
        )
      ]);
    }

    final pkType = schema.primaryKeyConfig.type;
    final field = sourceField;
    final hasSource = field != null && field.isNotEmpty;

    // FIFO + engine-assigned PK: sourceField is not used (and not allowed).
    if (usesPrimaryKeyFifo(pkType)) {
      if (hasSource) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devInvalidSchemaCapacityConfig,
            message:
                'Capacity FIFO for table "${schema.name}": sourceField is only required/allowed when primaryKey type is none, or when policy is lru. '
                'With primaryKey type ${pkType.name}, omit sourceField (FIFO uses primary key order).',
            tableName: schema.name,
            field: field,
          )
        ]);
      }
      return;
    }

    // LRU, or FIFO + PrimaryKeyType.none: durable datetime sourceField required.
    final policyLabel = policy == CapacityEvictionPolicy.lru ? 'LRU' : 'FIFO';
    if (!hasSource) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message: policy == CapacityEvictionPolicy.lru
              ? 'Capacity LRU for table "${schema.name}" requires sourceField (a DataType.datetime field used for eviction order).'
              : 'Capacity FIFO for table "${schema.name}" with primaryKey type none requires sourceField (insert-time DataType.datetime; do not update it).',
          tableName: schema.name,
        )
      ]);
    }

    final matched = schema.fields.where((f) => f.name == field);
    if (matched.isEmpty) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message:
              'Capacity $policyLabel source field "$field" does not exist in table "${schema.name}".',
          tableName: schema.name,
          field: field,
        )
      ]);
    }

    final fieldSchema = matched.first;
    if (fieldSchema.type != DataType.datetime) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message:
              'Capacity $policyLabel source field "$field" must be DataType.datetime, but got ${fieldSchema.type.name} in table "${schema.name}".',
          tableName: schema.name,
          field: field,
          wrongValue: fieldSchema.type.name,
        )
      ]);
    }

    if (fieldSchema.nullable) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message:
              'Capacity $policyLabel source field "$field" must be non-nullable in table "${schema.name}".',
          tableName: schema.name,
          field: field,
          wrongValue: {'nullable': true},
        )
      ]);
    }

    if (fieldSchema.defaultValueType != DefaultValueType.currentTimestamp) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message:
              'Capacity $policyLabel source field "$field" must use DefaultValueType.currentTimestamp in table "${schema.name}".',
          tableName: schema.name,
          field: field,
          wrongValue: fieldSchema.defaultValueType.name,
        )
      ]);
    }
  }

  /// Validate for DataStoreConfig KV capacity fields (no table context).
  void checkKvCapacityConfig({required String label}) {
    final entriesOk = maxEntries != null && maxEntries! > 0;
    final bytesOk = maxBytes != null && maxBytes! > 0;
    if (!entriesOk && !bytesOk) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message:
              'Capacity config "$label" requires at least one of maxEntries/maxBytes > 0.',
          tableName: '',
          field: label,
          wrongValue: {
            'maxEntries': maxEntries,
            'maxBytes': maxBytes,
          },
        )
      ]);
    }
    if (sourceField != null && sourceField!.isNotEmpty) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devInvalidSchemaCapacityConfig,
          message:
              'Capacity config "$label" must not set sourceField (KV capacity is engine-managed).',
          tableName: '',
          field: label,
          wrongValue: sourceField,
        )
      ]);
    }
  }
}

/// Table capacity config alias (same shape as [CapacityConfig]).
typedef TableCapacityConfig = CapacityConfig;

/// KV capacity config alias (same shape as [CapacityConfig]).
typedef KvCapacityConfig = CapacityConfig;

/// Field data type.
enum DataType {
  /// Integer. For general numeric values; use [bigInt] if values exceed 18 digits.
  integer,

  /// Big integer. For larger numeric values such as large IDs or counters.
  bigInt,

  /// Floating-point number. For decimal values like prices, scores, or measurements.
  double,

  /// Text. For strings such as names, descriptions, codes, or addresses.
  text,

  /// Binary data. For images, file contents, or other raw bytes.
  blob,

  /// Boolean. Represents true / false, e.g. toggles or flags.
  boolean,

  /// Date and time. For timestamps like created_at, updated_at, or order_time.
  datetime,

  /// Array. For storing an ordered list of values.
  array,

  /// Vector. For numerical vectors such as embeddings or feature vectors.
  vector,

  /// JSON object or structured data. For flexible or schema-less extension fields.
  json,

  /// Dynamic or untyped data. Holds arbitrary Dart objects (int, double, bool, String, Map, List, Uint8List, etc.) without forced type conversions.
  dynamic,

  /// Neural sparse vector. Non-zero dimension ids plus weights.
  sparse,
}

/// index type enum
enum IndexType {
  btree, // default, btree index
  vector, // vector similarity index
  text, // text retrieval index
  sparse, // neural sparse retrieval index
}

/// Field default value type
enum DefaultValueType {
  /// No special default value, use defaultValue static value
  none,

  /// Use current timestamp
  currentTimestamp,
}

/// Primary key generation method
enum PrimaryKeyType {
  /// Do not automatically generate primary key
  none,

  /// Sequential primary key  (Enabled by central server after exhaustion, then apply)
  sequential,

  /// Timestamp primary key (Based on timestamp + node + sequence number)
  timestampBased,

  /// Date prefixed primary key (Accurate to seconds, date + node + sequence number)
  datePrefixed,

  /// Short code primary key (Timestamp primary key encoded in Base62)
  shortCode,
}

/// Sequential primary key configuration
class SequentialIdConfig {
  /// Initial increment value
  final int initialValue;

  /// Increment step
  final int increment;

  /// Whether to enable random step (1 to increment)
  final bool useRandomIncrement;

  const SequentialIdConfig({
    this.initialValue = 1,
    this.increment = 1,
    this.useRandomIncrement = false,
  });

  SequentialIdConfig copyWith({
    int? initialValue,
    int? increment,
    bool? useRandomIncrement,
  }) {
    return SequentialIdConfig(
      initialValue: initialValue ?? this.initialValue,
      increment: increment ?? this.increment,
      useRandomIncrement: useRandomIncrement ?? this.useRandomIncrement,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'initialValue': initialValue,
      'increment': increment,
      'useRandomIncrement': useRandomIncrement,
    };
  }

  factory SequentialIdConfig.fromJson(Map<String, dynamic> json) {
    return SequentialIdConfig(
      initialValue: json['initialValue'] as int? ?? 1,
      increment: json['increment'] as int? ?? 1,
      useRandomIncrement: json['useRandomIncrement'] as bool? ?? false,
    );
  }
}

/// Primary key configuration
class PrimaryKeyConfig {
  /// Primary key field name
  final String name;

  /// Primary key generation method
  final PrimaryKeyType type;

  /// Sequential increment configuration (Only valid when genType is sequential)
  final SequentialIdConfig? sequentialConfig;

  /// Whether primary key is ordered
  final bool? isOrdered;

  /// When promoting a regular field to primary key with rename, the source
  /// field's stable [FieldSchema.fieldId]. Used only for declarative schema
  /// diff detection; cleared after promote cutover metadata is applied.
  final String? fromFieldId;

  const PrimaryKeyConfig({
    this.name = 'id',
    this.type = PrimaryKeyType.sequential,
    this.sequentialConfig,
    this.isOrdered,
    this.fromFieldId,
  });

  PrimaryKeyConfig copyWith({
    PrimaryKeyType? type,
    String? name,
    SequentialIdConfig? sequentialConfig,
    bool? isOrdered,
    String? fromFieldId,
    bool clearFromFieldId = false,
  }) {
    return PrimaryKeyConfig(
      type: type ?? this.type,
      name: name ?? this.name,
      sequentialConfig: sequentialConfig ?? this.sequentialConfig,
      isOrdered: isOrdered ?? this.isOrdered,
      fromFieldId: clearFromFieldId ? null : (fromFieldId ?? this.fromFieldId),
    );
  }

  /// Get matcher type for primary key
  MatcherType getMatcherType() {
    switch (type) {
      case PrimaryKeyType.sequential:
      case PrimaryKeyType.timestampBased:
      case PrimaryKeyType.datePrefixed:
        return MatcherType.pkNumericString;
      case PrimaryKeyType.shortCode:
        return MatcherType.pkShortCodeString;
      default:
        if (isOrdered == true) {
          return MatcherType.pkShortCodeString;
        }
        return MatcherType.pkString; // default
    }
  }

  /// Get default data type for primary key
  DataType getDefaultDataType() {
    // All primary key types use text type
    return DataType.text;
  }

  /// Convert value to primary key type.
  ///
  /// [tableName] is required for user-facing [ConstraintStatus] diagnostics
  /// (same pattern as [FieldSchema.checkConstraints]).
  dynamic convertPrimaryKey(dynamic value, {required String tableName}) {
    if (value == null) return null;
    if (value is String) {
      return value;
    }
    try {
      return value.toString();
    } catch (e) {
      throw DbException([
        ConstraintStatus(
          type: ResultType.bizTypeCastFailed,
          message:
              'Failed to convert value to primary key type for table "$tableName": $value',
          tableName: tableName,
          fields: [name],
          conflictingKeys: [value],
        )
      ]);
    }
  }

  Map<String, dynamic> toJson() {
    return {
      'type': type.toString().split('.').last,
      'name': name,
      if (sequentialConfig != null)
        'sequentialConfig': sequentialConfig!.toJson(),
      if (isOrdered != null) 'isOrdered': isOrdered,
      if (fromFieldId != null) 'fromFieldId': fromFieldId,
    };
  }

  factory PrimaryKeyConfig.fromJson(Map<String, dynamic> json) {
    PrimaryKeyType getGenType() {
      final value = json['type'] as String?;
      if (value == null) return PrimaryKeyType.sequential;

      switch (value.toLowerCase()) {
        case 'none':
          return PrimaryKeyType.none;
        case 'timestampbased':
          return PrimaryKeyType.timestampBased;
        case 'dateprefixed':
          return PrimaryKeyType.datePrefixed;
        case 'shortcode':
          return PrimaryKeyType.shortCode;
        default:
          return PrimaryKeyType.sequential;
      }
    }

    final genType = getGenType();

    return PrimaryKeyConfig(
      type: genType,
      name: json['name'] as String? ?? 'id',
      sequentialConfig: json['sequentialConfig'] != null
          ? SequentialIdConfig.fromJson(
              json['sequentialConfig'] as Map<String, dynamic>)
          : (genType == PrimaryKeyType.sequential
              ? const SequentialIdConfig()
              : null),
      isOrdered: json['isOrdered'] as bool?,
      fromFieldId: json['fromFieldId'] as String?,
    );
  }
}

/// Represents vector data for machine learning and similarity search operations.
///
/// Stored as IEEE-754 float64 values (MessagePack vector extension). Index-side
/// ANN uses online SQ8 codes derived at insert/search time.
class VectorData {
  /// Internal storage of vector values
  final List<double> values;

  /// The number of dimensions in this vector
  int get dimensions => values.length;

  /// Creates a new vector with the given values
  ///
  /// Each element represents one dimension in the vector.
  const VectorData(this.values);

  /// Creates a vector from a list of double values
  ///
  /// This is the standard way to create a vector from application data.

  factory VectorData.fromList(List<num> list) {
    return VectorData(list.map((v) => v.toDouble()).toList(growable: false));
  }

  /// Creates a vector from binary data
  ///
  /// The binary data must be in IEEE 754 double-precision format (8 bytes per value).
  /// The total length of the data must be a multiple of 8 bytes.

  factory VectorData.fromBytes(Uint8List bytes) {
    if (bytes.length % 8 != 0) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devInvalidArgumentFormat,
          message:
              'Binary data length (${bytes.length}) must be a multiple of 8 bytes',
          parameterName: 'bytes',
          passedValue: 'Uint8List(${bytes.length} bytes)',
        )
      ]);
    }

    final int count = bytes.length ~/ 8;
    final Float64List doubleList;
    if (bytes.offsetInBytes % 8 == 0) {
      doubleList = Float64List.view(bytes.buffer, bytes.offsetInBytes, count);
    } else {
      final aligned = Uint8List.fromList(bytes);
      doubleList = Float64List.view(aligned.buffer, 0, count);
    }
    return VectorData(doubleList.toList(growable: false));
  }

  /// Converts this vector to binary format
  ///
  /// Returns the vector as a list of bytes in IEEE 754 double-precision format.
  /// Each double value (8 bytes) is stored in little-endian byte order.
  ///
  /// Example:
  /// ```dart
  /// // Convert vector to binary for storage
  /// final bytes = vectorData.toBytes();
  /// await database.storeVector(fieldName, bytes);
  /// ```
  Uint8List toBytes() {
    final Float64List floatList = Float64List.fromList(values);
    return Uint8List.view(floatList.buffer);
  }

  /// Convert vector to a standard JSON representation
  List<double> toJson() {
    return List<double>.from(values);
  }

  /// Create a vector from JSON
  factory VectorData.fromJson(List<dynamic> json) {
    return VectorData(
        json.map<double>((v) => (v as num).toDouble()).toList(growable: false));
  }

  /// Get string representation of the vector
  @override
  String toString() {
    if (dimensions <= 6) {
      return 'VectorData$values';
    }
    // For long vectors, show first 3 and last 3 values
    return 'VectorData[${values[0].toStringAsFixed(4)}, ${values[1].toStringAsFixed(4)}, ${values[2].toStringAsFixed(4)}, ..., ${values[dimensions - 3].toStringAsFixed(4)}, ${values[dimensions - 2].toStringAsFixed(4)}, ${values[dimensions - 1].toStringAsFixed(4)}] (dim: $dimensions)';
  }

  /// Compare with another vector
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VectorData) return false;
    if (other.values.length != values.length) return false;

    for (int i = 0; i < values.length; i++) {
      // Use epsilon comparison for floating point values
      if ((values[i] - other.values[i]).abs() > 1e-10) {
        return false;
      }
    }

    return true;
  }

  @override
  int get hashCode => Object.hashAll(values);

  /// Creates a normalized copy of this vector (unit vector)
  ///
  /// Normalization scales the vector so its magnitude (length) equals 1,
  /// which is useful for cosine similarity calculations.

  VectorData normalize() {
    final magnitude = _magnitude();
    if (magnitude == 0) {
      return VectorData(List<double>.filled(dimensions, 0));
    }

    final normalized = List<double>.generate(
      dimensions,
      (i) => values[i] / magnitude,
    );
    return VectorData(normalized);
  }

  /// Calculates the magnitude (length) of this vector
  ///
  /// Returns the Euclidean norm (square root of the sum of squared values).
  double _magnitude() {
    double sumOfSquares = 0;
    for (final value in values) {
      sumOfSquares += value * value;
    }
    return sqrt(sumOfSquares);
  }

  /// Calculates the dot product between this vector and another
  ///
  /// The dot product is the sum of the products of corresponding elements.
  /// For normalized vectors, the dot product equals the cosine similarity.

  double dotProduct(VectorData other) {
    if (dimensions != other.dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devVectorDimensionMismatch,
          message:
              'Vector dimensions mismatch: $dimensions vs ${other.dimensions}',
          parameterName: 'other',
          passedValue: other.dimensions,
        )
      ]);
    }

    double result = 0;
    for (int i = 0; i < dimensions; i++) {
      result += values[i] * other.values[i];
    }
    return result;
  }

  /// Calculates cosine similarity between this vector and another
  ///
  /// Cosine similarity measures the cosine of the angle between two vectors,
  /// providing a value between -1 and 1 where:
  /// - 1 means vectors are identical
  /// - 0 means vectors are orthogonal (unrelated)
  /// - -1 means vectors are exactly opposite
  ///

  double cosineSimilarity(VectorData other) {
    return normalize().dotProduct(other.normalize());
  }

  /// Calculates Euclidean distance between this vector and another
  ///
  /// Euclidean distance measures the straight-line distance between two points
  /// in vector space. Lower values indicate greater similarity.

  double euclideanDistance(VectorData other) {
    if (dimensions != other.dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devVectorDimensionMismatch,
          message:
              'Vector dimensions mismatch: $dimensions vs ${other.dimensions}',
          parameterName: 'other',
          passedValue: other.dimensions,
        )
      ]);
    }

    double sumSquaredDifferences = 0;
    for (int i = 0; i < dimensions; i++) {
      final diff = values[i] - other.values[i];
      sumSquaredDifferences += diff * diff;
    }
    return sqrt(sumSquaredDifferences);
  }

  /// Adds another vector to this vector
  ///
  /// Element-wise addition of corresponding values.
  ///

  VectorData add(VectorData other) {
    if (dimensions != other.dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devVectorDimensionMismatch,
          message:
              'Vector dimensions mismatch: $dimensions vs ${other.dimensions}',
          parameterName: 'other',
          passedValue: other.dimensions,
        )
      ]);
    }

    final result = List<double>.generate(
      dimensions,
      (i) => values[i] + other.values[i],
    );
    return VectorData(result);
  }

  /// Subtracts another vector from this vector
  ///
  /// Element-wise subtraction of corresponding values.

  VectorData subtract(VectorData other) {
    if (dimensions != other.dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devVectorDimensionMismatch,
          message:
              'Vector dimensions mismatch: $dimensions vs ${other.dimensions}',
          parameterName: 'other',
          passedValue: other.dimensions,
        )
      ]);
    }

    final result = List<double>.generate(
      dimensions,
      (i) => values[i] - other.values[i],
    );
    return VectorData(result);
  }

  /// Scales this vector by a scalar value
  ///
  /// Multiplies each element by the given scale factor.

  VectorData scale(double factor) {
    final result = List<double>.generate(
      dimensions,
      (i) => values[i] * factor,
    );
    return VectorData(result);
  }

  /// Calculates the L1 (Manhattan) distance between this vector and another
  ///
  /// L1 distance is the sum of the absolute differences between corresponding elements.

  double manhattanDistance(VectorData other) {
    if (dimensions != other.dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devVectorDimensionMismatch,
          message:
              'Vector dimensions mismatch: $dimensions vs ${other.dimensions}',
          parameterName: 'other',
          passedValue: other.dimensions,
        )
      ]);
    }

    double sum = 0;
    for (int i = 0; i < dimensions; i++) {
      sum += (values[i] - other.values[i]).abs();
    }
    return sum;
  }

  /// Returns a subset of the vector with specified start and length
  ///
  /// Creates a new vector containing elements from `start` index to the index `start + length - 1`.
  ///
  /// Throws RangeError if the range is out of bounds.
  ///
  /// Example:
  /// ```dart
  /// // Get the first 128 dimensions
  /// final firstPart = embedding.subvector(0, 128);
  /// ```
  VectorData subvector(int start, int length) {
    if (start < 0 || start >= dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.engError,
          message: 'Start index out of range: $start',
          parameterName: 'start',
          passedValue: start,
        )
      ]);
    }
    if (start + length > dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.engError,
          message: 'End index out of range: ${start + length}',
          parameterName: 'length',
          passedValue: length,
        )
      ]);
    }

    return VectorData(values.sublist(start, start + length));
  }

  /// Creates a new vector by concatenating this vector with another
  ///
  /// The resulting vector will have dimensions equal to the sum of both vectors' dimensions.

  VectorData concat(VectorData other) {
    final result = List<double>.from(values)..addAll(other.values);
    return VectorData(result);
  }

  /// Truncates a vector to the specified number of dimensions
  ///
  /// Creates a new vector containing only the first `newDimensions` elements.
  ///
  /// Example:
  /// ```dart
  /// // Reduce a 1536-dim vector to 768 dimensions
  /// final reducedVector = fullVector.truncate(768);
  /// ```
  VectorData truncate(int newDimensions) {
    if (newDimensions > dimensions) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.engError,
          message:
              'New dimensions ($newDimensions) cannot be greater than current dimensions ($dimensions)',
          parameterName: 'newDimensions',
          passedValue: newDimensions,
        )
      ]);
    }
    return subvector(0, newDimensions);
  }
}

/// Vector field configuration (embedding width only).
class VectorFieldConfig {
  /// Inclusive max embedding width (NGH store dimensions as u16).
  static const int maxDimensions = InternalConfig.maxVectorDimensions;

  /// Dimension of the vector (must match write/query width). Range: 1..[maxDimensions].
  final int dimensions;

  const VectorFieldConfig({
    required this.dimensions,
  });

  Map<String, dynamic> toJson() => {'dimensions': dimensions};

  factory VectorFieldConfig.fromJson(Map<String, dynamic> json) {
    return VectorFieldConfig(
      dimensions: json['dimensions'] as int? ?? 0,
    );
  }

  VectorFieldConfig copyWith({int? dimensions}) {
    return VectorFieldConfig(
      dimensions: dimensions ?? this.dimensions,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VectorFieldConfig) return false;
    return other.dimensions == dimensions;
  }

  @override
  int get hashCode => dimensions.hashCode;
}

/// Vector distance metric for similarity calculations.
///
/// Engine ANN always ranks by a **distance** where lower is closer:
/// - [l2]: **squared** L2 (no square-root)
/// - [innerProduct]: **negated** IP (caller usually normalizes; engine does not)
/// - [cosine]: `1 - cosine` after engine auto-normalize
enum VectorDistanceMetric {
  /// Squared Euclidean distance in the ANN path (lower = closer).
  l2,

  /// Negated inner product in the ANN path (lower = closer).
  /// Prefer caller-normalized vectors for semantic IP search.
  innerProduct,

  /// Cosine distance `1 - similarity` (engine auto-normalizes).
  cosine,
}

/// Dense vector index algorithm family.
///
/// Public surface: treat values as **opaque algorithm ids**.
/// Currently only [ngh] (ToStore's built-in proprietary dense vector index).
/// Do not document internal structure or compare to third-party ANN names in
/// user-facing copy.
enum VectorIndexType {
  /// NGH — ToStore's built-in proprietary dense vector index.
  ngh,
}

/// Vector index configuration for dense ANN ([IndexType.vector]).
///
/// [indexType] selects the dense algorithm id (currently only [VectorIndexType.ngh]).
/// [distanceMetric] is user-configurable. Build quality and search depth are
/// engine / query owned.
///
/// Example:
/// ```dart
/// VectorIndexConfig(
///   indexType: VectorIndexType.ngh,
///   distanceMetric: VectorDistanceMetric.cosine,
/// )
/// ```
class VectorIndexConfig {
  /// Default ANN searchDepth when a query omits it.
  ///
  /// Production baseline (~95% recall intent). Larger values typically raise
  /// recall and latency. No hard maximum — depth>100 continues with the same
  /// average probe-budget step as below 100 (escape hatch on very large
  /// corpora). Best-effort ANN — not a guaranteed recall@K.
  static const int defaultSearchDepth = 50;

  /// Dense vector algorithm id. Defaults to [VectorIndexType.ngh].
  final VectorIndexType indexType;

  /// Distance metric for insert and search.
  ///
  /// Changing this after data exists requires rebuilding the vector index.
  final VectorDistanceMetric distanceMetric;

  const VectorIndexConfig({
    this.indexType = VectorIndexType.ngh,
    this.distanceMetric = VectorDistanceMetric.cosine,
  });

  Map<String, dynamic> toJson() => {
        'indexType': indexType.name,
        'distanceMetric': distanceMetric.name,
      };

  factory VectorIndexConfig.fromJson(Map<String, dynamic> json) {
    var indexType = VectorIndexType.ngh;
    final typeStr = json['indexType'] as String?;
    if (typeStr != null) {
      switch (typeStr.toLowerCase()) {
        case 'ngh':
          indexType = VectorIndexType.ngh;
          break;
      }
    }

    var distanceMetric = VectorDistanceMetric.cosine;
    final metricStr = json['distanceMetric'] as String?;
    if (metricStr != null) {
      switch (metricStr.toLowerCase()) {
        case 'l2':
          distanceMetric = VectorDistanceMetric.l2;
          break;
        case 'innerproduct':
          distanceMetric = VectorDistanceMetric.innerProduct;
          break;
      }
    }
    return VectorIndexConfig(
      indexType: indexType,
      distanceMetric: distanceMetric,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VectorIndexConfig) return false;
    return other.indexType == indexType &&
        other.distanceMetric == distanceMetric;
  }

  @override
  int get hashCode => Object.hash(indexType, distanceMetric);
}

/// Optional configuration for an [IndexType.text] index.
///
/// All options default to high-throughput universal settings. Updating
/// [TextIndexConfig] takes effect on subsequent writes and queries without
/// forcing an automatic full-table index rebuild.
class TextIndexConfig {
  /// Default configuration applied when [IndexSchema.textConfig] is omitted.
  static const TextIndexConfig defaultConfig = TextIndexConfig();

  /// Whether to emit single-character unigrams inside multi-character CJK and
  /// Hangul runs.
  ///
  /// Defaults to `false` (overlapping bigrams only; isolated single characters
  /// are always preserved) for higher ingest throughput, smaller index size,
  /// and lower noise. Set `true` only when single-character substring recall
  /// (such as surname lookup) is required.
  final bool emitCjkUnigrams;

  /// Whether to fold Latin diacritics/accents (e.g. `café` → `cafe`).
  ///
  /// Defaults to `false` to preserve accent/tone distinctions (e.g. Vietnamese).
  /// Fullwidth-to-halfwidth folding, halfwidth katakana folding, Hangul NFD
  /// composition, Arabic tashkeel/tatweel normalization, and Unicode case
  /// folding are always enabled.
  final bool foldDiacritics;

  const TextIndexConfig({
    this.emitCjkUnigrams = false,
    this.foldDiacritics = false,
  });

  Map<String, dynamic> toJson() => {
        'emitCjkUnigrams': emitCjkUnigrams,
        'foldDiacritics': foldDiacritics,
      };

  factory TextIndexConfig.fromJson(Map<String, dynamic> json) {
    return TextIndexConfig(
      emitCjkUnigrams: json['emitCjkUnigrams'] as bool? ?? false,
      foldDiacritics: json['foldDiacritics'] as bool? ?? false,
    );
  }

  TextIndexConfig copyWith({
    bool? emitCjkUnigrams,
    bool? foldDiacritics,
  }) {
    return TextIndexConfig(
      emitCjkUnigrams: emitCjkUnigrams ?? this.emitCjkUnigrams,
      foldDiacritics: foldDiacritics ?? this.foldDiacritics,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! TextIndexConfig) return false;
    return other.emitCjkUnigrams == emitCjkUnigrams &&
        other.foldDiacritics == foldDiacritics;
  }

  @override
  int get hashCode => Object.hash(emitCjkUnigrams, foldDiacritics);

  @override
  String toString() =>
      'TextIndexConfig(emitCjkUnigrams: $emitCjkUnigrams, foldDiacritics: $foldDiacritics)';
}

enum ForeignKeyCascadeAction {
  /// Restrict operation (RESTRICT)
  ///
  /// If there are records referencing this record in the child table, prohibit deleting or updating the record in the parent table
  /// This is the strictest constraint, ensuring data integrity
  restrict,

  /// Cascade delete/update (CASCADE)
  ///
  /// When the record in the parent table is deleted or updated, automatically delete or update all records referencing this record in the child table
  /// For example: when deleting a user, automatically delete all orders of the user
  cascade,

  /// Set to null (SET NULL)
  ///
  /// When the record in the parent table is deleted or updated, set the foreign key field in the child table referencing this record to null
  /// Note: the foreign key field must allow null
  setNull,

  /// Set to default value (SET DEFAULT)
  ///
  /// When the record in the parent table is deleted or updated, set the foreign key field in the child table referencing this record to default value
  /// Note: the foreign key field must have a default value
  setDefault,

  /// No action (NO ACTION)
  ///
  /// Similar to RESTRICT, but in some database systems, the check may be delayed until the end of the transaction
  /// If the constraint is violated, the transaction will be rolled back
  noAction,
}

/// ForeignKeySchema: Foreign key constraint configuration
///
/// Define the relationship between tables, ensuring reference integrity
///
/// Example:
/// ```dart
/// // Simple foreign key: order table references user table
/// ForeignKeySchema(
///   name: 'fk_order_user',
///   fields: ['user_id'],
///   referencedTable: 'users',
///   referencedFields: ['id'],
///   onDelete: ForeignKeyCascadeAction.cascade,
///   onUpdate: ForeignKeyCascadeAction.cascade,
/// )
///
/// // Composite foreign key: order item table references order table and product table
/// ForeignKeySchema(
///   name: 'fk_order_item_order',
///   fields: ['order_id', 'product_id'],
///   referencedTable: 'orders',
///   referencedFields: ['id', 'product_id'],
///   onDelete: ForeignKeyCascadeAction.restrict,
///   onUpdate: ForeignKeyCascadeAction.cascade,
/// )
/// ```
class ForeignKeySchema {
  /// Foreign key constraint name (optional, used for identification and management)
  ///
  /// If not provided, the system will automatically generate: fk_{table name}_{field name}
  final String? name;

  /// Fields in this table (child table)
  ///
  /// For simple foreign keys, only contains one field name
  /// For composite foreign keys, contains multiple field names, the order must correspond to referencedFields
  ///
  /// Example:
  /// - Simple foreign key: `['user_id']`
  /// - Composite foreign key: `['order_id', 'product_id']`
  final List<String> fields;

  /// Referenced table name (parent table)
  final String referencedTable;

  /// Fields in the referenced table (parent table)
  ///
  /// Usually the primary key or unique index fields
  /// The order must correspond to fields, and the field types must be compatible
  ///
  /// Example:
  /// - Simple foreign key: `['id']`
  /// - Composite foreign key: `['id', 'product_id']`
  final List<String> referencedFields;

  /// Cascade action for DELETE operation
  ///
  /// When the record in the parent table is deleted, how to handle the related records in the child table
  /// Default value: restrict (prohibit deletion)
  final ForeignKeyCascadeAction onDelete;

  /// Cascade action for UPDATE operation
  ///
  /// When the record in the parent table is updated, how to handle the related records in the child table
  /// Default value: restrict (prohibit update)
  final ForeignKeyCascadeAction onUpdate;

  /// Whether to automatically create index for foreign key fields
  ///
  /// Default value: true
  /// Foreign key fields usually need indexes to improve JOIN query performance
  final bool autoCreateIndex;

  /// Whether the foreign key constraint is enabled
  ///
  /// Default value: true
  /// Can temporarily disable foreign key constraints (e.g. during data migration)
  final bool enabled;

  /// Comment for the foreign key constraint
  final String? comment;

  ForeignKeySchema({
    this.name,
    required this.fields,
    required this.referencedTable,
    required this.referencedFields,
    this.onDelete = ForeignKeyCascadeAction.restrict,
    this.onUpdate = ForeignKeyCascadeAction.restrict,
    this.autoCreateIndex = true,
    this.enabled = true,
    this.comment,
  })  : assert(
          fields.isNotEmpty,
          'Foreign key fields cannot be empty',
        ),
        assert(
          referencedFields.isNotEmpty,
          'Referenced fields cannot be empty',
        ),
        assert(
          fields.length == referencedFields.length,
          'Fields and referencedFields must have the same length',
        );

  /// Get the actual name of the foreign key constraint
  ///
  /// If name is provided, use it; otherwise, generate automatically
  String get actualName {
    if (name != null && name!.isNotEmpty) {
      return name!;
    }
    // Automatically generate name: fk_{table name}_{field name}
    final fieldNames = fields.join('_');
    return 'fk_$fieldNames';
  }

  /// Whether it is a composite foreign key (contains multiple fields)
  bool get isComposite => fields.length > 1;

  /// Create a copy and modify some properties
  ForeignKeySchema copyWith({
    String? name,
    List<String>? fields,
    String? referencedTable,
    List<String>? referencedFields,
    ForeignKeyCascadeAction? onDelete,
    ForeignKeyCascadeAction? onUpdate,
    bool? autoCreateIndex,
    bool? enabled,
    String? comment,
  }) {
    return ForeignKeySchema(
      name: name ?? this.name,
      fields: fields ?? this.fields,
      referencedTable: referencedTable ?? this.referencedTable,
      referencedFields: referencedFields ?? this.referencedFields,
      onDelete: onDelete ?? this.onDelete,
      onUpdate: onUpdate ?? this.onUpdate,
      autoCreateIndex: autoCreateIndex ?? this.autoCreateIndex,
      enabled: enabled ?? this.enabled,
      comment: comment ?? this.comment,
    );
  }

  /// Convert to JSON
  Map<String, dynamic> toJson() {
    return {
      if (name != null) 'name': name,
      'fields': fields,
      'referencedTable': referencedTable,
      'referencedFields': referencedFields,
      'onDelete': onDelete.toString().split('.').last,
      'onUpdate': onUpdate.toString().split('.').last,
      'autoCreateIndex': autoCreateIndex,
      'enabled': enabled,
      if (comment != null) 'comment': comment,
    };
  }

  /// Create from JSON
  factory ForeignKeySchema.fromJson(Map<String, dynamic> json) {
    // Parse cascade action
    ForeignKeyCascadeAction parseCascadeAction(String? value) {
      if (value == null) return ForeignKeyCascadeAction.restrict;
      switch (value.toLowerCase()) {
        case 'restrict':
          return ForeignKeyCascadeAction.restrict;
        case 'cascade':
          return ForeignKeyCascadeAction.cascade;
        case 'setnull':
        case 'set_null':
          return ForeignKeyCascadeAction.setNull;
        case 'setdefault':
        case 'set_default':
          return ForeignKeyCascadeAction.setDefault;
        case 'noaction':
        case 'no_action':
          return ForeignKeyCascadeAction.noAction;
        default:
          return ForeignKeyCascadeAction.restrict;
      }
    }

    return ForeignKeySchema(
      name: json['name'] as String?,
      fields: (json['fields'] as List).cast<String>(),
      referencedTable: json['referencedTable'] as String,
      referencedFields: (json['referencedFields'] as List).cast<String>(),
      onDelete: parseCascadeAction(json['onDelete'] as String?),
      onUpdate: parseCascadeAction(json['onUpdate'] as String?),
      autoCreateIndex: json['autoCreateIndex'] as bool? ?? true,
      enabled: json['enabled'] as bool? ?? true,
      comment: json['comment'] as String?,
    );
  }

  /// Validate the validity of the foreign key configuration
  ///
  /// Check the number of fields, name format, etc.
  bool validate() {
    // Validate that the field list is not empty
    if (fields.isEmpty || referencedFields.isEmpty) {
      return false;
    }

    // Validate that the number of fields matches
    if (fields.length != referencedFields.length) {
      return false;
    }

    // Validate that the field name format is valid (letters, numbers, underscores)
    final nameRegex = RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*$');
    for (final field in fields) {
      if (!nameRegex.hasMatch(field)) {
        return false;
      }
    }
    for (final field in referencedFields) {
      if (!nameRegex.hasMatch(field)) {
        return false;
      }
    }

    // Validate that the table name format is valid
    if (!nameRegex.hasMatch(referencedTable)) {
      return false;
    }

    // Validate that the foreign key name format is valid (if provided)
    if (name != null && name!.isNotEmpty && !nameRegex.hasMatch(name!)) {
      return false;
    }

    return true;
  }

  @override
  String toString() {
    return 'ForeignKeySchema('
        'name: $actualName, '
        'fields: $fields, '
        'referencedTable: $referencedTable, '
        'referencedFields: $referencedFields, '
        'onDelete: $onDelete, '
        'onUpdate: $onUpdate)';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! ForeignKeySchema) return false;
    return actualName == other.actualName &&
        fields.toString() == other.fields.toString() &&
        referencedTable == other.referencedTable &&
        referencedFields.toString() == other.referencedFields.toString();
  }

  @override
  int get hashCode {
    return Object.hash(
      actualName,
      fields.toString(),
      referencedTable,
      referencedFields.toString(),
    );
  }
}

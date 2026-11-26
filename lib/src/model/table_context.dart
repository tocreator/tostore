import 'table_identity.dart';
import 'table_schema.dart';

/// Table context, mainly used to pass resolved table info conveniently across the engine path.
class TableContext {
  final TableUid tableUid;
  TableName tableName;
  final bool isGlobal;

  /// Upper-level data directory index (`tables_{dirIndex}`).
  final int dirIndex;
  final TableSchema schema;

  /// Precomputed bitmask of optional retrieval modules required by [schema.indexes]:
  /// bit 0 (`1`) = vector, bit 1 (`2`) = text/sparse.
  final int requiredModuleMask;

  TableContext({
    required this.tableUid,
    required this.tableName,
    required this.isGlobal,
    required this.dirIndex,
    required this.schema,
  }) : requiredModuleMask = _computeRequiredModuleMask(schema);

  static int _computeRequiredModuleMask(TableSchema schema) {
    final indexes = schema.indexes;
    if (indexes.isEmpty) return 0;
    var mask = 0;
    for (int i = 0; i < indexes.length; i++) {
      final type = indexes[i].type;
      if (type == IndexType.vector) {
        mask |= 1;
      } else if (type == IndexType.text || type == IndexType.sparse) {
        mask |= 2;
      }
    }
    return mask;
  }

  Map<String, FieldSchema>? _fieldMap;
  Map<String, FieldSchema> get fieldMap =>
      _fieldMap ??= {for (final f in schema.fields) f.name: f};

  @override
  String toString() =>
      'TableContext(uid: $tableUid, name: $tableName, isGlobal: $isGlobal, dir: $dirIndex, schemaVersion: ${schema.schemaVersion})';
}

/// Index context, used for index operations.
class IndexContext {
  final IndexUid indexUid;
  final IndexName indexName;
  final IndexSchema schema;
  final TableContext table;

  IndexContext({
    required this.indexUid,
    required this.indexName,
    required this.schema,
    required this.table,
  });

  @override
  String toString() =>
      'IndexContext(uid: $indexUid, name: $indexName, table: ${table.tableName})';
}

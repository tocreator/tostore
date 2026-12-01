import 'dart:convert';
import 'dart:typed_data';

import '../../model/meta_info.dart';
import '../../model/system_table.dart';
import '../../model/table_identity.dart';
import '../../model/table_meta.dart';
import '../../model/table_schema.dart';
import '../../handler/binary_codec.dart';
import '../../handler/binary_map_codec.dart';
import 'schema_binary_codec.dart';

/// Stable field IDs for TableMeta's TableSchema binary encoding.
/// Note: IDs 8..11 differ from [TableSchemaFieldId] in [SchemaBinaryCodec];
/// kept verbatim for on-disk wire compatibility.
abstract final class _TableMetaSchemaFieldId {
  static const int name = 1;
  static const int primaryKeyConfig = 2;
  static const int fields = 3;
  static const int indexes = 4;
  static const int foreignKeys = 5;
  static const int isGlobal = 6;
  static const int tableId = 7;
  static const int tableUid = 8;
  static const int schemaVersion = 9;
  static const int isSystemTable = 10;
  static const int ttlConfig = 11;
  static const int autoIndexes = 12;
  static const int capacityConfig = 13;
}

/// Stable field IDs for TableMeta's FieldSchema binary encoding.
/// Note: IDs 13..14 and dynamic value encoding differ from [FieldSchemaFieldId]
/// in [SchemaBinaryCodec]; kept verbatim for on-disk wire compatibility.
abstract final class _TableMetaFieldSchemaFieldId {
  static const int name = 1;
  static const int type = 2;
  static const int nullable = 3;
  static const int defaultValue = 4;
  static const int unique = 5;
  static const int createIndex = 6;
  static const int maxLength = 7;
  static const int minLength = 8;
  static const int minValue = 9;
  static const int maxValue = 10;
  static const int comment = 11;
  static const int fieldId = 12;
  static const int defaultValueType = 13;
  static const int vectorConfig = 14;
}

/// Dynamic default-value wire types for FieldSchema.defaultValue.
abstract final class _DynValueType {
  static const int null_ = 0;
  static const int bool_ = 1;
  static const int int_ = 2;
  static const int double_ = 3;
  static const int string_ = 4;
  static const int bytes_ = 5;

  /// Nested Map/List/other via [BinaryMapCodec] (MessagePack), not JSON text.
  static const int packed_ = 6;
}

/// Engine-internal binary codecs for TableSchema / FieldStorageLayout / TableMeta.
///
/// User-facing [TableSchema.fromJson]/[TableSchema.toJson] remain available.
final class TableMetaCodec {
  TableMetaCodec._();

  // -- TableSchema ----------------------------------------------------------

  static Uint8List encodeTableSchema(TableSchema schema) {
    final w = BinaryWriter(initialCapacity: 512);
    _writeTableSchema(w, schema);
    return w.view;
  }

  static TableSchema decodeTableSchema(Uint8List bytes) {
    final r = BinaryReader(bytes);
    return _readTableSchema(r);
  }

  static void _writeTableSchema(BinaryWriter w, TableSchema schema) {
    w.writeFieldTag(_TableMetaSchemaFieldId.name, WireType.lengthDelimited);
    w.writeString(schema.name);

    w.writeMessage(_TableMetaSchemaFieldId.primaryKeyConfig, (sw) {
      SchemaBinaryCodec.writePrimaryKeyConfig(sw, schema.primaryKeyConfig);
    });

    for (final f in schema.fields) {
      w.writeMessage(_TableMetaSchemaFieldId.fields, (sw) {
        _writeFieldSchema(sw, f);
      });
    }
    for (final i in schema.indexes) {
      w.writeMessage(_TableMetaSchemaFieldId.indexes, (sw) {
        SchemaBinaryCodec.writeIndexSchema(sw, i);
      });
    }
    for (final fk in schema.foreignKeys) {
      w.writeMessage(_TableMetaSchemaFieldId.foreignKeys, (sw) {
        SchemaBinaryCodec.writeForeignKeySchema(sw, fk);
      });
    }

    if (schema.isGlobal) {
      w.writeFieldTag(_TableMetaSchemaFieldId.isGlobal, WireType.varint);
      w.writeBool(true);
    }
    if (schema.tableId != null) {
      w.writeFieldTag(
          _TableMetaSchemaFieldId.tableId, WireType.lengthDelimited);
      w.writeString(schema.tableId!);
    }
    if (schema.tableUid.isNotEmpty) {
      w.writeFieldTag(
          _TableMetaSchemaFieldId.tableUid, WireType.lengthDelimited);
      w.writeString(schema.tableUid.value);
    }
    if (schema.schemaVersion != null) {
      w.writeFieldTag(
          _TableMetaSchemaFieldId.schemaVersion, WireType.lengthDelimited);
      w.writeString(schema.schemaVersion!);
    }
    if (schema.isSystemTable) {
      w.writeFieldTag(_TableMetaSchemaFieldId.isSystemTable, WireType.varint);
      w.writeBool(true);
    }
    if (schema.ttlConfig != null) {
      w.writeMessage(_TableMetaSchemaFieldId.ttlConfig, (sw) {
        SchemaBinaryCodec.writeTableTtlConfig(sw, schema.ttlConfig!);
      });
    }
    if (schema.capacityConfig != null) {
      w.writeMessage(_TableMetaSchemaFieldId.capacityConfig, (sw) {
        SchemaBinaryCodec.writeCapacityConfig(sw, schema.capacityConfig!);
      });
    }
    if (schema.autoIndexes != null) {
      for (final i in schema.autoIndexes!) {
        w.writeMessage(_TableMetaSchemaFieldId.autoIndexes, (sw) {
          SchemaBinaryCodec.writeIndexSchema(sw, i);
        });
      }
    }
  }

  static TableSchema _readTableSchema(BinaryReader r) {
    String name = '';
    PrimaryKeyConfig pk = const PrimaryKeyConfig();
    final fields = <FieldSchema>[];
    final indexes = <IndexSchema>[];
    final foreignKeys = <ForeignKeySchema>[];
    bool isGlobal = false;
    String? tableId;
    TableUid tableUid = TableUid.empty;
    String? schemaVersion;
    bool isSystemTable = false;
    TableTtlConfig? ttlConfig;
    TableCapacityConfig? capacityConfig;
    List<IndexSchema>? autoIndexes;

    while (!r.isEOF) {
      final (fieldId, wireType) = r.readFieldTag();
      switch (fieldId) {
        case _TableMetaSchemaFieldId.name:
          name = r.readString();
          break;
        case _TableMetaSchemaFieldId.primaryKeyConfig:
          r.readMessage((sr, _) {
            pk = SchemaBinaryCodec.readPrimaryKeyConfig(sr);
          });
          break;
        case _TableMetaSchemaFieldId.fields:
          r.readMessage((sr, _) {
            fields.add(_readFieldSchema(sr));
          });
          break;
        case _TableMetaSchemaFieldId.indexes:
          r.readMessage((sr, _) {
            indexes.add(SchemaBinaryCodec.readIndexSchema(sr));
          });
          break;
        case _TableMetaSchemaFieldId.foreignKeys:
          r.readMessage((sr, _) {
            foreignKeys.add(SchemaBinaryCodec.readForeignKeySchema(sr));
          });
          break;
        case _TableMetaSchemaFieldId.isGlobal:
          isGlobal = r.readBool();
          break;
        case _TableMetaSchemaFieldId.tableId:
          tableId = r.readString();
          break;
        case _TableMetaSchemaFieldId.tableUid:
          tableUid = TableUid(r.readString());
          break;
        case _TableMetaSchemaFieldId.schemaVersion:
          schemaVersion = r.readString();
          break;
        case _TableMetaSchemaFieldId.isSystemTable:
          isSystemTable = r.readBool();
          break;
        case _TableMetaSchemaFieldId.ttlConfig:
          r.readMessage((sr, _) {
            ttlConfig = SchemaBinaryCodec.readTableTtlConfig(sr);
          });
          break;
        case _TableMetaSchemaFieldId.capacityConfig:
          r.readMessage((sr, _) {
            capacityConfig = SchemaBinaryCodec.readCapacityConfig(sr);
          });
          break;
        case _TableMetaSchemaFieldId.autoIndexes:
          autoIndexes ??= <IndexSchema>[];
          r.readMessage((sr, _) {
            autoIndexes!.add(SchemaBinaryCodec.readIndexSchema(sr));
          });
          break;
        default:
          r.skipField(wireType);
      }
    }

    return TableSchema.rehydrate(
      name: name,
      primaryKeyConfig: pk,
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

  // -- FieldSchema ----------------------------------------------------------

  static void _writeFieldSchema(BinaryWriter w, FieldSchema f) {
    w.writeFieldTag(
        _TableMetaFieldSchemaFieldId.name, WireType.lengthDelimited);
    w.writeString(f.name);
    w.writeFieldTag(_TableMetaFieldSchemaFieldId.type, WireType.varint);
    w.writeVarint(f.type.index);
    if (!f.nullable) {
      w.writeFieldTag(_TableMetaFieldSchemaFieldId.nullable, WireType.varint);
      w.writeBool(false);
    }
    if (f.defaultValue != null) {
      w.writeMessage(_TableMetaFieldSchemaFieldId.defaultValue, (sw) {
        _writeDynValue(sw, f.defaultValue);
      });
    }
    if (f.unique) {
      w.writeFieldTag(_TableMetaFieldSchemaFieldId.unique, WireType.varint);
      w.writeBool(true);
    }
    if (f.createIndex) {
      w.writeFieldTag(
          _TableMetaFieldSchemaFieldId.createIndex, WireType.varint);
      w.writeBool(true);
    }
    if (f.maxLength != null) {
      w.writeFieldTag(_TableMetaFieldSchemaFieldId.maxLength, WireType.varint);
      w.writeVarint(f.maxLength!);
    }
    if (f.minLength != null) {
      w.writeFieldTag(_TableMetaFieldSchemaFieldId.minLength, WireType.varint);
      w.writeVarint(f.minLength!);
    }
    if (f.minValue != null) {
      w.writeFieldTag(_TableMetaFieldSchemaFieldId.minValue, WireType.fixed64);
      w.writeDouble(f.minValue!.toDouble());
    }
    if (f.maxValue != null) {
      w.writeFieldTag(_TableMetaFieldSchemaFieldId.maxValue, WireType.fixed64);
      w.writeDouble(f.maxValue!.toDouble());
    }
    if (f.comment != null) {
      w.writeFieldTag(
          _TableMetaFieldSchemaFieldId.comment, WireType.lengthDelimited);
      w.writeString(f.comment!);
    }
    if (f.fieldId != null) {
      w.writeFieldTag(
          _TableMetaFieldSchemaFieldId.fieldId, WireType.lengthDelimited);
      w.writeString(f.fieldId!);
    }
    if (f.defaultValueType != DefaultValueType.none) {
      w.writeFieldTag(
          _TableMetaFieldSchemaFieldId.defaultValueType, WireType.varint);
      w.writeVarint(f.defaultValueType.index);
    }
    if (f.vectorConfig != null) {
      w.writeMessage(_TableMetaFieldSchemaFieldId.vectorConfig, (sw) {
        SchemaBinaryCodec.writeVectorFieldConfig(sw, f.vectorConfig!);
      });
    }
  }

  static FieldSchema _readFieldSchema(BinaryReader r) {
    String name = '';
    DataType type = DataType.text;
    bool nullable = true;
    dynamic defaultValue;
    bool unique = false;
    bool createIndex = false;
    int? maxLength;
    int? minLength;
    num? minValue;
    num? maxValue;
    String? comment;
    String? fieldId;
    DefaultValueType defaultValueType = DefaultValueType.none;
    VectorFieldConfig? vectorConfig;

    while (!r.isEOF) {
      final (fid, wireType) = r.readFieldTag();
      switch (fid) {
        case _TableMetaFieldSchemaFieldId.name:
          name = r.readString();
          break;
        case _TableMetaFieldSchemaFieldId.type:
          type = DataType
              .values[r.readVarint().clamp(0, DataType.values.length - 1)];
          break;
        case _TableMetaFieldSchemaFieldId.nullable:
          nullable = r.readBool();
          break;
        case _TableMetaFieldSchemaFieldId.defaultValue:
          r.readMessage((sr, _) {
            defaultValue = _readDynValue(sr);
          });
          break;
        case _TableMetaFieldSchemaFieldId.unique:
          unique = r.readBool();
          break;
        case _TableMetaFieldSchemaFieldId.createIndex:
          createIndex = r.readBool();
          break;
        case _TableMetaFieldSchemaFieldId.maxLength:
          maxLength = r.readVarint();
          break;
        case _TableMetaFieldSchemaFieldId.minLength:
          minLength = r.readVarint();
          break;
        case _TableMetaFieldSchemaFieldId.minValue:
          minValue = r.readDouble();
          break;
        case _TableMetaFieldSchemaFieldId.maxValue:
          maxValue = r.readDouble();
          break;
        case _TableMetaFieldSchemaFieldId.comment:
          comment = r.readString();
          break;
        case _TableMetaFieldSchemaFieldId.fieldId:
          fieldId = r.readString();
          break;
        case _TableMetaFieldSchemaFieldId.defaultValueType:
          defaultValueType = DefaultValueType.values[
              r.readVarint().clamp(0, DefaultValueType.values.length - 1)];
          break;
        case _TableMetaFieldSchemaFieldId.vectorConfig:
          r.readMessage((sr, _) {
            vectorConfig = SchemaBinaryCodec.readVectorFieldConfig(sr);
          });
          break;
        default:
          r.skipField(wireType);
      }
    }

    return FieldSchema(
      name: name,
      type: type,
      nullable: nullable,
      defaultValue: defaultValue,
      unique: unique,
      createIndex: createIndex,
      maxLength: maxLength,
      minLength: minLength,
      minValue: minValue,
      maxValue: maxValue,
      comment: comment,
      fieldId: fieldId,
      defaultValueType: defaultValueType,
      vectorConfig: vectorConfig,
    );
  }

  // -- Dynamic default value ------------------------------------------------

  static void _writeDynValue(BinaryWriter w, dynamic value) {
    if (value == null) {
      w.writeFieldTag(1, WireType.varint);
      w.writeVarint(_DynValueType.null_);
      return;
    }
    if (value is bool) {
      w.writeFieldTag(1, WireType.varint);
      w.writeVarint(_DynValueType.bool_);
      w.writeFieldTag(2, WireType.varint);
      w.writeBool(value);
      return;
    }
    if (value is int) {
      w.writeFieldTag(1, WireType.varint);
      w.writeVarint(_DynValueType.int_);
      w.writeFieldTag(2, WireType.varint);
      w.writeZigZag64(value);
      return;
    }
    if (value is double) {
      w.writeFieldTag(1, WireType.varint);
      w.writeVarint(_DynValueType.double_);
      w.writeFieldTag(2, WireType.fixed64);
      w.writeDouble(value);
      return;
    }
    if (value is String) {
      w.writeFieldTag(1, WireType.varint);
      w.writeVarint(_DynValueType.string_);
      w.writeFieldTag(2, WireType.lengthDelimited);
      w.writeString(value);
      return;
    }
    if (value is Uint8List) {
      w.writeFieldTag(1, WireType.varint);
      w.writeVarint(_DynValueType.bytes_);
      w.writeFieldTag(2, WireType.lengthDelimited);
      w.writeBytes(value);
      return;
    }
    // Nested Map/List/other: MessagePack (aligns with SchemaBinaryCodec).
    w.writeFieldTag(1, WireType.varint);
    w.writeVarint(_DynValueType.packed_);
    w.writeFieldTag(2, WireType.lengthDelimited);
    w.writeBytes(BinaryMapCodec.encodeValue(value));
  }

  static dynamic _readDynValue(BinaryReader r) {
    int type = _DynValueType.null_;
    dynamic value;
    while (!r.isEOF) {
      final (fid, wireType) = r.readFieldTag();
      switch (fid) {
        case 1:
          type = r.readVarint();
          break;
        case 2:
          switch (type) {
            case _DynValueType.bool_:
              value = r.readBool();
              break;
            case _DynValueType.int_:
              value = r.readZigZag64();
              break;
            case _DynValueType.double_:
              value = r.readDouble();
              break;
            case _DynValueType.string_:
              value = r.readString();
              break;
            case _DynValueType.bytes_:
              value = r.readBytes();
              break;
            case _DynValueType.packed_:
              value = BinaryMapCodec.decodeValue(r.readBytes());
              break;
            default:
              r.skipField(wireType);
          }
          break;
        default:
          r.skipField(wireType);
      }
    }
    return value;
  }

  // -- FieldStorageLayout ---------------------------------------------------

  static Uint8List encodeFieldStorageLayout(FieldStorageLayout layout) {
    final w = BinaryWriter(initialCapacity: 256);
    SchemaBinaryCodec.writeFieldStorageLayout(w, layout);
    return w.view;
  }

  static FieldStorageLayout decodeFieldStorageLayout(Uint8List bytes) {
    return SchemaBinaryCodec.readFieldStorageLayout(BinaryReader(bytes));
  }

  // -- TableMeta <-> system-table row -----------------------------------------

  /// Encode [TableMeta] as a row map for `_system_table_meta` insert/upsert.
  static Map<String, dynamic> encodeRow(TableMeta meta) {
    final row = <String, dynamic>{
      SystemTable.tableMetaUidField: meta.tableUid.value,
      SystemTable.tableMetaNameField: meta.tableName.value,
      SystemTable.tableMetaIsGlobalField: meta.isGlobal,
      SystemTable.tableMetaSchemaField: encodeTableSchema(meta.schema),
      SystemTable.tableMetaFieldLayoutField:
          encodeFieldStorageLayout(meta.fieldLayout),
      SystemTable.tableMetaDirIndexField: meta.dirIndex,
      SystemTable.tableMetaCreatedAtField: meta.createdAt.toIso8601String(),
      SystemTable.tableMetaUpdatedAtField: meta.updatedAt.toIso8601String(),
    };
    final extraBytes = meta.extra?.toBytesOrNull();
    if (extraBytes != null) {
      row[SystemTable.tableMetaExtraField] = extraBytes;
    }
    return row;
  }

  /// Decode a `_system_table_meta` row into [TableMeta].
  static TableMeta decodeRow(Map<String, dynamic> row) {
    final schemaBytes = _asBytes(row[SystemTable.tableMetaSchemaField]);
    final layoutBytes = _asBytes(row[SystemTable.tableMetaFieldLayoutField]);
    final extraBytes = _asBytesOrNull(row[SystemTable.tableMetaExtraField]);

    return TableMeta(
      tableUid: TableUid(row[SystemTable.tableMetaUidField] as String),
      tableName: TableName(row[SystemTable.tableMetaNameField] as String),
      isGlobal: row[SystemTable.tableMetaIsGlobalField] as bool? ?? false,
      schema: decodeTableSchema(schemaBytes),
      fieldLayout: decodeFieldStorageLayout(layoutBytes),
      dirIndex: (row[SystemTable.tableMetaDirIndexField] as num?)?.toInt() ?? 0,
      extra: TableMetaExtra.fromBytes(extraBytes),
      createdAt: _parseDateTime(row[SystemTable.tableMetaCreatedAtField]),
      updatedAt: _parseDateTime(row[SystemTable.tableMetaUpdatedAtField]),
    );
  }

  static Uint8List _asBytes(dynamic v) {
    if (v is Uint8List) return v;
    if (v is List<int>) return Uint8List.fromList(v);
    if (v is String) return Uint8List.fromList(utf8.encode(v));
    return Uint8List(0);
  }

  static Uint8List? _asBytesOrNull(dynamic v) {
    if (v == null) return null;
    final b = _asBytes(v);
    return b.isEmpty ? null : b;
  }

  static DateTime _parseDateTime(dynamic v) {
    if (v is DateTime) return v;
    if (v is String) return DateTime.tryParse(v) ?? DateTime.now();
    return DateTime.now();
  }
}

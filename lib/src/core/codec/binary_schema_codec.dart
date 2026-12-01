import 'dart:typed_data';

import '../../handler/binary_map_codec.dart';
import '../../model/db_exception.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/sparse_vector_data.dart';
import '../../model/table_schema.dart' show VectorData;
import '../../model/value_ref.dart';

/// A compact binary codec for records using schema-based encoding.
///
/// This codec stores values in field order without field names, saving 20-40% space.
/// The field structure is stored in PartitionFooter.
///
/// Format: `[fieldCount:u16][value1][value2]...[valueN]`
/// Each value delegates to the shared MessagePack primitives in [BinaryMapCodec]
/// (`schemaMode: true`), preserving byte-for-byte wire compatibility.
class BinarySchemaCodec {
  static const int maxArraySize = BinaryMapCodec.maxArraySize;
  static const int maxStringLength = BinaryMapCodec.maxStringLength;
  static const int maxBinaryLength = BinaryMapCodec.maxBinaryLength;
  static const int maxFieldCount = 10000;

  /// MessagePack ext type for field-level overflow ValueRef (v1/v2).
  static const int extTypeOverflowRef = BinaryMapCodec.extTypeOverflowRef;

  static void _writeU16be(BytesBuilder b, int v) {
    b.addByte((v >> 8) & 0xFF);
    b.addByte(v & 0xFF);
  }

  /// Encode a record using field structure (values only, no field names).
  static Uint8List encodeRecord(
    Map<String, dynamic> record,
    List<FieldStructure> fieldStructure, {
    String? nullifyField,
  }) =>
      encodeRecordWithSlotOverrides(
        record,
        fieldStructure,
        nullifyField: nullifyField,
      );

  /// Encode a single field value to MessagePack bytes (no fieldCount header).
  static Uint8List encodeFieldValue(dynamic value) {
    final buffer = BytesBuilder(copy: false);
    BinaryMapCodec.writeValue(buffer, value, schemaMode: true);
    return buffer.toBytes();
  }

  /// Encode record where some slots are already [ValueRef] (field overflow).
  static Uint8List encodeRecordWithSlotOverrides(
    Map<String, dynamic> record,
    List<FieldStructure> fieldStructure, {
    Map<String, dynamic>? slotOverrides,
    String? nullifyField,
  }) {
    final buffer = BytesBuilder(copy: false);
    final fieldCount = fieldStructure.length;
    if (fieldCount > maxFieldCount) {
      throw DbException([
        GeneralStatus(
          type: ResultType.engError,
          message:
              'Binary schema codec: Field count $fieldCount exceeds maximum limit of $maxFieldCount.',
        )
      ]);
    }
    _writeU16be(buffer, fieldCount);
    for (int i = 0; i < fieldCount; i++) {
      final field = fieldStructure[i];
      if (field.deleted ||
          (nullifyField != null && field.name == nullifyField)) {
        BinaryMapCodec.writeValue(buffer, null, schemaMode: true);
        continue;
      }
      final override = slotOverrides?[field.name];
      BinaryMapCodec.writeValue(
        buffer,
        override ?? record[field.name],
        schemaMode: true,
      );
    }
    return buffer.toBytes();
  }

  /// Collect field-level overflow refs from a spine payload (for delete/GC).
  static List<ValueRef> collectFieldOverflowRefs(
    Uint8List data,
    List<FieldStructure> fieldStructure,
  ) {
    final out = <ValueRef>[];
    if (data.isEmpty) return out;
    try {
      final r = MsgPackReader(data);
      final fieldCount = r.u16be();
      if (fieldCount != fieldStructure.length) return out;
      for (int i = 0; i < fieldCount; i++) {
        final raw = BinaryMapCodec.readValue(r, schemaMode: true);
        if (raw is ValueRef) out.add(raw);
      }
    } catch (_) {}
    return out;
  }

  /// Decode a record using field structure.
  static Map<String, dynamic>? decodeRecord(
    Uint8List data,
    List<FieldStructure> fieldStructure, {
    Set<String>? neededFields,
    dynamic Function(ValueRef ref)? resolveOverflowSync,
  }) {
    if (data.isEmpty) return null;
    try {
      final r = MsgPackReader(data);
      final fieldCount = r.u16be();
      if (fieldCount > maxFieldCount || fieldCount != fieldStructure.length) {
        return null;
      }

      final result = <String, dynamic>{};
      for (int i = 0; i < fieldCount; i++) {
        final field = fieldStructure[i];
        final raw = BinaryMapCodec.readValue(r, schemaMode: true);
        if (field.deleted || raw == null) continue;
        if (neededFields != null && !neededFields.contains(field.name)) {
          continue;
        }
        if (raw is ValueRef) {
          if (resolveOverflowSync == null) continue;
          final resolved = resolveOverflowSync(raw);
          if (resolved == null) continue;
          result[field.name] = _coerceByTypeIndex(field.typeIndex, resolved);
          continue;
        }
        result[field.name] = _coerceByTypeIndex(field.typeIndex, raw);
      }

      return result;
    } catch (_) {
      return null;
    }
  }

  /// Async decode with field-overflow resolution and optional projection.
  static Future<Map<String, dynamic>?> decodeRecordAsync(
    Uint8List data,
    List<FieldStructure> fieldStructure, {
    Set<String>? neededFields,
    required Future<Uint8List?> Function(ValueRef ref) resolveOverflow,
  }) async {
    if (data.isEmpty) return null;
    try {
      final r = MsgPackReader(data);
      final fieldCount = r.u16be();
      if (fieldCount > maxFieldCount || fieldCount != fieldStructure.length) {
        return null;
      }

      final result = <String, dynamic>{};
      for (int i = 0; i < fieldCount; i++) {
        final field = fieldStructure[i];
        final raw = BinaryMapCodec.readValue(r, schemaMode: true);
        if (field.deleted || raw == null) continue;
        if (neededFields != null && !neededFields.contains(field.name)) {
          continue;
        }
        if (raw is ValueRef) {
          final bytes = await resolveOverflow(raw);
          if (bytes == null) continue;
          final value = BinaryMapCodec.readValue(
            MsgPackReader(bytes),
            schemaMode: true,
          );
          result[field.name] = _coerceByTypeIndex(field.typeIndex, value);
          continue;
        }
        result[field.name] = _coerceByTypeIndex(field.typeIndex, raw);
      }
      return result;
    } catch (_) {
      return null;
    }
  }

  static const bool _isJsNumber = identical(0, 0.0);
  static final BigInt _safeIntMin = BigInt.parse(
    _isJsNumber ? '-9007199254740991' : '-9223372036854775808',
  );
  static final BigInt _safeIntMax = BigInt.parse(
    _isJsNumber ? '9007199254740991' : '9223372036854775807',
  );

  static dynamic _coerceByTypeIndex(int typeIndex, dynamic value) {
    switch (typeIndex) {
      case 0: // DataType.integer
        if (value is BigInt && value >= _safeIntMin && value <= _safeIntMax) {
          return value.toInt();
        }
        return value;
      case 1: // DataType.bigInt
        return value is int ? BigInt.from(value) : value;
      case 2: // DataType.double
        if (value is double) return value;
        if (value is int) return value.toDouble();
        if (value is BigInt) {
          try {
            return value.toDouble();
          } catch (_) {
            return value;
          }
        }
        return value;
      case 8: // DataType.vector
        return value is Uint8List ? VectorData.fromBytes(value) : value;
      case 11: // DataType.sparse
        return value is Uint8List ? SparseVectorData.fromBytes(value) : value;
      default:
        return value;
    }
  }
}

/// Field structure for schema-based encoding (saves space by omitting field names in records)
final class FieldStructure {
  final String name;
  final int typeIndex;

  /// Deleted storage slot: still occupies a positional decode/encode slot, but
  /// must not appear in logical record maps (encode writes null).
  final bool deleted;

  const FieldStructure({
    required this.name,
    required this.typeIndex,
    this.deleted = false,
  });
}

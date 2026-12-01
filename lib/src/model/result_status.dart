import 'dart:typed_data';

import 'result_type.dart';

/// Base class for all database operation status results.
/// Provides basic status parameters and supports machine-friendly error diagnostic fields.
abstract class ResultStatus {
  /// Leaf result status type
  final ResultType type;

  /// Human-readable description message
  final String message;

  /// Sequence index in batch operations (0 for single operation)
  final int index;

  /// Numeric status code
  int get code => type.code;

  /// Semantic state identifier key
  String get codeKey => type.codeKey;

  /// Optional primary key of the record associated with this status
  String? get primaryKey => null;

  /// Whether this status is a Business Error
  bool get isBusinessError => type.isBusinessError;

  /// Whether this maps to [ConstraintStatus] (same range as [isBusinessError])
  bool get isConstraintError => type.isConstraintError;

  /// Whether this status is a Developer Error
  bool get isDeveloperError => type.isDeveloperError;

  /// Whether this status is a System Error
  bool get isSystemError => type.isSystemError;

  /// Whether this status is an Engine Error
  bool get isEngineError => type.isEngineError;

  /// Whether this status is a critical system error requiring manual intervention
  bool get isCriticalError => type.isCriticalError;

  ResultStatus({
    required this.type,
    required this.message,
    this.index = 0,
  });

  /// Convert result status to a Map for serialization
  Map<String, dynamic> toJson() {
    return {
      'index': index,
      'code': code,
      'codeKey': codeKey,
      'message': message,
    };
  }

  /// Returns a copy of this status with the specified batch sequence index.
  /// If the current index is already equal to [newIndex], returns `this` directly.
  ResultStatus withIndex(int newIndex);

  /// Build the concrete subclass that matches engine routing rules.
  ///
  /// Routing (must stay aligned with `doc/result_status_specification.md` §4):
  /// - `0` → [SuccessStatus]
  /// - `10000`–`19999` → [ConstraintStatus]
  /// - `30000`–`39999` → [SchemaValidationStatus]
  /// - `[20000,20999]` except `20005`/`20006`, plus `22004` → [InvalidArgumentStatus]
  /// - `50001`/`50002` → [TransactionOperationStatus]
  /// - otherwise → [GeneralStatus]
  factory ResultStatus.forType({
    required ResultType type,
    required String message,
    int index = 0,
    String? primaryKey,
    String tableName = '',
    String? constraintName,
    List<String> fields = const [],
    List<dynamic> conflictingKeys = const [],
    String? referencedTable,
    String? field,
    dynamic wrongValue,
    String parameterName = '',
    dynamic passedValue,
    String txId = '',
    String? target,
    String? operation,
  }) {
    if (type == ResultType.success) {
      return SuccessStatus(
        message: message,
        index: index,
        primaryKey: primaryKey,
      );
    }
    if (type.isConstraintError) {
      return ConstraintStatus(
        type: type,
        message: message,
        index: index,
        tableName: tableName,
        constraintName: constraintName,
        fields: fields,
        conflictingKeys: conflictingKeys,
        primaryKey: primaryKey,
        referencedTable: referencedTable,
      );
    }
    if (type.code >= 30000 && type.code < 40000) {
      return SchemaValidationStatus(
        type: type,
        message: message,
        index: index,
        tableName: tableName,
        field: field,
        wrongValue: wrongValue,
      );
    }
    if ((type.code >= 20000 &&
            type.code < 21000 &&
            type.code != 20005 &&
            type.code != 20006) ||
        type.code == 22004) {
      return InvalidArgumentStatus(
        type: type,
        message: message,
        index: index,
        parameterName: parameterName,
        passedValue: passedValue,
        primaryKey: primaryKey,
      );
    }
    if (type.code == 50001 || type.code == 50002) {
      return TransactionOperationStatus(
        type: type,
        message: message,
        index: index,
        txId: txId,
      );
    }
    return GeneralStatus(
      type: type,
      message: message,
      index: index,
      primaryKey: primaryKey,
      target: target,
      operation: operation,
    );
  }

  /// Create a specific [ResultStatus] instance from JSON (subclass by code range).
  factory ResultStatus.fromJson(Map<String, dynamic> json,
      {int? indexOverride}) {
    final codeValue = json['code'] as int? ?? 99001;
    final type = ResultType.fromCode(codeValue);
    final message = json['message'] as String? ?? '';
    final index = indexOverride ?? json['index'] as int? ?? 0;

    return ResultStatus.forType(
      type: type,
      message: message,
      index: index,
      primaryKey: json['primaryKey']?.toString(),
      tableName: json['tableName'] as String? ?? '',
      constraintName: json['constraintName'] as String?,
      fields: List<String>.from(json['fields'] as List? ?? []),
      conflictingKeys:
          List<dynamic>.from(json['conflictingKeys'] as List? ?? []),
      referencedTable: json['referencedTable']?.toString(),
      field: json['field'] as String?,
      wrongValue: json['wrongValue'],
      parameterName: json['parameterName'] as String? ?? '',
      passedValue: json['passedValue'],
      txId: json['txId'] as String? ?? '',
      target: json['target']?.toString(),
      operation: json['operation']?.toString(),
    );
  }
}

/// Status detail for successful database operations.
class SuccessStatus extends ResultStatus {
  /// The primary key of the successfully created/modified record
  @override
  final String? primaryKey;

  SuccessStatus({
    required super.message,
    super.index,
    this.primaryKey,
  }) : super(
          type: ResultType.success,
        );

  @override
  Map<String, dynamic> toJson() {
    final map = super.toJson();
    if (primaryKey != null) {
      map['primaryKey'] = primaryKey;
    }
    return map;
  }

  @override
  SuccessStatus withIndex(int newIndex) {
    if (index == newIndex) return this;
    return SuccessStatus(
      message: message,
      index: newIndex,
      primaryKey: primaryKey,
    );
  }
}

/// Status detail for database integrity and constraint violations.
class ConstraintStatus extends ResultStatus {
  /// The table where the constraint violation occurred
  final String tableName;

  /// Optional constraint name
  final String? constraintName;

  /// The list of fields involved in the constraint
  final List<String> fields;

  /// The conflicting keys/values
  final List<dynamic> conflictingKeys;

  /// Optional primary key associated with this constraint violation
  @override
  final String? primaryKey;

  /// Optional referenced table name (specifically for foreign key constraints)
  final String? referencedTable;

  ConstraintStatus({
    required super.type,
    required super.message,
    required this.tableName,
    super.index,
    this.constraintName,
    this.fields = const [],
    this.conflictingKeys = const [],
    this.primaryKey,
    this.referencedTable,
  });

  @override
  Map<String, dynamic> toJson() {
    final map = super.toJson();
    map['tableName'] = tableName;
    if (constraintName != null) {
      map['constraintName'] = constraintName;
    }
    map['fields'] = fields;
    map['conflictingKeys'] = conflictingKeys;
    if (primaryKey != null) {
      map['primaryKey'] = primaryKey;
    }
    if (referencedTable != null) {
      map['referencedTable'] = referencedTable;
    }
    return map;
  }

  @override
  ConstraintStatus withIndex(int newIndex) {
    if (index == newIndex) return this;
    return ConstraintStatus(
      type: type,
      message: message,
      tableName: tableName,
      index: newIndex,
      constraintName: constraintName,
      fields: fields,
      conflictingKeys: conflictingKeys,
      primaryKey: primaryKey,
      referencedTable: referencedTable,
    );
  }
}

/// Status detail for table schema validation and format failures.
class SchemaValidationStatus extends ResultStatus {
  /// The table whose schema is invalid
  final String tableName;

  /// Optional specific field name that caused validation failure
  final String? field;

  /// The incorrect configuration or schema definition value
  final dynamic wrongValue;

  SchemaValidationStatus({
    required super.type,
    required super.message,
    required this.tableName,
    super.index,
    this.field,
    this.wrongValue,
  });

  @override
  Map<String, dynamic> toJson() {
    final map = super.toJson();
    map['tableName'] = tableName;
    if (field != null) {
      map['field'] = field;
    }
    if (wrongValue != null) {
      map['wrongValue'] = jsonSafeDiagnosticValue(wrongValue);
    }
    return map;
  }

  @override
  SchemaValidationStatus withIndex(int newIndex) {
    if (index == newIndex) return this;
    return SchemaValidationStatus(
      type: type,
      message: message,
      tableName: tableName,
      index: newIndex,
      field: field,
      wrongValue: wrongValue,
    );
  }
}

/// Status detail for invalid argument errors.
class InvalidArgumentStatus extends ResultStatus {
  /// The parameter name that is invalid
  final String parameterName;

  /// The value passed to the parameter
  final dynamic passedValue;

  /// Optional primary key of the record associated with this argument error
  @override
  final String? primaryKey;

  InvalidArgumentStatus({
    required super.type,
    required super.message,
    required this.parameterName,
    super.index,
    this.passedValue,
    this.primaryKey,
  });

  @override
  Map<String, dynamic> toJson() {
    final map = super.toJson();
    map['parameterName'] = parameterName;
    if (passedValue != null) {
      map['passedValue'] = jsonSafeDiagnosticValue(passedValue);
    }
    if (primaryKey != null) {
      map['primaryKey'] = primaryKey;
    }
    return map;
  }

  @override
  InvalidArgumentStatus withIndex(int newIndex) {
    if (index == newIndex) return this;
    return InvalidArgumentStatus(
      type: type,
      message: message,
      parameterName: parameterName,
      index: newIndex,
      passedValue: passedValue,
      primaryKey: primaryKey,
    );
  }
}

/// Status detail for transaction failures.
class TransactionOperationStatus extends ResultStatus {
  /// The ID of the transaction
  final String txId;

  TransactionOperationStatus({
    required super.type,
    required super.message,
    required this.txId,
    super.index,
  });

  @override
  Map<String, dynamic> toJson() {
    final map = super.toJson();
    map['txId'] = txId;
    return map;
  }

  @override
  TransactionOperationStatus withIndex(int newIndex) {
    if (index == newIndex) return this;
    return TransactionOperationStatus(
      type: type,
      message: message,
      txId: txId,
      index: newIndex,
    );
  }
}

/// Generic status detail for other errors without custom diagnostics (e.g. timeouts, system, IO).
class GeneralStatus extends ResultStatus {
  /// Optional primary key associated with this general status error
  @override
  final String? primaryKey;

  /// Optional physical target resource associated with this status (e.g. file path, lock resource)
  final String? target;

  /// Optional operation type executed (e.g. 'readAsString', 'acquire')
  final String? operation;

  GeneralStatus({
    required super.type,
    required super.message,
    super.index,
    this.primaryKey,
    this.target,
    this.operation,
  });

  @override
  Map<String, dynamic> toJson() {
    final map = super.toJson();
    if (primaryKey != null) {
      map['primaryKey'] = primaryKey;
    }
    if (target != null) {
      map['target'] = target;
    }
    if (operation != null) {
      map['operation'] = operation;
    }
    return map;
  }

  @override
  GeneralStatus withIndex(int newIndex) {
    if (index == newIndex) return this;
    return GeneralStatus(
      type: type,
      message: message,
      index: newIndex,
      primaryKey: primaryKey,
      target: target,
      operation: operation,
    );
  }
}

bool _isJsonPrimitiveOrContainer(Object? v, [int depth = 0]) {
  if (depth >= 8) return false;
  if (v == null || v is bool) return true;
  if (v is String) return v.length <= 1000;
  if (v is num) return v.isFinite;
  if (v is TypedData) return false;
  if (v is List) {
    if (v.length > 100) return false;
    for (int i = 0; i < v.length; i++) {
      if (!_isJsonPrimitiveOrContainer(v[i], depth + 1)) return false;
    }
    return true;
  }
  if (v is Map) {
    if (v.length > 100) return false;
    for (final e in v.entries) {
      if (e.key is! String ||
          !_isJsonPrimitiveOrContainer(e.value, depth + 1)) {
        return false;
      }
    }
    return true;
  }
  return false;
}

/// Convert a diagnostic field value into a JSON-serializable representation.
///
/// Construction of [InvalidArgumentStatus] / [DbException] never calls this;
/// it is used when serializing or logging so exotic `passedValue` types cannot
/// cause secondary failures after the original error was thrown.
dynamic jsonSafeDiagnosticValue(dynamic value) =>
    _jsonSafeDiagnosticValue(value, 0);

dynamic _jsonSafeDiagnosticValue(dynamic value, int depth) {
  if (value == null) return null;
  if (value is String) {
    if (value.length > 1000) {
      return '${value.substring(0, 1000)}... (truncated, total length: ${value.length})';
    }
    return value;
  }
  if (value is bool) return value;
  if (value is num) return value.isFinite ? value : value.toString();
  if (value is TypedData) {
    return '${value.runtimeType}(${value.lengthInBytes} bytes)';
  }
  if (depth >= 8) {
    return '<nested ${value.runtimeType}>';
  }
  if (value is List) {
    if (value.length > 100) {
      final sub = value
          .take(100)
          .map((e) => _jsonSafeDiagnosticValue(e, depth + 1))
          .toList();
      return [...sub, '... (truncated, total length: ${value.length})'];
    }
    if (_isJsonPrimitiveOrContainer(value, depth)) return value;
    return value.map((e) => _jsonSafeDiagnosticValue(e, depth + 1)).toList();
  }
  if (value is Map) {
    if (value.length > 100) {
      final out = <String, dynamic>{};
      for (final e in value.entries.take(100)) {
        out[e.key.toString()] = _jsonSafeDiagnosticValue(e.value, depth + 1);
      }
      out['...'] = '(truncated, total size: ${value.length})';
      return out;
    }
    if (_isJsonPrimitiveOrContainer(value, depth)) return value;
    return value.map((k, v) =>
        MapEntry(k.toString(), _jsonSafeDiagnosticValue(v, depth + 1)));
  }
  try {
    final str = value.toString();
    if (str.length > 1000) {
      return '${str.substring(0, 1000)}... (truncated, total length: ${str.length})';
    }
    return str;
  } catch (_) {
    return value.runtimeType.toString();
  }
}

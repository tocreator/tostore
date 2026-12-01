import 'wal_pointer.dart';

/// Represents an entry in the memory buffer.
class BufferEntry {
  final BufferOperationType operation;
  final Map<String, dynamic> data;
  final DateTime timestamp;

  /// The WAL pointer associated with this entry.
  /// Used for strict versioning to prevent lost updates during flush.
  final WalPointer? walPointer;

  /// Optional transaction id owning this entry (uncommitted). Null means non-transactional/committed entry
  final String? transactionId;

  /// Optional: old values for updated/deleted record (indexed by field name).
  /// Used for unique/index maintenance without
  final Map<String, dynamic>? oldValues;

  /// The version of the table schema that validated this change.
  final String schemaVersion;

  BufferEntry(
      {required this.operation,
      required this.data,
      required this.timestamp,
      this.walPointer,
      this.transactionId,
      this.oldValues,
      required this.schemaVersion});

  BufferEntry copyWith({
    Map<String, dynamic>? data,
    BufferOperationType? operation,
    DateTime? timestamp,
    WalPointer? walPointer,
    String? transactionId,
    Map<String, dynamic>? oldValues,
    String? schemaVersion,
  }) {
    return BufferEntry(
      data: data ?? this.data,
      operation: operation ?? this.operation,
      timestamp: timestamp ?? this.timestamp,
      walPointer: walPointer ?? this.walPointer,
      transactionId: transactionId ?? this.transactionId,
      oldValues: oldValues ?? this.oldValues,
      schemaVersion: schemaVersion ?? this.schemaVersion,
    );
  }
}

enum BufferOperationType {
  insert, // insert operation
  update, // update operation
  delete, // delete operation
  rewrite, // rewrite operation, used for data migration or repair
}

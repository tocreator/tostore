import 'dart:typed_data';

import '../../handler/logger.dart';
import '../../model/table_schema.dart';
import '../compute/compute_manager.dart';
import '../../interface/vector_engine_port.dart';
import '../../model/db_exception.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import 'query_condition.dart';

// Matches are based on a > b, so 1 means a > b, -1 means a < b, 0 means a == b
typedef MatcherFunction = int Function(dynamic a, dynamic b);

// Define matcher types
enum MatcherType {
  // String-based primary keys
  pkString,
  pkNumericString,
  pkShortCodeString,

  // General fields
  integer,
  integerNullable,
  bigInt,
  bigIntNullable,
  double,
  doubleNullable,
  text,
  textNullable,
  boolean,
  booleanNullable,
  datetime,
  datetimeNullable,
  blob,
  blobNullable,

  // Default/unsupported
  unsupported,
}

class ValueMatcher {
  /// Asynchronously sorts a list of maps, offloading to an isolate if the list is large.
  ///
  /// This prevents UI jank when sorting large datasets on the main thread.
  static Future<List<Map<String, dynamic>>> sortMapList(
    List<Map<String, dynamic>> list,
    List<String> sortFields,
    List<bool> sortDirections,
    Map<String, TableSchema> schemas,
    String mainTableName,
  ) async {
    if (list.isEmpty || sortFields.isEmpty || list.length <= 1) {
      return list;
    }
    return await ComputeManager.run(
      ComputeTask(
        function: executeSort,
        message: SortMessage(
            list, sortFields, sortDirections, schemas, mainTableName),
      ),
      useIsolate: list.length >= 500,
    );
  }

  static void sortMapListWithIsolate(
    List<Map<String, dynamic>> list,
    List<String> sortFields,
    List<bool> sortDirections,
    Map<String, TableSchema> schemas,
    String mainTableName,
  ) {
    if (list.isEmpty || sortFields.isEmpty) {
      return;
    }

    final matchers = <String, MatcherFunction>{};
    for (final field in sortFields) {
      if (!matchers.containsKey(field)) {
        final schema = ConditionRecordMatcher.getSchemaForField(
            field, schemas, mainTableName);
        if (schema != null) {
          final fieldName = field.contains('.') ? field.split('.').last : field;
          matchers[field] =
              ValueMatcher.getMatcher(schema.getFieldMatcherType(fieldName));
        } else {
          matchers[field] = ValueMatcher.getMatcher(MatcherType.unsupported);
        }
      }
    }

    list.sort((a, b) {
      for (int i = 0; i < sortFields.length; i++) {
        final field = sortFields[i];
        final ascending = sortDirections[i];
        final matcher = matchers[field]!;

        final valA = ConditionRecordMatcher.getFieldValue(a, field);
        final valB = ConditionRecordMatcher.getFieldValue(b, field);

        final comparison = matcher(valA, valB);

        if (comparison != 0) {
          return ascending ? comparison : -comparison;
        }
      }
      return 0;
    });
  }

  static MatcherFunction getMatcher(MatcherType type) {
    switch (type) {
      // --- Primary Key Matchers (already robust) ---
      case MatcherType.pkString:
        return (a, b) {
          if (a is String && b is String) {
            // Dictionary order (lexicographic). This is required for user-defined PKs
            // to avoid length-first mis-ordering (e.g., 'b' vs 'aa'). Numeric/base62
            // order is handled by pkNumericString/pkShortCodeString.
            return a.compareTo(b);
          }
          return a.toString().compareTo(b.toString());
        };
      case MatcherType.pkNumericString:
      case MatcherType.pkShortCodeString:
        return (a, b) {
          // This is the most common case and avoids any type checks below.
          if (a is String && b is String) {
            // Handle sentinel value \uffff for range scans (MAX value)
            if (a == '\uffff') return (b == '\uffff') ? 0 : 1;
            if (b == '\uffff') return -1;

            if (a.length != b.length) return a.length.compareTo(b.length);
            return a.compareTo(b);
          }

          // Handle nulls safely.
          if (a == null || b == null) {
            return (a == b) ? 0 : (a == null ? -1 : 1);
          }

          final sA = a.toString();
          final sB = b.toString();

          // Handle sentinel value \uffff for mixed types
          if (sA == '\uffff') return (sB == '\uffff') ? 0 : 1;
          if (sB == '\uffff') return -1;

          if (sA.length != sB.length) return sA.length.compareTo(sB.length);
          return sA.compareTo(sB);
        };

      // --- Numeric Types (with safe conversion) ---
      case MatcherType.integer:
      case MatcherType.double:
        return (a, b) {
          if (a is num && b is num) return a.compareTo(b);
          // Slow path with safe conversion
          final numA = (a is num) ? a : (a is String ? num.tryParse(a) : null);
          final numB = (b is num) ? b : (b is String ? num.tryParse(b) : null);
          if (numA != null && numB != null) return numA.compareTo(numB);
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.integerNullable:
      case MatcherType.doubleNullable:
        return (a, b) {
          if (a == null || b == null) {
            return (a == b) ? 0 : (a == null ? -1 : 1);
          }
          if (a is num && b is num) return a.compareTo(b);
          // Slow path with safe conversion
          final numA = (a is num) ? a : (a is String ? num.tryParse(a) : null);
          final numB = (b is num) ? b : (b is String ? num.tryParse(b) : null);
          if (numA != null && numB != null) return numA.compareTo(numB);
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.bigInt:
        return (a, b) {
          if (a is BigInt && b is BigInt) return a.compareTo(b);
          final bigA = (a is BigInt)
              ? a
              : (a is int
                  ? BigInt.from(a)
                  : (a is String ? BigInt.tryParse(a) : null));
          final bigB = (b is BigInt)
              ? b
              : (b is int
                  ? BigInt.from(b)
                  : (b is String ? BigInt.tryParse(b) : null));
          if (bigA != null && bigB != null) return bigA.compareTo(bigB);
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.bigIntNullable:
        return (a, b) {
          if (a == null || b == null) {
            return (a == b) ? 0 : (a == null ? -1 : 1);
          }
          if (a is BigInt && b is BigInt) return a.compareTo(b);
          final bigA = (a is BigInt)
              ? a
              : (a is int
                  ? BigInt.from(a)
                  : (a is String ? BigInt.tryParse(a) : null));
          final bigB = (b is BigInt)
              ? b
              : (b is int
                  ? BigInt.from(b)
                  : (b is String ? BigInt.tryParse(b) : null));
          if (bigA != null && bigB != null) return bigA.compareTo(bigB);
          return _unsupportedMatcher(a, b);
        };

      // --- Other Standard Types ---
      case MatcherType.text:
      case MatcherType.datetime:
        return (a, b) {
          if (a is String && b is String) return a.compareTo(b);
          if (a is String) {
            final sB = b.toString();
            return a.compareTo(sB);
          }
          if (b is String) {
            final sA = a.toString();
            return sA.compareTo(b);
          }
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.textNullable:
      case MatcherType.datetimeNullable:
        return (a, b) {
          if (a == null || b == null) {
            return (a == b) ? 0 : (a == null ? -1 : 1);
          }
          if (a is String && b is String) return a.compareTo(b);
          if (a is String) {
            final sB = b.toString();
            return a.compareTo(sB);
          }
          if (b is String) {
            final sA = a.toString();
            return sA.compareTo(b);
          }
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.boolean:
        return (a, b) {
          if (a is bool && b is bool) return (a == b) ? 0 : (a ? 1 : -1);
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.booleanNullable:
        return (a, b) {
          if (a == null || b == null) {
            return (a == b) ? 0 : (a == null ? -1 : 1);
          }
          if (a is bool && b is bool) return (a == b) ? 0 : (a ? 1 : -1);
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.blob:
        return (a, b) {
          if (a is Uint8List && b is Uint8List) {
            final len1 = a.length;
            final len2 = b.length;
            if (len1 != len2) return len1.compareTo(len2);
            for (int i = 0; i < len1; i++) {
              if (a[i] != b[i]) return a[i].compareTo(b[i]);
            }
            return 0;
          }
          return _unsupportedMatcher(a, b);
        };
      case MatcherType.blobNullable:
        return (a, b) {
          if (a == null || b == null) {
            return (a == b) ? 0 : (a == null ? -1 : 1);
          }
          if (a is Uint8List && b is Uint8List) {
            final len1 = a.length;
            final len2 = b.length;
            if (len1 != len2) return len1.compareTo(len2);
            for (int i = 0; i < len1; i++) {
              if (a[i] != b[i]) return a[i].compareTo(b[i]);
            }
            return 0;
          }
          return _unsupportedMatcher(a, b);
        };

      default:
        return _unsupportedMatcher;
    }
  }

  static int _unsupportedMatcher(dynamic a, dynamic b) {
    // Handling for dynamic/unknown types (useful for aggregations like HAVING)
    if (a == null || b == null) {
      return (a == b) ? 0 : (a == null ? -1 : 1);
    }
    if (a is num && b is num) return a.compareTo(b);
    if (a is String && b is String) return a.compareTo(b);
    if (a is bool && b is bool) return (a == b) ? 0 : (a ? 1 : -1);
    if (a is DateTime && b is DateTime) return a.compareTo(b);

    // If types are different or unsupported, convert to string for a deterministic comparison.
    try {
      return a.toString().compareTo(b.toString());
    } catch (e) {
      Logger.warn('Unsupported comparison failed between $a and $b.',
          rawError: e);
      return -1;
    }
  }

  static bool isInRange(
      dynamic value, dynamic start, dynamic end, MatcherFunction matcher) {
    if (value == null) {
      return false;
    }
    return matcher(value, start) >= 0 && matcher(value, end) <= 0;
  }

  /// Escape `%`, `_`, and `\` so [literal] is matched as plain text in LIKE.
  ///
  /// Backslash is the escape character (same as [matchesLike]).
  static String escapeLikeLiteral(String literal) {
    return literal
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
  }

  /// Next UTF-16 string after [s] for exclusive prefix upper bounds.
  ///
  /// Returns null when [s] is empty or cannot be incremented (all 0xFFFF).
  static String? incrementUtf16Prefix(String s) {
    if (s.isEmpty) return null;
    final codeUnits = List<int>.from(s.codeUnits);
    for (int i = codeUnits.length - 1; i >= 0; i--) {
      if (codeUnits[i] < 0xFFFF) {
        codeUnits[i]++;
        return String.fromCharCodes(codeUnits);
      }
      codeUnits.removeLast();
    }
    return null;
  }

  /// Result of parsing an optimizable prefix LIKE pattern.
  ///
  /// [literalPrefix] is the unescaped text before a single trailing `%`.
  /// When [isExact] is true, the pattern has no wildcards (exact match).
  static ({String literalPrefix, bool isExact})? parseOptimizablePrefixLike(
      String pattern) {
    if (pattern.isEmpty) return null;
    final buf = StringBuffer();
    var i = 0;
    while (i < pattern.length) {
      final c = pattern[i];
      if (c == r'\' && i + 1 < pattern.length) {
        buf.write(pattern[i + 1]);
        i += 2;
        continue;
      }
      if (c == '%' || c == '_') {
        // Optimizable prefix: only a single trailing unescaped '%'.
        if (c == '%' && i == pattern.length - 1) {
          return (literalPrefix: buf.toString(), isExact: false);
        }
        return null;
      }
      buf.write(c);
      i++;
    }
    // No wildcards => exact match (degenerate prefix).
    return (literalPrefix: buf.toString(), isExact: true);
  }

  /// Whether [pattern] is a prefix LIKE that can use range scan (escape-aware).
  static bool isOptimizablePrefixLikePattern(String pattern) {
    final parsed = parseOptimizablePrefixLike(pattern);
    if (parsed == null) return false;
    // LIKE '%' matches everything — not a selective prefix range.
    if (!parsed.isExact && parsed.literalPrefix.isEmpty) return false;
    return true;
  }

  static bool matchesLike(String value, String pattern) {
    try {
      // Backslash escapes the next character (\% \_ \\). Unescaped %/_ are
      // SQL wildcards. Remaining characters are matched literally.
      final regex = StringBuffer();
      var i = 0;
      while (i < pattern.length) {
        final c = pattern[i];
        if (c == r'\' && i + 1 < pattern.length) {
          regex.write(RegExp.escape(pattern[i + 1]));
          i += 2;
          continue;
        }
        if (c == '%') {
          regex.write('.*');
          i++;
          continue;
        }
        if (c == '_') {
          regex.write('.');
          i++;
          continue;
        }
        regex.write(RegExp.escape(c));
        i++;
      }
      return RegExp('^$regex\$').hasMatch(value);
    } catch (e) {
      Logger.warn('Invalid LIKE pattern: $pattern', rawError: e);
      return false;
    }
  }
}

/// An internal, optimized evaluator for a query condition.
/// It pre-compiles matcher functions and uses an iterative approach
/// to avoid deep recursion risks.
class ConditionRecordMatcher {
  final QueryCondition _condition;
  final ConditionNode _rootNode;
  final Map<String, MatcherFunction> _matchers;

  ConditionRecordMatcher._(this._condition, this._rootNode, this._matchers);

  /// The original condition, can be used for query planning.
  QueryCondition get condition => _condition;

  /// Returns the set of fields involved in this condition tree.
  Set<String> get fields => _matchers.keys.toSet();

  /// Prepares an evaluator by creating optimized matcher functions for all
  /// fields involved in the query condition.
  factory ConditionRecordMatcher.prepare(QueryCondition condition,
      Map<String, TableSchema> schemas, String mainTableName) {
    // 1. Always filter out deleted records first.
    if (condition.isEmpty) {
      // Return a dummy evaluator for empty conditions that always returns true.
      return ConditionRecordMatcher._(
          condition, ConditionNode(type: NodeType.and), const {});
    }

    // 2. Prepare an evaluator for the condition and execute.
    // The preparation of matchers is handled internally.
    try {
      final matchers = <String, MatcherFunction>{};
      final conditionMap = condition.build();

      // Use an iterative approach (stack) to avoid deep recursion.
      final List<Map<String, dynamic>> conditionStack = [conditionMap];

      while (conditionStack.isNotEmpty) {
        final current = conditionStack.removeLast();
        for (var entry in current.entries) {
          final field = entry.key;

          if (field == 'AND' || field == 'OR') {
            if (entry.value is List) {
              for (var subCondition in (entry.value as List)) {
                if (subCondition is Map<String, dynamic>) {
                  conditionStack.add(subCondition); // Push to stack
                }
              }
            }
          } else {
            // Prepare matcher for the field if not already done.
            if (!matchers.containsKey(field)) {
              final schema = getSchemaForField(field, schemas, mainTableName);
              if (schema != null) {
                final fieldName =
                    field.contains('.') ? field.split('.').last : field;
                final matcherType = schema.getFieldMatcherType(fieldName);
                matchers[field] = ValueMatcher.getMatcher(matcherType);
              } else {
                // Fallback for safety.
                matchers[field] =
                    ValueMatcher.getMatcher(MatcherType.unsupported);
              }
            }
          }
        }
      }
      return ConditionRecordMatcher._(condition, condition.rootNode, matchers);
    } catch (e) {
      Logger.error('Condition evaluation failed', rawError: e);
      // Return a dummy evaluator that will prevent further errors.
      return ConditionRecordMatcher._(
          condition, ConditionNode(type: NodeType.and), const {});
    }
  }

  /// Finds the correct TableSchema for a given field, which may be prefixed
  /// with a table name (e.g., 'users.id').
  static TableSchema? getSchemaForField(
      String field, Map<String, TableSchema> schemas, String mainTableName) {
    if (field.contains('.')) {
      final tableName = field.split('.').first;
      return schemas[tableName];
    }
    return schemas[mainTableName];
  }

  /// Gets the value for a field from a record, handling prefixed names like 'table.field'.
  static dynamic getFieldValue(Map<String, dynamic> record, String field) {
    // 1. Fast path: Direct match (most common)
    final val = record[field];
    if (val != null || record.containsKey(field)) {
      return val;
    }

    // 2. Handle prefixed path (e.g., 'table.field' OR 'table_field')
    final dotIndex = field.indexOf('.');
    if (dotIndex != -1) {
      final fieldPart = field.substring(dotIndex + 1);
      final valBase = record[fieldPart];
      if (valBase != null || record.containsKey(fieldPart)) {
        return valBase;
      }

      // Try table_field format (common after joins or migrations)
      final underscored = field.replaceFirst('.', '_');
      final valUnderscore = record[underscored];
      if (valUnderscore != null || record.containsKey(underscored)) {
        return valUnderscore;
      }
    }

    // 3. Last resort: Slower search for any key ending with '.field'
    // This is only for legacy or complex join results where prefix is unknown.
    final suffix = '.$field';
    for (final key in record.keys) {
      if (key.endsWith(suffix)) {
        return record[key];
      }
    }

    return null;
  }

  /// matches the record against the prepared condition tree.
  bool matches(Map<String, dynamic> record) {
    // Handle the dummy evaluator for empty conditions
    if (_rootNode.children.isEmpty && _matchers.isEmpty) {
      return true;
    }
    return _matchNode(_rootNode, record);
  }

  /// Iteratively evaluates a node in the condition tree.
  bool _matchNode(ConditionNode node, Map<String, dynamic> record) {
    switch (node.type) {
      case NodeType.leaf:
        return _matchAllConditions(record, node.condition);
      case NodeType.and:
        // For AND, all children must be true.
        for (final child in node.children) {
          if (!_matchNode(child, record)) return false;
        }
        return true;
      case NodeType.or:
        // For OR, at least one child must be true.
        for (final child in node.children) {
          if (_matchNode(child, record)) return true;
        }
        // If the OR node has no children, it's considered false.
        return node.children.isEmpty ? true : false;
    }
  }

  /// Checks if a record satisfies all conditions in a leaf node.
  bool _matchAllConditions(
      Map<String, dynamic> record, Map<String, dynamic> conditions) {
    if (conditions.containsKey('AND')) {
      return (conditions['AND'] as List)
          .every((c) => _matchAllConditions(record, c as Map<String, dynamic>));
    }
    if (conditions.containsKey('OR')) {
      return (conditions['OR'] as List)
          .any((c) => _matchAllConditions(record, c as Map<String, dynamic>));
    }

    for (var entry in conditions.entries) {
      if (!_matchFieldCondition(record, entry.key, entry.value)) {
        return false;
      }
    }
    return true;
  }

  bool _matchFieldCondition(
      Map<String, dynamic> record, String field, dynamic condition) {
    dynamic fieldValue = getFieldValue(record, field);

    // Handle the special case where the field does not exist in the record.
    if (fieldValue == null && !_recordHasField(record, field)) {
      // IS NULL is true if the field doesn't exist.
      if (condition is Map && condition.containsKey('IS')) {
        return condition['IS'] == null;
      }
      // IS NOT is false if the field doesn't exist.
      if (condition is Map && condition.containsKey('IS NOT')) {
        return condition['IS NOT'] != null;
      }
      // For any other operator, a non-existent field cannot satisfy the condition.
      return false;
    }

    return _matchSingleCondition(field, fieldValue, condition);
  }

  /// Checks if a record contains a field, accounting for prefixed variants.
  bool _recordHasField(Map<String, dynamic> record, String field) {
    if (record.containsKey(field)) return true;
    for (String key in record.keys) {
      if (key.endsWith('.$field') || key.endsWith('_$field')) {
        return true;
      }
    }
    return false;
  }

  /// Matches a single value against a condition (e.g., {'=': 10}).
  bool _matchSingleCondition(String field, dynamic value, dynamic condition) {
    if (condition == null) return value == null;

    final matcher =
        _matchers[field] ?? ValueMatcher.getMatcher(MatcherType.unsupported);

    if (condition is Map) {
      // This is an operator map, e.g., {'>': 10, '<': 20}.
      // To be compatible with old structure, we assume OR between operators in the same map.
      // E.g., where('age', {'>': 60, '<': 10}) is `age > 60 OR age < 10`.
      for (var entry in condition.entries) {
        if (_evaluateOperator(matcher, value, entry.key, entry.value)) {
          return true; // Any matching operator is sufficient.
        }
      }
      return false;
    }

    // Simple equality check.
    return matcher(value, condition) == 0;
  }

  /// Evaluates a single operator (e.g., '>', '=', 'IN').
  bool _evaluateOperator(MatcherFunction matcher, dynamic value,
      String operator, dynamic compareValue) {
    switch (operator.toUpperCase()) {
      case '=':
        return matcher(value, compareValue) == 0;
      case '!=':
      case '<>':
        return matcher(value, compareValue) != 0;
      case '>':
        return value != null && matcher(value, compareValue) > 0;
      case '>=':
        return value != null && matcher(value, compareValue) >= 0;
      case '<':
        return value != null && matcher(value, compareValue) < 0;
      case '<=':
        return value != null && matcher(value, compareValue) <= 0;
      case 'IN':
        if (value == null || compareValue is! List) return false;
        return compareValue.any((item) => matcher(value, item) == 0);
      case 'NOT IN':
        if (value == null || compareValue is! List) return true;
        return !compareValue.any((item) => matcher(value, item) == 0);
      case 'BETWEEN':
        if (value == null ||
            compareValue is! Map ||
            !compareValue.containsKey('start') ||
            !compareValue.containsKey('end')) {
          return false;
        }
        return matcher(value, compareValue['start']) >= 0 &&
            matcher(value, compareValue['end']) <= 0;
      case 'LIKE':
        if (value == null || compareValue is! String) return false;
        return _matchesLike(value.toString(), compareValue);
      case 'NOT LIKE':
        if (value == null || compareValue is! String) return false;
        return !_matchesLike(value.toString(), compareValue);
      case 'IS':
        return value == null && compareValue == null;
      case 'IS NOT':
        return value != null && compareValue == null;
      case r'$VECTOR':
        if (value == null) return false;
        if (compareValue is Map) {
          final queryVec = compareValue['vector'];
          final distanceThreshold =
              (compareValue['distanceThreshold'] as num?)?.toDouble();
          final minScore = (compareValue['minScore'] as num?)?.toDouble();
          if (distanceThreshold == null && minScore == null) return true;
          final recordVec = value is VectorData
              ? value.values
              : (value is List
                  ? value.map((e) => (e as num).toDouble()).toList()
                  : null);
          if (recordVec == null || queryVec is! VectorData) return false;
          if (recordVec.length != queryVec.dimensions) return false;
          double dot = 0.0, normA = 0.0, normB = 0.0;
          for (int i = 0; i < recordVec.length; i++) {
            final a = recordVec[i];
            final b = queryVec.values[i];
            dot += a * b;
            normA += a * a;
            normB += b * b;
          }
          final metricName = compareValue['distanceMetric'] as String?;
          final metric = switch (metricName) {
            'l2' => VectorDistanceMetric.l2,
            'innerProduct' => VectorDistanceMetric.innerProduct,
            _ => VectorDistanceMetric.cosine,
          };
          final corpusSize = (compareValue['corpusSize'] as num?)?.toInt() ?? 0;
          final mu = (compareValue['nullFloorMu'] as num?)?.toDouble();
          final dEff = (compareValue['nullFloorDEff'] as num?)?.toDouble();
          final evaluator = VectorEnginePort.scoreEvaluator;
          if (evaluator == null) {
            throw DbException([
              GeneralStatus(
                type: ResultType.devModuleNotEnabled,
                message:
                    'Vector retrieval module is required for vector similarity matching. '
                    'Use ToStoreModules.vector (or omit modules for ToStoreModules.all).',
              ),
            ]);
          }
          final scored = evaluator(
            metric: metric,
            dimensions: recordVec.length,
            corpusSize: corpusSize,
            nullFloorMu: mu,
            nullFloorDEff: dEff,
            innerProduct: dot,
            querySquaredNorm: normB,
            candidateSquaredNorm: normA,
          );
          if (distanceThreshold != null &&
              scored.distance > distanceThreshold) {
            return false;
          }
          if (minScore != null && scored.score < minScore) return false;
          return true;
        }
        return true;
      default:
        Logger.warn('Unknown operator: $operator');
        return false;
    }
  }

  /// Converts a SQL LIKE pattern to a RegExp and executes it.
  bool _matchesLike(String value, String pattern) {
    return ValueMatcher.matchesLike(value, pattern);
  }

  /// Extracts primary keys if the condition restricts the query to a specific set of IDs.
  /// Returns null if the condition is not a simple equality/IN check on the primary key.
  Set<String>? getPrimaryKeys(String pkField) {
    return _getPrimaryKeysFromNode(_rootNode, pkField);
  }

  Set<String>? _getPrimaryKeysFromNode(ConditionNode node, String pkField) {
    if (node.type == NodeType.leaf) {
      return _getPrimaryKeysFromLeaf(node.condition, pkField);
    } else if (node.type == NodeType.and) {
      // Intersection.
      // If ANY child restricts PKs, we utilize it.
      // If multiple restrict, we intersect.
      Set<String>? current;
      bool found = false;
      for (final child in node.children) {
        final childPks = _getPrimaryKeysFromNode(child, pkField);
        if (childPks != null) {
          if (!found) {
            current = childPks;
            found = true;
          } else {
            current = current!.intersection(childPks);
          }
        }
      }
      return current;
    } else if (node.type == NodeType.or) {
      // Union.
      // All children MUST restrict PKs. If one doesn't, we can't optimize.
      final result = <String>{};
      for (final child in node.children) {
        final childPks = _getPrimaryKeysFromNode(child, pkField);
        if (childPks == null) return null; // Unbounded branch
        result.addAll(childPks);
      }
      return result;
    }
    return null;
  }

  Set<String>? _getPrimaryKeysFromLeaf(
      Map<String, dynamic> condition, String pkField) {
    if (condition.containsKey(pkField)) {
      final val = condition[pkField];
      // Check if value is Map (operator) or direct.
      if (val is Map) {
        if (val.containsKey('=')) {
          return {val['='].toString()};
        } else if (val.containsKey('IN')) {
          final list = val['IN'];
          if (list is List) {
            return list.map((e) => e.toString()).toSet();
          }
        }
      } else {
        // implicit =
        return {val.toString()};
      }
    }
    // Handle complex structure inside leaf (AND/OR keys valid in leaf map)
    if (condition.containsKey('AND') && condition['AND'] is List) {
      Set<String>? current;
      bool found = false;
      for (final sub in (condition['AND'] as List)) {
        if (sub is Map<String, dynamic>) {
          final subPks = _getPrimaryKeysFromLeaf(sub, pkField);
          if (subPks != null) {
            if (!found) {
              current = subPks;
              found = true;
            } else {
              current = current!.intersection(subPks);
            }
          }
        }
      }
      return current;
    } else if (condition.containsKey('OR') && condition['OR'] is List) {
      final result = <String>{};
      for (final sub in (condition['OR'] as List)) {
        if (sub is Map<String, dynamic>) {
          final subPks = _getPrimaryKeysFromLeaf(sub, pkField);
          if (subPks == null) return null;
          result.addAll(subPks);
        } else {
          return null;
        }
      }
      return result;
    }

    return null;
  }
}

/// Node type enumeration.
enum NodeType {
  /// Leaf node, contains actual conditions.
  leaf,

  /// AND operator node.
  and,

  /// OR operator node.
  or,
}

/// Condition node class, used by both QueryCondition and _ConditionEvaluator.
class ConditionNode {
  /// Node type.
  NodeType type;

  /// Condition content (only valid for leaf nodes).
  Map<String, dynamic> condition;

  /// Child node list.
  List<ConditionNode> children;

  /// Create a condition node.
  ConditionNode({
    required this.type,
    this.condition = const {},
  }) : children = [];

  /// Create a deep copy of the node.
  ConditionNode clone() {
    final copy = ConditionNode(
      type: type,
      condition: Map.from(condition),
    );

    for (final child in children) {
      copy.children.add(child.clone());
    }

    return copy;
  }
}

/// Message for offloading sort of Map lists to an isolate.
class SortMessage {
  final List<Map<String, dynamic>> list;
  final List<String> sortFields;
  final List<bool> sortDirections;
  final Map<String, TableSchema> schemas;
  final String mainTableName;

  SortMessage(this.list, this.sortFields, this.sortDirections, this.schemas,
      this.mainTableName);
}

/// Static entry point for execution in isolate.
List<Map<String, dynamic>> executeSort(SortMessage message) {
  ValueMatcher.sortMapListWithIsolate(
    message.list,
    message.sortFields,
    message.sortDirections,
    message.schemas,
    message.mainTableName,
  );
  return message.list;
}

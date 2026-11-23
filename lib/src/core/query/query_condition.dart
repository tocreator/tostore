import '../../model/db_exception.dart';
import '../../model/read_consistency.dart';
import '../../model/result_status.dart';
import '../../model/result_type.dart';
import '../../model/sparse_vector_data.dart';
import '../../model/table_schema.dart';
import '../../model/text_query.dart';
import 'value_matcher.dart';

/// Query Condition Builder
class QueryCondition {
  // Condition tree root node (lazily created)
  ConditionNode? _root;
  // Current active node (for building conditions)
  ConditionNode? _current;
  bool _isNormalized = false;
  int _conditionCount = 0;
  String? _fastSingleEqField;
  dynamic _fastSingleEqVal;
  String? _singleOp;

  // Memoized single equality fast-path cache
  ({String field, dynamic value})? _cachedSingleEq;
  bool _hasCalculatedSingleEq = false;
  bool _pendingOrConnector = false;

  void _invalidateSingleEqCache() {
    _hasCalculatedSingleEq = false;
    _cachedSingleEq = null;
    _cachedBuiltMap = null;
    _cachedPureVectorMatch = null;
    _cachedPureTextMatch = null;
    _cachedPureSparseMatch = null;
  }

  // Order by, limit, offset related properties
  List<String>? _orderBy;
  int? _limit;
  int? _offset;
  String? _cursor;

  static const int _retrievalMaskVector = 1 << 0;
  static const int _retrievalMaskText = 1 << 1;
  static const int _retrievalMaskSparse = 1 << 2;
  static const int _retrievalMaskAll =
      _retrievalMaskVector | _retrievalMaskText | _retrievalMaskSparse;

  int _retrievalFlags = 0;

  /// Hot-path cache set by [matchVector] when the condition is still a pure
  /// single-vector predicate. Cleared on any subsequent clause / OR.
  ({
    String field,
    VectorData vector,
    double weight,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  })? _cachedPureVectorMatch;

  /// Hot-path cache set by [matchText] when the condition is still a pure
  /// single-text predicate. Cleared on any subsequent clause / OR.
  ({
    String field,
    TextQuery query,
    TextMatchOperator operator,
    double weight,
    double? minScore,
  })? _cachedPureTextMatch;

  /// Hot-path cache set by [matchSparse] when the condition is still a pure
  /// single-sparse predicate. Cleared on any subsequent clause / OR.
  ({
    String field,
    SparseVectorData query,
    double weight,
    double? minScore,
  })? _cachedPureSparseMatch;

  /// Whether this condition tree contains any vector search predicates.
  @pragma('vm:prefer-inline')
  bool get hasVectorMatch => (_retrievalFlags & _retrievalMaskVector) != 0;

  /// Whether this condition tree contains any text retrieval predicates.
  @pragma('vm:prefer-inline')
  bool get hasTextMatch => (_retrievalFlags & _retrievalMaskText) != 0;

  /// Whether this condition tree contains any sparse retrieval predicates.
  @pragma('vm:prefer-inline')
  bool get hasSparseMatch => (_retrievalFlags & _retrievalMaskSparse) != 0;

  /// Whether this condition tree contains any hybrid retrieval predicate.
  @pragma('vm:prefer-inline')
  bool get hasRetrievalMatch => _retrievalFlags != 0;

  /// Create a new query condition builder
  QueryCondition();

  /// Creates a QueryCondition from a map representation.
  factory QueryCondition.fromMap(Map<String, dynamic> map) {
    final qc = QueryCondition();
    qc._retrievalFlags = _detectRetrievalFlags(map);
    qc._root = ConditionNode(type: NodeType.and);
    qc._root!.children.add(_nodeFromMap(map));
    qc._current = qc._root;
    return qc;
  }

  void _ensureTreeInitialized() {
    if (_root != null) return;
    _root = ConditionNode(type: NodeType.and);
    _current = ConditionNode(type: NodeType.and);
    _root!.children.add(_current!);
    if (_fastSingleEqField != null) {
      final condition = _buildCondition(
          _fastSingleEqField!, _singleOp ?? '=', _fastSingleEqVal);
      final leafNode = ConditionNode(type: NodeType.leaf, condition: condition);
      _current!.children.add(leafNode);
      _fastSingleEqField = null;
      _fastSingleEqVal = null;
      _singleOp = null;
    }
  }

  static ConditionNode _nodeFromMap(Map<String, dynamic> map) {
    if (map.containsKey('AND')) {
      final node = ConditionNode(type: NodeType.and);
      final conditions = map['AND'] as List;
      for (final condition in conditions) {
        node.children.add(_nodeFromMap(condition as Map<String, dynamic>));
      }
      return node;
    } else if (map.containsKey('OR')) {
      final node = ConditionNode(type: NodeType.or);
      final conditions = map['OR'] as List;
      for (final condition in conditions) {
        node.children.add(_nodeFromMap(condition as Map<String, dynamic>));
      }
      return node;
    } else {
      // It's a leaf node (a simple condition)
      return ConditionNode(type: NodeType.leaf, condition: map);
    }
  }

  static int _detectRetrievalFlags(Map<dynamic, dynamic> map) {
    int flags = 0;
    for (final entry in map.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key == 'AND' || key == 'OR') {
        if (value is List) {
          for (final item in value) {
            if (item is Map) {
              flags |= _detectRetrievalFlags(item);
              if (flags == _retrievalMaskAll) return flags;
            }
          }
        }
      } else if (value is Map) {
        if (value.containsKey(r'$vector')) flags |= _retrievalMaskVector;
        if (value.containsKey(r'$text')) flags |= _retrievalMaskText;
        if (value.containsKey(r'$sparse')) flags |= _retrievalMaskSparse;
        if (flags == _retrievalMaskAll) return flags;
      }
    }
    return flags;
  }

  /// Expose the root for external evaluators
  ConditionNode get rootNode {
    _ensureTreeInitialized();
    return _root!;
  }

  /// Check if a single record matches this query condition
  bool matches(Map<String, dynamic> record) {
    if (isEmpty) return true;
    final matcher = ConditionRecordMatcher.prepare(this, {}, '');
    return matcher.matches(record);
  }

  /// Create a copy of a query condition
  QueryCondition clone() {
    final copy = QueryCondition();
    copy._conditionCount = _conditionCount;
    copy._fastSingleEqField = _fastSingleEqField;
    copy._fastSingleEqVal = _fastSingleEqVal;
    copy._singleOp = _singleOp;
    copy._isNormalized = _isNormalized;
    copy._retrievalFlags = _retrievalFlags;
    copy._pendingOrConnector = _pendingOrConnector;

    if (_root != null) {
      copy._root = _root!.clone();
      if (_current == _root) {
        copy._current = copy._root;
      } else {
        copy._current =
            _findCorrespondingNode(copy._root!, _root!, _current!) ??
                copy._root;
      }
    }

    // Copy sorting and pagination parameters
    copy._orderBy = _orderBy != null ? List.from(_orderBy!) : null;
    copy._limit = _limit;
    copy._offset = _offset;
    copy._cursor = _cursor;
    return copy;
  }

  /// Find the corresponding node in two trees
  ConditionNode? _findCorrespondingNode(
      ConditionNode newRoot, ConditionNode oldRoot, ConditionNode target) {
    if (oldRoot == target) {
      return newRoot;
    }

    for (int i = 0;
        i < oldRoot.children.length && i < newRoot.children.length;
        i++) {
      final result = _findCorrespondingNode(
          newRoot.children[i], oldRoot.children[i], target);
      if (result != null) {
        return result;
      }
    }

    return null;
  }

  /// Add a basic condition
  QueryCondition where(String field, dynamic operator, dynamic value) {
    final bool explicitOr = _pendingOrConnector;
    _pendingOrConnector = false;
    _conditionCount++;
    _invalidateSingleEqCache();
    final cleanField = field.contains('.') ? field.split('.').last : field;
    if (_conditionCount == 1 &&
        _root == null &&
        (operator == '=' || operator == '==')) {
      _fastSingleEqField = cleanField;
      _fastSingleEqVal = value;
      _singleOp = '=';
      _cachedSingleEq = (field: cleanField, value: value);
      _hasCalculatedSingleEq = true;
      return this;
    }
    _ensureTreeInitialized();
    final condition = _buildCondition(field, operator, value);

    // If the current node is an AND node, add a new leaf node as a child
    if (_current!.type == NodeType.and) {
      final leafNode = ConditionNode(type: NodeType.leaf, condition: condition);
      _current!.children.add(leafNode);
    }
    // If the current node is an OR node, special handling is needed to maintain correct grouping
    else if (_current!.type == NodeType.or) {
      // Skip map/tree retrieval scans when this builder has no retrieval flags.
      if (hasRetrievalMatch) {
        final bool incomingRetrieval = _mapContainsRetrieval(condition);
        final bool currentHasRetrieval = _nodeContainsRetrieval(_current!);
        // A structured predicate after a retrieval OR (without an explicit
        // .or()/.orWhere()) filters every arm: (vector OR text) AND field = v.
        // Likewise, a retrieval predicate after a structured-only OR without
        // .or() becomes (a OR b) AND retrieval.
        if (!explicitOr &&
            ((!incomingRetrieval && currentHasRetrieval) ||
                (incomingRetrieval && !currentHasRetrieval))) {
          _andBesideOr(_current!, condition);
          return this;
        }
        if (explicitOr || incomingRetrieval) {
          _current!.children.add(
            ConditionNode(type: NodeType.leaf, condition: condition),
          );
          return this;
        }
      }
      // Create a new AND node under the OR node
      final andNode = ConditionNode(type: NodeType.and);

      // If the last child node of the OR node is a leaf node, it can be merged with the new condition into an AND node
      if (_current!.children.isNotEmpty &&
          _current!.children.last.type == NodeType.leaf) {
        // Remove the last leaf node
        final lastLeaf = _current!.children.removeLast();

        // Add the leaf node to the new AND node
        andNode.children.add(lastLeaf);

        // Add the new condition as a leaf node
        final leafNode =
            ConditionNode(type: NodeType.leaf, condition: condition);
        andNode.children.add(leafNode);

        // Add the AND node to the OR node
        _current!.children.add(andNode);

        // Update the current node to the AND node, so that subsequent conditions can be added to this AND group correctly
        _current = andNode;
      } else {
        // If the last child node is not a leaf node or has no children, add a new leaf node directly
        final leafNode =
            ConditionNode(type: NodeType.leaf, condition: condition);
        _current!.children.add(leafNode);
      }
    }
    // If the current node is a leaf node, create a new AND node as a parent
    else if (_current!.type == NodeType.leaf) {
      // Find the parent node of the leaf node
      final parent = _findParent(_root!, _current!);

      if (parent != null) {
        // Create a new AND node
        final andNode = ConditionNode(type: NodeType.and);

        // Replace the current leaf node with the AND node
        final index = parent.children.indexOf(_current!);
        parent.children[index] = andNode;

        // Add
        final newLeaf =
            ConditionNode(type: NodeType.leaf, condition: condition);
        andNode.children.add(newLeaf);

        // Update the current node to the AND node
        _current = andNode;
      }
    }

    return this;
  }

  /// AND [condition] with the whole [orNode], not with its last arm.
  void _andBesideOr(ConditionNode orNode, Map<String, dynamic> condition) {
    final leaf = ConditionNode(type: NodeType.leaf, condition: condition);
    final parent = _findParent(_root!, orNode);
    if (parent != null && parent.type == NodeType.and) {
      parent.children.add(leaf);
      _current = parent;
      return;
    }
    final andNode = ConditionNode(type: NodeType.and);
    andNode.children.add(orNode);
    andNode.children.add(leaf);
    if (parent == null || orNode == _root) {
      _root = andNode;
      _current = andNode;
      return;
    }
    final index = parent.children.indexOf(orNode);
    if (index >= 0) {
      parent.children[index] = andNode;
    } else {
      parent.children.add(andNode);
    }
    _current = andNode;
  }

  static bool _mapContainsRetrieval(Map<String, dynamic> condition) {
    for (final value in condition.values) {
      if (value is Map &&
          (value.containsKey(r'$vector') ||
              value.containsKey(r'$text') ||
              value.containsKey(r'$sparse'))) {
        return true;
      }
    }
    return false;
  }

  static bool _nodeContainsRetrieval(ConditionNode node) {
    if (node.type == NodeType.leaf) {
      return _mapContainsRetrieval(node.condition);
    }
    for (final child in node.children) {
      if (_nodeContainsRetrieval(child)) return true;
    }
    return false;
  }

  /// Find the parent node of a node
  ConditionNode? _findParent(ConditionNode root, ConditionNode target) {
    for (var child in root.children) {
      if (child == target) {
        return root;
      }

      final parent = _findParent(child, target);
      if (parent != null) {
        return parent;
      }
    }

    return null;
  }

  /// Start an OR condition
  QueryCondition or() {
    _ensureTreeInitialized();
    _pendingOrConnector = true;
    // If the current node is already an OR node, keep using that node
    if (_current!.type == NodeType.or) {
      return this;
    }

    // If the current node is an AND node with retrieval + structured siblings,
    // pair only the immediately preceding child into an OR group so earlier
    // AND siblings (e.g. retrieval in `matchSparse().whereBetween().orWhere()`,
    // or global filter in `whereEqual().matchVector().orWhere()`) stay in AND.
    if (_current!.type == NodeType.and &&
        hasRetrievalMatch &&
        _current!.children.length >= 2) {
      final last = _current!.children.last;
      if (last.type == NodeType.or) {
        _current = last;
        return this;
      }
      _current!.children.removeLast();
      final orNode = ConditionNode(type: NodeType.or);
      orNode.children.add(last);
      _current!.children.add(orNode);
      _current = orNode;
      return this;
    }

    if (_current!.type == NodeType.and &&
        _current!.children.length == 1 &&
        _current!.children.first.type == NodeType.or) {
      _current = _current!.children.first;
      return this;
    }

    // If the current node is a leaf node
    if (_current!.type == NodeType.leaf) {
      // Find the parent node of the current node
      final parent = _findParent(_root!, _current!);

      if (parent != null) {
        // If the parent node is an AND node, we need to create a new OR node
        if (parent.type == NodeType.and) {
          // Create a new OR node
          final orNode = ConditionNode(type: NodeType.or);

          // Remove the current leaf node from the parent node
          final index = parent.children.indexOf(_current!);
          if (index >= 0) {
            parent.children.removeAt(index);

            // Add the leaf node as a child of the OR node
            orNode.children.add(_current!);

            // Add the OR node to the parent AND node
            parent.children.add(orNode);

            // Update the current node to the OR node
            _current = orNode;
          }
        }
        // If the parent node is an OR node, we don't need to create a new OR node
        else if (parent.type == NodeType.or) {
          // Update the current node to the parent OR node
          _current = parent;
        }
      }
    }
    // If the current node is an AND node
    else if (_current!.type == NodeType.and) {
      // Find the parent node of the current AND node
      final parent = _findParent(_root!, _current!);

      if (parent != null) {
        // If the parent node is an AND node
        if (parent.type == NodeType.and) {
          // Create a new OR node
          final orNode = ConditionNode(type: NodeType.or);

          // Remove the current AND node from the parent node
          final index = parent.children.indexOf(_current!);
          if (index >= 0) {
            parent.children.removeAt(index);

            // Add the current AND node as a child of the OR node
            orNode.children.add(_current!);

            // Add the OR node to the parent AND node
            parent.children.add(orNode);

            // Update the current node to the OR node
            _current = orNode;
          }
        }
        // If the parent node is an OR node
        else if (parent.type == NodeType.or) {
          // Update the current node to the parent OR node
          _current = parent;
        }
      }
      // If there is no parent node (the current node is the root node)
      else if (_current == _root) {
        // Create a new OR node
        final orNode = ConditionNode(type: NodeType.or);

        // Move all child nodes to the OR node
        orNode.children.addAll(_current!.children);
        _current!.children.clear();

        // Add the OR node to the root node
        _root!.children.add(orNode);

        // Update the current node to the OR node
        _current = orNode;
      }
    }

    return this;
  }

  /// Add another condition as an AND condition
  QueryCondition condition(QueryCondition other) {
    if (other.isEmpty) return this;
    final bool explicitOr = _pendingOrConnector;
    _pendingOrConnector = false;
    _conditionCount++;
    _invalidateSingleEqCache();
    _retrievalFlags |= other._retrievalFlags;
    _ensureTreeInitialized();
    other._ensureTreeInitialized();

    // Clone the condition tree of other
    final otherRoot = other._root!.clone();

    // If the current condition is empty, use the condition tree of other
    if (isEmpty) {
      _root!.children.clear();
      for (var child in otherRoot.children) {
        _root!.children.add(child);
      }
      _current = _root;
      return this;
    }

    // If the current node is an OR node, special handling is needed
    if (_current!.type == NodeType.or) {
      if (!explicitOr &&
          hasRetrievalMatch &&
          !other.hasRetrievalMatch &&
          _nodeContainsRetrieval(_current!)) {
        final parent = _findParent(_root!, _current!);
        final wrapped = (otherRoot.children.length == 1 &&
                otherRoot.children[0].type == NodeType.and)
            ? otherRoot.children[0]
            : otherRoot;
        if (parent != null && parent.type == NodeType.and) {
          parent.children.add(wrapped);
          _current = parent;
        } else {
          final andNode = ConditionNode(type: NodeType.and);
          andNode.children.add(_current!);
          andNode.children.add(wrapped);
          if (parent == null || _current == _root) {
            _root = andNode;
          } else {
            final index = parent.children.indexOf(_current!);
            if (index >= 0) {
              parent.children[index] = andNode;
            } else {
              parent.children.add(andNode);
            }
          }
          _current = andNode;
        }
        return this;
      }

      // Create a new AND node
      final andNode = ConditionNode(type: NodeType.and);

      // Add the conditions of other to the AND node
      if (otherRoot.children.length == 1 &&
          otherRoot.children[0].type == NodeType.and) {
        // If other is a single AND node, use its children directly
        andNode.children.addAll(otherRoot.children[0].children);
      } else {
        // Otherwise, add the entire other as a child
        andNode.children.add(otherRoot);
      }

      // Add the AND node to the OR node, not directly to otherRoot
      _current!.children.add(andNode);

      // Update the current node to the new AND node, so that subsequent conditions will be added to this AND group
      _current = andNode;

      return this;
    }

    // If the current node is a leaf node, create a new AND node
    if (_current!.type == NodeType.leaf) {
      final andNode = ConditionNode(type: NodeType.and);

      // Find the parent node of the current node
      final parent = _findParent(_root!, _current!);

      if (parent != null) {
        // Replace the current node with the AND node in the parent node
        final index = parent.children.indexOf(_current!);
        parent.children[index] = andNode;

        // Add the current node as a child of the AND node
        andNode.children.add(_current!);

        // Update the current node to the AND node
        _current = andNode;
      }
    }

    // Now the current node should be an AND node

    // Add the conditions of other as a whole as a child node
    // This ensures that the entire condition structure of other is treated as a single "bracket"
    if (otherRoot.children.length == 1 &&
        otherRoot.children[0].type == NodeType.and) {
      // If other is a single AND node, its children can be added directly to avoid unnecessary nesting
      for (var child in otherRoot.children[0].children) {
        _current!.children.add(child);
      }
    } else {
      // Otherwise, add the entire other as a child
      _current!.children.add(otherRoot);
    }

    return this;
  }

  /// Add another condition as an OR condition
  QueryCondition orCondition(QueryCondition other) {
    if (other.isEmpty) return this;
    _retrievalFlags |= other._retrievalFlags;
    _ensureTreeInitialized();
    other._ensureTreeInitialized();

    // First call or() to ensure that the current node uses OR connection
    or();

    // If the current node is an OR node
    if (_current!.type == NodeType.or) {
      // Directly access the root node structure of other
      final otherRoot = other._root!;

      // If other is a simple condition (the root node has only one child)
      if (otherRoot.children.length == 1) {
        // Use clone to create a copy of the child nodes to prevent modifying the original conditions
        _current!.children.add(otherRoot.children[0].clone());
      } else {
        // For complex conditions, the entire structure needs to be cloned
        _current!.children.add(otherRoot.clone());
      }
    } else {
      final orNode = ConditionNode(type: NodeType.or);

      // Add the current node as a child of the OR node
      orNode.children.add(_current!);

      // Add the cloned root node of other as a child of the OR node
      orNode.children.add(other._root!.clone());

      // Replace the root node
      _root!.children.clear();
      _root!.children.add(orNode);

      // Update the current node to the OR node
      _current = orNode;
    }

    _pendingOrConnector = false;
    _conditionCount++;
    _invalidateSingleEqCache();
    return this;
  }

  Map<String, dynamic>? _cachedBuiltMap;

  /// Build the query condition
  Map<String, dynamic> build() {
    if (_cachedBuiltMap != null) return _cachedBuiltMap!;
    if (_conditionCount == 1 && _fastSingleEqField != null && _root == null) {
      return _cachedBuiltMap = _buildCondition(
          _fastSingleEqField!, _singleOp ?? '=', _fastSingleEqVal);
    }
    if (_root == null) return _cachedBuiltMap = const <String, dynamic>{};
    // Optimize the condition tree, merge unnecessary nested nodes
    _optimizeTree(_root!);

    // Build the final condition structure
    return _cachedBuiltMap = _nodeToCondition(_root!);
  }

  /// Optimize the condition tree
  void _optimizeTree(ConditionNode node) {
    // First recursively optimize all child nodes
    for (int i = 0; i < node.children.length; i++) {
      _optimizeTree(node.children[i]);
    }

    // Remove empty AND/OR nodes
    node.children.removeWhere((child) =>
        (child.type == NodeType.and || child.type == NodeType.or) &&
        child.children.isEmpty);

    // Merge same type parent and child nodes
    // For example, if an AND node has only one AND child node, the child's children can be moved directly to the parent node
    if (node.children.length == 1 &&
        node.children[0].type == node.type &&
        node.type != NodeType.leaf) {
      final child = node.children[0];
      node.children.clear();
      node.children.addAll(child.children);
    }
  }

  /// Convert the node to a condition structure
  Map<String, dynamic> _nodeToCondition(ConditionNode node) {
    // Handle leaf nodes
    if (node.type == NodeType.leaf) {
      return node.condition;
    }

    // If the node has no children, return an empty object
    if (node.children.isEmpty) {
      return {};
    }

    // If there is only one child node, return the condition of that child node
    if (node.children.length == 1) {
      return _nodeToCondition(node.children[0]);
    }

    // Handle AND/OR nodes
    final List<Map<String, dynamic>> childConditions = [];
    for (var child in node.children) {
      childConditions.add(_nodeToCondition(child));
    }

    // Create a condition structure based on the node type
    if (node.type == NodeType.and) {
      return {'AND': childConditions};
    } else if (node.type == NodeType.or) {
      return {'OR': childConditions};
    }

    // Default case (should not reach here)
    return {};
  }

  /// Build basic conditions
  Map<String, dynamic> _buildCondition(String field, dynamic operator,
      [dynamic value]) {
    if (operator == null) {
      return {field: null};
    }

    if (value == null) {
      if (operator == 'IS' || operator == 'IS NOT') {
        return {
          field: {operator: null}
        };
      }
      return {field: operator};
    }

    final operatorStr = operator.toString().toUpperCase();
    switch (operatorStr) {
      case '=':
        return {
          field: {'=': value}
        }; // always use Map format
      case '>':
      case '<':
      case '>=':
      case '<=':
      case '!=':
      case 'LIKE':
      case 'NOT LIKE':
      case 'IN':
      case 'NOT IN':
        return {
          field: {operatorStr: value}
        };
      case 'BETWEEN':
        return {
          field: {
            'BETWEEN': {'start': value[0], 'end': value[1]}
          }
        };
      case r'$VECTOR':
      case r'$vector':
        return {
          field: {r'$vector': value}
        };
      case r'$TEXT':
      case r'$text':
        return {
          field: {r'$text': value}
        };
      case r'$SPARSE':
      case r'$sparse':
        return {
          field: {r'$sparse': value}
        };
    }
    return {
      field: {operatorStr: value}
    };
  }

  /// Check if the condition is empty
  bool get isEmpty {
    if (_conditionCount == 0 && _root == null) return true;
    if (_root == null) return _conditionCount == 0;
    return !_hasMeaningfulPredicate(_root!);
  }

  /// Determine if the condition tree contains any effective predicate
  /// (leaf node with non-empty condition).
  bool _hasMeaningfulPredicate(ConditionNode node) {
    // A leaf node is meaningful only when it carries a condition
    if (node.type == NodeType.leaf) {
      return node.condition.isNotEmpty;
    }
    // For AND/OR nodes, check children recursively
    for (final child in node.children) {
      if (_hasMeaningfulPredicate(child)) {
        return true;
      }
    }
    return false;
  }

  /// orWhere condition - add OR logic
  QueryCondition orWhere(String field, String operator, dynamic value) {
    return or().where(field, operator, value);
  }

  /// whereIn condition
  QueryCondition whereIn(String field, List values) {
    return where(field, 'IN', values);
  }

  /// whereNotIn condition
  QueryCondition whereNotIn(String field, List values) {
    return where(field, 'NOT IN', values);
  }

  /// whereBetween condition
  QueryCondition whereBetween(String field, dynamic start, dynamic end) {
    return where(field, 'BETWEEN', [start, end]);
  }

  /// whereNull condition
  QueryCondition whereNull(String field) {
    return where(field, 'IS', null);
  }

  /// whereNotNull condition
  QueryCondition whereNotNull(String field) {
    return where(field, 'IS NOT', null);
  }

  /// whereLike condition
  QueryCondition whereLike(String field, String pattern) {
    return where(field, 'LIKE', pattern);
  }

  /// whereNotLike condition
  QueryCondition whereNotLike(String field, String pattern) {
    return where(field, 'NOT LIKE', pattern);
  }

  /// Set the condition to be any of the specified values
  QueryCondition whereContainsAny(String field, List values) {
    if (values.isEmpty) return this;

    // Create a nested OR condition, where any value matches
    final condition = QueryCondition();

    for (var i = 0; i < values.length; i++) {
      if (i > 0) condition.or();
      condition.where(field, 'LIKE', '%${values[i]}%');
    }

    return orCondition(condition);
  }

  /// Equal value condition
  QueryCondition whereEqual(String field, dynamic value) {
    return where(field, '=', value);
  }

  /// Not equal value condition
  QueryCondition whereNotEqual(String field, dynamic value) {
    return where(field, '!=', value);
  }

  /// Greater than condition
  QueryCondition whereGreaterThan(String field, dynamic value) {
    return where(field, '>', value);
  }

  /// Greater than or equal condition
  QueryCondition whereGreaterThanOrEqualTo(String field, dynamic value) {
    return where(field, '>=', value);
  }

  /// Less than condition
  QueryCondition whereLessThan(String field, dynamic value) {
    return where(field, '<', value);
  }

  /// Less than or equal condition
  QueryCondition whereLessThanOrEqualTo(String field, dynamic value) {
    return where(field, '<=', value);
  }

  /// Contains condition
  ///
  /// **PERFORMANCE WARNING:** Full substring matching ('%value%') will ALWAYS trigger a
  /// full table scan even if an index is present. For large-scale data, consider using
  QueryCondition whereContains(String field, String value) {
    return where(field, 'LIKE', '%$value%');
  }

  /// Not contains condition
  ///
  /// **PERFORMANCE WARNING:** Full substring matching ('%value%') will ALWAYS trigger a
  /// full table scan.
  QueryCondition whereNotContains(String field, String value) {
    return where(field, 'NOT LIKE', '%$value%');
  }

  /// Starts with condition (literal prefix; `%` / `_` in [prefix] are escaped).
  ///
  /// Still emitted as a `LIKE` predicate so query plans/results stay consistent.
  /// Engine path can push a simple escaped prefix LIKE down to a PK/index range.
  QueryCondition whereStartsWith(String field, String prefix) {
    if (prefix.isEmpty) {
      return where(field, 'LIKE', '%');
    }
    return where(field, 'LIKE', '${ValueMatcher.escapeLikeLiteral(prefix)}%');
  }

  /// Ends with condition
  ///
  /// **PERFORMANCE WARNING:** Suffix matching ('%suffix') will ALWAYS trigger a
  /// full table scan even if an index is present.
  QueryCondition whereEndsWith(String field, String suffix) {
    return where(field, 'LIKE', '%$suffix');
  }

  /// whereEmpty condition - matches null or empty string
  QueryCondition whereEmpty(String field) {
    final sub = QueryCondition();
    sub.whereNull(field).or().where(field, '=', '');
    return condition(sub);
  }

  /// whereNotEmpty condition - matches non-null and non-empty string
  QueryCondition whereNotEmpty(String field) {
    return whereNotNull(field).where(field, '!=', '');
  }

  /// whereTrue condition - matches true
  QueryCondition whereTrue(String field) {
    return where(field, '=', true);
  }

  /// whereFalse condition - matches false
  QueryCondition whereFalse(String field) {
    return where(field, '=', false);
  }

  /// set order by (asc)
  QueryCondition orderByAsc(String field) {
    _orderBy = _orderBy ?? [];
    _orderBy!.add(field);
    return this;
  }

  /// set order by (desc)
  QueryCondition orderByDesc(String field) {
    _orderBy = _orderBy ?? [];
    _orderBy!.add('-$field');
    return this;
  }

  /// set limit
  QueryCondition limit(int value) {
    _limit = value;
    return this;
  }

  /// set offset
  QueryCondition offset(int value) {
    _offset = value;
    _cursor = null;
    return this;
  }

  /// set cursor
  QueryCondition cursor(String? value) {
    _cursor = value;
    if (value != null && value.isNotEmpty) {
      _offset = null;
    }
    return this;
  }

  /// Internal method: apply order by, limit, offset settings to ChainBuilder
  void $internalApplySettings(
      List<String>? Function() getOrderBy,
      void Function(List<String>) setOrderBy,
      void Function(int) setLimit,
      void Function(int) setOffset,
      void Function(String?) setCursor) {
    if (_orderBy != null && _orderBy!.isNotEmpty) {
      final existingOrderBy = getOrderBy() ?? [];
      existingOrderBy.addAll(_orderBy!);
      setOrderBy(existingOrderBy);
    }

    if (_limit != null) {
      setLimit(_limit!);
    }

    if (_offset != null) {
      setOffset(_offset!);
    }

    if (_cursor != null) {
      setCursor(_cursor);
    }
  }

  /// Normalizes all values in the condition tree according to the table schemas.
  void normalize(Map<String, TableSchema> schemas, String mainTableName) {
    if (isEmpty || _isNormalized) return;
    _isNormalized = true;
    _cachedBuiltMap = null;
    if (_conditionCount == 1 && _fastSingleEqField != null && _root == null) {
      final fieldSchema =
          _getFieldSchema(_fastSingleEqField!, schemas, mainTableName);
      if (fieldSchema != null) {
        _fastSingleEqVal = fieldSchema.convertValue(_fastSingleEqVal);
      }
      return;
    }
    if (_root != null) {
      _normalizeNode(_root!, schemas, mainTableName);
    }
  }

  void _normalizeNode(ConditionNode node, Map<String, TableSchema> schemas,
      String mainTableName) {
    if (node.type == NodeType.leaf && node.condition.isNotEmpty) {
      node.condition =
          _normalizeConditionMap(node.condition, schemas, mainTableName);
    } else {
      for (final child in node.children) {
        _normalizeNode(child, schemas, mainTableName);
      }
    }
  }

  Map<String, dynamic> _normalizeConditionMap(Map<String, dynamic> conditionMap,
      Map<String, TableSchema> schemas, String mainTableName) {
    final newMap = <String, dynamic>{};
    conditionMap.forEach((key, value) {
      if (key == 'AND' || key == 'OR') {
        if (value is List) {
          newMap[key] = value
              .map((e) => _normalizeConditionMap(
                  e as Map<String, dynamic>, schemas, mainTableName))
              .toList();
        } else {
          newMap[key] = value;
        }
      } else {
        // This is a field condition
        final fieldSchema = _getFieldSchema(key, schemas, mainTableName);
        if (fieldSchema != null) {
          newMap[key] = _convertConditionValue(value, fieldSchema);
        } else {
          newMap[key] = value; // Keep original if no schema found
        }
      }
    });
    return newMap;
  }

  dynamic _convertConditionValue(dynamic value, FieldSchema fieldSchema) {
    if (value is Map) {
      // It's an operator map like {'>': 10} or {'BETWEEN': {'start': 1, 'end': 5}}
      final newMap = <String, dynamic>{};
      value.forEach((op, opValue) {
        if (op == r'$vector' || op == r'$text' || op == r'$sparse') {
          newMap[op] = opValue;
        } else if (op.toUpperCase() == 'BETWEEN' && opValue is Map) {
          newMap[op] = {
            'start': fieldSchema.convertValue(opValue['start']),
            'end': fieldSchema.convertValue(opValue['end']),
          };
        } else if (op.toUpperCase() == 'IN' || op.toUpperCase() == 'NOT IN') {
          if (opValue is List) {
            newMap[op] =
                opValue.map((v) => fieldSchema.convertValue(v)).toList();
          } else {
            newMap[op] = opValue;
          }
        } else {
          newMap[op] = fieldSchema.convertValue(opValue);
        }
      });
      return newMap;
    } else {
      // It's a direct equality value, e.g., where('name', 'John')
      return fieldSchema.convertValue(value);
    }
  }

  FieldSchema? _getFieldSchema(
      String field, Map<String, TableSchema> schemas, String mainTableName) {
    final tableName =
        field.contains('.') ? field.split('.').first : mainTableName;
    final schema = schemas[tableName];
    if (schema == null) return null;

    final fieldName = field.contains('.') ? field.split('.').last : field;

    if (fieldName == schema.primaryKey) {
      return FieldSchema(
          name: schema.primaryKey,
          type: schema.primaryKeyConfig.getDefaultDataType());
    }

    try {
      return schema.fields.firstWhere((f) => f.name == fieldName);
    } catch (_) {
      return null;
    }
  }

  /// Fast check if this query condition is a single equality condition:
  /// `where field = value` or `where field == value` (with no other conditions, no OR).
  ///
  /// Returns a record `(field: String, value: dynamic)?` if it matches, or null otherwise.
  /// Results are memoized in O(1) time after the first calculation.
  ({String field, dynamic value})? extractSingleEquality() {
    if (_hasCalculatedSingleEq) return _cachedSingleEq;
    _hasCalculatedSingleEq = true;

    if (_conditionCount == 1 &&
        _fastSingleEqField != null &&
        (_singleOp == null || _singleOp == '=' || _singleOp == '==')) {
      return _cachedSingleEq =
          (field: _fastSingleEqField!, value: _fastSingleEqVal);
    }
    if (_root == null) return _cachedSingleEq = null;
    ConditionNode? leaf;
    if (_root!.type == NodeType.leaf) {
      leaf = _root;
    } else if (_root!.type == NodeType.and) {
      if (_root!.children.length == 1) {
        final c1 = _root!.children.first;
        if (c1.type == NodeType.leaf) {
          leaf = c1;
        } else if (c1.type == NodeType.and &&
            c1.children.length == 1 &&
            c1.children.first.type == NodeType.leaf) {
          leaf = c1.children.first;
        }
      }
    }

    if (leaf == null || leaf.condition.isEmpty) return _cachedSingleEq = null;
    final cond = leaf.condition;
    if (cond.length != 1) return _cachedSingleEq = null;

    final entry = cond.entries.first;
    final field = entry.key;
    if (field == 'AND' || field == 'OR') return _cachedSingleEq = null;

    final rawVal = entry.value;
    if (rawVal is Map) {
      if (rawVal.length == 1 && rawVal.containsKey('=')) {
        return _cachedSingleEq = (field: field, value: rawVal['=']);
      }
      return _cachedSingleEq = null;
    } else {
      return _cachedSingleEq = (field: field, value: rawVal);
    }
  }

  /// Extract a pure single-vector predicate (no AND filters / OR branches).
  ///
  /// Prefer the O(1) cache written by [matchVector]; falls back to a shallow
  /// tree walk for [QueryCondition.fromMap] / rebuilt conditions.
  ({
    String field,
    VectorData vector,
    double weight,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  })? tryExtractPureVectorMatch() {
    if ((_retrievalFlags & _retrievalMaskVector) == 0) return null;
    final cached = _cachedPureVectorMatch;
    if (cached != null && _conditionCount == 1) return cached;

    if (_root == null) return null;

    ConditionNode? leaf;
    if (_root!.type == NodeType.leaf) {
      leaf = _root;
    } else if (_root!.type == NodeType.and) {
      if (_root!.children.length == 1) {
        final c1 = _root!.children.first;
        if (c1.type == NodeType.leaf) {
          leaf = c1;
        } else if (c1.type == NodeType.and &&
            c1.children.length == 1 &&
            c1.children.first.type == NodeType.leaf) {
          leaf = c1.children.first;
        }
      }
    }

    if (leaf == null || leaf.condition.isEmpty || leaf.condition.length != 1) {
      return null;
    }

    final entry = leaf.condition.entries.first;
    final field = entry.key;
    if (field == 'AND' || field == 'OR') return null;

    final rawVal = entry.value;
    if (rawVal is! Map ||
        rawVal.length != 1 ||
        !rawVal.containsKey(r'$vector')) {
      return null;
    }
    final payload = rawVal[r'$vector'];
    if (payload is! Map) return null;
    final vec = payload['vector'];
    if (vec is! VectorData) return null;

    return _cachedPureVectorMatch = (
      field: field,
      vector: vec,
      weight: (payload['weight'] as num?)?.toDouble() ?? 1.0,
      searchDepth: payload['searchDepth'] as int?,
      distanceThreshold: (payload['distanceThreshold'] as num?)?.toDouble(),
      minScore: (payload['minScore'] as num?)?.toDouble(),
      consistency: _parseReadConsistency(payload['consistency']),
    );
  }

  /// Extracts pure single-text query parameters in O(1) if available, or falls back to
  /// tree walk for [QueryCondition.fromMap] / rebuilt conditions.
  ({
    String field,
    TextQuery query,
    TextMatchOperator operator,
    double weight,
    double? minScore,
  })? tryExtractPureTextMatch() {
    if ((_retrievalFlags & _retrievalMaskText) == 0) return null;
    final cached = _cachedPureTextMatch;
    if (cached != null && _conditionCount == 1) return cached;

    if (_root == null) return null;

    ConditionNode? leaf;
    if (_root!.type == NodeType.leaf) {
      leaf = _root;
    } else if (_root!.type == NodeType.and) {
      if (_root!.children.length == 1) {
        final c1 = _root!.children.first;
        if (c1.type == NodeType.leaf) {
          leaf = c1;
        } else if (c1.type == NodeType.and &&
            c1.children.length == 1 &&
            c1.children.first.type == NodeType.leaf) {
          leaf = c1.children.first;
        }
      }
    }

    if (leaf == null || leaf.condition.isEmpty || leaf.condition.length != 1) {
      return null;
    }

    final entry = leaf.condition.entries.first;
    final field = entry.key;
    if (field == 'AND' || field == 'OR') return null;

    final rawVal = entry.value;
    if (rawVal is! Map || rawVal.length != 1 || !rawVal.containsKey(r'$text')) {
      return null;
    }
    final payload = rawVal[r'$text'];
    if (payload is! Map) return null;
    final q = payload['query'];
    if (q is! TextQuery) return null;
    final opName = payload['operator'] as String? ?? 'or';
    final op = opName == 'and' ? TextMatchOperator.and : TextMatchOperator.or;

    return _cachedPureTextMatch = (
      field: field,
      query: q,
      operator: op,
      weight: (payload['weight'] as num?)?.toDouble() ?? 1.0,
      minScore: (payload['minScore'] as num?)?.toDouble(),
    );
  }

  /// Extract a pure single-sparse predicate (no AND filters / OR branches).
  ///
  /// Prefer the O(1) cache written by [matchSparse]; falls back to a shallow
  /// tree walk for [QueryCondition.fromMap] / rebuilt conditions.
  ({
    String field,
    SparseVectorData query,
    double weight,
    double? minScore,
  })? tryExtractPureSparseMatch() {
    if ((_retrievalFlags & _retrievalMaskSparse) == 0) return null;
    final cached = _cachedPureSparseMatch;
    if (cached != null && _conditionCount == 1) return cached;

    if (_root == null) return null;

    ConditionNode? leaf;
    if (_root!.type == NodeType.leaf) {
      leaf = _root;
    } else if (_root!.type == NodeType.and) {
      if (_root!.children.length == 1) {
        final c1 = _root!.children.first;
        if (c1.type == NodeType.leaf) {
          leaf = c1;
        } else if (c1.type == NodeType.and &&
            c1.children.length == 1 &&
            c1.children.first.type == NodeType.leaf) {
          leaf = c1.children.first;
        }
      }
    }

    if (leaf == null || leaf.condition.isEmpty || leaf.condition.length != 1) {
      return null;
    }

    final entry = leaf.condition.entries.first;
    final field = entry.key;
    if (field == 'AND' || field == 'OR') return null;

    final rawVal = entry.value;
    if (rawVal is! Map ||
        rawVal.length != 1 ||
        !rawVal.containsKey(r'$sparse')) {
      return null;
    }
    final payload = rawVal[r'$sparse'];
    if (payload is! Map) return null;
    final q = payload['query'];
    if (q is! SparseVectorData) return null;

    return _cachedPureSparseMatch = (
      field: field,
      query: q,
      weight: (payload['weight'] as num?)?.toDouble() ?? 1.0,
      minScore: (payload['minScore'] as num?)?.toDouble(),
    );
  }

  /// Single retrieval channel AND non-empty structured filters (no multi-way
  /// recall OR). Used by the executor to skip build/analyze/fromMap on the
  /// common `matchX().whereEqual(...)` shape.
  ///
  /// Exactly one of [vector] / [text] / [sparse] is set. Returns null for pure
  /// retrieval (use [tryExtractPureVectorMatch] etc.) or hybrid multi-way trees.
  ({
    ({
      String field,
      VectorData vector,
      double weight,
      int? searchDepth,
      double? distanceThreshold,
      double? minScore,
      ReadConsistency? consistency,
    })? vector,
    ({
      String field,
      TextQuery query,
      TextMatchOperator operator,
      double weight,
      double? minScore,
    })? text,
    ({
      String field,
      SparseVectorData query,
      double weight,
      double? minScore,
    })? sparse,
    QueryCondition filter,
  })? tryExtractSingleRetrievalWithFilter() {
    if (_retrievalFlags == 0 || _root == null) return null;

    final retrievalLeaves = <Map<String, dynamic>>[];
    final filterNodes = <ConditionNode>[];
    if (!_collectSingleRetrievalAndFilters(
        _root!, retrievalLeaves, filterNodes)) {
      return null;
    }
    if (retrievalLeaves.length != 1 || filterNodes.isEmpty) return null;

    final leaf = retrievalLeaves.first;
    final vector = _parseVectorLeaf(leaf);
    final text = vector == null ? _parseTextLeaf(leaf) : null;
    final sparse =
        vector == null && text == null ? _parseSparseLeaf(leaf) : null;
    if (vector == null && text == null && sparse == null) return null;

    return (
      vector: vector,
      text: text,
      sparse: sparse,
      filter: _filterConditionFromNodes(filterNodes),
    );
  }

  /// Walk an AND-tree: collect at most one retrieval leaf and structured
  /// siblings. Returns false when a retrieval OR (multi-way recall) is found.
  static bool _collectSingleRetrievalAndFilters(
    ConditionNode node,
    List<Map<String, dynamic>> retrievalOut,
    List<ConditionNode> filterOut,
  ) {
    if (node.type == NodeType.leaf) {
      if (node.condition.isEmpty) return true;
      if (_mapContainsRetrieval(node.condition)) {
        retrievalOut.add(node.condition);
      } else {
        filterOut.add(node);
      }
      return true;
    }
    if (node.type == NodeType.or) {
      // Retrieval under OR ⇒ multi-way hybrid; structured-only OR is one filter.
      if (_nodeContainsRetrieval(node)) return false;
      filterOut.add(node);
      return true;
    }
    for (final child in node.children) {
      if (!_collectSingleRetrievalAndFilters(child, retrievalOut, filterOut)) {
        return false;
      }
    }
    return true;
  }

  static QueryCondition _filterConditionFromNodes(List<ConditionNode> nodes) {
    final qc = QueryCondition();
    qc._root = ConditionNode(type: NodeType.and);
    final and = ConditionNode(type: NodeType.and);
    qc._root!.children.add(and);
    for (final n in nodes) {
      and.children.add(n.clone());
    }
    qc._current = and;
    qc._conditionCount = nodes.length;
    return qc;
  }

  static ReadConsistency? _parseReadConsistency(dynamic raw) {
    if (raw is ReadConsistency) return raw;
    if (raw is String) {
      switch (raw.toLowerCase()) {
        case 'auto':
          return ReadConsistency.auto;
        case 'strong':
          return ReadConsistency.strong;
        case 'eventual':
          return ReadConsistency.eventual;
      }
    }
    return null;
  }

  static ({
    String field,
    VectorData vector,
    double weight,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  })? _parseVectorLeaf(Map<String, dynamic> condition) {
    if (condition.length != 1) return null;
    final entry = condition.entries.first;
    final field = entry.key;
    if (field == 'AND' || field == 'OR') return null;
    final rawVal = entry.value;
    if (rawVal is! Map ||
        rawVal.length != 1 ||
        !rawVal.containsKey(r'$vector')) {
      return null;
    }
    final payload = rawVal[r'$vector'];
    if (payload is! Map) return null;
    final vec = payload['vector'];
    if (vec is! VectorData) return null;
    return (
      field: field.contains('.') ? field.split('.').last : field,
      vector: vec,
      weight: (payload['weight'] as num?)?.toDouble() ?? 1.0,
      searchDepth: payload['searchDepth'] as int?,
      distanceThreshold: (payload['distanceThreshold'] as num?)?.toDouble(),
      minScore: (payload['minScore'] as num?)?.toDouble(),
      consistency: _parseReadConsistency(payload['consistency']),
    );
  }

  static ({
    String field,
    TextQuery query,
    TextMatchOperator operator,
    double weight,
    double? minScore,
  })? _parseTextLeaf(Map<String, dynamic> condition) {
    if (condition.length != 1) return null;
    final entry = condition.entries.first;
    final field = entry.key;
    if (field == 'AND' || field == 'OR') return null;
    final rawVal = entry.value;
    if (rawVal is! Map || rawVal.length != 1 || !rawVal.containsKey(r'$text')) {
      return null;
    }
    final payload = rawVal[r'$text'];
    if (payload is! Map) return null;
    final q = payload['query'];
    if (q is! TextQuery) return null;
    final opName = payload['operator'] as String? ?? 'or';
    final op = opName == 'and' ? TextMatchOperator.and : TextMatchOperator.or;
    return (
      field: field.contains('.') ? field.split('.').last : field,
      query: q,
      operator: op,
      weight: (payload['weight'] as num?)?.toDouble() ?? 1.0,
      minScore: (payload['minScore'] as num?)?.toDouble(),
    );
  }

  static ({
    String field,
    SparseVectorData query,
    double weight,
    double? minScore,
  })? _parseSparseLeaf(Map<String, dynamic> condition) {
    if (condition.length != 1) return null;
    final entry = condition.entries.first;
    final field = entry.key;
    if (field == 'AND' || field == 'OR') return null;
    final rawVal = entry.value;
    if (rawVal is! Map ||
        rawVal.length != 1 ||
        !rawVal.containsKey(r'$sparse')) {
      return null;
    }
    final payload = rawVal[r'$sparse'];
    if (payload is! Map) return null;
    final q = payload['query'];
    if (q is! SparseVectorData) return null;
    return (
      field: field.contains('.') ? field.split('.').last : field,
      query: q,
      weight: (payload['weight'] as num?)?.toDouble() ?? 1.0,
      minScore: (payload['minScore'] as num?)?.toDouble(),
    );
  }

  /// Match records using dense vector similarity search.
  QueryCondition matchVector(
    String field,
    VectorData queryVector, {
    double weight = 1.0,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  }) {
    final payload = <String, dynamic>{
      'vector': queryVector,
      'weight': weight,
      if (searchDepth != null) 'searchDepth': searchDepth,
      if (distanceThreshold != null) 'distanceThreshold': distanceThreshold,
      if (minScore != null) 'minScore': minScore,
      if (consistency != null) 'consistency': consistency,
    };

    final cleanField = field.contains('.') ? field.split('.').last : field;
    _retrievalFlags |= _retrievalMaskVector;
    where(cleanField, r'$vector', payload);
    // where() invalidates caches; re-stash while this remains a single predicate.
    if (_conditionCount == 1) {
      _cachedPureVectorMatch = (
        field: cleanField,
        vector: queryVector,
        weight: weight,
        searchDepth: searchDepth,
        distanceThreshold: distanceThreshold,
        minScore: minScore,
        consistency: consistency,
      );
    }
    return this;
  }

  /// Switch to OR for a retrieval channel (`orMatchVector`/`Text`/`Sparse`).
  ///
  /// When structured filters precede a retrieval predicate inside the same
  /// AND node (e.g. `whereEqual(...).matchVector(...).orMatchText(...)`), only
  /// the retrieval branch moves into the OR group; structured filters remain
  /// in the outer AND so they apply to every arm.
  QueryCondition _orForRetrieval() {
    _ensureTreeInitialized();
    _pendingOrConnector = true;
    if (_current!.type == NodeType.or) {
      return this;
    }
    if (_current!.type == NodeType.and && _current!.children.length >= 2) {
      final retrievalChildren = <ConditionNode>[];
      final structuredChildren = <ConditionNode>[];
      for (final child in _current!.children) {
        if (_nodeContainsRetrieval(child)) {
          retrievalChildren.add(child);
        } else {
          structuredChildren.add(child);
        }
      }
      if (retrievalChildren.isNotEmpty && structuredChildren.isNotEmpty) {
        _current!.children
          ..clear()
          ..addAll(structuredChildren);
        if (retrievalChildren.length == 1 &&
            retrievalChildren.first.type == NodeType.or) {
          final existingOr = retrievalChildren.first;
          _current!.children.add(existingOr);
          _current = existingOr;
          return this;
        }
        final orNode = ConditionNode(type: NodeType.or);
        orNode.children.addAll(retrievalChildren);
        _current!.children.add(orNode);
        _current = orNode;
        return this;
      }
    }
    return or();
  }

  /// OR branch with vector similarity search.
  QueryCondition orMatchVector(
    String field,
    VectorData queryVector, {
    double weight = 1.0,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  }) {
    final result = _orForRetrieval().matchVector(
      field,
      queryVector,
      weight: weight,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      minScore: minScore,
      consistency: consistency,
    );
    // OR branch is never a pure single-vector query.
    _cachedPureVectorMatch = null;
    return result;
  }

  /// Match records by text retrieval on an [IndexType.text] field.
  QueryCondition matchText(
    String field,
    TextQuery query, {
    TextMatchOperator operator = TextMatchOperator.or,
    double weight = 1.0,
    double? minScore,
  }) {
    if (operator != TextMatchOperator.or && operator != TextMatchOperator.and) {
      throw DbException([
        InvalidArgumentStatus(
          type: ResultType.devInvalidArgumentType,
          message:
              'Text match supports TextMatchOperator.or and TextMatchOperator.and',
          parameterName: 'operator',
          passedValue: operator.name,
        )
      ]);
    }
    final payload = <String, dynamic>{
      'query': query,
      'operator': operator.name,
      'weight': weight,
      if (minScore != null) 'minScore': minScore,
    };
    final cleanField = field.contains('.') ? field.split('.').last : field;
    _retrievalFlags |= _retrievalMaskText;
    where(cleanField, r'$text', payload);
    if (_conditionCount == 1) {
      _cachedPureTextMatch = (
        field: cleanField,
        query: query,
        operator: operator,
        weight: weight,
        minScore: minScore,
      );
    }
    return this;
  }

  /// OR branch with text retrieval.
  QueryCondition orMatchText(
    String field,
    TextQuery query, {
    TextMatchOperator operator = TextMatchOperator.or,
    double weight = 1.0,
    double? minScore,
  }) {
    final result = _orForRetrieval().matchText(
      field,
      query,
      operator: operator,
      weight: weight,
      minScore: minScore,
    );
    _cachedPureTextMatch = null;
    return result;
  }

  /// Match records by neural sparse retrieval on an [IndexType.sparse] field.
  QueryCondition matchSparse(
    String field,
    SparseVectorData query, {
    double weight = 1.0,
    double? minScore,
  }) {
    final payload = <String, dynamic>{
      'query': query,
      'weight': weight,
      if (minScore != null) 'minScore': minScore,
    };
    final cleanField = field.contains('.') ? field.split('.').last : field;
    _retrievalFlags |= _retrievalMaskSparse;
    where(cleanField, r'$sparse', payload);
    if (_conditionCount == 1) {
      _cachedPureSparseMatch = (
        field: cleanField,
        query: query,
        weight: weight,
        minScore: minScore,
      );
    }
    return this;
  }

  /// OR branch with neural sparse retrieval.
  QueryCondition orMatchSparse(
    String field,
    SparseVectorData query, {
    double weight = 1.0,
    double? minScore,
  }) {
    final result = _orForRetrieval().matchSparse(
      field,
      query,
      weight: weight,
      minScore: minScore,
    );
    _cachedPureSparseMatch = null;
    return result;
  }
}

part of '../../interface/chain_builder.dart';

/// query builder
class QueryBuilder extends ChainBuilder<QueryBuilder>
    with FutureBuilderMixin<QueryResult<Map<String, dynamic>>> {
  Future<ExecuteResult>? _future;
  List<String>? _selectedFields;
  bool _hasComplexProjection = false;
  List<QueryAggregation> _extraAggregations =
      const []; // To store inline Agg objects

  static final RegExp _asPattern = RegExp(r'\s+[aA][sS]\s+');

  static bool _isComplexField(String field) {
    if (field.contains('.')) return true;
    if (!field.contains(' ')) return false;
    return _asPattern.hasMatch(field);
  }

  /// Cached pure matchVector args for the direct-ANN fast path.
  /// Cleared when additional clauses make the query non-pure.
  ({
    String field,
    VectorData vector,
    double weight,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  })? _cachedPureVector;

  // related query related properties
  List<JoinClause>? _joins;

  // Pending foreign key joins to be resolved during query execution
  List<PendingForeignKeyJoin>? _pendingForeignKeyJoins;

  // query cache control
  bool _enableQueryCache = true;
  Duration? _queryCacheExpiry;

  /// Multi-way fusion strategy. Null uses [RetrievalFusionMethod.weightedScore].
  RetrievalFusionMethod? _fusionMethod;

  // distinct modifier
  bool _distinct = false;
  List<String>? _distinctFields;

  // For groupby and having
  List<String>? _groupByFields;
  QueryCondition? _havingCondition;
  List<QueryAggregation>? _aggregations;

  /// Flags that keep the pure-ANN cache valid (anything else clears it).
  /// select() does not touch clauseFlags (projection is field-list only).
  static const int _pureMatchVectorOkFlags = QueryClauseMask.matchVector;

  /// Cached pure matchText args for the direct-WMBP fast path.
  /// Cleared when additional clauses make the query non-pure.
  ({
    String field,
    TextQuery query,
    TextMatchOperator operator,
    double weight,
    double? minScore,
  })? _cachedPureText;

  static const int _pureMatchTextOkFlags = QueryClauseMask.matchText;
  static final Map<String, Map<String, dynamic>> _pureTextFieldMetaCache =
      <String, Map<String, dynamic>>{};

  /// Cached pure matchSparse args for the direct-WMBP sync fast path.
  ({
    String field,
    SparseVectorData query,
    double weight,
    double? minScore,
  })? _cachedPureSparse;

  static const int _pureMatchSparseOkFlags = QueryClauseMask.matchSparse;
  static final Map<String, Map<String, dynamic>> _pureSparseFieldMetaCache =
      <String, Map<String, dynamic>>{};

  QueryBuilder(super.db, super.tableName, {super.binding});

  void _invalidateFuture() {
    if (_future != null) {
      _future = null;
    }
  }

  @override
  void _onChanged() {
    _invalidateFuture();
    // Invalidate at write-time so execute() only needs a null check.
    final cachedVec = _cachedPureVector;
    if (cachedVec != null) {
      if (_conditionCount != 1 ||
          (_clauseFlags & ~_pureMatchVectorOkFlags) != 0) {
        _cachedPureVector = null;
      }
    }
    final cachedTxt = _cachedPureText;
    if (cachedTxt != null) {
      if (_conditionCount != 1 ||
          (_clauseFlags & ~_pureMatchTextOkFlags) != 0) {
        _cachedPureText = null;
      }
    }
    final cachedSparse = _cachedPureSparse;
    if (cachedSparse != null) {
      if (_conditionCount != 1 ||
          (_clauseFlags & ~_pureMatchSparseOkFlags) != 0) {
        _cachedPureSparse = null;
      }
    }
  }

  void _prewarm({String? nextCursor, int? nextOffset}) {
    // ANN / hybrid vector pages re-run full search for each offset; a background
    // next-page prewarm roughly doubles throughput cost under query storms.
    if (_clauseFlags & QueryClauseMask.retrieval != 0) return;
    if (!_db.isLowPressure()) return;

    // Safety Threshold: Avoid pre-warming excessively large result sets.
    final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
    if (effectiveLimit > 1000) return;

    // Use Future.delayed to ensure the pre-warm task starts after the current event tick,
    // allowing the user's primary query result to be processed first.
    Future.delayed(Duration.zero, () async {
      try {
        // Final pressure check before starting background IO
        if (!_db.isLowPressure()) return;

        // Try to acquire an auxiliary (low priority) token.
        // If the system is busy (e.g. heavy writes or many active queries),
        // tryAcquire will return null and we skip pre-warming to protect foreground tasks.
        final lease = await _db.workloadScheduler.tryAcquire(
          WorkloadType.aux,
          label: 'Prewarm:$_tableName',
        );
        if (lease == null) return;

        try {
          // Keep aggregation set identical to the foreground query so cursor
          // signature validation (joins/groupBy/aggs) does not self-mismatch.
          final combinedAggs = <QueryAggregation>[
            ...?_aggregations,
            ..._extraAggregations,
          ];
          // Directly call the executor to bypass builder overhead and avoid cloning.
          // This warms up the B-Tree Page Cache and Record Cache in ResourceManager.
          await _db.queryExecutor.execute(
            await _db.getTableContext(_tableName),
            condition: queryCondition,
            orderBy: _orderBy,
            limit: _limit,
            offset: nextCursor != null ? null : (nextOffset ?? _offset),
            cursor: nextCursor,
            joins: _joins ?? const [],
            enableQueryCache: false, // Don't interfere with manual result cache
            onlyCount: false,
            aggregations: combinedAggs.isNotEmpty ? combinedAggs : null,
            groupBy: _groupByFields,
            clauseFlags: _clauseFlags,
            selectedFields: _selectedFields,
          );
        } finally {
          lease.release();
        }
      } catch (e) {
        // Silently ignore pre-warm errors
        Logger.debug('Pre-warm next page failed (ignoring): $e');
      }
    });
  }

  /// Specified query returns specific fields. Can also accept `QueryAggregation` via `Agg` factory.
  /// Note: The original generic [fields] was `List<String>`. To support `Agg` blending,
  /// this is changed to `List<dynamic>`.
  QueryBuilder select(List<dynamic> fields) {
    _selectedFields = [];
    _extraAggregations = [];
    _hasComplexProjection = false;
    for (final field in fields) {
      if (field is String) {
        _selectedFields!.add(field);
        if (!_hasComplexProjection && _isComplexField(field)) {
          _hasComplexProjection = true;
        }
      } else if (field is QueryAggregation) {
        _extraAggregations.add(field);
        _hasComplexProjection = true;
      } else {
        throw DbException([
          InvalidArgumentStatus(
            type: ResultType.devInvalidQuerySelectField,
            message: 'select() field must be String or QueryAggregation (Agg), '
                'got ${field.runtimeType}',
            parameterName: 'select',
            passedValue: field.runtimeType.toString(),
          ),
        ]);
      }
    }
    // Do not set QueryClauseMask.selectedFields: point-hotspot detection is
    // clauseFlags == 0; projection is applied after isPointDirect from
    // _selectedFields.
    if (_extraAggregations.isNotEmpty) {
      _clauseFlags |= QueryClauseMask.aggregations;
    }
    _onChanged();
    return this;
  }

  /// select fields and aggregations simultaneously
  QueryBuilder selectAgg(List<dynamic> items) {
    _selectedFields = [];
    _aggregations = [];
    _hasComplexProjection = false;
    for (var item in items) {
      if (item is String) {
        _selectedFields!.add(item);
        if (!_hasComplexProjection && _isComplexField(item)) {
          _hasComplexProjection = true;
        }
      } else if (item is QueryAggregation) {
        _aggregations!.add(item);
        _hasComplexProjection = true;
      } else {
        throw DbException([
          InvalidArgumentStatus(
            type: ResultType.devInvalidQuerySelectField,
            message:
                'selectAgg() item must be String or QueryAggregation (Agg), '
                'got ${item.runtimeType}',
            parameterName: 'selectAgg',
            passedValue: item.runtimeType.toString(),
          ),
        ]);
      }
    }
    // See select(): never set selectedFields bit on clauseFlags.
    if (_aggregations!.isNotEmpty) {
      _clauseFlags |= QueryClauseMask.aggregations;
    }
    _onChanged();
    return this;
  }

  /// group by fields
  QueryBuilder groupBy(List<String> fields) {
    _groupByFields = fields;
    _clauseFlags |= QueryClauseMask.groupBy;
    _onChanged();
    return this;
  }

  /// having condition for groups
  QueryBuilder having(QueryCondition condition) {
    _havingCondition = condition;
    _clauseFlags |= QueryClauseMask.having;
    _onChanged();
    return this;
  }

  /// distinct modifier. to query results
  QueryBuilder distinct([List<String>? fields]) {
    _distinct = true;
    _distinctFields = fields;
    _clauseFlags |= QueryClauseMask.distinct;
    _onChanged();
    return this;
  }

  /// join another table
  QueryBuilder join(
      String table, String firstKey, String operator, String secondKey) {
    (_joins ??= []).add(JoinClause(
      type: JoinType.inner,
      table: table,
      firstKey: firstKey,
      operator: operator,
      secondKey: secondKey,
    ));
    _clauseFlags |= QueryClauseMask.joins;
    _onChanged();
    return this;
  }

  /// left join another table
  QueryBuilder leftJoin(
      String table, String firstKey, String operator, String secondKey) {
    (_joins ??= []).add(JoinClause(
      type: JoinType.left,
      table: table,
      firstKey: firstKey,
      operator: operator,
      secondKey: secondKey,
    ));
    _clauseFlags |= QueryClauseMask.joins;
    _onChanged();
    return this;
  }

  /// right join another table
  QueryBuilder rightJoin(
      String table, String firstKey, String operator, String secondKey) {
    (_joins ??= []).add(JoinClause(
      type: JoinType.right,
      table: table,
      firstKey: firstKey,
      operator: operator,
      secondKey: secondKey,
    ));
    _clauseFlags |= QueryClauseMask.joins;
    _onChanged();
    return this;
  }

  /// Automatically join a table based on foreign key relationship
  ///
  /// This method automatically finds the foreign key relationship between
  /// the current table and the specified table, and creates a JOIN clause.
  /// The actual foreign key lookup is performed when the query is executed.
  ///
  /// [tableName] The table to join with
  /// [type] The type of join (default: inner)
  ///
  /// Example:
  /// ```dart
  /// // If orders table has a foreign key to users table
  /// db.query('orders')
  ///   .joinWithForeignKey('users')  // Automatically uses orders.user_id = users.id
  ///   .future;
  /// ```
  ///
  /// Throws [DbException] if no foreign key relationship is found
  QueryBuilder joinWithForeignKey(String tableName,
      {JoinType type = JoinType.inner}) {
    // Store the join request - resolved during query execution (async existence check).
    _pendingForeignKeyJoins ??= [];
    _pendingForeignKeyJoins!.add(PendingForeignKeyJoin(
      tableName: tableName,
      type: type,
    ));
    _clauseFlags |= QueryClauseMask.joins;
    _onChanged();
    return this;
  }

  /// Join with a table that is referenced by the current table (via foreign key)
  ///
  /// This is a convenience method for joining with a parent/referenced table.
  /// It's equivalent to joinWithForeignKey but with clearer semantics.
  ///
  /// Example:
  /// ```dart
  /// // orders table references users table via user_id
  /// db.query('orders')
  ///   .joinReferencedTable('users')  // JOIN users ON orders.user_id = users.id
  ///   .future;
  /// ```
  QueryBuilder joinReferencedTable(String tableName,
      {JoinType type = JoinType.inner}) {
    return joinWithForeignKey(tableName, type: type);
  }

  /// Join with a table that references the current table (reverse foreign key)
  ///
  /// This joins with a child table that has a foreign key pointing to the current table.
  ///
  /// Example:
  /// ```dart
  /// // users table is referenced by orders table
  /// db.query('users')
  ///   .joinReferencingTable('orders')  // JOIN orders ON users.id = orders.user_id
  ///   .future;
  /// ```
  QueryBuilder joinReferencingTable(String tableName,
      {JoinType type = JoinType.left}) {
    return joinWithForeignKey(tableName, type: type);
  }

  /// Enable query result caching for this query
  /// If [expiry] is provided, the cache will be considered stale after this duration
  /// If no expiry is provided, the cache will not expire based on time
  QueryBuilder useQueryCache([Duration? expiry]) {
    _enableQueryCache = true;
    _queryCacheExpiry = expiry;
    _onChanged();
    return this;
  }

  /// Disable query result caching for this query, overriding the global setting.
  QueryBuilder noQueryCache() {
    _enableQueryCache = false;
    _onChanged();
    return this;
  }

  /// Clear the query cache for the current query condition.
  ///
  /// Returns `true` if the operation completes successfully (meaning the cache
  /// is clear, regardless of whether it was present before).
  /// Returns `false` only if an error occurred during the process.
  Future<bool> clearQueryCache() async {
    await _db.ensureInitialized();

    final tableUid =
        await _db.tableMetaManager?.getUidByName(TableName(_tableName));
    if (tableUid == null) return false;

    // Build cache key to ensure correct matching
    final cacheKey = QueryCacheKey(
      tableUid: tableUid,
      condition: queryCondition,
      orderBy: _orderBy,
      limit: _limit,
      offset: _offset,
      cursor: _cursor,
      selectedFields: _selectedFields,
    );
    return _db.queryExecutor.clearQueryCacheForKey(cacheKey);
  }

  /// get first record
  Future<Map<String, dynamic>?> first() async {
    limit(1);
    final result = await _executeQuery();
    return result.records.isEmpty ? null : result.records.first;
  }

  /// Synchronously retrieve query results from pure memory cache (Result Cache / Point Cache).
  ///
  /// Never hits disk/files; returns empty result if memory caches miss.
  /// Extremely fast (3M+ QPS for point lookups, 2M+ QPS for cached queries).
  QueryResult<Map<String, dynamic>> peek() {
    final result = _executePeekSync();

    return QueryResult.success(
      data: result.records,
      prevCursor: result.prevCursor,
      nextCursor: result.nextCursor,
      hasMore: result.hasMore,
      hasPrev: result.hasPrev,
      executionTimeMs: result.executionTimeMs,
      nextPageExecutor: result.hasMore
          ? () async {
              final cloned = clone();
              if (result.nextCursor != null) {
                cloned.cursor(result.nextCursor!);
              } else {
                final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
                final currentOffset = _offset ?? 0;
                cloned.offset(currentOffset + effectiveLimit);
              }
              return cloned.future;
            }
          : null,
      prevPageExecutor: result.hasPrev
          ? () async {
              final cloned = clone();
              if (result.prevCursor != null) {
                cloned.cursor(result.prevCursor!);
              } else {
                final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
                final currentOffset = _offset ?? 0;
                final newOffset = currentOffset - effectiveLimit;
                cloned.offset(newOffset >= 0 ? newOffset : 0);
              }
              return cloned.future;
            }
          : null,
      peekNextPageExecutor: result.hasMore
          ? () {
              final cloned = clone();
              if (result.nextCursor != null) {
                cloned.cursor(result.nextCursor!);
              } else {
                final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
                final currentOffset = _offset ?? 0;
                cloned.offset(currentOffset + effectiveLimit);
              }
              return cloned.peek();
            }
          : null,
      peekPrevPageExecutor: result.hasPrev
          ? () {
              final cloned = clone();
              if (result.prevCursor != null) {
                cloned.cursor(result.prevCursor!);
              } else {
                final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
                final currentOffset = _offset ?? 0;
                final newOffset = currentOffset - effectiveLimit;
                cloned.offset(newOffset >= 0 ? newOffset : 0);
              }
              return cloned.peek();
            }
          : null,
    );
  }

  /// Match records using dense vector similarity search.
  ///
  /// [field] The vector field name to search on.
  /// [queryVector] Query target vector (same type as [ToStore.vectorSearch]).
  /// [weight] Fusion weight multiplier (default: 1.0).
  /// [searchDepth] ANN search depth (`>= 1`). Larger values typically raise
  /// recall and latency. Approximate nearest neighbor is not a guaranteed
  /// recall@K. When null, uses [VectorIndexConfig.defaultSearchDepth] (`50`).
  /// [distanceThreshold] Maximum distance threshold to consider as a candidate.
  /// [minScore] Minimum normalized similarity score threshold (0.0 ~ 1.0).
  /// [consistency] Read consistency strategy for balancing latency and
  /// immediate visibility of newly written data. When null, uses
  /// [DataStoreConfig.defaultVectorReadConsistency].
  QueryBuilder matchVector(
    String field,
    VectorData queryVector, {
    double weight = 1.0,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  }) {
    _conditionCount++;
    _ensureConditionTree();
    _condition!.matchVector(
      field,
      queryVector,
      weight: weight,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      minScore: minScore,
      consistency: consistency,
    );
    _clauseFlags |= QueryClauseMask.matchVector;
    _onChanged();
    // O(1) cache from QueryCondition.matchVector (null if non-pure).
    if (_conditionCount == 1) {
      _cachedPureVector = _condition!.tryExtractPureVectorMatch();
    }
    return this;
  }

  /// OR branch with vector similarity search.
  QueryBuilder orMatchVector(
    String field,
    VectorData queryVector, {
    double weight = 1.0,
    int? searchDepth,
    double? distanceThreshold,
    double? minScore,
    ReadConsistency? consistency,
  }) {
    _conditionCount++;
    _ensureConditionTree();
    _condition!.orMatchVector(
      field,
      queryVector,
      weight: weight,
      searchDepth: searchDepth,
      distanceThreshold: distanceThreshold,
      minScore: minScore,
      consistency: consistency,
    );
    _clauseFlags |= QueryClauseMask.matchVector | QueryClauseMask.orClause;
    _onChanged();
    return this;
  }

  /// Set how multi-channel recall scores are combined (not a recall channel).
  ///
  /// Applies only to multi-way recall. Default is
  /// [RetrievalFusionMethod.weightedScore] (dominant-channel floor with bounded
  /// corroboration; a miss on another channel does not dilute a strong hit).
  /// [RetrievalFusionMethod.rrf] is relative score from ranks
  /// inside each channel's result set. One-channel queries ignore this setting.
  QueryBuilder fusionMethod(RetrievalFusionMethod method) {
    _fusionMethod = method;
    _onChanged();
    return this;
  }

  /// Match records by text retrieval on an [IndexType.text] field.
  ///
  /// [query] is either raw text or pre-tokenized weights.
  /// [operator] is [TextMatchOperator.or] (any term) or [TextMatchOperator.and]
  /// (every term).
  /// [weight] is the fusion weight when this branch is combined with others.
  /// [minScore] drops hits whose normalized score is below the threshold.
  QueryBuilder matchText(
    String field,
    TextQuery query, {
    TextMatchOperator operator = TextMatchOperator.or,
    double weight = 1.0,
    double? minScore,
  }) {
    _conditionCount++;
    _ensureConditionTree();
    _condition!.matchText(
      field,
      query,
      operator: operator,
      weight: weight,
      minScore: minScore,
    );
    _clauseFlags |= QueryClauseMask.matchText;
    _onChanged();
    if (_conditionCount == 1) {
      _cachedPureText = (
        field: field,
        query: query,
        operator: operator,
        weight: weight,
        minScore: minScore,
      );
    }
    return this;
  }

  /// OR branch with text retrieval.
  QueryBuilder orMatchText(
    String field,
    TextQuery query, {
    TextMatchOperator operator = TextMatchOperator.or,
    double weight = 1.0,
    double? minScore,
  }) {
    _conditionCount++;
    _ensureConditionTree();
    _condition!.orMatchText(
      field,
      query,
      operator: operator,
      weight: weight,
      minScore: minScore,
    );
    _clauseFlags |= QueryClauseMask.matchText | QueryClauseMask.orClause;
    _onChanged();
    return this;
  }

  /// Match records by neural sparse retrieval on an [IndexType.sparse] field.
  QueryBuilder matchSparse(
    String field,
    SparseVectorData query, {
    double weight = 1.0,
    double? minScore,
  }) {
    _conditionCount++;
    _ensureConditionTree();
    _condition!.matchSparse(
      field,
      query,
      weight: weight,
      minScore: minScore,
    );
    _clauseFlags |= QueryClauseMask.matchSparse;
    _onChanged();
    if (_conditionCount == 1) {
      _cachedPureSparse = (
        field: field,
        query: query,
        weight: weight,
        minScore: minScore,
      );
    }
    return this;
  }

  /// OR branch with neural sparse retrieval.
  QueryBuilder orMatchSparse(
    String field,
    SparseVectorData query, {
    double weight = 1.0,
    double? minScore,
  }) {
    _conditionCount++;
    _ensureConditionTree();
    _condition!.orMatchSparse(
      field,
      query,
      weight: weight,
      minScore: minScore,
    );
    _clauseFlags |= QueryClauseMask.matchSparse | QueryClauseMask.orClause;
    _onChanged();
    return this;
  }

  /// Synchronously retrieve the first matching record from pure memory cache.
  ///
  /// Returns null if not found in memory cache.
  Map<String, dynamic>? peekFirst() {
    final table = _db.getTableContextSync(_tableName);
    if (table == null) return null;
    return _db.queryExecutor.executePeekFirst(
      table,
      condition: _condition,
      fastSingleEqField: _fastSingleEqField,
      fastSingleEqVal: _fastSingleEqVal,
      fastSingleEqOp: _singleOp,
      joins: _joins,
    );
  }

  /// Synchronously check if any matching record exists in pure memory cache.
  bool peekExists() {
    final table = _db.getTableContextSync(_tableName);
    if (table == null) return false;
    return _db.queryExecutor.executePeekExists(
      table,
      condition: _condition,
      fastSingleEqField: _fastSingleEqField,
      fastSingleEqVal: _fastSingleEqVal,
      fastSingleEqOp: _singleOp,
      joins: _joins,
    );
  }

  /// Synchronously retrieve matching record count from pure memory cache.
  int peekCount() {
    final table = _db.getTableContextSync(_tableName);
    if (table == null) return 0;
    return _db.queryExecutor.executePeekCount(
      table,
      condition: _condition,
      fastSingleEqField: _fastSingleEqField,
      fastSingleEqVal: _fastSingleEqVal,
      fastSingleEqOp: _singleOp,
      joins: _joins,
    );
  }

  ExecuteResult _executePeekSync({
    bool onlyCount = false,
    List<QueryAggregation>? extraAggregations,
  }) {
    final table = _db.getTableContextSync(_tableName);
    if (table == null) {
      return const ExecuteResult.empty();
    }

    final List<QueryAggregation>? combinedAggs = (_aggregations != null ||
            extraAggregations != null ||
            _extraAggregations.isNotEmpty)
        ? <QueryAggregation>[
            ...?_aggregations,
            ...?extraAggregations,
            ..._extraAggregations,
          ]
        : null;

    final result = _db.getQueryExecutor()?.executePeek(
              table,
              condition: queryCondition,
              orderBy: _orderBy,
              limit: _limit,
              offset: _offset,
              cursor: _cursor,
              joins: _joins != null && _joins!.isNotEmpty ? _joins : null,
              enableQueryCache: _enableQueryCache,
              queryCacheExpiry: _enableQueryCache ? _queryCacheExpiry : null,
              onlyCount: onlyCount,
              aggregations: combinedAggs,
              groupBy: _groupByFields,
              clauseFlags: _clauseFlags,
              applyPromoteResultTransform: true,
            ) ??
        const ExecuteResult.empty();

    // Fast-path: Point query straight-through (zero post-processing checks and allocations)
    if (result.isPointDirect &&
        (_selectedFields == null || _selectedFields!.isEmpty)) {
      return result;
    }

    List<Map<String, dynamic>> results = result.records;

    if (result.aggregateResult is List) {
      results = List<Map<String, dynamic>>.from(result.aggregateResult);
    }

    if (_joins != null && _joins!.isNotEmpty) {
      final processed = _processManyTableResults(results, aggs: combinedAggs);
      return ExecuteResult(
        records: processed,
        nextCursor: result.nextCursor,
        prevCursor: result.prevCursor,
        hasMore: result.hasMore,
        hasPrev: result.hasPrev,
        executionTimeMs: result.executionTimeMs,
        count: result.count,
        aggregateResult: result.aggregateResult,
      );
    }

    if (_selectedFields != null && _selectedFields!.isNotEmpty) {
      final selected = _selectedFields!;
      results = results.map((record) {
        final filteredRecord = <String, dynamic>{};
        for (final field in selected) {
          if (record.containsKey(field)) {
            filteredRecord[field] = record[field];
          }
        }
        return filteredRecord;
      }).toList();
    }

    if (_distinct && results.isNotEmpty) {
      final seen = <String, bool>{};
      final distinctResults = <Map<String, dynamic>>[];
      final fieldsToCheck = _distinctFields ??
          (_selectedFields != null && _selectedFields!.isNotEmpty
              ? _selectedFields!.map(_getFieldAlias).toList()
              : results.first.keys.toList());

      for (final r in results) {
        final sig = fieldsToCheck.map((f) => r[f]?.toString() ?? '').join('|');
        if (!seen.containsKey(sig)) {
          seen[sig] = true;
          distinctResults.add(r);
        }
      }
      results = distinctResults;
    }

    return ExecuteResult(
      records: results,
      retrieval: result.retrieval,
      nextCursor: result.nextCursor,
      prevCursor: result.prevCursor,
      hasMore: result.hasMore,
      hasPrev: result.hasPrev,
      executionTimeMs: result.executionTimeMs,
      count: result.count,
      aggregateResult: result.aggregateResult,
    );
  }

  /// get record count
  Future<int> count() async {
    // if there are no conditions and no joins, get total count from metadata
    if (queryCondition.isEmpty &&
        (_joins == null || _joins!.isEmpty) &&
        _pendingForeignKeyJoins?.isEmpty != false) {
      final table = await _db.getTableContext(_tableName);
      return await _db.tableDataManager.getTableRecordCount(table);
    }

    if ((_joins == null || _joins!.isEmpty) &&
        (_pendingForeignKeyJoins == null || _pendingForeignKeyJoins!.isEmpty)) {
      final result = await _executeQuery(onlyCount: true);
      return result.count ?? result.records.length;
    }

    // otherwise, execute query and calculate count of records
    final results = await this;
    return results.data.length;
  }

  /// Efficient existence check.
  ///
  /// For simple single-table queries, this uses a count-only execution plan with
  /// a limit of 1 so the engine can short-circuit as soon as the first match is
  /// found. For join queries, it falls back to fetching at most one record.
  Future<bool> exists() async {
    // No conditions, no joins: use table data metadata for O(1) check.
    if (queryCondition.isEmpty &&
        (_joins == null || _joins!.isEmpty) &&
        _pendingForeignKeyJoins?.isEmpty != false) {
      final table = await _db.getTableContext(_tableName);
      final total = await _db.tableDataManager.getTableRecordCount(table);
      return total > 0;
    }

    // Single-table query: use count-only path with limit 1 for early-exit.
    if ((_joins == null || _joins!.isEmpty) &&
        (_pendingForeignKeyJoins == null || _pendingForeignKeyJoins!.isEmpty)) {
      // Temporarily cap limit to 1 so executor can stop as soon as a match is seen.
      limit(1);
      final result = await _executeQuery(onlyCount: true);
      final count = result.count ?? result.records.length;
      return count > 0;
    }

    // Join or complex query: fall back to fetching at most one row.
    limit(1);
    final results = await this;
    return results.data.isNotEmpty;
  }

  /// Calculate the sum of a specific field
  Future<num?> sum(String field) async =>
      await _aggregate(QueryAggregationType.sum, field) as num?;

  /// Calculate the average of a specific field
  Future<num?> avg(String field) async =>
      await _aggregate(QueryAggregationType.avg, field) as num?;

  /// Find the minimum value of a specific field
  Future<num?> min(String field) async =>
      await _aggregate(QueryAggregationType.min, field) as num?;

  /// Find the maximum value of a specific field
  Future<num?> max(String field) async =>
      await _aggregate(QueryAggregationType.max, field) as num?;

  Future<dynamic> _aggregate(QueryAggregationType type, String field) async {
    // If there are joins, aggregation might be slightly more complex,
    // but the query executor supports pushing it down.
    final result = await _executeQuery(
      extraAggregations: [QueryAggregation(type: type, field: field)],
    );
    return result.aggregateResult;
  }

  /// Clone the current QueryBuilder with all its filters, ordering, joins, cache, and limits intact.
  QueryBuilder clone() {
    final builder = QueryBuilder(_pinnedDb, _tableName, binding: _binding);
    // Copy base ChainBuilder properties
    builder._conditionCount = _conditionCount;
    builder._fastSingleEqField = _fastSingleEqField;
    builder._fastSingleEqVal = _fastSingleEqVal;
    builder._singleOp = _singleOp;
    builder._clauseFlags = _clauseFlags;
    if (_condition != null) {
      builder._condition = _condition!.clone();
    }
    if (_orderBy != null) builder._orderBy = List<String>.from(_orderBy!);
    builder._limit = _limit;
    builder._offset = _offset;
    builder._cursor = _cursor;

    // Copy QueryBuilder properties
    if (_selectedFields != null) {
      builder._selectedFields = List<String>.from(_selectedFields!);
    }
    builder._extraAggregations =
        List<QueryAggregation>.from(_extraAggregations);
    if (_joins != null) {
      builder._joins = List<JoinClause>.from(_joins!);
    }
    if (_pendingForeignKeyJoins != null) {
      builder._pendingForeignKeyJoins =
          List<PendingForeignKeyJoin>.from(_pendingForeignKeyJoins!);
    }
    builder._enableQueryCache = _enableQueryCache;
    builder._queryCacheExpiry = _queryCacheExpiry;
    builder._fusionMethod = _fusionMethod;
    builder._distinct = _distinct;
    if (_distinctFields != null) {
      builder._distinctFields = List<String>.from(_distinctFields!);
    }
    if (_groupByFields != null) {
      builder._groupByFields = List<String>.from(_groupByFields!);
    }
    if (_havingCondition != null) builder._havingCondition = _havingCondition;
    if (_aggregations != null) {
      builder._aggregations = List<QueryAggregation>.from(_aggregations!);
    }
    builder._cachedPureVector = _cachedPureVector;
    builder._cachedPureText = _cachedPureText;
    builder._cachedPureSparse = _cachedPureSparse;
    builder._hasComplexProjection = _hasComplexProjection;

    return builder;
  }

  @override
  Future<R> then<R>(
    FutureOr<R> Function(QueryResult<Map<String, dynamic>> value) onValue, {
    Function? onError,
  }) {
    final pureText = _cachedPureText;
    if (pureText != null && _future == null) {
      final syncResult = _tryExecutePureMatchTextSync(pureText);
      if (syncResult != null) {
        return _SyncFuture<QueryResult<Map<String, dynamic>>>(syncResult)
            .then<R>(onValue, onError: onError);
      }
    }
    final pureSparse = _cachedPureSparse;
    if (pureSparse != null && _future == null) {
      final syncResult = _tryExecutePureMatchSparseSync(pureSparse);
      if (syncResult != null) {
        return _SyncFuture<QueryResult<Map<String, dynamic>>>(syncResult)
            .then<R>(onValue, onError: onError);
      }
    }
    return super.then(onValue, onError: onError);
  }

  @override
  Future<QueryResult<Map<String, dynamic>>> get future async {
    final bool isFirstRun = _future == null;
    _future ??= _executeQuery();
    final ExecuteResult result;
    try {
      result = await _future!;
    } catch (e) {
      if (e is DbException) {
        DbException.checkDeveloperError(e);
        return QueryResult<Map<String, dynamic>>.error(
          type: e.statuses.isNotEmpty
              ? e.statuses.first.type
              : ResultType.engError,
          message: e.message,
        );
      }
      final queryResult = QueryResult<Map<String, dynamic>>.error(
        type: ResultType.engError,
        message: e.toString(),
      );
      return queryResult;
    }

    // Manual .cursor(prevToken) and QueryResult.prev() both land here.
    // Empty keyset-prev (e.g. capacity wiped earlier rows) → live first page.
    if (result.records.isEmpty &&
        _db.queryExecutor.isBackwardCursorToken(_cursor)) {
      return await clone().cursor(null).offset(0).future;
    }

    final queryResult = _buildQueryResult(result);

    // Trigger background pre-warm for next page if conditions are met (only on first execution).
    // Skip for matchVector: next-page ANN re-searches from scratch and would ~2x QPS cost.
    if (isFirstRun &&
        queryResult.hasMore &&
        (_clauseFlags & QueryClauseMask.retrieval) == 0) {
      if (queryResult.nextCursorToken != null) {
        _prewarm(nextCursor: queryResult.nextCursorToken);
      } else {
        // Offset-based pagination pre-warm: calculate and warm up next page
        // Use default limit if not specified to ensure correct page boundary
        final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
        if (effectiveLimit > 0) {
          final currentOffset = _offset ?? 0;
          _prewarm(nextOffset: currentOffset + effectiveLimit);
        }
      }
    }

    return queryResult;
  }

  QueryResult<Map<String, dynamic>> _buildQueryResult(ExecuteResult result) {
    return QueryResult.success(
      data: result.records,
      retrieval: result.retrieval,
      prevCursor: result.prevCursor,
      nextCursor: result.nextCursor,
      hasMore: result.hasMore,
      hasPrev: result.hasPrev,
      executionTimeMs: result.executionTimeMs,
      nextPageExecutor: result.hasMore
          ? () async {
              final cloned = clone();
              if (result.nextCursor != null) {
                cloned.cursor(result.nextCursor!);
              } else {
                final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
                final currentOffset = _offset ?? 0;
                cloned.offset(currentOffset + effectiveLimit);
              }
              return cloned.future;
            }
          : null,
      prevPageExecutor: result.hasPrev
          ? () async {
              final cloned = clone();
              if (result.prevCursor != null) {
                cloned.cursor(result.prevCursor!);
              } else {
                final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
                final currentOffset = _offset ?? 0;
                final newOffset = currentOffset - effectiveLimit;
                cloned.offset(newOffset >= 0 ? newOffset : 0);
              }
              return cloned.future;
            }
          : null,
    );
  }

  /// Watch for changes matching this query
  ///
  /// Uses the async query execution as a natural debounce window:
  /// while a re-query is in progress, incoming change notifications
  /// are coalesced via a boolean flag instead of spawning new queries.
  /// This keeps overhead at zero (no Timer, no extra allocations) and
  /// is self-adaptive -- the slower the query, the more events are batched.
  ///
  /// When created via [ToStore.query], the stream survives
  /// [ToStore.switchSpace]: it detaches before the old engine closes and
  /// re-attaches to the new space (emits a fresh snapshot).
  Stream<List<Map<String, dynamic>>> watch() {
    late StreamController<List<Map<String, dynamic>>> controller;
    StreamSubscription? subscription;
    StreamSubscription<void>? replacedSub;
    bool queryPending = false;
    bool needsRefresh = false;
    var listening = false;

    Future<void> detachNotification() async {
      final sub = subscription;
      subscription = null;
      await sub?.cancel();
    }

    Future<void> attach() async {
      if (!listening || controller.isClosed) return;
      await detachNotification();

      try {
        _invalidateFuture();
        final initialData = await this;
        if (!controller.isClosed) {
          controller.add(initialData.data);
        }
      } catch (e) {
        if (!controller.isClosed) {
          controller.addError(e);
        }
      }

      if (!listening || controller.isClosed) return;

      final db = _db;
      if (!db.isInitialized) {
        await db.ensureInitialized();
      }
      if (!listening || controller.isClosed || !identical(_db, db)) return;

      final table = await db.getTableContext(_tableName);
      if (!listening || controller.isClosed || !identical(_db, db)) return;

      subscription = db.notificationManager.register(
        table.tableUid,
        queryCondition,
        (event) async {
          if (queryPending) {
            needsRefresh = true;
            return;
          }

          queryPending = true;
          try {
            do {
              needsRefresh = false;
              _invalidateFuture();
              final newData = await this;
              if (!controller.isClosed) {
                controller.add(newData.data);
              }
            } while (needsRefresh && !controller.isClosed);
          } catch (e) {
            if (!controller.isClosed) {
              controller.addError(e);
            }
          } finally {
            queryPending = false;
          }
        },
      );
    }

    void onReplacing() {
      // Sync cancel path so switchSpace can close the old engine without
      // forwarding teardown errors into the user stream.
      final sub = subscription;
      subscription = null;
      unawaited(sub?.cancel());
    }

    controller = StreamController<List<Map<String, dynamic>>>(
      onListen: () async {
        listening = true;
        final binding = _binding;
        if (binding != null) {
          binding.addEngineReplacingListener(onReplacing);
          replacedSub = binding.onEngineReplaced.listen((_) {
            unawaited(attach());
          });
        }
        await attach();
      },
      onCancel: () async {
        listening = false;
        final binding = _binding;
        if (binding != null) {
          binding.removeEngineReplacingListener(onReplacing);
        }
        await replacedSub?.cancel();
        await detachNotification();
      },
    );

    return controller.stream;
  }

  /// execute query
  Future<ExecuteResult> _executeQuery({
    bool onlyCount = false,
    List<QueryAggregation>? extraAggregations,
  }) async {
    if (!_db.isInitialized) {
      await _db.ensureInitialized();
    }

    // Resolve pending foreign key joins
    if (_pendingForeignKeyJoins != null &&
        _pendingForeignKeyJoins!.isNotEmpty) {
      await _resolveForeignKeyJoins();
    }

    // Pure matchVector: cache is maintained at write-time; one null check here.
    ExecuteResult? pureResult;
    final pure = _cachedPureVector;
    if (pure != null && !onlyCount && extraAggregations == null) {
      pureResult = await _executePureMatchVector(pure);
      if (pureResult != null && pureResult.isProjected) {
        return pureResult;
      }
    }

    // Pure matchText: direct WMBP fast path -- avoid QueryExecutor planning/lock overhead.
    final pureText = _cachedPureText;
    if (pureText != null && !onlyCount && extraAggregations == null) {
      pureResult = await _executePureMatchText(pureText);
      if (pureResult != null && pureResult.isProjected) {
        return pureResult;
      }
    }

    // Pure matchSparse: same sync-first WMBP fast path as matchText.
    final pureSparse = _cachedPureSparse;
    if (pureSparse != null && !onlyCount && extraAggregations == null) {
      pureResult = await _executePureMatchSparse(pureSparse);
      if (pureResult != null && pureResult.isProjected) {
        return pureResult;
      }
    }

    // Execute Query including extra inline aggregations defined in select()
    final combinedAggs = <QueryAggregation>[];
    if (_aggregations != null) combinedAggs.addAll(_aggregations!);
    if (extraAggregations != null) combinedAggs.addAll(extraAggregations);
    combinedAggs.addAll(_extraAggregations);

    final table = _db.getTableContextSync(_tableName) ??
        await _db.getTableContext(_tableName);
    final result = pureResult ??
        await _db.getQueryExecutor()?.execute(
              table,
              condition: queryCondition,
              orderBy: _orderBy,
              limit: _limit,
              offset: _offset,
              cursor: _cursor,
              joins: _joins ?? const [],
              enableQueryCache: _enableQueryCache,
              queryCacheExpiry: _enableQueryCache ? _queryCacheExpiry : null,
              onlyCount: onlyCount,
              aggregations: combinedAggs.isNotEmpty ? combinedAggs : null,
              groupBy: _groupByFields,
              clauseFlags: _clauseFlags,
              applyPromoteResultTransform: true,
              selectedFields: _selectedFields,
              fusionMethod: _fusionMethod,
            ) ??
        const ExecuteResult.empty();

    // Fast-path: already projected / point lookup -- skip post-processing.
    if (result.isProjected ||
        (result.isPointDirect &&
            (_selectedFields == null || _selectedFields!.isEmpty))) {
      return result;
    }

    List<Map<String, dynamic>> results = result.records;

    // If query executor returned a list of aggregated results, use it instead of regular records
    if (result.aggregateResult is List) {
      results = List<Map<String, dynamic>>.from(result.aggregateResult);
    }

    // process related query results, ensure consistent field naming format
    if (_joins != null && _joins!.isNotEmpty) {
      final processed = _processManyTableResults(results, aggs: combinedAggs);
      return ExecuteResult(
        records: processed,
        retrieval: result.retrieval,
        nextCursor: result.nextCursor,
        prevCursor: result.prevCursor,
        hasMore: result.hasMore,
        hasPrev: result.hasPrev,
        executionTimeMs: result.executionTimeMs,
      );
    }

    // if fields are specified, only return selected fields
    if (_selectedFields != null && _selectedFields!.isNotEmpty) {
      results = results.map((record) {
        final filteredRecord = <String, dynamic>{};

        // If we have aggregated results, preserve all aggregated fields
        if (combinedAggs.isNotEmpty) {
          for (final agg in combinedAggs) {
            final aggName = agg.outputName;
            if (record.containsKey(aggName)) {
              filteredRecord[aggName] = record[aggName];
            }
          }
        }

        for (final field in _selectedFields!) {
          // handle field alias (e.g. "name as username")
          final hasAlias = _asPattern.hasMatch(field);
          final fieldName =
              hasAlias ? field.split(_asPattern)[0].trim() : field;
          final aliasName = _getFieldAlias(field);

          // handle field with table name prefix (e.g. "users.id")
          if (fieldName.contains('.')) {
            final parts = fieldName.split('.');
            final tableName = parts[0];
            final columnName = parts[1];

            // try to match complete table name.field name format
            if (record.containsKey(fieldName)) {
              filteredRecord[aliasName] = record[fieldName];
              continue;
            }

            // try using table name_field name format
            final prefixedKey = '${tableName}_$columnName';
            if (record.containsKey(prefixedKey)) {
              filteredRecord[aliasName] = record[prefixedKey];
              continue;
            }

            // if the field name itself exists and has no ambiguity, use it directly
            if (record.containsKey(columnName)) {
              filteredRecord[aliasName] = record[columnName];
              continue;
            }
          } else {
            // handle normal field without table name prefix
            if (record.containsKey(fieldName)) {
              filteredRecord[aliasName] = record[fieldName];
            }
          }
        }
        return filteredRecord;
      }).toList();
    }

    RetrievalContext? effectiveRetrieval = result.retrieval;

    // apply distinct modifier if requested
    if (_distinct && results.isNotEmpty) {
      final seen = <String, bool>{};
      final distinctResults = <Map<String, dynamic>>[];
      final fieldsToCheck = _distinctFields ??
          (_selectedFields != null && _selectedFields!.isNotEmpty
              ? _selectedFields!.map(_getFieldAlias).toList()
              : results.first.keys.toList());

      final yieldController = YieldController('QueryBuilder.distinct');

      if (effectiveRetrieval != null) {
        // Hybrid search path: preserve 1:1 retrieval entries alignment
        final distinctEntries = <RetrievalEntry>[];
        final currentEntries = effectiveRetrieval.entries;
        for (int i = 0; i < results.length; i++) {
          final y1 = yieldController.maybeYield();
          if (y1 != null) await y1;
          final r = results[i];
          final sig =
              fieldsToCheck.map((f) => r[f]?.toString() ?? '').join('|');
          if (!seen.containsKey(sig)) {
            seen[sig] = true;
            distinctResults.add(r);
            if (i < currentEntries.length) {
              distinctEntries.add(currentEntries[i]);
            }
          }
        }
        results = distinctResults;
        effectiveRetrieval = RetrievalContext(
          entries: distinctEntries,
          fusionMethod: effectiveRetrieval.fusionMethod,
          meta: effectiveRetrieval.meta,
        );
      } else {
        // Pure relational fast-path: zero index calculation & zero extra allocations
        for (final r in results) {
          final y1 = yieldController.maybeYield();
          if (y1 != null) await y1;
          final sig =
              fieldsToCheck.map((f) => r[f]?.toString() ?? '').join('|');
          if (!seen.containsKey(sig)) {
            seen[sig] = true;
            distinctResults.add(r);
          }
        }
        results = distinctResults;
      }
    }

    // apply having condition post-processing if necessary
    if (_havingCondition != null) {
      final passedGroups = <Map<String, dynamic>>[];
      final yieldController = YieldController('QueryBuilder.having');

      if (effectiveRetrieval != null) {
        final passedEntries = <RetrievalEntry>[];
        final currentEntries = effectiveRetrieval.entries;
        for (int i = 0; i < results.length; i++) {
          final y2 = yieldController.maybeYield();
          if (y2 != null) await y2;
          final groupRow = results[i];
          if (_havingCondition!.matches(groupRow)) {
            passedGroups.add(groupRow);
            if (i < currentEntries.length) {
              passedEntries.add(currentEntries[i]);
            }
          }
        }
        results = passedGroups;
        effectiveRetrieval = RetrievalContext(
          entries: passedEntries,
          fusionMethod: effectiveRetrieval.fusionMethod,
          meta: effectiveRetrieval.meta,
        );
      } else {
        // Pure relational fast-path
        for (final groupRow in results) {
          final y2 = yieldController.maybeYield();
          if (y2 != null) await y2;
          if (_havingCondition!.matches(groupRow)) {
            passedGroups.add(groupRow);
          }
        }
        results = passedGroups;
      }
    }

    return ExecuteResult(
      records: results,
      retrieval: effectiveRetrieval,
      nextCursor: result.nextCursor,
      prevCursor: result.prevCursor,
      hasMore: result.hasMore,
      hasPrev: result.hasPrev,
      executionTimeMs: result.executionTimeMs,
      count: result.count ?? results.length,
      aggregateResult: result.aggregateResult,
    );
  }

  /// Process multiple table query results, ensure consistent field naming format
  List<Map<String, dynamic>> _processManyTableResults(
      List<Map<String, dynamic>> results,
      {List<QueryAggregation>? aggs}) {
    final processedResults = <Map<String, dynamic>>[];

    // if fields are specified, use field selection processing
    if (_selectedFields != null && _selectedFields!.isNotEmpty) {
      final processedSelects = <Map<String, dynamic>>[];
      for (final record in results) {
        final filteredRecord = <String, dynamic>{};

        // If we have aggregated results, preserve all aggregated fields
        if (aggs != null && aggs.isNotEmpty) {
          for (final agg in aggs) {
            final aggName = agg.outputName;
            if (record.containsKey(aggName)) {
              filteredRecord[aggName] = record[aggName];
            }
          }
        }

        for (final field in _selectedFields!) {
          // handle field alias (e.g. "name as username")
          // detect AS keyword in case-insensitive way
          final hasAlias = _asPattern.hasMatch(field);
          final fieldName =
              hasAlias ? field.split(_asPattern)[0].trim() : field;
          final aliasName = _getFieldAlias(field);

          dynamic fieldValue;

          // handle field with table name prefix (e.g. "users.id")
          if (fieldName.contains('.')) {
            final parts = fieldName.split('.');
            final tableName = parts[0];
            final columnName = parts[1];

            // find dot separated format
            final dotFormat = '$tableName.$columnName';
            if (record.containsKey(dotFormat)) {
              fieldValue = record[dotFormat];
            } else if (record.containsKey(columnName)) {
              // if the field name itself exists and has no ambiguity, use it directly
              fieldValue = record[columnName];
            }
          } else {
            // for fields without prefix, try main table name prefix first
            final prefixedKey = '$_tableName.$fieldName';
            if (record.containsKey(prefixedKey)) {
              fieldValue = record[prefixedKey];
            } else if (record.containsKey(fieldName)) {
              // no prefix form
              fieldValue = record[fieldName];
            }
          }

          if (fieldValue != null) {
            filteredRecord[aliasName] = fieldValue;
          }
        }
        processedSelects.add(filteredRecord);
      }
      return processedSelects;
    }

    // when no fields are specified, collect and process field name conflicts
    for (final record in results) {
      // create new record
      final normalizedRecord = <String, dynamic>{};

      // collect all field names and corresponding table names
      final Map<String, Set<String>> fieldToTablesMap = {};
      for (final key in record.keys) {
        if (key.contains('.')) {
          final parts = key.split('.');
          final tableName = parts[0];
          final columnName = parts[1];

          if (!fieldToTablesMap.containsKey(columnName)) {
            fieldToTablesMap[columnName] = {};
          }
          fieldToTablesMap[columnName]!.add(tableName);
        }
      }

      // find fields with conflicts (a field name appears in multiple tables)
      final Set<String> conflictFields = {};
      for (final entry in fieldToTablesMap.entries) {
        if (entry.value.length > 1) {
          conflictFields.add(entry.key);
        }
      }

      //  handle all fields, keep table name prefix for conflict fields
      for (final key in record.keys) {
        if (key.contains('.')) {
          // handle field with table name prefix
          final parts = key.split('.');
          final columnName = parts[1];

          if (conflictFields.contains(columnName)) {
            // field has conflict, keep table name prefix
            normalizedRecord[key] = record[key];
          } else {
            // no conflict, use field name without prefix
            normalizedRecord[columnName] = record[key];
          }
        } else {
          // copy field without prefix
          normalizedRecord[key] = record[key];
        }
      }

      processedResults.add(normalizedRecord);
    }

    return processedResults;
  }

  /// Pure [matchVector] ANN path -- same core call as [DataStoreImpl.vectorSearch],
  /// avoiding QueryExecutor planning / cache / normalize overhead.
  Future<ExecuteResult?> _executePureMatchVector(
    ({
      String field,
      VectorData vector,
      double weight,
      int? searchDepth,
      double? distanceThreshold,
      double? minScore,
      ReadConsistency? consistency,
    }) pure,
  ) async {
    final stopwatch = Stopwatch()..start();
    final vim = _db.vectorIndexManager;
    if (vim == null) return null;

    final table = _db.getTableContextSync(_tableName) ??
        await _db.getTableContext(_tableName);
    // Skip when promote dual-write is active (field remap required).
    if (_db.migrationManager?.getPromoteRuntime(table.tableUid) != null) {
      return null;
    }

    final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
    if (effectiveLimit <= 0) return null;

    // Exact topK -- same ANN cost as db.vectorSearch(topK).
    // hasMore is inferred from a full page (rare false-positive when corpus
    // size equals topK exactly).
    final vecResults = await vim.vectorSearch(
      table: table,
      fieldName: pure.field,
      queryVector: pure.vector,
      topK: effectiveLimit,
      searchDepth: pure.searchDepth,
      distanceThreshold: pure.distanceThreshold,
      minScore: pure.minScore,
      consistency: pure.consistency,
    );

    final hasMore = vecResults.length >= effectiveLimit;
    final page = vecResults;

    if (page.isEmpty) {
      stopwatch.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        count: 0,
        isProjected: true,
        executionTimeMs: stopwatch.elapsedMilliseconds,
      );
    }

    final pkField = table.schema.primaryKey;
    final selected = _selectedFields;
    final bool pkOnly =
        selected != null && selected.length == 1 && selected.first == pkField;
    // No select / PK-only -- final shape; other selects remap in post-process.
    final bool projected = selected == null || selected.isEmpty || pkOnly;

    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];
    final fieldName = pure.field;

    if (pkOnly) {
      for (final cand in page) {
        records.add(<String, dynamic>{pkField: cand.primaryKey});
        entries.add(RetrievalEntry(
          score: cand.score,
          channel: RetrievalChannel.vector,
          rawScore: cand.rawScore,
          meta: {
            'distance': cand.distance,
            'field': fieldName,
          },
        ));
      }
    } else {
      final pks = [for (final c in page) c.primaryKey];
      final recordsMap =
          _db.tableDataManager.queryRecordsMapBatchSync(table, pks) ??
              await _db.tableDataManager.queryRecordsMapBatch(table, pks);
      for (final cand in page) {
        final rec = recordsMap[cand.primaryKey];
        if (rec == null) continue;
        records.add(rec);
        entries.add(RetrievalEntry(
          score: cand.score,
          channel: RetrievalChannel.vector,
          rawScore: cand.rawScore,
          meta: {
            'distance': cand.distance,
            'field': fieldName,
          },
        ));
      }
    }

    stopwatch.stop();
    return ExecuteResult(
      records: records,
      retrieval: RetrievalContext(
        entries: entries,
        fusionMethod: null,
      ),
      hasMore: hasMore,
      count: records.length,
      isProjected: projected,
      executionTimeMs: stopwatch.elapsedMilliseconds,
    );
  }

  /// Pure [matchText] retrieval path -- direct call to [WmbpIndexManager.searchTextSync],
  /// bypassing QueryExecutor planning / lock / tree walk overhead.
  Future<ExecuteResult?> _executePureMatchText(
    ({
      String field,
      TextQuery query,
      TextMatchOperator operator,
      double weight,
      double? minScore,
    }) pure,
  ) async {
    final stopwatch = Stopwatch()..start();
    final manager = _db.wmbpIndexManager;
    if (manager == null) return null;

    final table = _db.getTableContextSync(_tableName) ??
        await _db.getTableContext(_tableName);
    // Skip when promote dual-write is active (field remap required).
    if (_db.migrationManager?.getPromoteRuntime(table.tableUid) != null) {
      return null;
    }

    final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
    if (effectiveLimit <= 0) return null;

    final hits = manager.searchTextSync(
          table: table,
          fieldName: pure.field,
          query: pure.query,
          topK: effectiveLimit,
          operator: pure.operator,
        ) ??
        await manager.searchText(
          table: table,
          fieldName: pure.field,
          query: pure.query,
          topK: effectiveLimit,
          operator: pure.operator,
        );

    var candidates = hits;
    if (pure.minScore != null) {
      final minScore = pure.minScore!;
      candidates = [
        for (final hit in candidates)
          if (WmbpScore.relevanceFromRaw(
                  WmbpScore.textRawScore(hit.rawUnits)) >=
              minScore)
            hit
      ];
    }

    final hasMore = candidates.length >= effectiveLimit;
    final page = candidates;

    if (page.isEmpty) {
      stopwatch.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        count: 0,
        isProjected: true,
        executionTimeMs: stopwatch.elapsedMilliseconds,
      );
    }

    final selected = _selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !_hasComplexProjection;
    final bool projected = fullRecord || pkOnly || simpleSelect;

    final fieldName = pure.field;
    final fieldMeta =
        _pureTextFieldMetaCache[fieldName] ??= {'field': fieldName};

    if (pkOnly) {
      final records = <Map<String, dynamic>>[];
      final entries = <RetrievalEntry>[];
      for (final hit in page) {
        records.add(<String, dynamic>{pkField: hit.primaryKey});
        final raw = WmbpScore.textRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpScore.relevanceFromRaw(raw),
          channel: RetrievalChannel.text,
          rawScore: raw,
          meta: fieldMeta,
        ));
      }
      stopwatch.stop();
      return ExecuteResult(
        records: records,
        retrieval: RetrievalContext(
          entries: entries,
          fusionMethod: null,
        ),
        hasMore: hasMore,
        count: records.length,
        isProjected: projected,
        executionTimeMs: stopwatch.elapsedMilliseconds,
      );
    }

    final pks = [for (final c in page) c.primaryKey];
    final recordsMap =
        _db.tableDataManager.queryRecordsMapBatchSync(table, pks) ??
            await _db.tableDataManager.queryRecordsMapBatch(table, pks);

    return _materializePureTextRecords(
      page: page,
      recordsMap: recordsMap,
      hasMore: hasMore,
      simpleSelect: simpleSelect,
      projected: projected,
      selected: selected,
      fieldMeta: fieldMeta,
      stopwatch: stopwatch,
    );
  }

  /// Pure synchronous fast-path for in-memory WMBP queries.
  ///
  /// Resolves entirely synchronously when WMBP index caches and requested table
  /// records are resident in memory (no Future / microtask hop). If WMBP hits are
  /// computed synchronously but a record misses in memory, binds an async record-fetch
  /// task to [_future] so the escalated execution does not re-run WMBP or
  /// repeat minScore filtering.
  QueryResult<Map<String, dynamic>>? _tryExecutePureMatchTextSync(
    ({
      String field,
      TextQuery query,
      TextMatchOperator operator,
      double weight,
      double? minScore,
    }) pure,
  ) {
    final stopwatch = Stopwatch()..start();
    if (!_db.isInitialized) return null;
    if (_extraAggregations.isNotEmpty ||
        (_aggregations != null && _aggregations!.isNotEmpty) ||
        (_pendingForeignKeyJoins != null &&
            _pendingForeignKeyJoins!.isNotEmpty)) {
      return null;
    }
    final manager = _db.wmbpIndexManager;
    if (manager == null) return null;

    final table = _db.getTableContextSync(_tableName);
    if (table == null) return null;
    if (_db.migrationManager?.getPromoteRuntime(table.tableUid) != null) {
      return null;
    }

    final selected = _selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !_hasComplexProjection;
    if (!pkOnly && !fullRecord && !simpleSelect) return null;

    final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
    if (effectiveLimit <= 0) return null;

    final hits = manager.searchTextSync(
      table: table,
      fieldName: pure.field,
      query: pure.query,
      topK: effectiveLimit,
      operator: pure.operator,
    );
    if (hits == null) return null;

    var candidates = hits;
    if (pure.minScore != null) {
      final minScore = pure.minScore!;
      candidates = [
        for (final hit in candidates)
          if (WmbpScore.relevanceFromRaw(
                  WmbpScore.textRawScore(hit.rawUnits)) >=
              minScore)
            hit
      ];
    }

    final hasMore = candidates.length >= effectiveLimit;
    final page = candidates;
    final int pageLen = page.length;
    final fieldName = pure.field;
    final fieldMeta =
        _pureTextFieldMetaCache[fieldName] ??= {'field': fieldName};

    if (pageLen == 0) {
      stopwatch.stop();
      return _buildQueryResult(
        ExecuteResult(
          records: const [],
          retrieval: const RetrievalContext(
            entries: [],
            fusionMethod: null,
          ),
          count: 0,
          isProjected: true,
          executionTimeMs: stopwatch.elapsedMilliseconds,
        ),
      );
    }

    if (pkOnly) {
      final records = List<Map<String, dynamic>>.generate(
        pageLen,
        (i) => <String, dynamic>{pkField: page[i].primaryKey},
        growable: false,
      );
      final entries = List<RetrievalEntry>.generate(
        pageLen,
        (i) {
          final hit = page[i];
          final raw = WmbpScore.textRawScore(hit.rawUnits);
          return RetrievalEntry(
            score: WmbpScore.relevanceFromRaw(raw),
            channel: RetrievalChannel.text,
            rawScore: raw,
            meta: fieldMeta,
          );
        },
        growable: false,
      );
      stopwatch.stop();
      return _buildQueryResult(
        ExecuteResult(
          records: records,
          retrieval: RetrievalContext(
            entries: entries,
            fusionMethod: null,
          ),
          hasMore: hasMore,
          count: records.length,
          isProjected: true,
          executionTimeMs: stopwatch.elapsedMilliseconds,
        ),
      );
    }

    final pks = [for (final c in page) c.primaryKey];
    final recordsMap =
        _db.tableDataManager.queryRecordsMapBatchSync(table, pks);
    if (recordsMap == null) {
      _future = _completePureTextRecordsAsync(
        table: table,
        page: page,
        pks: pks,
        hasMore: hasMore,
        simpleSelect: simpleSelect,
        projected: true,
        selected: selected,
        fieldMeta: fieldMeta,
        stopwatch: stopwatch,
      );
      return null;
    }

    return _buildQueryResult(
      _materializePureTextRecords(
        page: page,
        recordsMap: recordsMap,
        hasMore: hasMore,
        simpleSelect: simpleSelect,
        projected: true,
        selected: selected,
        fieldMeta: fieldMeta,
        stopwatch: stopwatch,
      ),
    );
  }

  Future<ExecuteResult> _completePureTextRecordsAsync({
    required TableContext table,
    required List<WmbpHit> page,
    required List<String> pks,
    required bool hasMore,
    required bool simpleSelect,
    required bool projected,
    required List<String>? selected,
    required Map<String, dynamic> fieldMeta,
    required Stopwatch stopwatch,
  }) async {
    final recordsMap =
        await _db.tableDataManager.queryRecordsMapBatch(table, pks);
    return _materializePureTextRecords(
      page: page,
      recordsMap: recordsMap,
      hasMore: hasMore,
      simpleSelect: simpleSelect,
      projected: projected,
      selected: selected,
      fieldMeta: fieldMeta,
      stopwatch: stopwatch,
    );
  }

  ExecuteResult _materializePureTextRecords({
    required List<WmbpHit> page,
    required Map<String, Map<String, dynamic>> recordsMap,
    required bool hasMore,
    required bool simpleSelect,
    required bool projected,
    required List<String>? selected,
    required Map<String, dynamic> fieldMeta,
    required Stopwatch stopwatch,
  }) {
    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];
    final pageLen = page.length;
    final selectedCount = selected?.length ?? 0;
    for (int i = 0; i < pageLen; i++) {
      final hit = page[i];
      final rec = recordsMap[hit.primaryKey];
      if (rec == null) continue;
      if (simpleSelect && selected != null) {
        final projectedRecord = <String, dynamic>{};
        for (int j = 0; j < selectedCount; j++) {
          final f = selected[j];
          final val = rec[f];
          if (val != null) {
            projectedRecord[f] = val;
          } else if (rec.containsKey(f)) {
            projectedRecord[f] = null;
          }
        }
        records.add(projectedRecord);
      } else {
        records.add(rec);
      }
      final raw = WmbpScore.textRawScore(hit.rawUnits);
      entries.add(RetrievalEntry(
        score: WmbpScore.relevanceFromRaw(raw),
        channel: RetrievalChannel.text,
        rawScore: raw,
        meta: fieldMeta,
      ));
    }
    stopwatch.stop();
    return ExecuteResult(
      records: records,
      retrieval: RetrievalContext(
        entries: entries,
        fusionMethod: null,
      ),
      hasMore: hasMore,
      count: records.length,
      isProjected: projected,
      executionTimeMs: stopwatch.elapsedMilliseconds,
    );
  }

  /// Pure [matchSparse] retrieval path - sync-first via [searchSparseSync].
  Future<ExecuteResult?> _executePureMatchSparse(
    ({
      String field,
      SparseVectorData query,
      double weight,
      double? minScore,
    }) pure,
  ) async {
    final stopwatch = Stopwatch()..start();
    final manager = _db.wmbpIndexManager;
    if (manager == null) return null;

    final table = _db.getTableContextSync(_tableName) ??
        await _db.getTableContext(_tableName);
    if (_db.migrationManager?.getPromoteRuntime(table.tableUid) != null) {
      return null;
    }

    final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
    if (effectiveLimit <= 0) return null;

    final hits = manager.searchSparseSync(
          table: table,
          fieldName: pure.field,
          query: pure.query,
          topK: effectiveLimit,
        ) ??
        await manager.searchSparse(
          table: table,
          fieldName: pure.field,
          query: pure.query,
          topK: effectiveLimit,
        );

    var candidates = hits;
    if (pure.minScore != null) {
      final minScore = pure.minScore!;
      candidates = [
        for (final hit in candidates)
          if (WmbpScore.relevanceFromRaw(
                  WmbpScore.sparseRawScore(hit.rawUnits)) >=
              minScore)
            hit
      ];
    }

    final hasMore = candidates.length >= effectiveLimit;
    final page = candidates;

    if (page.isEmpty) {
      stopwatch.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        count: 0,
        isProjected: true,
        executionTimeMs: stopwatch.elapsedMilliseconds,
      );
    }

    final selected = _selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !_hasComplexProjection;
    final bool projected = fullRecord || pkOnly || simpleSelect;

    final fieldName = pure.field;
    final fieldMeta =
        _pureSparseFieldMetaCache[fieldName] ??= {'field': fieldName};

    if (pkOnly) {
      final records = <Map<String, dynamic>>[];
      final entries = <RetrievalEntry>[];
      for (final hit in page) {
        records.add(<String, dynamic>{pkField: hit.primaryKey});
        final raw = WmbpScore.sparseRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpScore.relevanceFromRaw(raw),
          channel: RetrievalChannel.sparse,
          rawScore: raw,
          meta: fieldMeta,
        ));
      }
      stopwatch.stop();
      return ExecuteResult(
        records: records,
        retrieval: RetrievalContext(
          entries: entries,
          fusionMethod: null,
        ),
        hasMore: hasMore,
        count: records.length,
        isProjected: projected,
        executionTimeMs: stopwatch.elapsedMilliseconds,
      );
    }

    final pks = [for (final hit in page) hit.primaryKey];
    final recordsMap =
        _db.tableDataManager.queryRecordsMapBatchSync(table, pks) ??
            await _db.tableDataManager.queryRecordsMapBatch(table, pks);
    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];
    for (final hit in page) {
      final rec = recordsMap[hit.primaryKey];
      if (rec == null) continue;
      if (simpleSelect) {
        final projectedRec = <String, dynamic>{};
        for (final f in selected) {
          if (rec.containsKey(f)) projectedRec[f] = rec[f];
        }
        records.add(projectedRec);
      } else {
        records.add(rec);
      }
      final raw = WmbpScore.sparseRawScore(hit.rawUnits);
      entries.add(RetrievalEntry(
        score: WmbpScore.relevanceFromRaw(raw),
        channel: RetrievalChannel.sparse,
        rawScore: raw,
        meta: fieldMeta,
      ));
    }
    stopwatch.stop();
    return ExecuteResult(
      records: records,
      retrieval: RetrievalContext(
        entries: entries,
        fusionMethod: null,
      ),
      hasMore: hasMore,
      count: records.length,
      isProjected: projected,
      executionTimeMs: stopwatch.elapsedMilliseconds,
    );
  }

  QueryResult<Map<String, dynamic>>? _tryExecutePureMatchSparseSync(
    ({
      String field,
      SparseVectorData query,
      double weight,
      double? minScore,
    }) pure,
  ) {
    final stopwatch = Stopwatch()..start();
    if (!_db.isInitialized) return null;
    if (_extraAggregations.isNotEmpty ||
        (_aggregations != null && _aggregations!.isNotEmpty) ||
        (_pendingForeignKeyJoins != null &&
            _pendingForeignKeyJoins!.isNotEmpty)) {
      return null;
    }
    final manager = _db.wmbpIndexManager;
    if (manager == null) return null;

    final table = _db.getTableContextSync(_tableName);
    if (table == null) return null;
    if (_db.migrationManager?.getPromoteRuntime(table.tableUid) != null) {
      return null;
    }

    final selected = _selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !_hasComplexProjection;
    if (!pkOnly && !fullRecord && !simpleSelect) return null;

    final effectiveLimit = _limit ?? _db.config.defaultQueryLimit;
    if (effectiveLimit <= 0) return null;

    final hits = manager.searchSparseSync(
      table: table,
      fieldName: pure.field,
      query: pure.query,
      topK: effectiveLimit,
    );
    if (hits == null) return null;

    var candidates = hits;
    if (pure.minScore != null) {
      final minScore = pure.minScore!;
      candidates = [
        for (final hit in candidates)
          if (WmbpScore.relevanceFromRaw(
                  WmbpScore.sparseRawScore(hit.rawUnits)) >=
              minScore)
            hit
      ];
    }

    final hasMore = candidates.length >= effectiveLimit;
    final page = candidates;
    final fieldName = pure.field;
    final fieldMeta =
        _pureSparseFieldMetaCache[fieldName] ??= {'field': fieldName};

    if (page.isEmpty) {
      stopwatch.stop();
      return _buildQueryResult(
        ExecuteResult(
          records: const [],
          retrieval: const RetrievalContext(
            entries: [],
            fusionMethod: null,
          ),
          count: 0,
          isProjected: true,
          executionTimeMs: stopwatch.elapsedMilliseconds,
        ),
      );
    }

    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];
    if (pkOnly) {
      for (final hit in page) {
        records.add(<String, dynamic>{pkField: hit.primaryKey});
        final raw = WmbpScore.sparseRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpScore.relevanceFromRaw(raw),
          channel: RetrievalChannel.sparse,
          rawScore: raw,
          meta: fieldMeta,
        ));
      }
    } else {
      final pks = [for (final hit in page) hit.primaryKey];
      final recordsMap =
          _db.tableDataManager.queryRecordsMapBatchSync(table, pks);
      if (recordsMap == null) return null;
      for (final hit in page) {
        final rec = recordsMap[hit.primaryKey];
        if (rec == null) continue;
        if (simpleSelect) {
          final projectedRec = <String, dynamic>{};
          for (final f in selected) {
            if (rec.containsKey(f)) projectedRec[f] = rec[f];
          }
          records.add(projectedRec);
        } else {
          records.add(rec);
        }
        final raw = WmbpScore.sparseRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpScore.relevanceFromRaw(raw),
          channel: RetrievalChannel.sparse,
          rawScore: raw,
          meta: fieldMeta,
        ));
      }
    }
    stopwatch.stop();
    return _buildQueryResult(
      ExecuteResult(
        records: records,
        retrieval: RetrievalContext(
          entries: entries,
          fusionMethod: null,
        ),
        hasMore: hasMore,
        count: records.length,
        isProjected: true,
        executionTimeMs: stopwatch.elapsedMilliseconds,
      ),
    );
  }

  /// Get field alias, support "field as alias" or "table.field as alias" format
  /// Support any case format of AS keyword
  String _getFieldAlias(String field) {
    // Use regular expression to match AS keyword case-insensitively
    if (_asPattern.hasMatch(field)) {
      final parts = field.split(_asPattern);
      if (parts.length > 1) {
        final alias = parts[1].trim();
        // Validate alias format, only allow letters, numbers, and underscores
        if (!RegExp(r'^[a-zA-Z0-9_]+$').hasMatch(alias)) {
          throw DbException([
            InvalidArgumentStatus(
              type: ResultType.devInvalidQueryFieldAlias,
              message: 'Invalid alias format: $alias',
              parameterName: 'alias',
              passedValue: alias,
            ),
          ]);
        }
        return alias;
      }
    }

    // If the field contains a table name, return the field part as the default alias
    if (field.contains('.')) {
      return field.split('.')[1];
    }

    return field;
  }

  /// Resolve pending foreign key joins by looking up foreign key relationships
  Future<void> _resolveForeignKeyJoins() async {
    if (_pendingForeignKeyJoins == null || _pendingForeignKeyJoins!.isEmpty) {
      return;
    }

    // Get current table schema
    final currentSchema =
        await _db.tableMetaManager?.getTableSchemaByName(TableName(_tableName));
    if (currentSchema == null) {
      throw DbException([
        SchemaValidationStatus(
          type: ResultType.devTableNotFound,
          message: 'Current table $_tableName does not exist',
          tableName: _tableName,
        ),
      ]);
    }

    for (final pendingJoin in _pendingForeignKeyJoins!) {
      final tableName = pendingJoin.tableName;
      final type = pendingJoin.type;

      // Get target table schema (async existence check)
      final targetSchema = await _db.tableMetaManager
          ?.getTableSchemaByName(TableName(tableName));
      if (targetSchema == null) {
        throw DbException([
          SchemaValidationStatus(
            type: ResultType.devTableNotFound,
            message: 'Target table $tableName does not exist',
            tableName: tableName,
          ),
        ]);
      }

      // Try to find foreign key from current table to target table
      ForeignKeySchema? fk;
      for (final foreignKey in currentSchema.foreignKeys) {
        if (foreignKey.referencedTable == tableName && foreignKey.enabled) {
          fk = foreignKey;
          break;
        }
      }

      // If not found, try reverse: find foreign key from target table to current table
      if (fk == null) {
        for (final foreignKey in targetSchema.foreignKeys) {
          if (foreignKey.referencedTable == _tableName && foreignKey.enabled) {
            // Reverse the relationship
            // Current table is referenced by target table
            // So we join: current_table.pk = target_table.fk
            if (foreignKey.fields.length == 1 &&
                foreignKey.referencedFields.length == 1) {
              (_joins ??= []).add(JoinClause(
                type: type,
                table: tableName,
                firstKey: '$_tableName.${foreignKey.referencedFields.first}',
                operator: '=',
                secondKey: '$tableName.${foreignKey.fields.first}',
              ));
              continue;
            }
          }
        }

        // If still not found, throw error
        if (fk == null) {
          throw DbException([
            InvalidArgumentStatus(
              type: ResultType.devInvalidQueryForeignKeyJoin,
              message:
                  'No foreign key relationship found between $_tableName and $tableName. '
                  'Please use manual join() method instead.',
              parameterName: 'joinWithForeignKey',
              passedValue: tableName,
            ),
          ]);
        }
      }

      // Found foreign key from current table to target table
      // Join: current_table.fk = target_table.pk
      if (fk.fields.length == 1 && fk.referencedFields.length == 1) {
        // Simple foreign key: single field join
        (_joins ??= []).add(JoinClause(
          type: type,
          table: tableName,
          firstKey: '$_tableName.${fk.fields.first}',
          operator: '=',
          secondKey: '$tableName.${fk.referencedFields.first}',
        ));
      } else {
        // Composite foreign key: join on first field pair
        // Additional field pairs need to be added as WHERE conditions
        // This is a limitation of the current JoinClause design
        if (fk.fields.isNotEmpty && fk.referencedFields.isNotEmpty) {
          (_joins ??= []).add(JoinClause(
            type: type,
            table: tableName,
            firstKey: '$_tableName.${fk.fields.first}',
            operator: '=',
            secondKey: '$tableName.${fk.referencedFields.first}',
          ));

          // Add additional field pairs as WHERE conditions for composite foreign keys
          // This ensures all fields in the composite key are matched
          for (int i = 1;
              i < fk.fields.length && i < fk.referencedFields.length;
              i++) {
            queryCondition.where(
              '$_tableName.${fk.fields[i]}',
              '=',
              '$tableName.${fk.referencedFields[i]}',
            );
          }
        }
      }
    }

    // Clear pending joins after resolution
    _pendingForeignKeyJoins = null;
  }
}

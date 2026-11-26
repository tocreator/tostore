import 'dart:math';

import '../../interface/retrieval_executor_port.dart';
import '../../model/join_clause.dart';
import '../../model/query_aggregation.dart';
import '../../model/query_result.dart';
import '../../model/read_consistency.dart';
import '../../model/sparse_vector_data.dart';
import '../../model/table_context.dart';
import '../../model/table_identity.dart';
import '../../model/table_schema.dart';
import '../../model/text_query.dart';
import '../../model/wmbp_hit.dart';
import '../compute/yield_controller.dart';
import '../engine/data_store_impl.dart';
import '../maintenance/promote_primary_key.dart';
import 'query_condition.dart';
import 'query_executor.dart';
import 'value_matcher.dart';

/// Optional retrieval orchestration and multi-way hybrid fusion executor.
///
/// Instantiated only when at least one retrieval module ([ToStoreModules.vector]
/// or [ToStoreModules.textSparse]) is enabled, allowing [ToStoreModules.core] to
/// tree-shake all retrieval & fusion code in Dart AOT builds.
class HybridRetrievalExecutor implements RetrievalExecutorPort {
  final DataStoreImpl _dataStore;

  static final Map<String, Map<String, dynamic>> _pureTextFieldMetaCache =
      <String, Map<String, dynamic>>{};
  static final Map<String, Map<String, dynamic>> _pureSparseFieldMetaCache =
      <String, Map<String, dynamic>>{};

  HybridRetrievalExecutor(this._dataStore);

  @override
  Future<ExecuteResult> executeRetrievalQuery(
    TableContext table, {
    required QueryExecutor queryExecutor,
    QueryCondition? condition,
    List<String>? orderBy,
    int? limit,
    int? offset,
    String? cursor,
    List<JoinClause>? joins,
    bool onlyCount = false,
    List<QueryAggregation>? aggregations,
    List<String>? groupBy,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    RetrievalFusionMethod? fusionMethod,
  }) async {
    final tableName = table.tableName;
    final schema = table.schema;
    final schemaMgr = _dataStore.tableMetaManager!;

    // Pure single-vector / text / sparse fast paths: skip normalize/build/shape analysis.
    if (promoteDesc == null &&
        condition != null &&
        (joins == null || joins.isEmpty) &&
        (orderBy == null || orderBy.isEmpty) &&
        !onlyCount &&
        (aggregations == null || aggregations.isEmpty) &&
        (groupBy == null || groupBy.isEmpty) &&
        (cursor == null || cursor.isEmpty)) {
      final pure = condition.tryExtractPureVectorMatch();
      if (pure != null) {
        final stopwatch = Stopwatch()..start();
        return _executeSingleVectorRetrieval(
          table,
          spec: _VectorMatchSpec(
            field: pure.field,
            vector: pure.vector,
            weight: pure.weight,
            searchDepth: pure.searchDepth,
            distanceThreshold: pure.distanceThreshold,
            minScore: pure.minScore,
            consistency: pure.consistency,
          ),
          effectiveLimit: limit ?? _dataStore.config.defaultQueryLimit,
          effectiveOffset: offset ?? 0,
          readFromFileOnly: readFromFileOnly,
          promoteDesc: null,
          applyPromoteResultTransform: applyPromoteResultTransform,
          selectedFields: selectedFields,
          stopwatch: stopwatch,
        );
      }

      final pureText = condition.tryExtractPureTextMatch();
      if (pureText != null) {
        final stopwatch = Stopwatch()..start();
        return _executeSingleWmbpRetrieval(
          table,
          text: _TextMatchSpec(
            field: pureText.field,
            query: pureText.query,
            operator: pureText.operator,
            weight: pureText.weight,
            minScore: pureText.minScore,
          ),
          effectiveLimit: limit ?? _dataStore.config.defaultQueryLimit,
          effectiveOffset: offset ?? 0,
          readFromFileOnly: readFromFileOnly,
          promoteDesc: null,
          applyPromoteResultTransform: applyPromoteResultTransform,
          selectedFields: selectedFields,
          stopwatch: stopwatch,
        );
      }

      final pureSparse = condition.tryExtractPureSparseMatch();
      if (pureSparse != null) {
        final stopwatch = Stopwatch()..start();
        return _executeSingleWmbpRetrieval(
          table,
          sparse: _SparseMatchSpec(
            field: pureSparse.field,
            query: pureSparse.query,
            weight: pureSparse.weight,
            minScore: pureSparse.minScore,
          ),
          effectiveLimit: limit ?? _dataStore.config.defaultQueryLimit,
          effectiveOffset: offset ?? 0,
          readFromFileOnly: readFromFileOnly,
          promoteDesc: null,
          applyPromoteResultTransform: applyPromoteResultTransform,
          selectedFields: selectedFields,
          stopwatch: stopwatch,
        );
      }

      // Single retrieval + structured filters: skip build/analyze/fromMap.
      final filtered = condition.tryExtractSingleRetrievalWithFilter();
      if (filtered != null) {
        final schemas = <String, TableSchema>{tableName: schema};
        filtered.filter.normalize(schemas, tableName);
        final effectiveLimit = limit ?? _dataStore.config.defaultQueryLimit;
        final effectiveOffset = offset ?? 0;
        final stopwatch = Stopwatch()..start();
        final v = filtered.vector;
        if (v != null) {
          return _executeVectorWithFilterRetrieval(
            table,
            spec: _VectorMatchSpec(
              field: v.field,
              vector: v.vector,
              weight: v.weight,
              searchDepth: v.searchDepth,
              distanceThreshold: v.distanceThreshold,
              minScore: v.minScore,
              consistency: v.consistency,
            ),
            filterCondition: filtered.filter,
            effectiveLimit: effectiveLimit,
            effectiveOffset: effectiveOffset,
            readFromFileOnly: readFromFileOnly,
            promoteDesc: null,
            applyPromoteResultTransform: applyPromoteResultTransform,
            selectedFields: selectedFields,
            stopwatch: stopwatch,
          );
        }
        final t = filtered.text;
        if (t != null) {
          return _executeSingleWmbpRetrieval(
            table,
            text: _TextMatchSpec(
              field: t.field,
              query: t.query,
              operator: t.operator,
              weight: t.weight,
              minScore: t.minScore,
            ),
            filterCondition: filtered.filter,
            effectiveLimit: effectiveLimit,
            effectiveOffset: effectiveOffset,
            readFromFileOnly: readFromFileOnly,
            promoteDesc: null,
            applyPromoteResultTransform: applyPromoteResultTransform,
            selectedFields: selectedFields,
            stopwatch: stopwatch,
          );
        }
        final s = filtered.sparse;
        if (s != null) {
          return _executeSingleWmbpRetrieval(
            table,
            sparse: _SparseMatchSpec(
              field: s.field,
              query: s.query,
              weight: s.weight,
              minScore: s.minScore,
            ),
            filterCondition: filtered.filter,
            effectiveLimit: effectiveLimit,
            effectiveOffset: effectiveOffset,
            readFromFileOnly: readFromFileOnly,
            promoteDesc: null,
            applyPromoteResultTransform: applyPromoteResultTransform,
            selectedFields: selectedFields,
            stopwatch: stopwatch,
          );
        }
      }
    }

    var effectiveOrderBy = orderBy;
    if (promoteDesc != null) {
      if (condition != null && !condition.isEmpty) {
        remapPromoteConditionNewToOld(condition, promoteDesc);
      }
      effectiveOrderBy = remapPromoteOrderByNewToOld(orderBy, promoteDesc);
    }

    final schemas = <String, TableSchema>{tableName: schema};
    if (condition != null && !condition.isEmpty) {
      if (joins != null && joins.isNotEmpty) {
        for (final join in joins) {
          final joinSchema =
              await schemaMgr.getTableSchemaByName(TableName(join.table));
          if (joinSchema != null) {
            schemas[join.table] = joinSchema;
          }
        }
      }
      condition.normalize(schemas, tableName);
    }

    Map<String, dynamic>? where = condition?.build();
    if (where != null &&
        where.isNotEmpty &&
        joins != null &&
        joins.isNotEmpty) {
      where = queryExecutor.prefixMainTableForJoinWhere(table, where);
    }

    return await _executeHybridRetrieval(
      table,
      queryExecutor: queryExecutor,
      condition: condition ?? QueryCondition(),
      where: where ?? const {},
      orderBy: effectiveOrderBy,
      limit: limit,
      offset: offset,
      readFromFileOnly: readFromFileOnly,
      promoteDesc: promoteDesc,
      applyPromoteResultTransform: applyPromoteResultTransform,
      selectedFields: selectedFields,
      fusionMethod: fusionMethod,
    );
  }

  @override
  Future<ExecuteResult?> executePureMatchVector({
    required String tableName,
    required PureVectorMatchInput pure,
    List<String>? selectedFields,
    int? limit,
  }) async {
    final stopwatch = Stopwatch()..start();
    final vim = _dataStore.vectorIndexManager;
    if (vim == null) return null;

    final table = _dataStore.getTableContextSync(tableName) ??
        await _dataStore.getTableContext(tableName);
    if (_dataStore.migrationManager?.getPromoteRuntime(table.tableUid) !=
        null) {
      return null;
    }

    final effectiveLimit = limit ?? _dataStore.config.defaultQueryLimit;
    if (effectiveLimit <= 0) return null;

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
    final selected = selectedFields;
    final bool pkOnly =
        selected != null && selected.length == 1 && selected.first == pkField;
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
      final recordsMap = _dataStore.tableDataManager
              .queryRecordsMapBatchSync(table, pks) ??
          await _dataStore.tableDataManager.queryRecordsMapBatch(table, pks);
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

  @override
  Future<ExecuteResult?> executePureMatchText({
    required String tableName,
    required PureTextMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
  }) async {
    final stopwatch = Stopwatch()..start();
    final manager = _dataStore.wmbpIndexManager;
    if (manager == null) return null;

    final table = _dataStore.getTableContextSync(tableName) ??
        await _dataStore.getTableContext(tableName);
    if (_dataStore.migrationManager?.getPromoteRuntime(table.tableUid) !=
        null) {
      return null;
    }

    final effectiveLimit = limit ?? _dataStore.config.defaultQueryLimit;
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
          if (WmbpPublicScore.relevanceFromRaw(
                  WmbpPublicScore.textRawScore(hit.rawUnits)) >=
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

    final selected = selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !hasComplexProjection;
    final bool projected = fullRecord || pkOnly || simpleSelect;

    final fieldName = pure.field;
    final fieldMeta =
        _pureTextFieldMetaCache[fieldName] ??= {'field': fieldName};

    if (pkOnly) {
      final records = <Map<String, dynamic>>[];
      final entries = <RetrievalEntry>[];
      for (final hit in page) {
        records.add(<String, dynamic>{pkField: hit.primaryKey});
        final raw = WmbpPublicScore.textRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpPublicScore.relevanceFromRaw(raw),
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
        _dataStore.tableDataManager.queryRecordsMapBatchSync(table, pks) ??
            await _dataStore.tableDataManager.queryRecordsMapBatch(table, pks);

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

  @override
  PureSyncRetrievalOutcome? tryExecutePureMatchTextSync({
    required String tableName,
    required PureTextMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
    required bool hasAggregationsOrJoins,
  }) {
    final stopwatch = Stopwatch()..start();
    if (!_dataStore.isInitialized) return null;
    if (hasAggregationsOrJoins) return null;
    final manager = _dataStore.wmbpIndexManager;
    if (manager == null) return null;

    final table = _dataStore.getTableContextSync(tableName);
    if (table == null) return null;
    if (_dataStore.migrationManager?.getPromoteRuntime(table.tableUid) !=
        null) {
      return null;
    }

    final selected = selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !hasComplexProjection;
    if (!pkOnly && !fullRecord && !simpleSelect) return null;

    final effectiveLimit = limit ?? _dataStore.config.defaultQueryLimit;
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
          if (WmbpPublicScore.relevanceFromRaw(
                  WmbpPublicScore.textRawScore(hit.rawUnits)) >=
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
      return (
        syncResult: ExecuteResult(
          records: const [],
          retrieval: const RetrievalContext(
            entries: [],
            fusionMethod: null,
          ),
          count: 0,
          isProjected: true,
          executionTimeMs: stopwatch.elapsedMilliseconds,
        ),
        asyncFallback: null,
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
          final raw = WmbpPublicScore.textRawScore(hit.rawUnits);
          return RetrievalEntry(
            score: WmbpPublicScore.relevanceFromRaw(raw),
            channel: RetrievalChannel.text,
            rawScore: raw,
            meta: fieldMeta,
          );
        },
        growable: false,
      );
      stopwatch.stop();
      return (
        syncResult: ExecuteResult(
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
        asyncFallback: null,
      );
    }

    final pks = [for (final c in page) c.primaryKey];
    final recordsMap =
        _dataStore.tableDataManager.queryRecordsMapBatchSync(table, pks);
    if (recordsMap == null) {
      return (
        syncResult: null,
        asyncFallback: _completePureTextRecordsAsync(
          table: table,
          page: page,
          pks: pks,
          hasMore: hasMore,
          simpleSelect: simpleSelect,
          projected: true,
          selected: selected,
          fieldMeta: fieldMeta,
          stopwatch: stopwatch,
        ),
      );
    }

    return (
      syncResult: _materializePureTextRecords(
        page: page,
        recordsMap: recordsMap,
        hasMore: hasMore,
        simpleSelect: simpleSelect,
        projected: true,
        selected: selected,
        fieldMeta: fieldMeta,
        stopwatch: stopwatch,
      ),
      asyncFallback: null,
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
        await _dataStore.tableDataManager.queryRecordsMapBatch(table, pks);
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
      final raw = WmbpPublicScore.textRawScore(hit.rawUnits);
      entries.add(RetrievalEntry(
        score: WmbpPublicScore.relevanceFromRaw(raw),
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

  @override
  Future<ExecuteResult?> executePureMatchSparse({
    required String tableName,
    required PureSparseMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
  }) async {
    final stopwatch = Stopwatch()..start();
    final manager = _dataStore.wmbpIndexManager;
    if (manager == null) return null;

    final table = _dataStore.getTableContextSync(tableName) ??
        await _dataStore.getTableContext(tableName);
    if (_dataStore.migrationManager?.getPromoteRuntime(table.tableUid) !=
        null) {
      return null;
    }

    final effectiveLimit = limit ?? _dataStore.config.defaultQueryLimit;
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
          if (WmbpPublicScore.relevanceFromRaw(
                  WmbpPublicScore.sparseRawScore(hit.rawUnits)) >=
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

    final selected = selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !hasComplexProjection;
    final bool projected = fullRecord || pkOnly || simpleSelect;

    final fieldName = pure.field;
    final fieldMeta =
        _pureSparseFieldMetaCache[fieldName] ??= {'field': fieldName};

    if (pkOnly) {
      final records = <Map<String, dynamic>>[];
      final entries = <RetrievalEntry>[];
      for (final hit in page) {
        records.add(<String, dynamic>{pkField: hit.primaryKey});
        final raw = WmbpPublicScore.sparseRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpPublicScore.relevanceFromRaw(raw),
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
        _dataStore.tableDataManager.queryRecordsMapBatchSync(table, pks) ??
            await _dataStore.tableDataManager.queryRecordsMapBatch(table, pks);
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
      final raw = WmbpPublicScore.sparseRawScore(hit.rawUnits);
      entries.add(RetrievalEntry(
        score: WmbpPublicScore.relevanceFromRaw(raw),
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

  @override
  PureSyncRetrievalOutcome? tryExecutePureMatchSparseSync({
    required String tableName,
    required PureSparseMatchInput pure,
    List<String>? selectedFields,
    required bool hasComplexProjection,
    int? limit,
    required bool hasAggregationsOrJoins,
  }) {
    final stopwatch = Stopwatch()..start();
    if (!_dataStore.isInitialized) return null;
    if (hasAggregationsOrJoins) return null;
    final manager = _dataStore.wmbpIndexManager;
    if (manager == null) return null;

    final table = _dataStore.getTableContextSync(tableName);
    if (table == null) return null;
    if (_dataStore.migrationManager?.getPromoteRuntime(table.tableUid) !=
        null) {
      return null;
    }

    final selected = selectedFields;
    final bool fullRecord = selected == null || selected.isEmpty;
    final pkField = table.schema.primaryKey;
    final bool pkOnly =
        !fullRecord && selected.length == 1 && selected.first == pkField;
    final bool simpleSelect = !fullRecord && !pkOnly && !hasComplexProjection;
    if (!pkOnly && !fullRecord && !simpleSelect) return null;

    final effectiveLimit = limit ?? _dataStore.config.defaultQueryLimit;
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
          if (WmbpPublicScore.relevanceFromRaw(
                  WmbpPublicScore.sparseRawScore(hit.rawUnits)) >=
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
      return (
        syncResult: ExecuteResult(
          records: const [],
          retrieval: const RetrievalContext(
            entries: [],
            fusionMethod: null,
          ),
          count: 0,
          isProjected: true,
          executionTimeMs: stopwatch.elapsedMilliseconds,
        ),
        asyncFallback: null,
      );
    }

    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];
    if (pkOnly) {
      for (final hit in page) {
        records.add(<String, dynamic>{pkField: hit.primaryKey});
        final raw = WmbpPublicScore.sparseRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpPublicScore.relevanceFromRaw(raw),
          channel: RetrievalChannel.sparse,
          rawScore: raw,
          meta: fieldMeta,
        ));
      }
    } else {
      final pks = [for (final hit in page) hit.primaryKey];
      final recordsMap =
          _dataStore.tableDataManager.queryRecordsMapBatchSync(table, pks);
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
        final raw = WmbpPublicScore.sparseRawScore(hit.rawUnits);
        entries.add(RetrievalEntry(
          score: WmbpPublicScore.relevanceFromRaw(raw),
          channel: RetrievalChannel.sparse,
          rawScore: raw,
          meta: fieldMeta,
        ));
      }
    }
    stopwatch.stop();
    return (
      syncResult: ExecuteResult(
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
      asyncFallback: null,
    );
  }

  /// Hybrid retrieval and fusion execution entry point.
  Future<ExecuteResult> _executeSingleWmbpRetrieval(
    TableContext table, {
    _TextMatchSpec? text,
    _SparseMatchSpec? sparse,
    required int effectiveLimit,
    required int effectiveOffset,
    Map<String, dynamic>? structuredWhere,
    QueryCondition? filterCondition,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    Stopwatch? stopwatch,
  }) async {
    final manager = _dataStore.requireWmbpEngine(
      tableName: table.tableName,
      operation: text != null ? 'matchText' : 'matchSparse',
    );
    if (effectiveLimit <= 0) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        hasMore: false,
        hasPrev: effectiveOffset > 0,
        count: 0,
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }
    final QueryCondition? resolvedFilter = filterCondition ??
        ((structuredWhere != null && structuredWhere.isNotEmpty)
            ? QueryCondition.fromMap(structuredWhere)
            : null);
    final bool hasFilter = resolvedFilter != null && !resolvedFilter.isEmpty;
    final int need = effectiveOffset + effectiveLimit;
    final int candidateK = hasFilter
        ? max(need, min(need * 3, max(need + 64, 512)))
        : (effectiveOffset == 0 ? effectiveLimit : need + 1);
    final List<WmbpHit> found;
    final String field;
    final double? minScore;
    final RetrievalChannel channel;
    if (text != null) {
      field = text.field;
      minScore = text.minScore;
      channel = RetrievalChannel.text;
      final syncHits = manager.searchTextSync(
        table: table,
        fieldName: text.field,
        query: text.query,
        topK: candidateK,
        operator: text.operator,
      );
      found = syncHits ??
          await manager.searchText(
            table: table,
            fieldName: text.field,
            query: text.query,
            topK: candidateK,
            operator: text.operator,
          );
    } else {
      field = sparse!.field;
      minScore = sparse.minScore;
      channel = RetrievalChannel.sparse;
      found = await manager.searchSparse(
        table: table,
        fieldName: sparse.field,
        query: sparse.query,
        topK: candidateK,
      );
    }
    var candidates = found;
    if (minScore != null) {
      candidates = candidates
          .where((hit) => _wmbpPublicScore(channel, hit.rawUnits) >= minScore!)
          .toList();
    }
    if (!hasFilter) {
      final bool hasMore = effectiveOffset == 0
          ? candidates.length >= effectiveLimit
          : candidates.length > need;
      final int start =
          effectiveOffset == 0 ? 0 : min(effectiveOffset, candidates.length);
      final int end = effectiveOffset == 0
          ? min(candidates.length, effectiveLimit)
          : min(candidates.length, need);
      final page = start == 0 && end == candidates.length
          ? candidates
          : candidates.sublist(start, end);
      return _materializeWmbpPage(
        table,
        page: page,
        channel: channel,
        field: field,
        hasMore: hasMore,
        effectiveOffset: effectiveOffset,
        readFromFileOnly: readFromFileOnly,
        promoteDesc: promoteDesc,
        applyPromoteResultTransform: applyPromoteResultTransform,
        selectedFields: selectedFields,
        stopwatch: stopwatch,
      );
    }

    final matcher = ConditionRecordMatcher.prepare(
      resolvedFilter,
      {table.tableName.toString(): table.schema},
      table.tableName.toString(),
    );
    final recordsMap = candidates.isEmpty
        ? const <String, Map<String, dynamic>>{}
        : await _dataStore.tableDataManager.queryRecordsMapBatch(
            table,
            [for (final hit in candidates) hit.primaryKey],
            readFromFileOnly: readFromFileOnly,
          );
    final kept = <WmbpHit>[];
    for (final hit in candidates) {
      final rec = recordsMap[hit.primaryKey];
      if (rec != null && matcher.matches(rec)) kept.add(hit);
    }
    final bool hasMore = kept.length > need;
    final int start = min(effectiveOffset, kept.length);
    final int end = min(kept.length, need);
    final page = kept.sublist(start, end);
    return _materializeWmbpPage(
      table,
      page: page,
      channel: channel,
      field: field,
      hasMore: hasMore,
      effectiveOffset: effectiveOffset,
      readFromFileOnly: readFromFileOnly,
      promoteDesc: promoteDesc,
      applyPromoteResultTransform: applyPromoteResultTransform,
      selectedFields: selectedFields,
      stopwatch: stopwatch,
      knownRecords: recordsMap,
    );
  }

  Future<ExecuteResult> _materializeWmbpPage(
    TableContext table, {
    required List<WmbpHit> page,
    required RetrievalChannel channel,
    required String field,
    required bool hasMore,
    required int effectiveOffset,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    Stopwatch? stopwatch,
    Map<String, Map<String, dynamic>>? knownRecords,
  }) async {
    if (page.isEmpty) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }
    final pkField = table.schema.primaryKey;
    if (selectedFields != null &&
        promoteDesc == null &&
        selectedFields.length == 1 &&
        selectedFields.first == pkField) {
      stopwatch?.stop();
      return ExecuteResult(
        records: [
          for (final hit in page) <String, dynamic>{pkField: hit.primaryKey}
        ],
        retrieval: RetrievalContext(
          entries: [
            for (final hit in page)
              RetrievalEntry(
                score: _wmbpPublicScore(channel, hit.rawUnits),
                channel: channel,
                rawScore: _wmbpPublicRawScore(channel, hit.rawUnits),
                meta: {'field': field},
              ),
          ],
          fusionMethod: null,
        ),
        hasMore: hasMore,
        hasPrev: effectiveOffset > 0,
        count: page.length,
        executionTimeMs: stopwatch?.elapsedMilliseconds,
        isProjected: true,
      );
    }
    final recordsMap = knownRecords ??
        await _dataStore.tableDataManager.queryRecordsMapBatch(
          table,
          [for (final hit in page) hit.primaryKey],
          readFromFileOnly: readFromFileOnly,
        );
    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];
    for (final hit in page) {
      final rec = recordsMap[hit.primaryKey];
      if (rec == null) continue;
      final Map<String, dynamic> row;
      if (promoteDesc != null && applyPromoteResultTransform) {
        row = Map<String, dynamic>.from(rec);
        transformPromoteOldToNewInPlace(row, promoteDesc);
      } else {
        row = rec;
      }
      records.add(row);
      entries.add(RetrievalEntry(
        score: _wmbpPublicScore(channel, hit.rawUnits),
        channel: channel,
        rawScore: _wmbpPublicRawScore(channel, hit.rawUnits),
        meta: {'field': field},
      ));
    }
    stopwatch?.stop();
    return ExecuteResult(
      records: records,
      retrieval: RetrievalContext(
        entries: entries,
        fusionMethod: null,
      ),
      hasMore: hasMore,
      hasPrev: effectiveOffset > 0,
      count: records.length,
      executionTimeMs: stopwatch?.elapsedMilliseconds,
    );
  }

  Future<ExecuteResult> _executeHybridRetrieval(
    TableContext table, {
    required QueryExecutor queryExecutor,
    required QueryCondition condition,
    required Map<String, dynamic> where,
    List<String>? orderBy,
    int? limit,
    int? offset,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    RetrievalFusionMethod? fusionMethod,
  }) async {
    final effectiveFusion = fusionMethod ?? RetrievalFusionMethod.weightedScore;
    final stopwatch = Stopwatch()..start();
    final effectiveLimit = limit ?? _dataStore.config.defaultQueryLimit;
    final effectiveOffset = offset ?? 0;

    final shape = _HybridQueryShape.analyze(where);

    if (!shape.isMultiWay && shape.singleVectorSpec != null) {
      if (shape.globalFilter == null || shape.globalFilter!.isEmpty) {
        return _executeSingleVectorRetrieval(
          table,
          spec: shape.singleVectorSpec!,
          effectiveLimit: effectiveLimit,
          effectiveOffset: effectiveOffset,
          readFromFileOnly: readFromFileOnly,
          promoteDesc: promoteDesc,
          applyPromoteResultTransform: applyPromoteResultTransform,
          selectedFields: selectedFields,
          stopwatch: stopwatch,
        );
      } else {
        return _executeVectorWithFilterRetrieval(
          table,
          spec: shape.singleVectorSpec!,
          structuredWhere: shape.globalFilter!,
          effectiveLimit: effectiveLimit,
          effectiveOffset: effectiveOffset,
          readFromFileOnly: readFromFileOnly,
          promoteDesc: promoteDesc,
          applyPromoteResultTransform: applyPromoteResultTransform,
          selectedFields: selectedFields,
          stopwatch: stopwatch,
        );
      }
    }

    if (!shape.isMultiWay && shape.singleTextSpec != null) {
      return _executeSingleWmbpRetrieval(
        table,
        text: shape.singleTextSpec,
        effectiveLimit: effectiveLimit,
        effectiveOffset: effectiveOffset,
        structuredWhere: shape.globalFilter,
        readFromFileOnly: readFromFileOnly,
        promoteDesc: promoteDesc,
        applyPromoteResultTransform: applyPromoteResultTransform,
        selectedFields: selectedFields,
        stopwatch: stopwatch,
      );
    }
    if (!shape.isMultiWay && shape.singleSparseSpec != null) {
      return _executeSingleWmbpRetrieval(
        table,
        sparse: shape.singleSparseSpec,
        effectiveLimit: effectiveLimit,
        effectiveOffset: effectiveOffset,
        structuredWhere: shape.globalFilter,
        readFromFileOnly: readFromFileOnly,
        promoteDesc: promoteDesc,
        applyPromoteResultTransform: applyPromoteResultTransform,
        selectedFields: selectedFields,
        stopwatch: stopwatch,
      );
    }

    return await _executeMultiWayHybridFusion(
      table,
      queryExecutor: queryExecutor,
      recallBranches: shape.recallBranches,
      globalFilter: shape.globalFilter,
      effectiveLimit: effectiveLimit,
      effectiveOffset: effectiveOffset,
      readFromFileOnly: readFromFileOnly,
      promoteDesc: promoteDesc,
      applyPromoteResultTransform: applyPromoteResultTransform,
      selectedFields: selectedFields,
      stopwatch: stopwatch,
      fusionMethod: effectiveFusion,
    );
  }

  Future<ExecuteResult> _executeSingleVectorRetrieval(
    TableContext table, {
    required _VectorMatchSpec spec,
    required int effectiveLimit,
    required int effectiveOffset,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    Stopwatch? stopwatch,
  }) async {
    final vectorIndexMgr = _dataStore.requireVectorEngine(
      tableName: table.tableName,
      operation: 'matchVector',
    );

    if (effectiveLimit <= 0) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        hasMore: false,
        hasPrev: effectiveOffset > 0,
        count: 0,
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }

    final int need = effectiveOffset + effectiveLimit;
    final int candidateK = effectiveOffset == 0 ? effectiveLimit : need + 1;

    final vecResults = await vectorIndexMgr.vectorSearch(
      table: table,
      fieldName: spec.field,
      queryVector: spec.vector,
      topK: candidateK,
      searchDepth: spec.searchDepth,
      distanceThreshold: spec.distanceThreshold,
      minScore: spec.minScore,
      consistency: spec.consistency,
      readFromFileOnly: readFromFileOnly,
    );

    if (vecResults.isEmpty) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }

    final candidates = vecResults;

    final bool hasMore = effectiveOffset == 0
        ? candidates.length >= effectiveLimit
        : candidates.length > need;
    final int start =
        effectiveOffset == 0 ? 0 : min(effectiveOffset, candidates.length);
    final int end = effectiveOffset == 0
        ? min(candidates.length, effectiveLimit)
        : min(candidates.length, need);
    final pageCandidates = start == 0 && end == candidates.length
        ? candidates
        : candidates.sublist(start, end);

    if (selectedFields != null && promoteDesc == null) {
      final pkField = table.schema.primaryKey;
      if (selectedFields.length == 1 && selectedFields.first == pkField) {
        final records = <Map<String, dynamic>>[];
        final entries = <RetrievalEntry>[];
        final fieldName = spec.field;
        for (final cand in pageCandidates) {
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
        stopwatch?.stop();
        return ExecuteResult(
          records: records,
          retrieval: RetrievalContext(
            entries: entries,
            fusionMethod: null,
          ),
          hasMore: hasMore,
          hasPrev: effectiveOffset > 0,
          count: records.length,
          executionTimeMs: stopwatch?.elapsedMilliseconds,
          isProjected: true,
        );
      }
    }

    final pks = [for (final c in pageCandidates) c.primaryKey];
    final neededFields = QueryExecutor.resolveNeededFields(
      selectedFields: selectedFields,
      primaryKey: table.schema.primaryKey,
    );
    final recordsMap = await _dataStore.tableDataManager.queryRecordsMapBatch(
      table,
      pks,
      readFromFileOnly: readFromFileOnly,
      neededFields: neededFields,
    );

    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];

    for (int i = 0; i < pageCandidates.length; i++) {
      final cand = pageCandidates[i];
      final rec = recordsMap[cand.primaryKey];
      if (rec != null) {
        final Map<String, dynamic> row;
        if (promoteDesc != null && applyPromoteResultTransform) {
          row = Map<String, dynamic>.from(rec);
          transformPromoteOldToNewInPlace(row, promoteDesc);
        } else {
          row = rec;
        }
        records.add(row);
        entries.add(RetrievalEntry(
          score: cand.score,
          channel: RetrievalChannel.vector,
          rawScore: cand.rawScore,
          meta: {
            'distance': cand.distance,
            'field': spec.field,
          },
        ));
      }
    }

    stopwatch?.stop();
    return ExecuteResult(
      records: records,
      retrieval: RetrievalContext(
        entries: entries,
        fusionMethod: null,
      ),
      hasMore: hasMore,
      hasPrev: effectiveOffset > 0,
      count: records.length,
      executionTimeMs: stopwatch?.elapsedMilliseconds,
    );
  }

  Future<ExecuteResult> _executeVectorWithFilterRetrieval(
    TableContext table, {
    required _VectorMatchSpec spec,
    Map<String, dynamic>? structuredWhere,
    QueryCondition? filterCondition,
    required int effectiveLimit,
    required int effectiveOffset,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    Stopwatch? stopwatch,
  }) async {
    final vectorIndexMgr = _dataStore.requireVectorEngine(
      tableName: table.tableName,
      operation: 'matchVector',
    );
    if (effectiveLimit <= 0) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        hasMore: false,
        hasPrev: effectiveOffset > 0,
        count: 0,
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }

    final int need = effectiveOffset + effectiveLimit;
    final int recallPool = max(need, min(need * 3, max(need + 64, 512)));

    final vecResults = await vectorIndexMgr.vectorSearch(
      table: table,
      fieldName: spec.field,
      queryVector: spec.vector,
      topK: recallPool,
      searchDepth: spec.searchDepth,
      distanceThreshold: spec.distanceThreshold,
      minScore: spec.minScore,
      consistency: spec.consistency,
      readFromFileOnly: readFromFileOnly,
    );

    if (vecResults.isEmpty) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: const RetrievalContext(
          entries: [],
          fusionMethod: null,
        ),
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }

    final QueryCondition resolvedFilter =
        filterCondition ?? QueryCondition.fromMap(structuredWhere!);
    final matcher = ConditionRecordMatcher.prepare(
      resolvedFilter,
      {table.tableName.toString(): table.schema},
      table.tableName.toString(),
    );

    final candidatePks = <String>[];
    final scoreFiltered = <VectorSearchResult>[];
    for (final cand in vecResults) {
      scoreFiltered.add(cand);
      candidatePks.add(cand.primaryKey);
    }

    final neededFields = promoteDesc == null
        ? QueryExecutor.resolveNeededFields(
            selectedFields: selectedFields,
            matcher: matcher,
            primaryKey: table.schema.primaryKey,
          )
        : null;
    final recordsMap = candidatePks.isEmpty
        ? const <String, Map<String, dynamic>>{}
        : await _dataStore.tableDataManager.queryRecordsMapBatch(
            table,
            candidatePks,
            readFromFileOnly: readFromFileOnly,
            neededFields: neededFields,
          );

    final qualifiedCandidates =
        <({VectorSearchResult result, Map<String, dynamic> record})>[];

    for (final cand in scoreFiltered) {
      final rec = recordsMap[cand.primaryKey];
      if (rec != null && matcher.matches(rec)) {
        qualifiedCandidates.add((result: cand, record: rec));
      }
    }

    final bool hasMore =
        qualifiedCandidates.length > (effectiveOffset + effectiveLimit);
    final page =
        qualifiedCandidates.skip(effectiveOffset).take(effectiveLimit).toList();

    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];

    for (final item in page) {
      final Map<String, dynamic> row;
      if (promoteDesc != null && applyPromoteResultTransform) {
        row = Map<String, dynamic>.from(item.record);
        transformPromoteOldToNewInPlace(row, promoteDesc);
      } else {
        row = item.record;
      }
      records.add(row);
      entries.add(RetrievalEntry(
        score: item.result.score,
        channel: RetrievalChannel.vector,
        rawScore: item.result.rawScore,
        meta: {
          'distance': item.result.distance,
          'field': spec.field,
        },
      ));
    }

    stopwatch?.stop();
    return ExecuteResult(
      records: records,
      retrieval: RetrievalContext(
        entries: entries,
        fusionMethod: null,
      ),
      hasMore: hasMore,
      hasPrev: effectiveOffset > 0,
      count: records.length,
      executionTimeMs: stopwatch?.elapsedMilliseconds,
    );
  }

  Future<ExecuteResult> _executeMultiWayHybridFusion(
    TableContext table, {
    required QueryExecutor queryExecutor,
    required List<Map<String, dynamic>> recallBranches,
    Map<String, dynamic>? globalFilter,
    required int effectiveLimit,
    required int effectiveOffset,
    bool readFromFileOnly = false,
    PromoteRuntimeDescriptor? promoteDesc,
    bool applyPromoteResultTransform = false,
    List<String>? selectedFields,
    Stopwatch? stopwatch,
    RetrievalFusionMethod fusionMethod = RetrievalFusionMethod.weightedScore,
  }) async {
    final effectiveFusion = fusionMethod;
    final need = effectiveOffset + effectiveLimit;
    final int recallPerChannel = max(need, min(need * 3, max(need + 64, 256)));

    final channelHits = <String,
        Map<
            String,
            ({
              int rank,
              double? rawScore,
              double score,
              RetrievalChannel channel,
              Map<String, dynamic>? meta
            })>>{};
    final channelWeights = <String, double>{};

    ConditionRecordMatcher? globalMatcher;
    if (globalFilter != null && globalFilter.isNotEmpty) {
      globalMatcher = ConditionRecordMatcher.prepare(
        QueryCondition.fromMap(globalFilter),
        {table.tableName.toString(): table.schema},
        table.tableName.toString(),
      );
    }
    final neededFields = QueryExecutor.resolveNeededFields(
      selectedFields: selectedFields,
      matcher: globalMatcher,
      primaryKey: table.schema.primaryKey,
    );

    final branchTasks = <Future<
        ({
          String branchKey,
          double weight,
          Map<
              String,
              ({
                int rank,
                double? rawScore,
                double score,
                RetrievalChannel channel,
                Map<String, dynamic>? meta
              })> hits
        })>>[];

    var retrievalQueryWeight = 0.0;
    var retrievalMaxWeight = 0.0;
    for (final branch in recallBranches) {
      final double? weight = _TextMatchSpec.extract(branch)?.weight ??
          _SparseMatchSpec.extract(branch)?.weight ??
          _VectorMatchSpec.extract(branch)?.weight;
      if (weight != null && weight > 0) {
        retrievalQueryWeight += weight;
        if (weight > retrievalMaxWeight) retrievalMaxWeight = weight;
      }
    }

    for (int branchIdx = 0; branchIdx < recallBranches.length; branchIdx++) {
      final branch = recallBranches[branchIdx];
      final branchKey = 'channel_$branchIdx';
      final localFilter = (branch.containsKey('AND') || branch.length > 1) &&
              _mapTreeContainsRetrieval(branch)
          ? _stripRetrieval(branch)
          : null;
      branchTasks.add(() async {
        final hits = <String,
            ({
          int rank,
          double? rawScore,
          double score,
          RetrievalChannel channel,
          Map<String, dynamic>? meta
        })>{};
        var weight = 1.0;

        if (_TextMatchSpec.contains(branch)) {
          final spec = _TextMatchSpec.extract(branch);
          if (spec != null) {
            weight = spec.weight;
            final wmbpMgr = _dataStore.requireWmbpEngine(
              tableName: table.tableName,
              operation: 'hybridSearch(text)',
            );
            final textResults = await wmbpMgr.searchText(
              table: table,
              fieldName: spec.field,
              query: spec.query,
              topK: recallPerChannel,
              operator: spec.operator,
            );
            int rank = 1;
            for (final r in textResults) {
              final raw = WmbpPublicScore.textRawScore(r.rawUnits);
              final relevance = WmbpPublicScore.relevanceFromRaw(raw);
              if (spec.minScore != null && relevance < spec.minScore!) continue;
              hits[r.primaryKey] = (
                rank: rank++,
                rawScore: raw,
                score: relevance,
                channel: RetrievalChannel.text,
                meta: {'field': spec.field},
              );
            }
          }
        } else if (_SparseMatchSpec.contains(branch)) {
          final spec = _SparseMatchSpec.extract(branch);
          if (spec != null) {
            weight = spec.weight;
            final wmbpMgr = _dataStore.requireWmbpEngine(
              tableName: table.tableName,
              operation: 'hybridSearch(sparse)',
            );
            final sparseResults = await wmbpMgr.searchSparse(
              table: table,
              fieldName: spec.field,
              query: spec.query,
              topK: recallPerChannel,
            );
            int rank = 1;
            for (final r in sparseResults) {
              final raw = WmbpPublicScore.sparseRawScore(r.rawUnits);
              final relevance = WmbpPublicScore.relevanceFromRaw(raw);
              if (spec.minScore != null && relevance < spec.minScore!) continue;
              hits[r.primaryKey] = (
                rank: rank++,
                rawScore: raw,
                score: relevance,
                channel: RetrievalChannel.sparse,
                meta: {'field': spec.field},
              );
            }
          }
        } else if (_VectorMatchSpec.containsVector(branch)) {
          final spec = _VectorMatchSpec.extract(branch);
          if (spec != null) {
            weight = spec.weight;
            final vectorMgr = _dataStore.requireVectorEngine(
              tableName: table.tableName,
              operation: 'hybridSearch(vector)',
            );
            final vecResults = await vectorMgr.vectorSearch(
              table: table,
              fieldName: spec.field,
              queryVector: spec.vector,
              topK: recallPerChannel,
              searchDepth: spec.searchDepth,
              distanceThreshold: spec.distanceThreshold,
              minScore: spec.minScore,
              consistency: spec.consistency,
              readFromFileOnly: readFromFileOnly,
            );

            int rank = 1;
            for (final r in vecResults) {
              hits[r.primaryKey] = (
                rank: rank++,
                rawScore: r.rawScore,
                score: r.score,
                channel: RetrievalChannel.vector,
                meta: {'distance': r.distance, 'field': spec.field},
              );
            }
          }
        } else {
          final Map<String, dynamic> effectiveBranch =
              (globalFilter != null && globalFilter.isNotEmpty)
                  ? {
                      'AND': [branch, globalFilter]
                    }
                  : branch;
          final subResult = await queryExecutor.execute(
            table,
            condition: QueryCondition.fromMap(effectiveBranch),
            limit: recallPerChannel,
            readFromFileOnly: readFromFileOnly,
          );

          final pkField = table.schema.primaryKey;
          for (int rank = 0; rank < subResult.records.length; rank++) {
            final rec = subResult.records[rank];
            final pk = rec[pkField]?.toString();
            if (pk != null && pk.isNotEmpty) {
              hits[pk] = (
                rank: rank + 1,
                rawScore: null,
                score: 0.0,
                channel: RetrievalChannel.structured,
                meta: {'structuredBranch': branch},
              );
            }
          }
        }

        if (localFilter != null && hits.isNotEmpty) {
          final localMatcher = ConditionRecordMatcher.prepare(
            QueryCondition.fromMap(localFilter),
            {table.tableName.toString(): table.schema},
            table.tableName.toString(),
          );
          final localMap =
              await _dataStore.tableDataManager.queryRecordsMapBatch(
            table,
            hits.keys.toList(growable: false),
            readFromFileOnly: readFromFileOnly,
            neededFields: localMatcher.fields.isEmpty
                ? null
                : {table.schema.primaryKey, ...localMatcher.fields},
          );
          hits.removeWhere((pk, _) {
            final rec = localMap[pk];
            return rec == null || !localMatcher.matches(rec);
          });
        }

        return (branchKey: branchKey, weight: weight, hits: hits);
      }());
    }

    final branchResults = await Future.wait(branchTasks);
    for (final branchResult in branchResults) {
      channelWeights[branchResult.branchKey] = branchResult.weight;
      channelHits[branchResult.branchKey] = branchResult.hits;
    }

    final rrfScores = <String, double>{};
    final pkChannelScores = <String, List<({double score, double weight})>>{};
    final pkContributions = <String, Map<String, dynamic>>{};
    bool hasStructuredHit = false;

    for (final entry in channelHits.entries) {
      final channelKey = entry.key;
      final hits = entry.value;
      final weight = channelWeights[channelKey] ?? 1.0;

      for (final hit in hits.entries) {
        final pk = hit.key;
        final info = hit.value;
        final rrfDelta = weight > 0 ? weight / (60.0 + info.rank) : 0.0;
        rrfScores[pk] = (rrfScores[pk] ?? 0.0) + rrfDelta;
        if (info.channel == RetrievalChannel.text ||
            info.channel == RetrievalChannel.sparse ||
            info.channel == RetrievalChannel.vector) {
          pkChannelScores
              .putIfAbsent(pk, () => <({double score, double weight})>[])
              .add((score: info.score, weight: weight));
        } else if (info.channel == RetrievalChannel.structured) {
          hasStructuredHit = true;
        }

        final contrib =
            pkContributions.putIfAbsent(pk, () => <String, dynamic>{});
        contrib[channelKey] = {
          'channel': info.channel.name,
          'rank': info.rank,
          'score': info.score,
          if (info.rawScore != null) 'rawScore': info.rawScore,
          if (info.meta != null) ...info.meta!,
        };
      }
    }

    if (rrfScores.isEmpty) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: RetrievalContext(
          entries: const [],
          fusionMethod: effectiveFusion,
        ),
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }

    double fusedRelevance(String pk) {
      final hits = pkChannelScores[pk];
      if (hits == null || hits.isEmpty || retrievalMaxWeight <= 0) return 0.0;

      var bestIdx = 0;
      var sDom = -1.0;
      for (var i = 0; i < hits.length; i++) {
        final e = hits[i].score * (hits[i].weight / retrievalMaxWeight);
        if (e > sDom) {
          sDom = e;
          bestIdx = i;
        }
      }
      if (sDom < 0) return 0.0;
      if (hits.length == 1 || retrievalQueryWeight <= 0) {
        return sDom > 1.0 ? 1.0 : (sDom < 0.0 ? 0.0 : sDom);
      }

      var corrNum = 0.0;
      for (var i = 0; i < hits.length; i++) {
        if (i == bestIdx) continue;
        final excess = hits[i].score - 0.30;
        if (excess > 0.0) {
          corrNum += hits[i].weight * excess;
        }
      }
      if (corrNum <= 0.0) {
        return sDom > 1.0 ? 1.0 : (sDom < 0.0 ? 0.0 : sDom);
      }
      final fused =
          sDom + (1.0 - sDom) * 0.35 * (corrNum / retrievalQueryWeight);
      return fused > 1.0 ? 1.0 : (fused < 0.0 ? 0.0 : fused);
    }

    final bool useRrf = effectiveFusion == RetrievalFusionMethod.rrf;
    final bool rankByRrf = useRrf || hasStructuredHit;
    double publicScore(String pk) =>
        useRrf ? (rrfScores[pk] ?? 0.0) : fusedRelevance(pk);
    double? publicRawScore(double fused, Map<String, dynamic>? contribs) {
      if (useRrf) return fused;
      if (contribs == null || contribs.length != 1) return null;
      return (contribs.values.first['rawScore'] as num?)?.toDouble();
    }

    final sortedPks = <String>{
      ...pkChannelScores.keys,
      ...rrfScores.keys,
    }.toList()
      ..sort((a, b) {
        if (rankByRrf) {
          final int byRrf =
              (rrfScores[b] ?? 0.0).compareTo(rrfScores[a] ?? 0.0);
          if (byRrf != 0) return byRrf;
          if (!useRrf) {
            final int byRel = fusedRelevance(b).compareTo(fusedRelevance(a));
            if (byRel != 0) return byRel;
          }
        } else {
          final int byScore = fusedRelevance(b).compareTo(fusedRelevance(a));
          if (byScore != 0) return byScore;
          final int byRrf =
              (rrfScores[b] ?? 0.0).compareTo(rrfScores[a] ?? 0.0);
          if (byRrf != 0) return byRrf;
        }
        return a.compareTo(b);
      });

    RetrievalEntry buildEntry(String pk) {
      final rawRrf = rrfScores[pk] ?? 0.0;
      final contribs = pkContributions[pk];
      final bool isMultiHit = contribs != null && contribs.length > 1;
      final RetrievalChannel primaryChannel = isMultiHit
          ? RetrievalChannel.hybrid
          : _retrievalChannelByName(contribs?.values.first['channel']);
      final fused = publicScore(pk);
      return RetrievalEntry(
        score: fused,
        channel: primaryChannel,
        rawScore: publicRawScore(fused, contribs),
        meta: {
          'rrfScore': rawRrf,
          'relevanceScore': fusedRelevance(pk),
          'channelContributions': contribs,
        },
      );
    }

    if (selectedFields != null &&
        globalMatcher == null &&
        promoteDesc == null) {
      final pkField = table.schema.primaryKey;
      if (selectedFields.length == 1 && selectedFields.first == pkField) {
        final records = <Map<String, dynamic>>[];
        final entries = <RetrievalEntry>[];
        final start = min(effectiveOffset, sortedPks.length);
        final end = min(sortedPks.length, effectiveOffset + effectiveLimit);
        for (int i = start; i < end; i++) {
          final pk = sortedPks[i];
          records.add(<String, dynamic>{pkField: pk});
          entries.add(buildEntry(pk));
        }
        stopwatch?.stop();
        return ExecuteResult(
          records: records,
          retrieval: RetrievalContext(
            entries: entries,
            fusionMethod: effectiveFusion,
            meta: {
              'totalCandidates': sortedPks.length,
              'channels': channelWeights,
            },
          ),
          hasMore: effectiveLimit > 0 && end < sortedPks.length,
          hasPrev: effectiveOffset > 0,
          count: records.length,
          executionTimeMs: stopwatch?.elapsedMilliseconds,
          isProjected: true,
        );
      }
    }

    if (effectiveLimit <= 0) {
      stopwatch?.stop();
      return ExecuteResult(
        records: const [],
        retrieval: RetrievalContext(
          entries: const [],
          fusionMethod: effectiveFusion,
          meta: {
            'totalCandidates': sortedPks.length,
            'channels': channelWeights,
          },
        ),
        hasMore: false,
        hasPrev: effectiveOffset > 0,
        count: 0,
        executionTimeMs: stopwatch?.elapsedMilliseconds,
      );
    }

    final records = <Map<String, dynamic>>[];
    final entries = <RetrievalEntry>[];
    int qualifiedOffsetCount = 0;
    bool hasMore = false;
    int loadedUntil = globalMatcher != null
        ? min(sortedPks.length, max(need * 3, need + 16))
        : min(sortedPks.length, need + 1);
    final batchPks = sortedPks.sublist(0, loadedUntil);
    final recordsMap = batchPks.isEmpty
        ? <String, Map<String, dynamic>>{}
        : Map<String, Map<String, dynamic>>.from(
            await _dataStore.tableDataManager.queryRecordsMapBatch(
              table,
              batchPks,
              readFromFileOnly: readFromFileOnly,
              neededFields: neededFields,
            ),
          );

    final yieldController =
        YieldController('HybridRetrievalExecutor.hybridMaterialize');
    for (int i = 0; i < sortedPks.length; i++) {
      final y = yieldController.maybeYield();
      if (y != null) await y;

      if (i >= loadedUntil) {
        final int nextEnd =
            min<int>(sortedPks.length, loadedUntil + max<int>(32, need));
        final morePks = sortedPks.sublist(loadedUntil, nextEnd);
        loadedUntil = nextEnd;
        if (morePks.isNotEmpty) {
          final moreMap =
              await _dataStore.tableDataManager.queryRecordsMapBatch(
            table,
            morePks,
            readFromFileOnly: readFromFileOnly,
            neededFields: neededFields,
          );
          recordsMap.addAll(moreMap);
        }
      }

      final pk = sortedPks[i];
      final rec = recordsMap[pk];

      if (rec != null) {
        if (globalMatcher != null && !globalMatcher.matches(rec)) {
          continue;
        }

        if (qualifiedOffsetCount < effectiveOffset) {
          qualifiedOffsetCount++;
          continue;
        }

        if (records.length >= effectiveLimit) {
          hasMore = true;
          break;
        }

        final Map<String, dynamic> row;
        if (promoteDesc != null && applyPromoteResultTransform) {
          row = Map<String, dynamic>.from(rec);
          transformPromoteOldToNewInPlace(row, promoteDesc);
        } else {
          row = rec;
        }
        records.add(row);
        entries.add(buildEntry(pk));
      }
    }

    stopwatch?.stop();
    return ExecuteResult(
      records: records,
      retrieval: RetrievalContext(
        entries: entries,
        fusionMethod: effectiveFusion,
        meta: {
          'totalCandidates': sortedPks.length,
          'channels': channelWeights,
        },
      ),
      hasMore: hasMore,
      hasPrev: effectiveOffset > 0,
      count: records.length,
      executionTimeMs: stopwatch?.elapsedMilliseconds,
    );
  }
}

class _HybridQueryShape {
  final Map<String, dynamic>? globalFilter;
  final List<Map<String, dynamic>> recallBranches;
  final _VectorMatchSpec? singleVectorSpec;
  final _TextMatchSpec? singleTextSpec;
  final _SparseMatchSpec? singleSparseSpec;
  final bool isMultiWay;

  _HybridQueryShape({
    this.globalFilter,
    required this.recallBranches,
    this.singleVectorSpec,
    this.singleTextSpec,
    this.singleSparseSpec,
    required this.isMultiWay,
  });

  static _HybridQueryShape analyze(Map<String, dynamic> where) {
    if (where.containsKey('OR') &&
        where['OR'] is List &&
        (where['OR'] as List).isNotEmpty) {
      final arms = <Map<String, dynamic>>[
        for (final arm in (where['OR'] as List))
          if (arm is Map<String, dynamic>) arm,
      ];
      return _HybridQueryShape(
        recallBranches: arms,
        isMultiWay: true,
      );
    }

    if (where.containsKey('AND') && where['AND'] is List) {
      final andList = where['AND'] as List;
      Map<String, dynamic>? orBranchMap;
      final extraRetrievalBranches = <Map<String, dynamic>>[];
      final globalFilters = <Map<String, dynamic>>[];

      for (final item in andList) {
        if (item is Map<String, dynamic>) {
          if (item.containsKey('OR') &&
              item['OR'] is List &&
              _mapTreeContainsRetrieval(item) &&
              orBranchMap == null) {
            orBranchMap = item;
          } else if (_mapTreeContainsRetrieval(item)) {
            extraRetrievalBranches.add(item);
          } else {
            globalFilters.add(item);
          }
        }
      }

      if (orBranchMap != null) {
        final arms = <Map<String, dynamic>>[
          for (final arm in (orBranchMap['OR'] as List))
            if (arm is Map<String, dynamic>) arm,
          ...extraRetrievalBranches,
        ];
        final Map<String, dynamic>? combinedGlobalFilter = globalFilters.isEmpty
            ? null
            : (globalFilters.length == 1
                ? globalFilters.first
                : {'AND': globalFilters});
        return _HybridQueryShape(
          globalFilter: combinedGlobalFilter,
          recallBranches: arms,
          isMultiWay: true,
        );
      }
    }

    final retrievalBranches = <Map<String, dynamic>>[];
    final filters = <Map<String, dynamic>>[];
    void take(Map<String, dynamic> item) {
      if (_isRetrievalLeaf(item)) {
        retrievalBranches.add(item);
      } else {
        filters.add(item);
      }
    }

    if (where.containsKey('AND') && where['AND'] is List) {
      for (final item in (where['AND'] as List)) {
        if (item is Map<String, dynamic>) take(item);
      }
    } else {
      take(where);
    }

    Map<String, dynamic>? combinedFilter;
    if (filters.isNotEmpty) {
      combinedFilter = filters.length == 1 ? filters.first : {'AND': filters};
    }

    if (retrievalBranches.length >= 2) {
      return _HybridQueryShape(
        globalFilter: combinedFilter,
        recallBranches: retrievalBranches,
        isMultiWay: true,
      );
    }

    final single = retrievalBranches.isEmpty ? where : retrievalBranches.first;
    return _HybridQueryShape(
      globalFilter: combinedFilter ??
          (retrievalBranches.isEmpty ? null : _stripRetrieval(single)),
      recallBranches: [single],
      singleVectorSpec: _VectorMatchSpec.extract(single),
      singleTextSpec: _TextMatchSpec.extract(single),
      singleSparseSpec: _SparseMatchSpec.extract(single),
      isMultiWay: false,
    );
  }
}

bool _isRetrievalLeaf(Map<String, dynamic> item) {
  for (final value in item.values) {
    if (value is Map) {
      if (value.containsKey(r'$vector') ||
          value.containsKey(r'$text') ||
          value.containsKey(r'$sparse')) {
        return true;
      }
    }
  }
  return false;
}

bool _mapTreeContainsRetrieval(Map<String, dynamic> where) {
  if (where.containsKey('AND') && where['AND'] is List) {
    for (final item in where['AND'] as List) {
      if (item is Map<String, dynamic> && _mapTreeContainsRetrieval(item)) {
        return true;
      }
    }
    return false;
  }
  if (where.containsKey('OR') && where['OR'] is List) {
    for (final item in where['OR'] as List) {
      if (item is Map<String, dynamic> && _mapTreeContainsRetrieval(item)) {
        return true;
      }
    }
    return false;
  }
  for (final value in where.values) {
    if (value is Map &&
        (value.containsKey(r'$vector') ||
            value.containsKey(r'$text') ||
            value.containsKey(r'$sparse'))) {
      return true;
    }
  }
  return false;
}

Map<String, dynamic>? _stripRetrieval(Map<String, dynamic>? where) {
  if (where == null || where.isEmpty) return null;
  if (where.containsKey('AND') && where['AND'] is List) {
    final kept = <Map<String, dynamic>>[];
    for (final item in (where['AND'] as List)) {
      if (item is Map<String, dynamic>) {
        final next = _stripRetrieval(item);
        if (next != null && next.isNotEmpty) kept.add(next);
      }
    }
    if (kept.isEmpty) return null;
    if (kept.length == 1) return kept.first;
    return {'AND': kept};
  }
  final result = <String, dynamic>{};
  for (final entry in where.entries) {
    if (entry.value is Map) {
      final payload = entry.value as Map;
      if (payload.containsKey(r'$vector') ||
          payload.containsKey(r'$text') ||
          payload.containsKey(r'$sparse')) {
        continue;
      }
    }
    result[entry.key] = entry.value;
  }
  return result.isEmpty ? null : result;
}

double _wmbpPublicRawScore(RetrievalChannel channel, int rawUnits) {
  if (channel == RetrievalChannel.sparse) {
    return WmbpPublicScore.sparseRawScore(rawUnits);
  }
  return WmbpPublicScore.textRawScore(rawUnits);
}

double _wmbpPublicScore(RetrievalChannel channel, int rawUnits) {
  return WmbpPublicScore.relevanceFromRaw(
      _wmbpPublicRawScore(channel, rawUnits));
}

RetrievalChannel _retrievalChannelByName(Object? name) {
  if (name == RetrievalChannel.text.name) return RetrievalChannel.text;
  if (name == RetrievalChannel.sparse.name) return RetrievalChannel.sparse;
  if (name == RetrievalChannel.vector.name) return RetrievalChannel.vector;
  if (name == RetrievalChannel.graph.name) return RetrievalChannel.graph;
  if (name == RetrievalChannel.hybrid.name) return RetrievalChannel.hybrid;
  return RetrievalChannel.structured;
}

class _TextMatchSpec {
  final String field;
  final TextQuery query;
  final TextMatchOperator operator;
  final double weight;
  final double? minScore;

  _TextMatchSpec({
    required this.field,
    required this.query,
    this.operator = TextMatchOperator.or,
    this.weight = 1.0,
    this.minScore,
  });

  static bool contains(Map<String, dynamic>? where) =>
      _containsPayload(where, r'$text');

  static _TextMatchSpec? extract(Map<String, dynamic>? where) {
    final found = _extractPayload(where, r'$text');
    if (found == null) return null;
    final query = found.payload['query'];
    if (query is! TextQuery) return null;
    return _TextMatchSpec(
      field: found.field,
      query: query,
      operator: found.payload['operator'] == TextMatchOperator.and.name
          ? TextMatchOperator.and
          : TextMatchOperator.or,
      weight: (found.payload['weight'] as num?)?.toDouble() ?? 1.0,
      minScore: (found.payload['minScore'] as num?)?.toDouble(),
    );
  }
}

class _SparseMatchSpec {
  final String field;
  final SparseVectorData query;
  final double weight;
  final double? minScore;

  _SparseMatchSpec({
    required this.field,
    required this.query,
    this.weight = 1.0,
    this.minScore,
  });

  static bool contains(Map<String, dynamic>? where) =>
      _containsPayload(where, r'$sparse');

  static _SparseMatchSpec? extract(Map<String, dynamic>? where) {
    final found = _extractPayload(where, r'$sparse');
    if (found == null) return null;
    final query = found.payload['query'];
    if (query is! SparseVectorData) return null;
    return _SparseMatchSpec(
      field: found.field,
      query: query,
      weight: (found.payload['weight'] as num?)?.toDouble() ?? 1.0,
      minScore: (found.payload['minScore'] as num?)?.toDouble(),
    );
  }
}

({String field, Map payload})? _extractPayload(
  Map<String, dynamic>? where,
  String operator,
) {
  if (where == null || where.isEmpty) return null;
  if (where.containsKey('AND') && where['AND'] is List) {
    for (final item in (where['AND'] as List)) {
      if (item is Map<String, dynamic>) {
        final found = _extractPayload(item, operator);
        if (found != null) return found;
      }
    }
    return null;
  }
  for (final entry in where.entries) {
    if (entry.value is Map && (entry.value as Map).containsKey(operator)) {
      final payload = (entry.value as Map)[operator];
      if (payload is Map) {
        final field =
            entry.key.contains('.') ? entry.key.split('.').last : entry.key;
        return (field: field, payload: payload);
      }
    }
  }
  return null;
}

bool _containsPayload(Map<String, dynamic>? where, String operator) {
  if (where == null || where.isEmpty) return false;
  for (final entry in where.entries) {
    if (entry.key == 'AND' || entry.key == 'OR') {
      if (entry.value is List) {
        for (final item in (entry.value as List)) {
          if (item is Map<String, dynamic> &&
              _containsPayload(item, operator)) {
            return true;
          }
        }
      }
    } else if (entry.value is Map &&
        (entry.value as Map).containsKey(operator)) {
      return true;
    }
  }
  return false;
}

class _VectorMatchSpec {
  final String field;
  final VectorData vector;
  final double weight;
  final int? searchDepth;
  final double? distanceThreshold;
  final double? minScore;
  final ReadConsistency? consistency;

  _VectorMatchSpec({
    required this.field,
    required this.vector,
    this.weight = 1.0,
    this.searchDepth,
    this.distanceThreshold,
    this.minScore,
    this.consistency,
  });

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

  static _VectorMatchSpec? extract(Map<String, dynamic>? where) {
    if (where == null || where.isEmpty) return null;
    if (where.containsKey('AND') && where['AND'] is List) {
      for (final item in (where['AND'] as List)) {
        if (item is Map<String, dynamic>) {
          final s = extract(item);
          if (s != null) return s;
        }
      }
      return null;
    }
    for (final entry in where.entries) {
      if (entry.value is Map && (entry.value as Map).containsKey(r'$vector')) {
        final payload = (entry.value as Map)[r'$vector'] as Map;
        final vec = payload['vector'];
        if (vec is VectorData) {
          final field =
              entry.key.contains('.') ? entry.key.split('.').last : entry.key;
          return _VectorMatchSpec(
            field: field,
            vector: vec,
            weight: (payload['weight'] as num?)?.toDouble() ?? 1.0,
            searchDepth: payload['searchDepth'] as int?,
            distanceThreshold:
                (payload['distanceThreshold'] as num?)?.toDouble(),
            minScore: (payload['minScore'] as num?)?.toDouble(),
            consistency: _parseReadConsistency(payload['consistency']),
          );
        }
      }
    }
    return null;
  }

  static bool containsVector(Map<String, dynamic>? where) {
    if (where == null || where.isEmpty) return false;
    for (final entry in where.entries) {
      if (entry.key == 'AND' || entry.key == 'OR') {
        if (entry.value is List) {
          for (final item in (entry.value as List)) {
            if (item is Map<String, dynamic> && containsVector(item)) {
              return true;
            }
          }
        }
      } else if (entry.value is Map &&
          (entry.value as Map).containsKey(r'$vector')) {
        return true;
      }
    }
    return false;
  }
}

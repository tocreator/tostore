import 'dart:math';

import '../handler/logger.dart';
import '../handler/platform_handler.dart';
import 'encoder_config.dart';
import 'migration_config.dart';
import 'read_consistency.dart';
import 'table_schema.dart';

/// data store config
class DataStoreConfig {
  /// database path
  final String? dbPath;

  /// Whether to ignore fields not defined in the table schema when inserting/updating data.
  /// If true (default), unknown fields in DML input maps will be silently ignored.
  /// If false, a DbException containing InvalidArgumentStatus will be thrown.
  final bool ignoreUnknownFields;

  /// database name, used for quickly creating different database instances
  final String dbName;

  /// current space name
  final String spaceName;

  /// Persistence mode (file-backed vs pure in-memory).
  ///
  /// Note: Prefer switching mode via factory methods (e.g. `ToStore.open()` / `ToStore.memory()`)
  /// instead of setting this directly in user code.
  final PersistenceMode persistenceMode;

  /// Encryption configuration
  /// If null, will use default encryption settings
  final EncryptionConfig? encryptionConfig;

  /// migration config
  final MigrationConfig? migrationConfig;

  /// max partition file size based on platform
  /// Web: 64KB, Mobile: 256MB, Desktop: 512MB, Server: 1-4GB (dynamic).
  final int maxPartitionFileSize;

  /// Enable diagnostic logging (info/debug/warn/error).
  /// This controls application/engine diagnostic prints, not commit log/WAL.
  @Deprecated('Use ToStore.setLogConfig() instead')
  final bool enableLog;

  /// Diagnostic log level for application/engine logs (not commit log/WAL).
  @Deprecated('Use ToStore.setLogConfig() instead')
  final LogLevel logLevel;

  /// Maximum concurrency for CPU-bound tasks (isolates)
  final int maxConcurrency;

  /// Maximum concurrency for I/O-bound tasks (file processing)
  final int maxIoConcurrency;

  /// Default query limit when the caller does not explicitly specify `limit`.
  ///
  /// - Set to a positive number (recommended) to avoid unbounded result sets that
  ///   can cause memory pressure in large-scale tables.
  /// - Set to 0 (or negative) to keep legacy behavior (no default limit).
  final int defaultQueryLimit;

  /// Hard cap for query `offset` to prevent pathological pagination that may
  /// cause excessive IO and memory pressure.
  ///
  /// - Set to a positive number to enforce a max offset.
  /// - Set to 0 (or negative) to disable the check.
  final int maxQueryOffset;

  /// Distributed node configuration
  final DistributedNodeConfig distributedNodeConfig;

  /// Memory threshold in MB for all caches combined
  /// If null, system will automatically determine appropriate value based on available memory
  final int? cacheMemoryBudgetMB;

  /// Whether to prewarm the cache, when is true, the cache will be prewarmed when the data store is initialized
  final bool? enablePrewarmCache;

  /// The threshold in megabytes for automatic cache prewarming when [enablePrewarmCache] is true.
  ///
  /// If null, the engine will derive a threshold from available memory at startup.
  final int? prewarmThresholdMB;

  /// The proportion of [cacheMemoryBudgetMB] allocated to the compact vector
  /// index cache ceiling (0.0 to 0.85).
  ///
  /// Defaults to null, which automatically uses an adaptive **0.50** (50% of the
  /// total cache memory budget) as the independent vector cache ceiling.
  ///
  /// This allocation is lazy and zero-cost when no vector operations are performed.
  final double? vectorCacheBudgetRatio;

  /// Default read consistency strategy for vector search queries when not
  /// explicitly specified per query.
  ///
  /// Defaults to [ReadConsistency.auto].
  final ReadConsistency defaultVectorReadConsistency;

  /// Log segment file size in bytes.
  /// Defaults to a fraction of the main data partition size.
  final int maxLogPartitionFileSize;

  /// WAL/log write batch size for background log persistence.
  /// Controls how many log entries are written to the log file per batch.
  /// This is independent of [writeBatchSize] which controls table data flush batching.
  final int logWriteBatchSize;

  /// The cycle length for log partition indices before they wrap around.
  /// Defaults to 900,000. after the cycle, the log partition index will be reset to 0.
  final int logPartitionCycle;

  /// Enable/disable WAL (write-ahead logging) file persistence.
  final bool enableJournal;

  /// Write batch size for WAL-driven parallel flush processing.
  final int writeBatchSize;

  /// Max latency before forcing a flush (milliseconds).
  final int maxFlushLatencyMs;

  /// Maximum number of open file handles to keep in the handle pool (native only).
  final int maxOpenFiles;

  /// Explicitly force server environment optimizations (throughput prioritized over UI responsiveness).
  final bool isServerEnvironment;

  /// Default recovery-log durability for write acknowledgements.
  ///
  /// - [RecoveryDurability.async]: Enqueue only; brief crash loss until background drain to OS.
  /// - [RecoveryDurability.standard]: Sync recovery log to OS page cache; crash/kill safe (default).
  /// - [RecoveryDurability.durable]: Sync recovery log to physical media; power-loss safe.
  final RecoveryDurability defaultRecoveryDurability;

  /// Whether to persist recovery artifacts (recovery log / journal / meta) at commit/batch boundaries.
  /// Set true to ensure durability on commit; false to rely on background flush only.
  final bool persistRecoveryOnCommit;

  /// Default transaction isolation level for this instance
  /// readCommitted: readers only see committed data
  /// serializable: Serializable Snapshot Isolation (SSI)
  final TransactionIsolationLevel defaultTransactionIsolationLevel;

  /// transaction timeout
  final Duration transactionTimeout;

  /// Whether to enable periodic transaction metadata cleanup
  final bool enableTransactionCleanup;

  /// Interval between transaction cleanups in milliseconds
  final int transactionCleanupIntervalMs;

  /// Time-to-live for transaction metadata in milliseconds
  final int transactionMetaTtlMs;

  /// Unified database-level TTL cleanup polling interval in milliseconds.
  ///
  /// To avoid excessive polling pressure, values lower than 1 minutes are clamped to 60000.
  final int ttlCleanupIntervalMs;

  /// Capacity eviction for space-scoped KV (`isGlobal: false`).
  ///
  /// null = disabled.
  /// capacity is an instance-level policy applied after writes.
  final KvCapacityConfig? kvCapacityConfig;

  /// Capacity eviction for global KV (`isGlobal: true`).
  final KvCapacityConfig? globalKvCapacityConfig;

  /// The budgeted duration in milliseconds to yield execution for UI thread responsiveness during intensive tasks.
  /// Defaults to 8ms for client (UI) platforms, 50ms for server.
  final int yieldDurationMs;

  /// Private generative constructor for DataStoreConfig.
  DataStoreConfig._internal({
    required this.persistenceMode,
    this.dbPath,
    required this.dbName,
    required this.spaceName,
    required this.ignoreUnknownFields,
    this.encryptionConfig,
    this.migrationConfig,
    required this.maxPartitionFileSize,
    required this.enableLog,
    required this.logLevel,
    required this.maxConcurrency,
    required this.maxIoConcurrency,
    required this.distributedNodeConfig,
    this.cacheMemoryBudgetMB,
    this.enablePrewarmCache,
    this.prewarmThresholdMB,
    this.vectorCacheBudgetRatio,
    required this.defaultVectorReadConsistency,
    required this.maxLogPartitionFileSize,
    required this.logPartitionCycle,
    required this.enableJournal,
    required this.logWriteBatchSize,
    required this.writeBatchSize,
    required this.maxFlushLatencyMs,
    required this.maxOpenFiles,
    required this.defaultRecoveryDurability,
    required this.persistRecoveryOnCommit,
    required this.defaultTransactionIsolationLevel,
    required this.transactionTimeout,
    required this.enableTransactionCleanup,
    required this.transactionCleanupIntervalMs,
    required this.transactionMetaTtlMs,
    required this.ttlCleanupIntervalMs,
    this.kvCapacityConfig,
    this.globalKvCapacityConfig,
    required this.defaultQueryLimit,
    required this.maxQueryOffset,
    required this.yieldDurationMs,
    required this.isServerEnvironment,
  });

  /// Factory constructor for DataStoreConfig that handles default parameters
  /// and platform-specific environment resolutions.
  factory DataStoreConfig({
    PersistenceMode persistenceMode = PersistenceMode.file,
    String? dbPath,
    String dbName = 'default',
    String spaceName = 'default',
    bool ignoreUnknownFields = true,
    EncryptionConfig? encryptionConfig,
    MigrationConfig? migrationConfig = const MigrationConfig(),
    int? maxPartitionFileSize,
    @Deprecated('Use ToStore.setLogConfig() instead') bool enableLog = true,
    @Deprecated('Use ToStore.setLogConfig() instead')
    LogLevel logLevel = LogLevel.warn,
    int? maxConcurrency,
    int? maxIoConcurrency,
    DistributedNodeConfig? distributedNodeConfig,
    int? cacheMemoryBudgetMB,
    bool? enablePrewarmCache,
    int? prewarmThresholdMB,
    double? vectorCacheBudgetRatio,
    ReadConsistency defaultVectorReadConsistency = ReadConsistency.auto,
    int? maxLogPartitionFileSize,
    int logPartitionCycle = 900000,
    bool? enableJournal,
    int? logWriteBatchSize,
    int? writeBatchSize,
    int? maxFlushLatencyMs,
    int? maxOpenFiles,
    RecoveryDurability? defaultRecoveryDurability,
    bool? persistRecoveryOnCommit,
    TransactionIsolationLevel? defaultTransactionIsolationLevel,
    Duration transactionTimeout = const Duration(minutes: 5),
    bool enableTransactionCleanup = true,
    int? transactionCleanupIntervalMs,
    int? transactionMetaTtlMs,
    int? ttlCleanupIntervalMs,
    KvCapacityConfig? kvCapacityConfig,
    KvCapacityConfig? globalKvCapacityConfig,
    int? defaultQueryLimit,
    int? maxQueryOffset,
    int? yieldDurationMs,
    bool? isServerEnvironment,
  }) {
    kvCapacityConfig?.checkKvCapacityConfig(label: 'kvCapacityConfig');
    globalKvCapacityConfig?.checkKvCapacityConfig(
        label: 'globalKvCapacityConfig');

    final resolvedServer =
        isServerEnvironment ?? PlatformHandler.isServerEnvironment;
    final resolvedMaxPartition =
        maxPartitionFileSize ?? _getDefaultMaxPartitionFileSize(resolvedServer);
    final resolvedMaxLogPartition = maxLogPartitionFileSize ??
        _getDefaultMaxLogPartitionFileSize(resolvedServer);
    final resolvedConcurrency = maxConcurrency ?? _getDefaultMaxConcurrent();

    return DataStoreConfig._internal(
      persistenceMode: persistenceMode,
      dbPath: dbPath,
      dbName: dbName,
      spaceName: spaceName,
      ignoreUnknownFields: ignoreUnknownFields,
      encryptionConfig: encryptionConfig,
      migrationConfig: migrationConfig,
      maxPartitionFileSize: resolvedMaxPartition,
      enableLog: enableLog,
      logLevel: logLevel,
      maxConcurrency: resolvedConcurrency,
      maxIoConcurrency: maxIoConcurrency ??
          _getDefaultMaxIoConcurrent(resolvedConcurrency, resolvedServer),
      distributedNodeConfig:
          distributedNodeConfig ?? const DistributedNodeConfig(),
      cacheMemoryBudgetMB: cacheMemoryBudgetMB,
      enablePrewarmCache: enablePrewarmCache,
      prewarmThresholdMB: prewarmThresholdMB,
      vectorCacheBudgetRatio: vectorCacheBudgetRatio,
      defaultVectorReadConsistency: defaultVectorReadConsistency,
      maxLogPartitionFileSize: resolvedMaxLogPartition,
      logPartitionCycle: logPartitionCycle,
      enableJournal: enableJournal ?? !PlatformHandler.isWeb,
      logWriteBatchSize:
          logWriteBatchSize ?? _getDefaultLogWriteBatchSize(resolvedServer),
      writeBatchSize: writeBatchSize ??
          _getWriteBatchSize(cacheMemoryBudgetMB, resolvedServer),
      maxFlushLatencyMs:
          maxFlushLatencyMs ?? _getDefaultMaxFlushLatencyMs(resolvedServer),
      maxOpenFiles: maxOpenFiles ?? _getDefaultMaxOpenHandles(resolvedServer),
      defaultRecoveryDurability:
          defaultRecoveryDurability ?? _getDefaultRecoveryDurability(),
      persistRecoveryOnCommit:
          persistRecoveryOnCommit ?? _getDefaultPersistRecoveryOnCommit(),
      defaultTransactionIsolationLevel: defaultTransactionIsolationLevel ??
          _getDefaultTransactionIsolationLevel(),
      transactionTimeout: transactionTimeout,
      enableTransactionCleanup: enableTransactionCleanup,
      transactionCleanupIntervalMs: transactionCleanupIntervalMs ?? 600000,
      transactionMetaTtlMs: transactionMetaTtlMs ?? 600000,
      ttlCleanupIntervalMs: max(ttlCleanupIntervalMs ?? 60000, 60000),
      kvCapacityConfig: kvCapacityConfig,
      globalKvCapacityConfig: globalKvCapacityConfig,
      defaultQueryLimit: defaultQueryLimit ?? 1000,
      maxQueryOffset: maxQueryOffset ?? 10000,
      yieldDurationMs:
          yieldDurationMs ?? _getDefaultYieldDurationMs(resolvedServer),
      isServerEnvironment: resolvedServer,
    );
  }

  /// Default yield duration based on platform constraint
  static int _getDefaultYieldDurationMs(bool isServer) {
    if (isServer) {
      return 50; // Server: prioritize throughput over latency
    }
    return 8; // Client: prioritize 120fps/60fps UI responsiveness
  }

  /// get default partition file size limit, based on platform
  static int _getDefaultMaxPartitionFileSize(bool isServer) {
    if (PlatformHandler.isWeb) {
      // Web must rewrite whole blobs; keep tiny.
      return 64 * 1024; // 64KB
    } else if (PlatformHandler.isMobile) {
      return 256 * 1024 * 1024; // 256MB
    } else if (isServer) {
      // Server: 1GB baseline (low-spec VPS/containers), scale to 4GB on
      // wider machines. Use real core count -- not recommendedConcurrency
      // (which floors at 8 on servers and would oversize tiny boxes).
      final cores = PlatformHandler.processorCores;
      const int base = 1024 * 1024 * 1024; // 1GB
      const int maxSize = 4 * 1024 * 1024 * 1024; // 4GB
      // +192MB per core (up to 16) => +3GB max -> 1-4GB range.
      final int scaled = base + (min(max(cores, 1), 16) * 192 * 1024 * 1024);
      return min(max(scaled, base), maxSize);
    } else {
      return 512 * 1024 * 1024; // Desktop: 512MB
    }
  }

  /// Default WAL/txn/redo log segment size -- intentionally small and
  /// independent of data partition size.
  static int _getDefaultMaxLogPartitionFileSize(bool isServer) {
    if (PlatformHandler.isWeb) {
      return 64 * 1024; // 64KB
    } else if (isServer) {
      return 8 * 1024 * 1024; // 8MB
    } else {
      // Mobile + desktop
      return 4 * 1024 * 1024; // 4MB
    }
  }

  /// Default WAL/log write batch size for background persistence.
  /// Tuned separately from [writeBatchSize] which is for table data flush.
  static int _getDefaultLogWriteBatchSize(bool isServer) {
    if (PlatformHandler.isWeb) {
      return 1000;
    } else if (PlatformHandler.isMobile) {
      return 10000;
    } else if (isServer) {
      // Server: higher throughput
      return 100000;
    } else {
      // Desktop
      return 20000;
    }
  }

  /// Parse log level from string
  static LogLevel _parseLogLevel(dynamic value) {
    if (value == null) return LogLevel.warn;

    if (value is String) {
      switch (value.toLowerCase()) {
        case 'debug':
          return LogLevel.debug;
        case 'info':
          return LogLevel.info;
        case 'warn':
          return LogLevel.warn;
        case 'error':
          return LogLevel.error;
      }
    } else if (value is int) {
      try {
        return LogLevel.values[value];
      } catch (_) {
        return LogLevel.warn;
      }
    }

    return LogLevel.warn;
  }

  /// Get default max concurrency
  static int _getDefaultMaxConcurrent() {
    return PlatformHandler.recommendedConcurrency;
  }

  /// get default max io concurrency, based on cpu concurrent and platform
  static int _getDefaultMaxIoConcurrent(int cpuConcurrent, bool isServer) {
    int baseIo;
    int minIo;
    int maxIo;

    if (isServer) {
      // Server: IO is highly parallelizable; clamp to avoid FD exhaustion
      baseIo = cpuConcurrent * 2;
      minIo = 32;
      maxIo = 256;
    } else if (PlatformHandler.isDesktop) {
      baseIo = cpuConcurrent * 2;
      minIo = 12;
      maxIo = 64;
    } else if (PlatformHandler.isMobile) {
      baseIo = cpuConcurrent * 2;
      minIo = 12;
      maxIo = 64;
    } else {
      // Web: keep low
      return 6;
    }

    return baseIo.clamp(minIo, maxIo);
  }

  static int _getDefaultMaxOpenHandles(bool isServer) {
    // Use fine-grained defaults tuned by specific platforms to avoid EMFILE (Too many open files)
    // or handle exhaustion, while maintaining optimal storage engine performance.
    if (PlatformHandler.isWeb) {
      return 64; // Web doesn't use standard OS file descriptors
    }

    if (PlatformHandler.isWindows) {
      // Windows OS handle limit is extremely high, but CRT default limit is 512.
      // 256 is safe and provides excellent concurrency.
      return 256;
    }

    if (PlatformHandler.isMacOS) {
      // macOS has a notoriously low default soft limit of 256 file descriptors per process.
      // Setting to 128 leaves a safe buffer for GUI assets, sockets, and standard I/O.
      return 128;
    }

    if (PlatformHandler.isLinux) {
      // Linux default soft limit is 1024.
      // Server environment gets 512 for higher concurrency, Desktop gets 256.
      return isServer ? 512 : 256;
    }

    if (PlatformHandler.isAndroid) {
      // Android default soft limit is typically 1024+. 128 is highly safe and performant.
      return 128;
    }

    if (PlatformHandler.isIOS) {
      // iOS has a strict file descriptor limit (often 256 soft limit), and shares resources
      // heavily with system frameworks. 64 is a safe default.
      return 64;
    }

    // Fallback default
    return 128;
  }

  static RecoveryDurability _getDefaultRecoveryDurability() {
    return RecoveryDurability.standard;
  }

  static bool _getDefaultPersistRecoveryOnCommit() {
    if (PlatformHandler.isWeb) return false;
    return true; // native defaults to persisting recovery log/journal/meta at commit
  }

  static int _getWriteBatchSize(int? cacheMemoryBudgetMB, bool isServer) {
    final int cores = PlatformHandler.processorCores;

    // Scale factor based on cores: more cores = more parallel flush capacity
    // For mobile, each core contributes 10k
    // For desktop/server, each core contributes 20k
    final int coreFactor =
        (PlatformHandler.isMobile || PlatformHandler.isWeb) ? 10000 : 20000;

    // Base batch size (e.g., 50k) + per-core bonus
    int targetBatchSize = 50000 + (cores * coreFactor);

    // Memory weighting: If user provides a large memory budget, scale up the batch size.
    // Heuristic: for every 1GB above 1GB, increase batch size by 50%
    if (cacheMemoryBudgetMB != null && cacheMemoryBudgetMB > 1024) {
      final double memoryMultiplier =
          1.0 + (cacheMemoryBudgetMB - 1024) / 1024.0;
      targetBatchSize = (targetBatchSize * memoryMultiplier).round();
    }

    if (PlatformHandler.isWeb) {
      // Web: very conservative due to browser main-thread and memory limits
      return (targetBatchSize / 10).round().clamp(1000, 10000);
    } else if (PlatformHandler.isMobile) {
      // Mobile: 50k - 200k
      return targetBatchSize.clamp(50000, 200000);
    } else if (isServer) {
      // Server: 100k - 500k (High throughput focus)
      return targetBatchSize.clamp(100000, 500000);
    } else {
      // Desktop: 50k - 200k
      return targetBatchSize.clamp(50000, 200000);
    }
  }

  static int _getDefaultMaxFlushLatencyMs(bool isServer) {
    // Favor energy saving with bounded latency; mobile defaults a bit lower
    if (PlatformHandler.isMobile || PlatformHandler.isDesktop) {
      return 5000; // 5s on mobile/desktop
    }
    if (PlatformHandler.isWeb) {
      return 6000; // 6s on web to avoid long main-thread tasks
    }
    return 10000; // 10s on server
  }

  /// Default isolation level: prefer readCommitted for broad compatibility
  static TransactionIsolationLevel _getDefaultTransactionIsolationLevel() {
    return TransactionIsolationLevel.readCommitted;
  }

  /// from json create config
  factory DataStoreConfig.fromJson(Map<String, dynamic> json) {
    // Parse persistence mode (default: file)
    PersistenceMode parsedPersistenceMode = PersistenceMode.file;
    final pm = json['persistenceMode'];
    if (pm is String) {
      switch (pm.toLowerCase()) {
        case 'memory':
          parsedPersistenceMode = PersistenceMode.memory;
          break;
        case 'file':
        default:
          parsedPersistenceMode = PersistenceMode.file;
          break;
      }
    }

    // Parse isolation level
    TransactionIsolationLevel? parsedIsolation;
    final isoVal = json['transactionIsolationLevel'];
    if (isoVal is String) {
      switch (isoVal.toLowerCase()) {
        case 'readcommitted':
        case 'read_committed':
          parsedIsolation = TransactionIsolationLevel.readCommitted;
          break;
        case 'serializable':
          parsedIsolation = TransactionIsolationLevel.serializable;
          break;
      }
    } else if (isoVal is int) {
      try {
        parsedIsolation = TransactionIsolationLevel.values[isoVal];
      } catch (_) {}
    }

    // Parse default recovery durability
    RecoveryDurability? parsedDefaultRecoveryDurability;
    final dynDurability =
        json['defaultRecoveryDurability'] ?? json['recoveryDurability'];
    if (dynDurability is String) {
      switch (dynDurability.toLowerCase()) {
        case 'async':
          parsedDefaultRecoveryDurability = RecoveryDurability.async;
          break;
        case 'standard':
          parsedDefaultRecoveryDurability = RecoveryDurability.standard;
          break;
        case 'durable':
          parsedDefaultRecoveryDurability = RecoveryDurability.durable;
          break;
      }
    }

    // Parse default vector read consistency
    ReadConsistency parsedDefaultVectorReadConsistency = ReadConsistency.auto;
    final dynVectorConsistency = json['defaultVectorReadConsistency'];
    if (dynVectorConsistency is String) {
      switch (dynVectorConsistency.toLowerCase()) {
        case 'auto':
          parsedDefaultVectorReadConsistency = ReadConsistency.auto;
          break;
        case 'strong':
          parsedDefaultVectorReadConsistency = ReadConsistency.strong;
          break;
        case 'eventual':
          parsedDefaultVectorReadConsistency = ReadConsistency.eventual;
          break;
      }
    } else if (dynVectorConsistency is int &&
        dynVectorConsistency >= 0 &&
        dynVectorConsistency < ReadConsistency.values.length) {
      parsedDefaultVectorReadConsistency =
          ReadConsistency.values[dynVectorConsistency];
    }

    // Parse encryption config if present
    EncryptionConfig? parsedEncryptionConfig;
    if (json['encryptionConfig'] != null) {
      parsedEncryptionConfig = EncryptionConfig.fromJson(
          json['encryptionConfig'] as Map<String, dynamic>);
    } else if (json['encryptionType'] != null ||
        json['encodingKey'] != null ||
        json['encryptionKey'] != null) {
      // Convert old format to EncryptionConfig for backward compatibility
      final encryptionType = json['encryptionType'] != null
          ? EncryptionTypeExtension.fromConfigString(
              json['encryptionType'] as String)
          : (json['enableEncoding'] as bool? ?? false)
              ? (json['enableEncodingObfuscation'] as bool? ?? false)
                  ? EncryptionType.xorObfuscation
                  : EncryptionType.none
              : EncryptionType.xorObfuscation;
      parsedEncryptionConfig = EncryptionConfig(
        encryptionType: encryptionType,
        encodingKey: json['encodingKey'] as String?,
        encryptionKey: json['encryptionKey'] as String?,
      );
    }

    return DataStoreConfig(
      persistenceMode: parsedPersistenceMode,
      dbPath: json['dbPath'] as String?,
      dbName: json['dbName'] as String? ?? 'default',
      spaceName: json['spaceName'] as String? ?? 'default',
      ignoreUnknownFields: json['ignoreUnknownFields'] as bool? ?? true,
      transactionTimeout:
          Duration(milliseconds: json['transactionTimeout'] as int? ?? 300000),
      encryptionConfig: parsedEncryptionConfig,
      migrationConfig: json['migrationConfig'] != null
          ? MigrationConfig.fromJson(
              json['migrationConfig'] as Map<String, dynamic>)
          : const MigrationConfig(),
      maxPartitionFileSize: json['maxPartitionFileSize'] as int?,
      enableLog: json['enableLog'] as bool? ?? true,
      logLevel: _parseLogLevel(json['logLevel']),
      maxConcurrency: json['maxConcurrency'] as int?,
      maxIoConcurrency: json['maxIoConcurrency'] as int?,
      distributedNodeConfig: json['distributedNodeConfig'] != null
          ? DistributedNodeConfig.fromJson(
              json['distributedNodeConfig'] as Map<String, dynamic>)
          : const DistributedNodeConfig(),
      cacheMemoryBudgetMB: json['cacheMemoryBudgetMB'] as int?,
      enablePrewarmCache: json['enablePrewarmCache'] as bool?,
      prewarmThresholdMB: json['prewarmThresholdMB'] as int?,
      vectorCacheBudgetRatio:
          (json['vectorCacheBudgetRatio'] as num?)?.toDouble(),
      defaultVectorReadConsistency: parsedDefaultVectorReadConsistency,
      maxLogPartitionFileSize: json['maxLogPartitionFileSize'] as int?,
      logPartitionCycle: json['logPartitionCycle'] as int? ?? 900000,
      enableJournal: json['enableJournal'] as bool? ?? !PlatformHandler.isWeb,
      logWriteBatchSize: json['logWriteBatchSize'] as int?,
      writeBatchSize: json['writeBatchSize'] as int?,
      maxFlushLatencyMs: json['maxFlushLatencyMs'] as int?,
      maxOpenFiles: json['maxOpenFiles'] as int?,
      defaultRecoveryDurability: parsedDefaultRecoveryDurability,
      persistRecoveryOnCommit: json['persistRecoveryOnCommit'] as bool? ??
          _getDefaultPersistRecoveryOnCommit(),
      defaultTransactionIsolationLevel:
          parsedIsolation ?? _getDefaultTransactionIsolationLevel(),
      enableTransactionCleanup:
          json['enableTransactionCleanup'] as bool? ?? true,
      transactionCleanupIntervalMs:
          json['transactionCleanupIntervalMs'] as int?,
      transactionMetaTtlMs: json['transactionMetaTtlMs'] as int?,
      ttlCleanupIntervalMs: json['ttlCleanupIntervalMs'] as int?,
      kvCapacityConfig: json['kvCapacityConfig'] is Map
          ? KvCapacityConfig.fromJson(
              Map<String, dynamic>.from(json['kvCapacityConfig'] as Map),
            )
          : null,
      globalKvCapacityConfig: json['globalKvCapacityConfig'] is Map
          ? KvCapacityConfig.fromJson(
              Map<String, dynamic>.from(json['globalKvCapacityConfig'] as Map),
            )
          : null,
      defaultQueryLimit: (json['defaultQueryLimit'] is int)
          ? json['defaultQueryLimit'] as int
          : int.tryParse('${json['defaultQueryLimit']}'),
      maxQueryOffset: (json['maxQueryOffset'] is int)
          ? json['maxQueryOffset'] as int
          : int.tryParse('${json['maxQueryOffset']}'),
      yieldDurationMs: json['yieldDurationMs'] as int?,
      isServerEnvironment: json['isServerEnvironment'] as bool?,
    );
  }

  /// convert to json
  Map<String, dynamic> toJson() {
    return {
      'persistenceMode': persistenceMode.toString().split('.').last,
      'dbPath': dbPath,
      'dbName': dbName,
      'spaceName': spaceName,
      'ignoreUnknownFields': ignoreUnknownFields,
      'transactionTimeout': transactionTimeout.inMilliseconds,
      if (encryptionConfig != null)
        'encryptionConfig': encryptionConfig!.toJson(),
      'migrationConfig': migrationConfig?.toJson(),
      'maxPartitionFileSize': maxPartitionFileSize,
      'enableLog': enableLog,
      'logLevel': logLevel.toString().split('.').last,
      'maxConcurrency': maxConcurrency,
      'maxIoConcurrency': maxIoConcurrency,
      'distributedNodeConfig': distributedNodeConfig.toJson(),
      'cacheMemoryBudgetMB': cacheMemoryBudgetMB,
      'enablePrewarmCache': enablePrewarmCache,
      'prewarmThresholdMB': prewarmThresholdMB,
      if (vectorCacheBudgetRatio != null)
        'vectorCacheBudgetRatio': vectorCacheBudgetRatio,
      'defaultVectorReadConsistency': defaultVectorReadConsistency.name,
      'maxLogPartitionFileSize': maxLogPartitionFileSize,
      'logPartitionCycle': logPartitionCycle,
      'enableJournal': enableJournal,
      'logWriteBatchSize': logWriteBatchSize,
      'writeBatchSize': writeBatchSize,
      'maxFlushLatencyMs': maxFlushLatencyMs,
      'maxOpenFiles': maxOpenFiles,
      'defaultRecoveryDurability': defaultRecoveryDurability.name,
      'persistRecoveryOnCommit': persistRecoveryOnCommit,
      'transactionIsolationLevel':
          defaultTransactionIsolationLevel.toString().split('.').last,
      'enableTransactionCleanup': enableTransactionCleanup,
      'transactionCleanupIntervalMs': transactionCleanupIntervalMs,
      'transactionMetaTtlMs': transactionMetaTtlMs,
      'ttlCleanupIntervalMs': ttlCleanupIntervalMs,
      if (kvCapacityConfig != null)
        'kvCapacityConfig': kvCapacityConfig!.toJson(),
      if (globalKvCapacityConfig != null)
        'globalKvCapacityConfig': globalKvCapacityConfig!.toJson(),
      'defaultQueryLimit': defaultQueryLimit,
      'maxQueryOffset': maxQueryOffset,
      'yieldDurationMs': yieldDurationMs,
      'isServerEnvironment': isServerEnvironment,
    };
  }

  /// create new config instance
  DataStoreConfig copyWith({
    PersistenceMode? persistenceMode,
    String? dbPath,
    String? dbName,
    String? spaceName,
    bool? ignoreUnknownFields,
    Duration? transactionTimeout,
    EncryptionConfig? encryptionConfig,
    MigrationConfig? migrationConfig,
    int? maxPartitionFileSize,
    @Deprecated('Use ToStore.setLogConfig() instead') bool? enableLog,
    @Deprecated('Use ToStore.setLogConfig() instead') LogLevel? logLevel,
    int? maxConcurrency,
    int? maxIoConcurrency,
    DistributedNodeConfig? distributedNodeConfig,
    int? cacheMemoryBudgetMB,
    bool? enablePrewarmCache,
    int? prewarmThresholdMB,
    double? vectorCacheBudgetRatio,
    ReadConsistency? defaultVectorReadConsistency,
    int? maxLogPartitionFileSize,
    int? logPartitionCycle,
    bool? enableJournal,
    int? logWriteBatchSize,
    int? writeBatchSize,
    int? maxFlushLatencyMs,
    int? maxOpenFiles,
    RecoveryDurability? defaultRecoveryDurability,
    bool? persistRecoveryOnCommit,
    TransactionIsolationLevel? defaultTransactionIsolationLevel,
    bool? enableTransactionCleanup,
    int? transactionCleanupIntervalMs,
    int? transactionMetaTtlMs,
    int? ttlCleanupIntervalMs,
    KvCapacityConfig? kvCapacityConfig,
    KvCapacityConfig? globalKvCapacityConfig,
    int? defaultQueryLimit,
    int? maxQueryOffset,
    int? yieldDurationMs,
    bool? isServerEnvironment,
  }) {
    return DataStoreConfig(
      persistenceMode: persistenceMode ?? this.persistenceMode,
      dbPath: dbPath ?? this.dbPath,
      dbName: dbName ?? this.dbName,
      spaceName: spaceName ?? this.spaceName,
      ignoreUnknownFields: ignoreUnknownFields ?? this.ignoreUnknownFields,
      transactionTimeout: transactionTimeout ?? this.transactionTimeout,
      encryptionConfig: encryptionConfig ?? this.encryptionConfig,
      migrationConfig: migrationConfig ?? this.migrationConfig,
      maxPartitionFileSize: maxPartitionFileSize ?? this.maxPartitionFileSize,
      enableLog: enableLog ?? this.enableLog,
      logLevel: logLevel ?? this.logLevel,
      maxConcurrency: maxConcurrency ?? this.maxConcurrency,
      maxIoConcurrency: maxIoConcurrency ?? this.maxIoConcurrency,
      distributedNodeConfig:
          distributedNodeConfig ?? this.distributedNodeConfig,
      cacheMemoryBudgetMB: cacheMemoryBudgetMB ?? this.cacheMemoryBudgetMB,
      enablePrewarmCache: enablePrewarmCache ?? this.enablePrewarmCache,
      prewarmThresholdMB: prewarmThresholdMB ?? this.prewarmThresholdMB,
      vectorCacheBudgetRatio:
          vectorCacheBudgetRatio ?? this.vectorCacheBudgetRatio,
      defaultVectorReadConsistency:
          defaultVectorReadConsistency ?? this.defaultVectorReadConsistency,
      maxLogPartitionFileSize:
          maxLogPartitionFileSize ?? this.maxLogPartitionFileSize,
      logPartitionCycle: logPartitionCycle ?? this.logPartitionCycle,
      enableJournal: enableJournal ?? this.enableJournal,
      logWriteBatchSize: logWriteBatchSize ?? this.logWriteBatchSize,
      writeBatchSize: writeBatchSize ?? this.writeBatchSize,
      maxFlushLatencyMs: maxFlushLatencyMs ?? this.maxFlushLatencyMs,
      maxOpenFiles: maxOpenFiles ?? this.maxOpenFiles,
      defaultRecoveryDurability:
          defaultRecoveryDurability ?? this.defaultRecoveryDurability,
      persistRecoveryOnCommit:
          persistRecoveryOnCommit ?? this.persistRecoveryOnCommit,
      defaultTransactionIsolationLevel: defaultTransactionIsolationLevel ??
          this.defaultTransactionIsolationLevel,
      enableTransactionCleanup:
          enableTransactionCleanup ?? this.enableTransactionCleanup,
      transactionCleanupIntervalMs:
          transactionCleanupIntervalMs ?? this.transactionCleanupIntervalMs,
      transactionMetaTtlMs: transactionMetaTtlMs ?? this.transactionMetaTtlMs,
      ttlCleanupIntervalMs:
          max(ttlCleanupIntervalMs ?? this.ttlCleanupIntervalMs, 60000),
      kvCapacityConfig: kvCapacityConfig ?? this.kvCapacityConfig,
      globalKvCapacityConfig:
          globalKvCapacityConfig ?? this.globalKvCapacityConfig,
      defaultQueryLimit: defaultQueryLimit ?? this.defaultQueryLimit,
      maxQueryOffset: maxQueryOffset ?? this.maxQueryOffset,
      yieldDurationMs: yieldDurationMs ?? this.yieldDurationMs,
      isServerEnvironment: isServerEnvironment ?? this.isServerEnvironment,
    );
  }
}

/// Persistence mode for the engine.
///
/// - [file]: Default durable mode backed by platform storage (files/web storage).
/// - [memory]: Pure in-memory mode. No file IO (including WAL/meta/config).
enum PersistenceMode {
  file,
  memory,
}

/// Distributed node configuration
class DistributedNodeConfig {
  /// Whether to enable distributed mode
  final bool enableDistributed;

  /// Cluster ID affiliation
  final int clusterId;

  /// Node ID
  final int nodeId;

  /// Central server URL
  final String? centralServerUrl;

  /// Node access token
  final String? accessToken;

  /// Whether to automatically fetch node information from central server
  final bool autoFetchNodeInfo;

  /// Central node communication timeout
  final Duration connectionTimeout;

  /// ID pre-allocation threshold percentage (async request for new batch when reaching this percentage)
  final double idFetchThreshold;

  const DistributedNodeConfig({
    this.enableDistributed = false,
    this.clusterId = 0,
    this.nodeId = 0,
    this.centralServerUrl,
    this.accessToken,
    this.autoFetchNodeInfo = true,
    this.connectionTimeout = const Duration(seconds: 30),
    this.idFetchThreshold = 0.7,
  });

  DistributedNodeConfig copyWith({
    bool? enableDistributed,
    int? clusterId,
    int? nodeId,
    String? centralServerUrl,
    String? accessToken,
    bool? autoFetchNodeInfo,
    Duration? connectionTimeout,
    double? idFetchThreshold,
  }) {
    return DistributedNodeConfig(
      enableDistributed: enableDistributed ?? this.enableDistributed,
      clusterId: clusterId ?? this.clusterId,
      nodeId: nodeId ?? this.nodeId,
      centralServerUrl: centralServerUrl ?? this.centralServerUrl,
      accessToken: accessToken ?? this.accessToken,
      autoFetchNodeInfo: autoFetchNodeInfo ?? this.autoFetchNodeInfo,
      connectionTimeout: connectionTimeout ?? this.connectionTimeout,
      idFetchThreshold: idFetchThreshold ?? this.idFetchThreshold,
    );
  }

  factory DistributedNodeConfig.fromJson(Map<String, dynamic> json) {
    return DistributedNodeConfig(
      enableDistributed: json['enableDistributed'] as bool? ?? false,
      clusterId: json['clusterId'] as int? ?? 0,
      nodeId: json['nodeId'] as int? ?? 0,
      centralServerUrl: json['centralServerUrl'] as String?,
      accessToken: json['accessToken'] as String?,
      autoFetchNodeInfo: json['autoFetchNodeInfo'] as bool? ?? true,
      connectionTimeout:
          Duration(milliseconds: json['connectionTimeoutMs'] as int? ?? 30000),
      idFetchThreshold: json['idFetchThreshold'] as double? ?? 0.7,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'enableDistributed': enableDistributed,
      'clusterId': clusterId,
      'nodeId': nodeId,
      'centralServerUrl': centralServerUrl,
      'accessToken': accessToken,
      'autoFetchNodeInfo': autoFetchNodeInfo,
      'connectionTimeoutMs': connectionTimeout.inMilliseconds,
      'idFetchThreshold': idFetchThreshold,
    };
  }
}

/// Transaction isolation levels
enum TransactionIsolationLevel {
  /// Read committed: readers only see committed data
  readCommitted,

  /// Serializable (SSI): Serializable Snapshot Isolation
  serializable,
}

/// Recovery-log durability guarantee before a write is acknowledged.
enum RecoveryDurability {
  /// Asynchronous recovery-log queue (fastest).
  ///
  /// Entries are enqueued in memory and the call returns immediately; a
  /// background pump drains them to the OS page cache.
  ///
  /// - Safe against graceful application exit.
  /// - On sudden crash/kill, only the still-queued tail may be lost.
  async,

  /// Synchronous OS page-cache append (balanced, default).
  ///
  /// Recovery-log entries reach the OS page cache before the call returns
  /// (no physical disk sync).
  ///
  /// - Durable against application crashes, uncaught exceptions, and process kills (OOM).
  /// - Vulnerable only to sudden power loss before the OS writes dirty pages out.
  standard,

  /// Synchronous physical disk flush (highest durability).
  ///
  /// Recovery-log entries are written to the OS and forced to stable storage
  /// before the call returns.
  ///
  /// - Durable against sudden power cuts, kernel panics, and hardware crashes.
  /// - Slower due to physical media sync latency.
  durable,
}

/// Encryption type enumeration for data encoding and encryption
enum EncryptionType {
  /// No encryption (highest performance)
  none,

  /// XOR obfuscation (lightweight, fast, provides basic privacy protection)
  /// Recommended for most use cases to balance security and performance
  xorObfuscation,

  /// ChaCha20-Poly1305 AEAD encryption (pure Dart implementation)
  /// Faster than AES-GCM in pure Dart, compatible with mainstream libraries
  chacha20Poly1305,

  /// AES-256-GCM AEAD encryption (pure Dart implementation)
  /// Industry standard, slower than ChaCha20-Poly1305 in pure Dart
  aes256Gcm,
}

extension EncryptionTypeExtension on EncryptionType {
  /// Convert encryption type to integer for storage
  int toInt() {
    switch (this) {
      case EncryptionType.none:
        return 0;
      case EncryptionType.xorObfuscation:
        return 1;
      case EncryptionType.chacha20Poly1305:
        return 2;
      case EncryptionType.aes256Gcm:
        return 3;
    }
  }

  /// Convert encryption type to string for configuration
  String toConfigString() {
    switch (this) {
      case EncryptionType.none:
        return 'none';
      case EncryptionType.xorObfuscation:
        return 'xor';
      case EncryptionType.chacha20Poly1305:
        return 'chacha20';
      case EncryptionType.aes256Gcm:
        return 'aes256';
    }
  }

  /// Create encryption type from integer
  static EncryptionType fromInt(int value) {
    switch (value) {
      case 0:
        return EncryptionType.none;
      case 1:
        return EncryptionType.xorObfuscation;
      case 2:
        return EncryptionType.chacha20Poly1305;
      case 3:
        return EncryptionType.aes256Gcm;
      default:
        return EncryptionType.xorObfuscation; // Default fallback
    }
  }

  /// Create encryption type from configuration string
  static EncryptionType fromConfigString(String value) {
    switch (value.toLowerCase()) {
      case 'none':
        return EncryptionType.none;
      case 'xor':
      case 'xor_obfuscation':
        return EncryptionType.xorObfuscation;
      case 'chacha20':
      case 'chacha20_poly1305':
      case 'chacha20-poly1305':
        return EncryptionType.chacha20Poly1305;
      case 'aes256':
      case 'aes_256_gcm':
      case 'aes-256-gcm':
        return EncryptionType.aes256Gcm;
      default:
        return EncryptionType.xorObfuscation; // Default fallback
    }
  }
}

/// Encryption scope configuration
enum EncryptionScope {
  /// Default standard encryption, encrypts key data such as table data, index data, and log data.
  standard,

  /// Full encryption, encrypts the entire engine files completely.
  full,
}

extension EncryptionScopeExtension on EncryptionScope {
  /// Convert encryption scope to string for configuration
  String toConfigString() {
    switch (this) {
      case EncryptionScope.standard:
        return 'standard';
      case EncryptionScope.full:
        return 'full';
    }
  }

  /// Create encryption scope from configuration string
  static EncryptionScope fromConfigString(String? value) {
    if (value == null) return EncryptionScope.standard;
    switch (value.toLowerCase()) {
      case 'standard':
        return EncryptionScope.standard;
      case 'full':
        return EncryptionScope.full;
      default:
        return EncryptionScope.standard;
    }
  }
}

/// Engine built-in KEK when [EncryptionConfig.encryptionKey] is null.
///
/// Protects GlobalConfig (incl. AppliedEncryption). Rotating this key does not
String get defaultEncryptionKey => deriveBuiltinKey('encryption_v1');

/// Engine built-in DEK seed when [EncryptionConfig.encodingKey] is null.
String get defaultEncodingKey => deriveBuiltinKey('encoding_v1');

/// Encryption configuration for data store
class EncryptionConfig {
  /// Encryption type for data encoding
  /// Used for encrypting table data, log files, index data, and other critical privacy data
  final EncryptionType encryptionType;

  /// Encoding key for encoding/decoding data (DEK).
  /// If null, [defaultEncodingKey] is used.
  final String? encodingKey;

  /// Security key protecting encodingKey and other critical information (KEK).
  /// If null, [defaultEncryptionKey] is used.
  /// Rotate online via `rotateEncryptionKey` -- does not rewrite table data.
  final String? encryptionKey;

  /// The encryption scope configures how much of the database engine is encrypted.
  /// standard: Default standard encryption, encrypts key data such as table data, index data, and log data.
  /// full: Full encryption, encrypts the entire engine files completely.
  final EncryptionScope encryptionScope;

  const EncryptionConfig({
    this.encryptionType = EncryptionType.none,
    this.encodingKey,
    this.encryptionKey,
    this.encryptionScope = EncryptionScope.standard,
  });

  /// Effective encoding key (user or built-in default).
  String resolveEncodingKey() {
    if (encodingKey != null && encodingKey!.isNotEmpty) {
      return encodingKey!;
    }
    return defaultEncodingKey;
  }

  /// Effective encryption key (user or built-in default).
  String resolveEncryptionKey() {
    if (encryptionKey != null && encryptionKey!.isNotEmpty) {
      return encryptionKey!;
    }
    return defaultEncryptionKey;
  }

  /// True when vector pages should be encrypted ([EncryptionScope.full]).
  bool get shouldEncryptVectorIndex {
    if (encryptionType == EncryptionType.none) return false;
    return encryptionScope == EncryptionScope.full;
  }

  /// Create from JSON
  factory EncryptionConfig.fromJson(Map<String, dynamic> json) {
    return EncryptionConfig(
      encryptionType: json['encryptionType'] != null
          ? EncryptionTypeExtension.fromConfigString(
              json['encryptionType'] as String,
            )
          : EncryptionType.xorObfuscation,
      encodingKey: json['encodingKey'] as String?,
      encryptionKey: json['encryptionKey'] as String?,
      encryptionScope: json['encryptionScope'] != null
          ? EncryptionScopeExtension.fromConfigString(
              json['encryptionScope'] as String?,
            )
          : EncryptionScope.standard,
    );
  }

  /// Convert to JSON
  Map<String, dynamic> toJson() {
    return {
      'encryptionType': encryptionType.toConfigString(),
      if (encodingKey != null) 'encodingKey': encodingKey,
      if (encryptionKey != null) 'encryptionKey': encryptionKey,
      'encryptionScope': encryptionScope.toConfigString(),
    };
  }

  /// Create a copy with modified fields
  EncryptionConfig copyWith({
    EncryptionType? encryptionType,
    String? encodingKey,
    String? encryptionKey,
    bool clearEncryptionKey = false,
    EncryptionScope? encryptionScope,
  }) {
    return EncryptionConfig(
      encryptionType: encryptionType ?? this.encryptionType,
      encodingKey: encodingKey ?? this.encodingKey,
      encryptionKey:
          clearEncryptionKey ? null : (encryptionKey ?? this.encryptionKey),
      encryptionScope: encryptionScope ?? this.encryptionScope,
    );
  }

  @override
  String toString() {
    return 'EncryptionConfig('
        'encryptionType: $encryptionType, '
        'encryptionScope: $encryptionScope)';
  }
}

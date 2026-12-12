# Changelog

All notable changes to this project will be documented in this file.

## 3.6.6

### Changed
- Updated Web conditional imports to the modern standard for Flutter 3.52+ compatibility, replacing deprecated legacy Web JS conditional imports.
- Updated repository URLs to the TowayWorld GitHub organization and license copyright to `toway.world`.

## 3.6.5

### Added
- Added `ReadConsistency` (`auto` / `strong` / `eventual`) to control whether newly written vectors are searchable before background sync completes. Configure per query via `consistency` on `vectorSearch` / `matchVector` / `orMatchVector`, or set the instance default with `DataStoreConfig.defaultVectorReadConsistency` (default `auto`).
- Added optional `modules` on `ToStore.open` / `ToStore.memory` for size-sensitive apps: omit unused vector / full-text / sparse retrieval to shrink release packages (typically ~1–1.8 MB per architecture). Default remains `all`. Presets: `core` (tables + KV), `vector`, `textSparse`; combine with `+`. Pass the same `modules` at every open site; using a disabled capability throws `DbException` (`ResultType.devModuleNotEnabled`).
- Added `TextIndexConfig` (`emitCjkUnigrams`, `foldDiacritics`) on `IndexSchema` (`textConfig`) for `IndexType.text` indexes. Updates apply to subsequent writes and queries without rebuilding existing indexes.

### Changed
- Enhanced built-in full-text indexing with zero-dependency universal multilingual support—requiring no external tokenizers or dictionaries—covering whitespace-delimited scripts (Latin, Cyrillic, Arabic, Indic, Vietnamese, etc.), CJK/Kana/Hangul, and spaceless Southeast Asian scripts (Thai, Lao, Myanmar, Khmer). Also added precision matching for compound and symbol-bearing tokens (e.g. `C++`, `.NET`, `AT&T`, `$100`, `alice@example.com`, `ToStore-v3.6.5`, `1920*1080`) in both `TextQuery.text` and `TextQuery.terms`, and improved CJK write throughput with backward-compatible, zero-rebuild indexing.
- Reduced overall release package size and removed the third-party `archive` dependency with a built-in zero-dependency ZIP implementation.
- Optimized flush batch sizing to reduce peak memory pressure under mixed write workloads.

## 3.6.3

### Added
- Added `db.updateSchema(...).renamePrimaryKey(newName)` as a convenience method for primary key renaming.

### Changed
- `db.rotateEncryptionKey` now takes `required String? newKey`. Pass `null` or `""` to switch back to the engine built-in encryption key. Whitespace is kept as entered and is not treated as empty.
- Optimized full-text tokenization.
- Hardened cross-platform binary verification and 64-bit precision consistency across Web (JS / Wasm) and native environments.

### Fixed
- Encrypted databases now open normally when switching between Wasm and non-Wasm web builds.

## 3.6.1

### Added
- Added lexical text indexes (`IndexType.text`, full-text / keyword retrieval via `matchText`) and neural sparse indexes (`IndexType.sparse`, `matchSparse`), with hybrid fusion; designed to scale beyond tens of billions of records.
- Added optional `minScore` to `db.vectorSearch(...)` (same relevance floor as `matchVector`).
- Added table/KV capacity eviction (`CapacityConfig`: `maxEntries` / `maxBytes`, `fifo` / `lru`) with online schema enable/disable.

### Changed
- Improved the Normalized Relevance Score (`score`): relevance in `0.0 ~ 1.0` (higher = more relevant). Use `minScore` to keep strong matches; use `rawScore` / `distance` for the physical metric. The published score baseline is for typical embeddings (dimensions ≥ 128).
- Multi-way hybrid fusion now defaults to `weightedScore` so fused `score` stays on the same relevance scale; use `.fusionMethod(RetrievalFusionMethod.rrf)` for rank-only fusion.
- `TableTtlConfig.sourceField` is now **required** for new tables and when enabling TTL on a table that did not previously use TTL. Tables that already persist TTL with an omitted `sourceField` remain compatible and are not forced to rebuild.

## 3.6.0

### Added
- Added `RecoveryDurability` (`standard`, `durable`, `async`) and optional `durability` parameter across write operations (CRUD, batch, KV, and chained updates/deletes) to configure self-healing recovery policies when returning operation results.
- Added `defaultRecoveryDurability` to `DataStoreConfig` to set the instance-wide default recovery policy upon operation response.
- Added `FlushMode` (`recovery`, `recoveryDurable`, `full`) for `db.flush(mode: ...)`.
- Added optional `flush` to `close()` (default `true`); `flush: false` for fast shutdown without persisting outstanding writes.

### Changed
- Optimized database initialization and first-startup performance.
- Optimized vector search throughput (up to ~10×) and vector index build speed (about 2× faster / ~50% less build time).
- `matchVector` / `orMatchVector` now take `VectorData queryVector` (aligned with `db.vectorSearch`); wrap lists via `VectorData.fromList(...)`.
- `db.flush()` now defaults to `FlushMode.full`. Deprecated `flushStorage`; use `mode` instead.
- `deleteDatabase` closes with `flush: false` before removing files.

### Fixed
- Fixed child-table foreign key cascade during batch insert incorrectly treating newly inserted parent records as missing.

## 3.5.1

### Changed
- Optimized pub points only for the latest Dart 3.13 static analysis.

## 3.5.0

### Added
- **Major improvement**: Added zero-impact background execution for heavy database maintenance tasks (including structure migrations, encryption key rotation, and massive deletions or updates), allowing long-running services and AI agents to upgrade and iterate seamlessly.
- Added instant database shutdown and space switching by gracefully pausing background operations and resuming from checkpoints on next launch, eliminating potential delays.
- Added dynamic field storage layout and optimized index building to support schema modifications (such as adding or dropping fields) without requiring full table data rewrites.
- Added `next()` and `prev()` methods to `QueryResult` for seamless and stateful cursor-based pagination.
- Added `ResultStatus` (along with `SuccessStatus` and `GeneralStatus`) to represent granular item-level diagnostic outcomes, optimized for AI agents and automated scripts to precisely inspect operation results.
- Added `LogRecord` structure and `LogLevel.critical` level for human-intervention-required events.
- Added configurable `EncryptionScope` (`standard` and `full`) to `EncryptionConfig` to allow users to customize the database encryption boundary, **`db.rotateEncryptionKey()`** for online `encryptionKey` rotation without rewriting encrypted data..

### Changed
- Changed `db.updateSchema(...)` return value from a plain `String` (taskId) to `SchemaUpdateResult` to carry validation statuses, task identifier, estimated duration, and migration write mode.
- Deprecated `LogConfig.setConfig` in favor of `ToStore.setLogConfig()`.
- Standardized response models (`DbResult`, `QueryResult`, `TransactionResult`) and exception model `DbException` under a unified diagnostic architecture.
- Refactored `ResultType` to support granular error classifications with unique numeric codes and semantic string keys (`codeKey`).
- Renamed `nextCursor` and `prevCursor` to `nextCursorToken` and `prevCursorToken` to clarify their role as stateless pagination tokens.
- Optimized cursor pagination resilience to fully support complex queries and multi-table joins.
- Deprecated `DbResult.isSuccess`, `DbResult.type`, `successKeys`, `failedKeys`, and `TransactionResult.isSuccess` in favor of `hasErrors`, `firstType`, and `firstPrimaryKey` to eliminate semantic ambiguities in batch operations.

### Fixed
- Fixed missing `.watch()` notifications for table clearing, drop table, restoration, and batch insert operations.


## 3.1.2

### Fixed
- Urgently fixed cache update issues for new key-value update operations (e.g., `setMany`) introduced in 3.1.1.
- Urgently fixed cache update issues for new table batch update operations (e.g., `batchUpdate`) introduced in 3.1.1.
- Fixed glibc `statvfs` FFI struct field padding on 64-bit Linux to prevent memory heap corruption and crashes when retrieving disk free space.

### Changed
- Improved comprehensive benchmark testing for all new interfaces to prevent similar issues in future releases.

## 3.1.1

### Fixed
- Fixed `upsert` validation for numeric unique keys
- Optimized database lifecycle resilience during space switching and closure.

### Added
- Added `batchUpdate` bulk update interface.
- Added `db.kv` namespace for advanced Key-Value operations (e.g., `db.kv.get()`, `db.kv.clear()`, `db.kv.count()`, `db.kv.setMany()`).

### Changed
- Standardized the database shutdown and cleanup pipeline for improved stability.
- Improved documentation navigation compatibility
- Optimized memory cleanup
- Optimized `count()` performance
- Enhanced system table protection to prevent accidental manual deletion/clearing of critical internal tables.
- Optimized query channel performance, significantly improving the performance of data operations including queries, bulk inserts, and bulk updates.
- Optimized resource-aware scheduling for improved resource management.
- Optimized dense computation and parallel thread scheduling for better isolate dispatch efficiency and high-volume batch processing performance.
- Optimized very large update and delete operations.



## 3.1.0

### Added
- Added support for key-value TTL expiration automatic cleanup via `setValue(..., {Duration? ttl, DateTime? expiresAt})`
- Added support for key-value data state monitoring via `db.watchValue` and `db.watchValues` to facilitate UI refreshing
- Added some semantic queries: support `whereTrue`、`whereFalse`、`whereEmpty`、`whereNotEmpty`、`whereStartsWith`、`whereEndsWith`

### Changed
- Optimized benchmark tests
- Optimized documentation and multi-language

### Fixed
- Fixed global config cache state leakage between different database instances in the same process.

## 3.0.9

### Changed
- Optimized `upsert` handling for concurrently executed records when the primary key and unique key contain the same value
- Optimized WebAssembly build support on the Web platform
- Optimized table structure migration validation
- Improved table structure migration and integrity check error reporting, providing detailed failure reasons

### Fixed
- Fixed an issue where composite index queries could fall back to table scans

## 3.0.8

### Added
- Added aggregation functions: `sum()`, `avg()`, `min()`, `max()`
- Added `groupBy()`, `having()`, `distinct()` query support
- Added `Agg` helper for inline aggregation in `select()`
- Added `tableExists` API to check whether a table is defined in the database schema (space‑agnostic)
- Added `query('table').exists()` chain API for efficient existence checks based on conditions without loading full records
- Added table schema TTL configuration and automatic expiration cleanup for time-based data
- Added pure memory mode (`ToStore.memory()`), providing ultra-high performance for scenarios like data caching, temporary computation, or diskless environments

### Fixed
- Fixed `count()` consistency with write buffer and index scan paths
- Fixed type cast error in aggregation return values

### Changed
- Changed license from MIT to Apache License 2.0
- Optimized `watch()` with adaptive debounce to coalesce high-frequency data change notifications, avoiding redundant re-queries under burst writes
- Optimized `batchInsert` insertion performance for large-scale batch write scenarios
- Optimized Windows performance

## 3.0.5

### Added
- Added `ToCrypto` for encrypting specific field values
- Added `batchUpsert` for batch upsert operations
- Added atomic condition judgment expressions for conditional updates and logic in expressions

### Changed
- Intelligent workload scheduling for more stable behavior under very large data volumes
- Adjusted `upsert` API: removed chained query conditions; use atomic condition expressions for conditional upsert logic
- `switchSpace` and `close`: added `keepActive` / `keepActiveSpace` options to manage active space for “keep login state” and “logout” scenarios, avoiding extra open-then-switch flow; opening with default space can use stored active space so the first open lands in the last used space
- Optimized constraint and migration prompt wording and consistency
- Standardized README and translation docs (multi-space, login state, and close examples)
- Optimized documentation
- Optimized initialization loading

### Fixed
- Fixed Windows file handle issues caused by atomic replacement and stream reading
- Fixed vulnerability where the system could treat numeric values as bigint by default
- Fixed numerical precision issues on Web

## 3.0.2

### Added
- Added foreign key support with comprehensive relationship management and referential integrity enforcement
- Added atomic expression update operations for efficient batch data modifications
- Added AES encryption support for critical data including logs, indexes, and table data, with device fingerprint binding for enhanced security
- Added data change listeners for arbitrary queries, enabling automatic UI refresh when data changes
- Added cursor-based pagination support for efficient large dataset navigation

### Changed
- Enhanced WAL (Write-Ahead Logging) and journal recovery mechanisms to handle catastrophic failures, power outages, and premature application shutdowns, ensuring data integrity through comprehensive benchmark testing
- Enhanced transaction handling with improved reliability and performance
- Optimized storage space usage, reducing data footprint
- Improved pure Dart environment support for better server-side compatibility
- Refined partitioning strategy with B+ tree, implementing file-level tree node structures to support TB and PB-scale data volumes on edge devices
- Optimized parallel scheduling mechanism for better resource utilization and performance
- Enhanced TreeCache caching mechanism for improved memory efficiency and access speed
- Improved UI responsiveness and smoothness across various operations

## 2.2.3

### Changed
- Optimized storage path acquisition in pure Dart environments (like servers) to be more reliable and efficient.

## 2.2.2

### Removed
- Removed automatic query cache management. A more efficient caching mechanism is now in place, making it unnecessary for non-large-scale data scenarios.

### Changed
- Optimized UI smoothness and responsiveness for large-scale data insertion, deletion, and updates.
- Improved performance for `limit`, sorting, and pagination.
- Feat: Intelligent idle task mechanism for optimized power consumption and data safety on mobile devices.

### Fixed
- Fixed a path issue that occurred when using a custom `dbName`.
- Fixed an issue where parallel searches would return prematurely upon finding a result.
- Fixed an issue where key changes during initialization would not be logged.

## 2.1.6

### Changed
- Refactored the value matching engine for more precise and efficient algorithm implementation.
- Adjusted the return type of `setValue` to `DbResult` for a more consistent and informative result model.
- Optimized `compute` performance by refining task distribution and resource management.
- Fine-tuned the query optimizer for better execution plan generation and improved query performance.
- Enhanced benchmark tests and data view.

## 2.1.5

### Added
- Added `DataType.json` to support JSON and Map data types.
- Added benchmark tests to simulate production environments with hundreds of thousands of concurrent operations (insert, update, delete, query) across multiple tables. This enables one-click validation of all database APIs and functional integrity, enhancing reliability.
- Added a data view for a more direct and intuitive data manipulation experience.

### Changed
- Optimized space management.

## 2.1.4

### Added
- Implemented a unified parallel computing scheduler to manage and execute concurrent tasks efficiently.
- Introduced `noQueryCache` method to allow explicit disabling of the query cache for individual queries.
- Added performance testing and one-click validation for all database interfaces, enabling comprehensive automated integrity checks.

### Changed
- Optimized CPU-intensive operations by offloading them to background isolates, ensuring a smooth UI experience while maximizing computational throughput.
- Enhanced memory management with granular scheduling for multi-level cache systems.
- Re-architected indexing algorithms for improved scalability and performance with large-scale datasets.
- Significantly improved the throughput of write and delete buffers for high-volume data operations.
- Refined query cache mechanisms for better performance and control.

### Fixed
- Resolved a memory overflow issue in the caching system when handling ultra-large datasets.

## 2.1.2

### Changed
- Optimized cache cleanup logic for large-scale data scenarios.
- Refined B+Tree node splitting algorithm to handle high-volume index data more robustly.
- Optimized retrieval algorithms for binary search and range queries.

### Fixed
- Addressed an issue in the query cache cleanup mechanism.

## 2.1.0

### Added
- Added `DefaultValueType` to support default values that automatically fill current timestamp

### Changed
- Enhanced B+Tree index structure for optimized retrieval efficiency and data access speed
- Improved data repair mechanisms for better consistency and reliability
- Optimized hash calculation algorithm for table structure comparison
- Improved overall system stability and reliability with comprehensive testing under high-load conditions

### Fixed
- Fixed issues during index deletion process

## 2.0.8

### Added
- Implemented comprehensive intelligent parallel processing mechanism for database operations, boosting performance by several times
- Added advanced computational models for cparallel processing
- Introduced dynamic resource allocation system for optimized memory management
- Enhanced buffering mechanism with predictive data loading capabilities

### Changed
- Completely redesigned index architecture for faster data retrieval and reduced latency
- Optimized buffer management with improved write/delete handling
- Enhanced memory usage through dynamic allocation based on workload patterns
- Refined error handling and recovery processes for increased reliability


### Fixed
- Resolved concurrency issues in high-load environments

## 2.0.6

### Added
- Added `useQueryCache` and `clearQueryCache` APIs for fine-grained developer control over query caching
- Enhanced query capabilities with new `condition`, `whereCustom` methods and `QueryCondition` builder
- Implemented support for infinitely nestable complex query conditions with fully customizable data retrieval logic

### Changed
- Optimized indexing algorithms for improved data retrieval performance
- Enhanced parallel processing mechanism for data migrations, increasing migration efficiency
- Improved documentation examples with additional complex query scenarios

### Fixed
- Fixed issue where primary keys were not properly included in regular field indexes
- Resolved JOIN operation failures when primary and foreign keys had different types
- Implemented automatic repair for corrupted index structures, improving system stability

## 2.0.3

### Changed
- Adjusted whether to delete backup files and whether to compress backup files when restoring them

### Fixed
- Fixed the zip compression issue of backup files on the web platform

## 2.0.2

### Changed
- Adjust document example


## 2.0.1

### Fixed
- Fixed string comparison issue where values with and without quotes weren't being matched comparison
- Improved query execution for secondary indexes when handling string values
- Fixed empty results when querying non-primary index fields with quoted string values


## 2.0.0

### Added
- Cross-platform support for Web, Linux, Windows, Mobile, and Mac platforms
- Neural network-inspired distributed architecture with interconnected node topology
- Efficient data partitioning mechanism for distributed processing
- Isolate parallel processing for improved read/write operations with dynamic workload balancing
- Multi-node computational network for parallel data operations
- Resource-aware distributed processing framework
- Distributed primary key algorithms (sequential, timestampBased, datePrefixed, shortCode)
- Support for unlimited node expansion with adaptive scaling
- Intelligent schema migration with precise table/field rename detection and automatic data migration
- Stream query interface (`streamQuery`) for efficient large data processing
- ChaCha20Poly1305 encryption algorithm for secure table data encoding/decoding
- Startup caching mechanism for faster application launch
- Enhanced data retrieval capabilities with optimized indexing and search patterns

### Changed
- Complete architecture overhaul to support network-based distributed processing
- Enhanced cross-platform storage abstraction with efficient data distribution
- Intelligent workload distribution across computational nodes


### Changed
- Optimized large file handling with chunked storage support

### Fixed
- Fixed file path handling issues in cross-platform environments

## 1.8.8

### Changed
* Improved auto increment setting validation and handling
* Enhanced data type validation with better error messages
* Added automatic primary key type conversion for auto increment
* Fixed DateTime serialization and validation
* Improved error handling in file operations

## 1.8.7

### Breaking Changes
- Renamed `renameTo` to `renameTable`
- Changed field operation naming to be more consistent:
  - `dropField` -> `removeField`
  - `dropIndex` -> `removeIndex`

### Enhancements
- Improved schema migration logic
- Optimized file operations using FileManager

### Bug Fixes
- Fixed transaction handling in schema operations

## 1.8.6

* Update topics in pubspec.yaml
* Fix data type conversion in DataStoreImpl

## 1.8.5

### Added
- Added automatic schema upgrade support through `schemas` parameter
- Added chainable schema update operations for table structure modifications
- Added comprehensive example for schema upgrades and migrations

### Changed
- Improved table structure upgrade mechanism
- Enhanced documentation with schema upgrade examples
- Optimized constraint checking


## 1.8.4

### Added
  - Added `upsert()` for auto upsert data
  - Supports both where conditions and primary key matching
  - Chain-style API consistent with other operations
  - Added array data type for storing List values
  - Added array comparison and sorting support
  - Optimized array type validation


## 1.8.3

* Added multi-language documentation support (日本語, 한국어, Español, Português, Русский, Deutsch, Français, Italiano, Türkçe)
* Reorganized documentation structure under docs/translations directory

## 1.8.2

### Changed
- Optimized multi-space switching
- Refined documentation examples

## 1.8.1

### Added
- Performance optimization for file operations
- Enhanced backup efficiency
- Improved index performance
- Basic cache strategy improvements

### Changed
- Optimized query execution
- Enhanced memory usage
- Improved logging details
- Updated documentation

## 1.8.0

### Added
- Performance improvements for multi-space operations
- Enhanced query optimization
- Basic monitoring capabilities
- Extended documentation

### Changed
- Optimized storage engine performance
- Enhanced query execution
- Improved resource utilization

## 1.7.2

### Changed
- Enhanced query performance
- Optimized index usage
- Improved cache efficiency
- Better resource management

## 1.7.1

### Changed
- Optimized query execution
- Enhanced memory usage
- Improved space management
- Updated documentation

## 1.7.0

### Added
- Enhanced query optimization
- Improved backup functionality
- Basic monitoring support
- Extended documentation

### Changed
- Optimized resource usage
- Improved performance
- Enhanced documentation

## 1.6.1

### Changed
- Enhanced operation efficiency
- Optimized resource usage
- Improved documentation
- Better developer experience

## 1.6.0

### Added
- Basic backup and restore
- File-based security features
- Improved backup strategies
- Enhanced error handling

### Changed
- Enhanced query performance
- Improved space management
- Better error handling

## 1.5.0

### Added
- Basic indexing system
- Query result caching
- Basic monitoring

### Changed
- Improved query optimizer
- Enhanced backup system
- Better error reporting

## 1.4.0

### Added
- Basic transaction support
- concurrency control
- Enhanced error handling
- Basic migration support

### Changed
- Performance optimization
- Enhanced error handling
- Improved documentation

## 1.3.0

### Added
- Basic backup system
- Simple recovery tools
- Index improvements
- Query optimization

### Changed
- Better space management
- Improved error handling
- Enhanced documentation

## 1.2.0

### Added
- Basic query builder
- Enhanced type handling
- Simple validation
- Basic logging

### Changed
- Improved performance
- Basic security
- Enhanced documentation

## 1.1.0

### Added
- Enhanced query capabilities
- Basic transaction support
- Error handling
- Simple caching

### Changed
- Performance optimization
- Type safety improvements
- Documentation updates

## 1.0.0

### Added
- First stable release
- Basic CRUD operations
- Simple query system
- File-based storage
- Documentation

## 0.5.0

### Added
- Beta release
- Basic storage engine
- Multi-space optimization
- Global tables support
- Simple indexing
- Query improvements

### Changed
- Enhanced space switching
- Improved isolation
- Better data handling

## 0.4.0

### Added
- Enhanced multi-space features
- Global data sharing
- Space switching
- Basic type support
- Documentation

### Changed
- Space isolation
- Data sharing mechanism
- Space management

## 0.3.0

### Added
- Multi-space architecture foundation
- Global tables initial support
- Space switching mechanism
- Core functionality
- Basic CRUD operations
- Simple queries

### Changed
- Storage structure for multi-space
- Data isolation mechanism
- Space management

## 0.2.0

### Added
- Core system implementation
- File handling
- Error handling
- Type support

## 0.1.0

### Added
- Initial development release
- Basic file structure
- Core interfaces
- Simple storage implementation

## 0.0.1

### Added
- Project initialization
- Basic project structure
- Development environment setup

---
id: tostore-ai-02-lifecycle
title: Lifecycle
audience: coding-agent
source_apis:
  - ToStore.open
  - ToStore.memory
  - ToStore.close
  - ToStore.deleteDatabase
  - ToStore.flush
  - ToStore.getVersion
  - ToStore.setVersion
version: 3.x
status: complete
---

# Lifecycle

## Purpose

Create, initialize, observe startup, flush, close, and destroy ToStore instances.

## Preferred constructors

### `ToStore.open`

**Signature (conceptual):**

```dart
static Future<ToStore> open({
  String? dbPath,
  String? dbName,
  DataStoreConfig? config,
  List<TableSchema> schemas = const [],
  ToStoreModules modules = ToStoreModules.all,
  StartupProgressCallback? onStartupProgress,
  Future<void> Function(ToStore db)? onConfigure,
  Future<void> Function(ToStore db)? onCreate,
  Future<void> Function(ToStore db)? onOpen,
  bool reinitialize = false,
  bool noPersistOnClose = false,
  bool applyActiveSpaceOnDefault = true,
})
```

- **MUST** use this for persistent databases.
- Multi-instance: different `dbPath` and/or `dbName` → different instances.
- `dbPath` / `dbName` arguments override the same fields on `config`.
- `schemas`: initial/declarative schemas for automatic migration (typical mobile apps).
- `modules`: optional capability preset (`ToStoreModules.all` by default — enables dense vector, BM25 full-text, and neural sparse retrieval out of the box). Using vector/text/sparse DDL, writes, or queries when the matching capability is disabled throws `DbException` with `ResultType.devModuleNotEnabled` (24002).
- **Release binary size slimming** — same `ToStore.open` / `ToStore.memory` API; pass a narrower `ToStoreModules` preset at every call site so unused retrieval capabilities are removed from release builds:
  - Full retrieval (default): omit `modules` (or `modules: ToStoreModules.all`)
  - Core tables + KV only: `modules: ToStoreModules.core`
  - Core + dense vector only: `modules: ToStoreModules.vector`
  - Core + full-text/sparse only: `modules: ToStoreModules.textSparse`
  - Combine subsets freely: `ToStoreModules.vector + ToStoreModules.textSparse`
- `applyActiveSpaceOnDefault`: when true, opening space `default` may restore last active space.
- `reinitialize`: force close-then-open; pair with `noPersistOnClose: true` when skipping buffer flush on that close (maps to `close(flush: false)`).

### `ToStore.memory`

```dart
static Future<ToStore> memory({
  String? dbName,
  DataStoreConfig? config,
  List<TableSchema> schemas = const [],
  ToStoreModules modules = ToStoreModules.all,
  Future<void> Function(ToStore db)? onConfigure,
  Future<void> Function(ToStore db)? onCreate,
  Future<void> Function(ToStore db)? onOpen,
  bool reinitialize = false,
})
```

- No WAL / recovery / meta persistence; data lives in memory.
- Engine forces `PersistenceMode.memory`, disables journal, etc.
- Use for tests, ephemeral session stores, fast in-process caches.

### Deprecated (MUST NOT in new code)

- `factory ToStore({...})`
- `Future<void> initialize({...})`

## Instance properties / methods

| API | Returns | Notes |
| :--- | :--- | :--- |
| `config` | `DataStoreConfig` | Live config |
| `currentSpaceName` | `String?` | Active space |
| `instancePath` | `String?` | Final storage directory |
| `getVersion()` | `Future<int>` | User-defined only |
| `setVersion(int)` | `Future<void>` | User-defined only |
| `flush({FlushMode mode = FlushMode.full})` | `Future<void>` | Explicit durability barrier (rarely needed; see Hard Rules) |
| `close({bool flush = true, bool keepActiveSpace = true})` | `Future<void>` | Releases instance from pool; `flush: false` skips persisting outstanding writes after quiesce (still stops background work); `keepActiveSpace: false` clears active space (e.g. logout) |
| `deleteDatabase({dbPath, dbName})` | `Future<void>` | Deletes DB files (closes with `flush: false`); removes instance from pool |

## FlushMode

| Mode | Behavior |
| :--- | :--- |
| `recovery` | Fastest. Ensures crash-safe recovery (survives app crash; power loss may still lose data). |
| `recoveryDurable` | Slower. Ensures power-loss safe recovery so startup can recover all committed data. |
| `full` | Default, most expensive. Persists all pending table and index data to physical storage. |

## Startup progress

```dart
typedef StartupProgressCallback = void Function(
  double progress, // 0.0–1.0
  DbStartupStage stage,
);
```

See enum `DbStartupStage` in package exports.

## Canonical example

```dart
import 'package:tostore/tostore.dart';

Future<ToStore> openAppDb(String path) {
  return ToStore.open(
    dbPath: path,
    dbName: 'app',
    schemas: const [/* TableSchema... */],
    onStartupProgress: (p, stage) {
      // optional UI / Agent progress
    },
  );
}
```

## Mobile vs server (summary)

- **Mobile/desktop apps:** often pass `schemas` at `open`; use path_provider (or equivalent) on mobile.
- **Server/Agent:** may create tables dynamically; tune `DataStoreConfig` (`isServerEnvironment`, concurrency, partition sizes). Details in **Config & Security**.

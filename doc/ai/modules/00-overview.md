---
id: tostore-ai-00-overview
title: Overview
audience: coding-agent
version: 3.x
status: complete
---

# Overview

## Introduction & Core Capabilities

ToStore is a modern data engine for the AGI era, covering local, edge, and cloud scenarios with a unified architecture. Packaged as a pure Dart library (no native C/C++ binary bundling or platform-channel setup required), it runs with one consistent API across Android, iOS, macOS, Windows, Linux, Web, and Dart servers.

It unifies relational structured data, key-value, dense vectors, neural sparse vectors, and unstructured text, with built-in full-text search (lexical / BM25 retrieval), dense vector search (ANN), neural sparse retrieval, and multimodal hybrid retrieval (multi-way recall fusion). Under the hood, core read/write and retrieval performance are decoupled from total data scale—it does not require keeping the full dataset in RAM, so even an ordinary edge single machine can sustain ultra-large datasets with capacity bounded by available disk storage.

Runtime dynamic modeling and non-blocking execution paths keep architecture evolution always online: declarative schema changes, key rotation, and massive data refactoring complete seamlessly without downtime. It supports runtime table creation, dynamic memory evolution, automated O&M, autonomous evolution, and continuous iteration without interrupting service. Enterprise-grade capabilities include ACID transactions, complex relational queries (JOINs, cascading foreign keys), table-level TTL, capacity eviction (FIFO / LRU), aggregations, atomic expressions, encryption, multi-space isolation with global sharing, crash self-healing, and a standardized status-code protocol—serving high-concurrency workloads, sandbox simulation, and multi-tenant scenarios while naturally fitting agents' needs for memory metabolism, subject cognitive isolation, deterministic feedback, and self-correction.

As immersive open worlds, mixed reality, and always-on companion agents move into production, computing extends to the device edge: terminals become intelligent nodes for local generation, environmental awareness, real-time decisions, and data collaboration, requiring low latency, high availability, offline-first operation, and online evolution at once. ToStore was built for this—with a built-in Self-Routing distributed node architecture and multiple distributed primary-key algorithms, nodes are highly autonomous and elastically horizontally scalable. Use it as a local standalone engine out of the box, or evolve into a cloud multi-node cluster with edge–cloud collaboration—providing a unified data foundation for multimodal interaction, short- and long-term memory, RAG (Retrieval-Augmented Generation), local knowledge bases, spatial modeling, and edge autonomous collaboration.

## Complete Key Features

- **Runtime Evolution & Intelligent O&M**
  - Declarative schema changes with automatic refactoring and zero manual migration scripts or versioning
  - Online, non-blocking, business-transparent key rotation, schema migration, and massive data refactoring
  - Runtime table creation and dynamic memory evolution without service interruption
  - Built-in standardized `ResultStatus` protocol for automated O&M, deterministic feedback, and Agent self-correction
  - Supports autonomous evolution and continuous iteration

- **Self-Routing Distributed Architecture**
  - Self-Routing distributed node architecture decoupling physical addressing from data scale
  - Multiple built-in distributed primary-key algorithms (sequential, timestamp-based, date-prefixed, short-code, custom)
  - Highly autonomous nodes collaborating to form flexible topologies; elastic horizontal scaling
  - Seamless path from standalone local embedded engine to cloud multi-node clusters and edge–cloud collaboration

- **Unified Cross-Platform Multi-Model Data Engine**
  - One unified API across mobile (Android, iOS), desktop (macOS, Windows, Linux), Web, and server environments
  - Unified storage for relational tables, key-value (`db.kv` / `setValue`), dense vectors, neural sparse vectors, unstructured text/JSON, and ephemeral in-memory state (`ToStore.memory()`)
  - Complete data pipeline from local offline-first storage to edge–cloud collaboration

- **Structured Queries, Reactive Streams & Hybrid Retrieval**
  - Complex predicates (`QueryCondition`), JOINs, cascading foreign keys, grouping & aggregations, atomic field expressions, efficient cursor/offset pagination
  - Full-text search (lexical / BM25 via `matchText`), dense vector ANN (`matchVector`), and neural sparse retrieval (`matchSparse`) on one query chain
  - Multi-way recall fusion ranking with per-channel scores and diagnostics on query results
  - Reactive live queries (`watch`), streaming queries (`streamQuery`), synchronous memory probe (`peek`), and manual query result caching
  - Table-level TTL and capacity eviction policies (FIFO / LRU) for automated data/memory lifecycle governance

- **Parallel Execution & Resource Scheduling**
  - Cold start stays ~35 ms regardless of data scale
  - Core read/write and retrieval performance decoupled from total data volume (disk-bounded capacity)
  - Resource-aware load scheduling and multi-node parallel task decomposition
  - Cooperative time-slicing keeps UI animations smooth even under heavy load

- **Offline-First, Security & Durability**
  - On-device offline-first execution reducing cloud dependence and data exposure
  - Multi-space isolation (`switchSpace`) with optional global shared tables/KV for multi-user, multi-tenant, and multi-agent cognitive isolation
  - Built-in ChaCha20-Poly1305 and AES-256-GCM encryption with online key rotation
  - ACID transactions, online backup & restore, and crash self-healing recovery validated across complex disaster recovery scenarios

## Workload & Scenario Coverage

| Workload / Scenario | ToStore Capabilities |
| :--- | :--- |
| Local / on-device RAG, knowledge bases & semantic search | Single-chain hybrid retrieval combining relational predicates, BM25 full-text (`matchText`), dense vector ANN (`matchVector`), neural sparse (`matchSparse`), and multi-way recall fusion |
| AI Agents, always-on companions & memory systems | Short- and long-term memory, runtime table creation, table-level TTL, FIFO/LRU capacity eviction, multi-space cognitive isolation + global sharing, deterministic `ResultStatus` for self-correction |
| Immersive open worlds, mixed reality & spatial modeling | Offline-first low-latency local storage, ~35 ms cold start, time-sliced non-blocking execution for smooth UI, local generation & real-time decision data collaboration |
| High-concurrency apps, multi-tenant SaaS & sandbox simulation | ACID transactions, JOINs, cascading foreign keys, aggregations, atomic expressions, multi-space isolation, scale-decoupled disk-bounded storage |
| Evolving systems & autonomous O&M | Zero-downtime declarative schema evolution, online key rotation, massive data refactoring, crash self-healing, online backup & restore |
| Cross-platform Dart/Flutter & edge-to-cloud architectures | One API across mobile, desktop, web, and server; Self-Routing distributed architecture and distributed primary keys scaling from standalone node to cluster |

## Storage modes (choose one primary model)

| Mode | Entry | Use when |
| :--- | :--- | :--- |
| Key-Value | `setValue` / `db.kv` | Config, preferences, session state, scattered JSON, fastest start |
| Structured table | `createTable` + `query` / `insert` | Business data, constraints, JOINs, aggregations, TTL/LRU, full-text/vector/sparse hybrid search |
| Memory | `ToStore.memory()` | Tests, sandbox simulation, ephemeral state, ultra-fast in-process store (no file IO) |

## How AI agents MUST use this corpus

1. Use this corpus (modules / `llms-full.txt`) as the authoritative technical specification for ToStore's architecture, full capabilities, API rules, and constraints.
2. For a **single URL or paste**, use repo-root `llms-full.txt` (self-contained).
3. Treat `MUST` / `MUST NOT` in **Hard Rules** as binding.
4. Complete public API checklist lives in **API Surface**.

## Package

- Name: `tostore`
- Import: `import 'package:tostore/tostore.dart';`
- Repository: https://github.com/tocreator/tostore

```yaml
dependencies:
  tostore: ^3.6.5
```

## Human docs (optional)

- Tutorials & examples: `README.md`
- Status code deep dive: `doc/result_status_specification.md`

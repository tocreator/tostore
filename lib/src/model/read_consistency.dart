/// Read consistency level for vector search queries.
///
/// Controls the trade-off between search latency/throughput and immediate
/// visibility of newly written data.
///
/// 向量检索的一致性级别。
///
/// 用于平衡检索延迟/吞吐量与最新写入数据的立即可见性。
enum ReadConsistency {
  /// Automatically balances search latency and data visibility (default).
  ///
  /// Newly written data is immediately searchable after low-frequency or small
  /// writes. During sustained high-frequency or large batch writes, queries
  /// automatically prioritize low latency and high throughput, and newly
  /// written data becomes visible once background synchronization completes.
  ///
  /// 自动平衡检索延迟与数据可见性（默认）。
  /// 低频或小规模写入后新数据可立即检索；在持续高频写入或大批量写入期间，
  /// 自动优先保障低延迟与高吞吐，新数据将在后台同步完成后可见。
  auto,

  /// Strong consistency.
  ///
  /// Always includes all latest writes so newly written data is immediately
  /// searchable. May increase single-query latency during high-frequency or
  /// large batch writes.
  ///
  /// 强一致检索。
  /// 始终包含所有最新数据的写入变更，确保立即可检索；在高频或大批量写入期间
  /// 可能增加单次检索延迟。
  strong,

  /// Eventual consistency.
  ///
  /// Prioritizes maximum search performance and stable throughput by searching
  /// only synchronized index data. Newly written data becomes visible once
  /// background synchronization completes.
  ///
  /// 最终一致检索。
  /// 优先保障极致检索性能与稳定吞吐，仅检索已同步完成的索引数据，新写入数据
  /// 将在后台同步完成后可见。
  eventual,
}

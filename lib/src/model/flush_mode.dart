/// Controls what `db.flush` persists and how strongly
/// (ToStore instance method).
///
/// Routine writes already carry recovery guarantees before returning (default:
/// `RecoveryDurability.standard`), and critical operations (major schema
/// changes, `backup`, `close`) flush automatically. Only call `db.flush` in
/// rare cases such as after a batch of `RecoveryDurability.async` writes.
///
/// 控制 `db.flush` 的刷盘范围与恢复强度（ToStore 实例方法）。
///
/// 常规写入在返回结果前已默认具备恢复保障（`RecoveryDurability.standard`），
/// 且重大表结构变更、`backup`、`close` 等关键操作引擎会自动落盘；仅在批量使用
/// `RecoveryDurability.async` 写入后等极少数场景按需调用 `db.flush`。
enum FlushMode {
  /// Fastest. Ensures crash-safe recovery (survives app interrupt / crash
  /// restart; power loss may still lose data).
  ///
  /// 最快：确保具备防应用中断、崩溃重启恢复能力（不防突发断电）。
  recovery,

  /// Slower. Ensures power-loss safe recovery so startup can recover all
  /// committed data.
  ///
  /// 较耗时：确保具备防突发断电恢复能力，断电重启可恢复全部已提交数据。
  recoveryDurable,

  /// Strongest and most expensive. Persists all pending table and index data
  /// to physical storage.
  ///
  /// 开销最高：全量落盘，将所有待处理表数据与索引写入物理存储。
  full,
}

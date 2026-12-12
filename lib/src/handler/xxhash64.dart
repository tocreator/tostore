/// Official XXH64 (xxHash 64-bit) for ToStore.
///
/// Platform backends (conditional export):
/// - Native: [xxhash64_vm.dart] -- 64-bit `int` arithmetic (fast)
/// - Web (dart2js / dart2wasm, `dart.library.js_interop`): [xxhash64_web.dart] -- [BigInt] arithmetic
///
/// Both backends implement the same algorithm from the xxHash specification
/// and produce identical little-endian digest bytes.
library;

export 'xxhash64_vm.dart' if (dart.library.js_interop) 'xxhash64_web.dart';

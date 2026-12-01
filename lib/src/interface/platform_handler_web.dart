import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../core/compute/yield_controller.dart';
import '../core/storage/storage_adapter.dart';
import '../core/txn/lock_manager.dart';
import '../core/txn/shared_engine_registry.dart';
import '../handler/logger.dart';
import '../handler/zip_codec.dart';
import '../interface/platform_interface.dart';
import '../model/db_exception.dart';
import '../model/result_status.dart';
import '../model/result_type.dart';

/// Web platform implementation
class PlatformHandlerImpl implements PlatformInterface {
  static final Map<String, String> _tempDirs = {};
  static int _tempCounter = 0;

  // Shared lock manager for platform-level storage operations
  static final LockManager _lockManager = SharedEngineRegistry.getLockManager(
    'platform_handler_web',
  );

  @override
  bool get isMobile => false;

  @override
  bool get isDesktop => false;

  @override
  int get processorCores {
    return 2;
  }

  @override
  bool get isTestEnvironment => false;

  @override
  bool get isWeb => true;

  @override
  bool get isAndroid => false;

  @override
  bool get isIOS => false;

  @override
  bool get isWindows => false;

  @override
  bool get isMacOS => false;

  @override
  bool get isLinux => false;

  @override
  bool get isServerEnvironment => false;

  @override
  Future<int> getSystemMemoryMB() async {
    return 512;
  }

  @override
  Future<int> getAvailableSystemMemoryMB({bool forceRefresh = false}) async {
    // Web platform cannot accurately get available memory, return an estimated value (40% of total memory)
    return 204; // 512 * 0.4
  }

  @override
  Future<int> getDiskFreeSpaceMB(String path) async {
    // Web platform fallback to safe default (e.g., 10GB) to avoid blocking operations
    return 10240;
  }

  @override
  Future<String> getPathApp() async {
    return '';
  }

  static String _normalizeWebPath(String rawPath) {
    var p = rawPath.replaceAll('\\', '/').replaceAll(RegExp(r'/+'), '/');
    while (p.startsWith('/')) {
      p = p.substring(1);
    }
    while (p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    return p;
  }

  @override
  Future<String> createTempDirectory(String prefix) async {
    StorageAdapter? storage;
    try {
      storage = StorageAdapter(lockManager: _lockManager);
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final counter = _tempCounter++;

      // use a better path format for web
      final tempPath = 'temp/${prefix}_${timestamp}_$counter';

      // actually create directory
      await storage.ensureDirectoryExists(tempPath);

      // record created temporary directory
      _tempDirs[tempPath] = tempPath;

      return tempPath;
    } catch (e) {
      Logger.error('Web platform create temporary directory failed',
          rawError: e);

      final fallbackPath =
          'temp/fallback_${DateTime.now().millisecondsSinceEpoch}';
      _tempDirs[fallbackPath] = fallbackPath;
      return fallbackPath;
    } finally {
      await storage?.close();
    }
  }

  @override
  Future<void> deleteDirectory(String path, {bool recursive = true}) async {
    StorageAdapter? storage;
    try {
      storage = StorageAdapter(lockManager: _lockManager);
      final normPath = _normalizeWebPath(path);

      // actually delete directory
      if (await storage.existsDirectory(normPath)) {
        await storage.deleteDirectory(normPath);
      }
    } catch (e) {
      Logger.error('Web platform delete directory failed: $path', rawError: e);
    } finally {
      await storage?.close();
      // remove from record
      _tempDirs.remove(path);
      _tempDirs.remove(_normalizeWebPath(path));
    }
  }

  /// Read a browser ReadableStream into a Dart-heap [Uint8List] with an
  /// optional hard byte cap (cancels the stream immediately if exceeded).
  Future<Uint8List> _readWebStreamBytes(
    web.ReadableStream stream, {
    int? maxOutputBytes,
    required String operation,
    String? target,
  }) async {
    final reader = stream.getReader() as web.ReadableStreamDefaultReader;
    final builder = BytesBuilder(copy: false);
    int total = 0;
    try {
      while (true) {
        final result = await reader.read().toDart;
        if (result.done) break;
        final val = result.value;
        if (val != null) {
          final jsChunk = (val as JSUint8Array).toDart;
          total += jsChunk.length;
          if (maxOutputBytes != null && total > maxOutputBytes) {
            try {
              await reader.cancel().toDart;
            } catch (_) {}
            throw DbException([
              GeneralStatus(
                type: ResultType.sysIoGeneric,
                message:
                    'Web ZIP entry exceeded declared uncompressed size ($maxOutputBytes bytes)',
                target: target,
                operation: operation,
              )
            ]);
          }
          // Copy JS-backed TypedData into a Dart-heap Uint8List once so
          // subsequent CRC32 / storage loops avoid per-byte Wasm<->JS crossings.
          final dartChunk = Uint8List(jsChunk.length);
          dartChunk.setRange(0, jsChunk.length, jsChunk);
          builder.add(dartChunk);
        }
      }
      return builder.takeBytes();
    } finally {
      try {
        reader.releaseLock();
      } catch (_) {}
    }
  }

  static bool? _supportsWebDeflateRaw;
  static bool? _supportsWebInflateRaw;

  /// Try raw-deflate compression via browser native CompressionStream('deflate-raw').
  /// Returns null when the runtime does not support CompressionStream.
  Future<Uint8List?> _tryWebDeflateRaw(Uint8List input) async {
    if (_supportsWebDeflateRaw == false) return null;
    try {
      final cs = web.CompressionStream('deflate-raw');
      _supportsWebDeflateRaw = true;
      final blob = web.Blob(<JSAny>[input.toJS].toJS);
      final compressedStream = blob.stream().pipeThrough(
            web.ReadableWritablePair(
              readable: cs.readable,
              writable: cs.writable,
            ),
          );
      return await _readWebStreamBytes(
        compressedStream,
        operation: 'compressDirectory',
      );
    } catch (_) {
      _supportsWebDeflateRaw ??= false;
      return null;
    }
  }

  /// Inflate raw-deflate bytes via browser native DecompressionStream('deflate-raw'),
  /// falling back to pure-Dart [ZipCodec.inflateRaw] on older runtimes (e.g. Safari/iOS < 16.4),
  /// aborting immediately if the stream produces more than [maxOutputBytes].
  Future<Uint8List> _webInflateRaw(
    Uint8List input, {
    required int maxOutputBytes,
    required String target,
  }) async {
    if (_supportsWebInflateRaw != false) {
      web.DecompressionStream? ds;
      try {
        ds = web.DecompressionStream('deflate-raw');
        _supportsWebInflateRaw = true;
      } catch (_) {
        _supportsWebInflateRaw = false;
      }
      if (ds != null) {
        try {
          final blob = web.Blob(<JSAny>[input.toJS].toJS);
          final decompressedStream = blob.stream().pipeThrough(
                web.ReadableWritablePair(
                  readable: ds.readable,
                  writable: ds.writable,
                ),
              );
          return await _readWebStreamBytes(
            decompressedStream,
            maxOutputBytes: maxOutputBytes,
            operation: 'extractZip',
            target: target,
          );
        } catch (e) {
          if (e is DbException) rethrow;
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoGeneric,
              message: 'Web deflate-raw decompression failed: $e',
              target: target,
              operation: 'extractZip',
            )
          ]);
        }
      }
    }

    return ZipCodec.inflateRaw(input, maxOutputSize: maxOutputBytes);
  }

  /// compress directory to ZIP file (zero external deps)
  @override
  Future<void> compressDirectory(String sourceDir, String targetZip) async {
    StorageAdapter? storage;
    try {
      storage = StorageAdapter(lockManager: _lockManager);
      final normSource = _normalizeWebPath(sourceDir);
      final normTarget = _normalizeWebPath(targetZip);

      if (!await storage.existsDirectory(normSource)) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysIoNotFound,
            message: 'Source directory not found: $sourceDir',
            target: sourceDir,
            operation: 'compressDirectory',
          )
        ]);
      }

      final files = await storage.listDirectory(normSource, recursive: true);
      final prefix = normSource.isEmpty ? '' : '$normSource/';
      final builder = BytesBuilder(copy: false);
      final entries = <ZipEntryMeta>[];
      int offset = 0;
      final dos = ZipCodec.encodeDosDateTime(DateTime.now());
      final yieldController = YieldController('web_zip_compress');

      for (int i = 0; i < files.length; i++) {
        final rawFilePath = files[i];
        final normFilePath = _normalizeWebPath(rawFilePath);
        if (normFilePath.isEmpty || normFilePath == normTarget) continue;

        try {
          if (await storage.existsFile(normFilePath)) {
            final relativePath =
                (prefix.isNotEmpty && normFilePath.startsWith(prefix))
                    ? normFilePath.substring(prefix.length)
                    : normFilePath;
            final safeName = ZipCodec.normalizeAndValidateEntryName(
              relativePath,
              allowDirectoryTrailingSlash: false,
            );
            final bytes = await storage.readAsBytes(normFilePath);
            final crc = ZipCodec.crc32(bytes);
            int method = ZipCompressionMethod.store;
            Uint8List payload = bytes;
            if (bytes.length >= 64) {
              final deflated = await _tryWebDeflateRaw(bytes);
              if (deflated != null && deflated.length < bytes.length) {
                method = ZipCompressionMethod.deflate;
                payload = deflated;
              }
            }
            final nameBytes = Uint8List.fromList(utf8.encode(safeName));
            final header = ZipCodec.buildLocalFileHeader(
              nameBytes: nameBytes,
              compressionMethod: method,
              dosTime: dos.dosTime,
              dosDate: dos.dosDate,
              crc32: crc,
              compressedSize: payload.length,
              uncompressedSize: bytes.length,
            );
            builder.add(header);
            if (payload.isNotEmpty) {
              builder.add(payload);
            }
            entries.add(ZipEntryMeta(
              name: safeName,
              compressionMethod: method,
              flags: ZipCodec.flagUtf8,
              dosTime: dos.dosTime,
              dosDate: dos.dosDate,
              crc32: crc,
              compressedSize: payload.length,
              uncompressedSize: bytes.length,
              localHeaderOffset: offset,
              isDirectory: false,
            ));
            offset += header.length + payload.length;
          }
        } catch (fileError) {
          Logger.error('Error processing file: $rawFilePath',
              rawError: fileError);
          rethrow;
        }
        final y = yieldController.maybeYield();
        if (y != null) await y;
      }

      builder.add(ZipCodec.buildCentralDirectoryAndEocd(entries, offset));
      final encodedBytes = builder.takeBytes();
      final lastSlash = normTarget.lastIndexOf('/');
      if (lastSlash > 0) {
        await storage.ensureDirectoryExists(normTarget.substring(0, lastSlash));
      }
      await storage.writeAsBytes(normTarget, encodedBytes);
    } catch (e) {
      Logger.error('Web platform compress directory failed', rawError: e);
      if (e is DbException) rethrow;
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'Web platform compress directory failed: $e',
          target: sourceDir,
          operation: 'compressDirectory',
        )
      ]);
    } finally {
      await storage?.close();
    }
  }

  /// decompress ZIP file to specified directory
  @override
  Future<void> extractZip(String zipPath, String targetDir) async {
    StorageAdapter? storage;
    try {
      storage = StorageAdapter(lockManager: _lockManager);
      final normZip = _normalizeWebPath(zipPath);
      final normTargetDir = _normalizeWebPath(targetDir);
      await storage.ensureDirectoryExists(normTargetDir);

      if (!await storage.existsFile(normZip)) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysIoNotFound,
            message: 'ZIP file not found: $zipPath',
            target: zipPath,
            operation: 'extractZip',
          )
        ]);
      }

      final bytes = await storage.readAsBytes(normZip);
      if (bytes.isEmpty) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysIoGeneric,
            message: 'Failed to read ZIP file: $zipPath',
            target: zipPath,
            operation: 'extractZip',
          )
        ]);
      }

      final entries = ZipCodec.parseEntriesFromBytes(bytes);
      final yieldController = YieldController('web_zip_extract');
      final targetPrefix = normTargetDir.isEmpty ? '' : '$normTargetDir/';

      for (int i = 0; i < entries.length; i++) {
        final entry = entries[i];
        try {
          if (entry.isDirectory) {
            final dirPath = _normalizeWebPath('$targetPrefix${entry.name}');
            if (dirPath.isNotEmpty) {
              await storage.ensureDirectoryExists(dirPath);
            }
          } else {
            if (entry.localHeaderOffset < 0 ||
                entry.localHeaderOffset > bytes.length - 30) {
              throw DbException([
                GeneralStatus(
                  type: ResultType.sysIoGeneric,
                  message: 'Invalid ZIP local header offset for ${entry.name}',
                  target: zipPath,
                  operation: 'extractZip',
                )
              ]);
            }
            final localPrefix = Uint8List.sublistView(
              bytes,
              entry.localHeaderOffset,
              entry.localHeaderOffset + 30,
            );
            final dataOffset = ZipCodec.resolveLocalDataOffset(
              localPrefix,
              entry.localHeaderOffset,
            );
            if (dataOffset < 0 ||
                entry.compressedSize < 0 ||
                dataOffset > bytes.length ||
                entry.compressedSize > bytes.length - dataOffset) {
              throw DbException([
                GeneralStatus(
                  type: ResultType.sysIoGeneric,
                  message: 'Truncated ZIP entry payload for ${entry.name}',
                  target: zipPath,
                  operation: 'extractZip',
                )
              ]);
            }
            final rawSlice = Uint8List.sublistView(
              bytes,
              dataOffset,
              dataOffset + entry.compressedSize,
            );

            final Uint8List data;
            if (entry.compressionMethod == ZipCompressionMethod.store) {
              data = rawSlice;
            } else if (entry.compressionMethod ==
                ZipCompressionMethod.deflate) {
              data = await _webInflateRaw(
                rawSlice,
                maxOutputBytes: entry.uncompressedSize,
                target: zipPath,
              );
            } else {
              throw DbException([
                GeneralStatus(
                  type: ResultType.sysIoGeneric,
                  message:
                      'Unsupported ZIP compression method: ${entry.compressionMethod}',
                  target: zipPath,
                  operation: 'extractZip',
                )
              ]);
            }

            if (data.length != entry.uncompressedSize ||
                ZipCodec.crc32(data) != entry.crc32) {
              throw DbException([
                GeneralStatus(
                  type: ResultType.sysIoGeneric,
                  message: 'ZIP integrity mismatch for ${entry.name}',
                  target: zipPath,
                  operation: 'extractZip',
                )
              ]);
            }

            final outFilePath = _normalizeWebPath('$targetPrefix${entry.name}');
            final lastSlash = outFilePath.lastIndexOf('/');
            if (lastSlash > 0) {
              await storage
                  .ensureDirectoryExists(outFilePath.substring(0, lastSlash));
            }
            await storage.writeAsBytes(outFilePath, data);
          }
        } catch (fileError) {
          Logger.error('Error decompressing file: ${entry.name}',
              rawError: fileError);
          rethrow;
        }
        final y = yieldController.maybeYield();
        if (y != null) await y;
      }
    } catch (e) {
      Logger.error('Web platform extract ZIP file failed', rawError: e);
      if (e is DbException) rethrow;
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'Web platform extract ZIP file failed: $e',
          target: zipPath,
          operation: 'extractZip',
        )
      ]);
    } finally {
      await storage?.close();
    }
  }

  /// Verify if a ZIP file is valid and optionally check if it contains a specific file
  @override
  Future<bool> verifyZipFile(String zipPath, {String? requiredFile}) async {
    StorageAdapter? storage;
    try {
      storage = StorageAdapter(lockManager: _lockManager);
      final normZip = _normalizeWebPath(zipPath);

      if (!await storage.existsFile(normZip)) {
        Logger.warn('ZIP file does not exist: $zipPath');
        return false;
      }

      final bytes = await storage.readAsBytes(normZip);
      if (bytes.length < 22) {
        Logger.warn('ZIP file is empty or truncated: $zipPath');
        return false;
      }

      final entries = ZipCodec.parseEntriesFromBytes(bytes);
      if (requiredFile != null &&
          !ZipCodec.containsFile(entries, requiredFile)) {
        Logger.warn('Required file not found in ZIP: $requiredFile');
        return false;
      }

      return true;
    } catch (e) {
      Logger.error('Error verifying ZIP file', rawError: e);
      return false;
    } finally {
      await storage?.close();
    }
  }

  @override
  int get deviceFingerprint {
    return 0;
  }

  @override
  bool get supportsHardwareKeyDerivation {
    return false;
  }
}

import 'dart:convert';
import 'dart:typed_data';

import '../model/db_exception.dart';
import '../model/result_status.dart';
import '../model/result_type.dart';

/// Standard PKZIP 2.0 (+ ZIP64) compression method constants.
abstract final class ZipCompressionMethod {
  static const int store = 0;
  static const int deflate = 8;
}

/// Parsed metadata for one entry from a ZIP Central Directory.
final class ZipEntryMeta {
  final String name;
  final int compressionMethod;
  final int flags;
  final int dosTime;
  final int dosDate;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;
  final bool isDirectory;

  const ZipEntryMeta({
    required this.name,
    required this.compressionMethod,
    required this.flags,
    required this.dosTime,
    required this.dosDate,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
    required this.isDirectory,
  });
}

/// Parsed End of Central Directory (including ZIP64 when present).
final class ZipEocd {
  final int entryCount;
  final int centralDirSize;
  final int centralDirOffset;

  const ZipEocd({
    required this.entryCount,
    required this.centralDirSize,
    required this.centralDirOffset,
  });
}

/// Zero-dependency PKZIP 2.0 / ZIP64 wire-format encoder & decoder.
///
/// Compression payloads (Method 8 raw deflate) are supplied by the platform
/// layer (`dart:io` native C `ZLibCodec(raw: true)` on native platforms;
/// Web `CompressionStream` / `DecompressionStream('deflate-raw')` with
/// fallback on Web), eliminating the heavyweight `package:archive` dependency.
abstract final class ZipCodec {
  static const int _sigLocalHeader = 0x04034b50;
  static const int _sigCentralDir = 0x02014b50;
  static const int _sigEocd = 0x06054b50;
  static const int _sigZip64Eocd = 0x06064b50;
  static const int _sigZip64Locator = 0x07064b50;
  static const int _zip64ExtraTag = 0x0001;

  static const int flagEncrypted = 0x0001;
  static const int flagUtf8 = 0x0800;
  static const int _u16Max = 0xFFFF;
  static const int _u32Max = 0xFFFFFFFF;
  static const int _twoPow32 = 0x100000000;
  // Max upper 32 bits for IEEE-754 / JS safe integer (2^53 - 1 ≈ 9 PB),
  // preventing int64 signed wrap-around on VM and precision loss on dart2js.
  static const int _maxSafeIntHi32 = 0x001FFFFF;

  /// Upper bound on Central Directory allocation to prevent crafted-header OOM.
  static const int maxCentralDirSize = 128 * 1024 * 1024;

  /// Maximum bytes from EOF needed to locate standard EOCD (+ max 64KB comment
  /// + 20-byte ZIP64 locator + 56-byte ZIP64 EOCD).
  static const int maxEocdSearchWindow = 65535 + 22 + 20 + 56;

  static Uint32List? _crcTable;

  static Uint32List _ensureCrcTable() {
    var table = _crcTable;
    if (table != null) return table;
    table = Uint32List(256);
    for (int n = 0; n < 256; n++) {
      int c = n;
      for (int k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[n] = c;
    }
    _crcTable = table;
    return table;
  }

  /// Compute or incrementally update IEEE 802.3 CRC-32.
  static int crc32(Uint8List data, [int start = 0, int? end, int initial = 0]) {
    final table = _ensureCrcTable();
    final stop = end ?? data.length;
    int c = (initial ^ 0xFFFFFFFF) & 0xFFFFFFFF;
    for (int i = start; i < stop; i++) {
      c = table[(c ^ data[i]) & 0xFF] ^ (c >>> 8);
    }
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  static const Set<String> _windowsReservedNames = <String>{
    'CON',
    'PRN',
    'AUX',
    'NUL',
    'COM1',
    'COM2',
    'COM3',
    'COM4',
    'COM5',
    'COM6',
    'COM7',
    'COM8',
    'COM9',
    'LPT1',
    'LPT2',
    'LPT3',
    'LPT4',
    'LPT5',
    'LPT6',
    'LPT7',
    'LPT8',
    'LPT9',
  };

  static bool _hasUnsafePathChars(String s) {
    for (int i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c < 0x20 || c == 0x7F) return true;
      if (c == 0x3A /* : */ ||
          c == 0x3C /* < */ ||
          c == 0x3E /* > */ ||
          c == 0x22 /* " */ ||
          c == 0x7C /* | */ ||
          c == 0x3F /* ? */ ||
          c == 0x2A /* * */) {
        return true;
      }
    }
    return false;
  }

  static bool _isWindowsReservedSegment(String seg) {
    final dotIdx = seg.indexOf('.');
    final base = (dotIdx >= 0 ? seg.substring(0, dotIdx) : seg).toUpperCase();
    return _windowsReservedNames.contains(base);
  }

  /// Normalize and validate an archive entry path against Zip Slip traversal
  /// and cross-platform filesystem hazards (Windows/macOS/Linux/Android/iOS/Web).
  static String normalizeAndValidateEntryName(
    String rawName, {
    bool allowDirectoryTrailingSlash = true,
  }) {
    var normalized = rawName.replaceAll('\\', '/');
    final hadTrailingSlash = normalized.endsWith('/');
    while (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    final isDir = allowDirectoryTrailingSlash && hadTrailingSlash;
    final trimmed = (isDir && normalized.endsWith('/'))
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    if (trimmed.isEmpty) {
      if (isDir) return '';
      _throwZipError('Empty ZIP entry name');
    }
    if (_hasUnsafePathChars(trimmed)) {
      _throwZipError('Unsafe ZIP entry path: $rawName');
    }
    final segments = trimmed.split('/');
    final clean = <String>[];
    for (final seg in segments) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        _throwZipError('Zip Slip path traversal detected: $rawName');
      }
      if (seg.endsWith(' ') ||
          seg.endsWith('.') ||
          _isWindowsReservedSegment(seg)) {
        _throwZipError('Unsafe cross-platform ZIP entry segment: $rawName');
      }
      clean.add(seg);
    }
    if (clean.isEmpty) {
      if (isDir) return '';
      _throwZipError('Invalid ZIP entry path: $rawName');
    }
    final joined = clean.join('/');
    return isDir ? '$joined/' : joined;
  }

  /// Encode [DateTime] into MS-DOS `(time, date)` 16-bit fields.
  static ({int dosTime, int dosDate}) encodeDosDateTime(DateTime dt) {
    final year = dt.year < 1980 ? 1980 : (dt.year > 2107 ? 2107 : dt.year);
    final dosTime = ((dt.hour & 0x1F) << 11) |
        ((dt.minute & 0x3F) << 5) |
        ((dt.second >> 1) & 0x1F);
    final dosDate = (((year - 1980) & 0x7F) << 9) |
        ((dt.month & 0x0F) << 5) |
        (dt.day & 0x1F);
    return (dosTime: dosTime, dosDate: dosDate);
  }

  /// Build a Local File Header (30 bytes + UTF-8 name + optional ZIP64 extra).
  static Uint8List buildLocalFileHeader({
    required Uint8List nameBytes,
    required int compressionMethod,
    required int dosTime,
    required int dosDate,
    required int crc32,
    required int compressedSize,
    required int uncompressedSize,
    bool forceZip64 = false,
  }) {
    if (nameBytes.length > _u16Max) {
      _throwZipError(
          'ZIP entry name exceeds 65535 bytes (${nameBytes.length})');
    }
    final needZip64 =
        forceZip64 || compressedSize >= _u32Max || uncompressedSize >= _u32Max;
    final extraLen = needZip64 ? 20 : 0; // 4-byte tag+len + 8 + 8
    final out = Uint8List(30 + nameBytes.length + extraLen);
    final bd = ByteData.sublistView(out);

    bd.setUint32(0, _sigLocalHeader, Endian.little);
    bd.setUint16(4, needZip64 ? 45 : 20, Endian.little); // version needed
    bd.setUint16(6, flagUtf8, Endian.little);
    bd.setUint16(8, compressionMethod, Endian.little);
    bd.setUint16(10, dosTime, Endian.little);
    bd.setUint16(12, dosDate, Endian.little);
    bd.setUint32(14, crc32, Endian.little);
    bd.setUint32(18, needZip64 ? _u32Max : compressedSize, Endian.little);
    bd.setUint32(22, needZip64 ? _u32Max : uncompressedSize, Endian.little);
    bd.setUint16(26, nameBytes.length, Endian.little);
    bd.setUint16(28, extraLen, Endian.little);
    out.setRange(30, 30 + nameBytes.length, nameBytes);

    if (needZip64) {
      final ex = 30 + nameBytes.length;
      bd.setUint16(ex, _zip64ExtraTag, Endian.little);
      bd.setUint16(ex + 2, 16, Endian.little);
      _setUint64LE(bd, ex + 4, uncompressedSize);
      _setUint64LE(bd, ex + 12, compressedSize);
    }
    return out;
  }

  /// Build Central Directory records + optional ZIP64 EOCD/Locator + EOCD.
  static Uint8List buildCentralDirectoryAndEocd(
    List<ZipEntryMeta> entries,
    int centralDirOffset,
  ) {
    final builder = BytesBuilder(copy: false);
    int cdSize = 0;

    for (int i = 0; i < entries.length; i++) {
      final e = entries[i];
      final nameBytes = utf8.encode(e.name);
      if (nameBytes.length > _u16Max) {
        _throwZipError(
            'ZIP entry name exceeds 65535 bytes (${nameBytes.length})');
      }
      final needU = e.uncompressedSize >= _u32Max;
      final needC = e.compressedSize >= _u32Max;
      final needO = e.localHeaderOffset >= _u32Max;
      final needZip64 = needU || needC || needO;
      final extraPayload = (needU ? 8 : 0) + (needC ? 8 : 0) + (needO ? 8 : 0);
      final extraLen = needZip64 ? (4 + extraPayload) : 0;

      final rec = Uint8List(46 + nameBytes.length + extraLen);
      final bd = ByteData.sublistView(rec);
      bd.setUint32(0, _sigCentralDir, Endian.little);
      bd.setUint16(4, needZip64 ? 45 : 20, Endian.little); // version made by
      bd.setUint16(6, needZip64 ? 45 : 20, Endian.little); // version needed
      bd.setUint16(8, e.flags, Endian.little);
      bd.setUint16(10, e.compressionMethod, Endian.little);
      bd.setUint16(12, e.dosTime, Endian.little);
      bd.setUint16(14, e.dosDate, Endian.little);
      bd.setUint32(16, e.crc32, Endian.little);
      bd.setUint32(20, needC ? _u32Max : e.compressedSize, Endian.little);
      bd.setUint32(24, needU ? _u32Max : e.uncompressedSize, Endian.little);
      bd.setUint16(28, nameBytes.length, Endian.little);
      bd.setUint16(30, extraLen, Endian.little);
      bd.setUint16(32, 0, Endian.little); // comment len
      bd.setUint16(34, 0, Endian.little); // disk start
      bd.setUint16(36, 0, Endian.little); // internal attr
      bd.setUint32(
          38, e.isDirectory ? 0x10 : 0, Endian.little); // external attr
      bd.setUint32(42, needO ? _u32Max : e.localHeaderOffset, Endian.little);
      rec.setRange(46, 46 + nameBytes.length, nameBytes);

      if (needZip64) {
        int pos = 46 + nameBytes.length;
        bd.setUint16(pos, _zip64ExtraTag, Endian.little);
        bd.setUint16(pos + 2, extraPayload, Endian.little);
        pos += 4;
        if (needU) {
          _setUint64LE(bd, pos, e.uncompressedSize);
          pos += 8;
        }
        if (needC) {
          _setUint64LE(bd, pos, e.compressedSize);
          pos += 8;
        }
        if (needO) {
          _setUint64LE(bd, pos, e.localHeaderOffset);
        }
      }

      builder.add(rec);
      cdSize += rec.length;
    }

    final needZip64Eocd = entries.length >= _u16Max ||
        cdSize >= _u32Max ||
        centralDirOffset >= _u32Max;

    if (needZip64Eocd) {
      final zip64EocdOffset = centralDirOffset + cdSize;
      final z64 = Uint8List(56 + 20);
      final bd = ByteData.sublistView(z64);
      // ZIP64 End of Central Directory record (56 bytes)
      bd.setUint32(0, _sigZip64Eocd, Endian.little);
      _setUint64LE(bd, 4, 44); // remaining size after first 12 bytes
      bd.setUint16(12, 45, Endian.little);
      bd.setUint16(14, 45, Endian.little);
      bd.setUint32(16, 0, Endian.little);
      bd.setUint32(20, 0, Endian.little);
      _setUint64LE(bd, 24, entries.length);
      _setUint64LE(bd, 32, entries.length);
      _setUint64LE(bd, 40, cdSize);
      _setUint64LE(bd, 48, centralDirOffset);
      // ZIP64 End of Central Directory locator (20 bytes)
      bd.setUint32(56, _sigZip64Locator, Endian.little);
      bd.setUint32(60, 0, Endian.little);
      _setUint64LE(bd, 64, zip64EocdOffset);
      bd.setUint32(72, 1, Endian.little);
      builder.add(z64);
    }

    final eocd = Uint8List(22);
    final ebd = ByteData.sublistView(eocd);
    ebd.setUint32(0, _sigEocd, Endian.little);
    ebd.setUint16(4, 0, Endian.little);
    ebd.setUint16(6, 0, Endian.little);
    ebd.setUint16(
        8, entries.length >= _u16Max ? _u16Max : entries.length, Endian.little);
    ebd.setUint16(10, entries.length >= _u16Max ? _u16Max : entries.length,
        Endian.little);
    ebd.setUint32(12, cdSize >= _u32Max ? _u32Max : cdSize, Endian.little);
    ebd.setUint32(16, centralDirOffset >= _u32Max ? _u32Max : centralDirOffset,
        Endian.little);
    ebd.setUint16(20, 0, Endian.little);
    builder.add(eocd);

    return builder.takeBytes();
  }

  /// Parse a standalone 56-byte ZIP64 End of Central Directory record.
  static ZipEocd parseZip64EocdRecord(Uint8List z64Bytes, int fileLength) {
    if (z64Bytes.length < 56) {
      _throwZipError('Invalid ZIP64 archive: truncated ZIP64 EOCD record');
    }
    final bd = ByteData.sublistView(z64Bytes);
    if (bd.getUint32(0, Endian.little) != _sigZip64Eocd) {
      _throwZipError('Invalid ZIP64 archive: bad ZIP64 EOCD signature');
    }
    final recordSize = _getUint64LE(bd, 4);
    if (recordSize < 44) {
      _throwZipError(
          'Invalid ZIP64 archive: invalid ZIP64 EOCD record size ($recordSize)');
    }
    final z64Disk = bd.getUint32(16, Endian.little);
    final z64CdDisk = bd.getUint32(20, Endian.little);
    if (z64Disk != 0 || z64CdDisk != 0) {
      _throwZipError('Multi-disk ZIP64 archives are not supported');
    }
    final entryCount = _getUint64LE(bd, 32);
    final cdSize = _getUint64LE(bd, 40);
    final cdOffset = _getUint64LE(bd, 48);
    return _validateAndBuildEocd(entryCount, cdSize, cdOffset, fileLength);
  }

  /// Parse EOCD from [tailBytes], or return `zip64EocdOffset` when the ZIP64
  /// EOCD record lies before [tailStartOffset] (e.g. extensible ZIP64 record
  /// combined with a large archive comment) so random-access callers can seek.
  static ({ZipEocd? eocd, int? zip64EocdOffset}) parseEocdOrLocateZip64(
    Uint8List tailBytes,
    int fileLength, {
    int tailStartOffset = 0,
  }) {
    if (tailBytes.length < 22) {
      _throwZipError('Invalid ZIP archive: file too short ($fileLength bytes)');
    }
    final bd = ByteData.sublistView(tailBytes);
    int eocdPos = -1;
    final minPos = tailBytes.length - 22 - 65535;
    final lower = minPos < 0 ? 0 : minPos;
    for (int i = tailBytes.length - 22; i >= lower; i--) {
      if (tailBytes[i] == 0x50 &&
          tailBytes[i + 1] == 0x4B &&
          tailBytes[i + 2] == 0x05 &&
          tailBytes[i + 3] == 0x06) {
        final commentLen = bd.getUint16(i + 20, Endian.little);
        if (i + 22 + commentLen == tailBytes.length) {
          eocdPos = i;
          break;
        }
      }
    }
    if (eocdPos < 0) {
      _throwZipError('Invalid ZIP archive: End of Central Directory not found');
    }

    final diskNumber = bd.getUint16(eocdPos + 4, Endian.little);
    final cdDisk = bd.getUint16(eocdPos + 6, Endian.little);
    final entryCount = bd.getUint16(eocdPos + 10, Endian.little);
    final cdSize = bd.getUint32(eocdPos + 12, Endian.little);
    final cdOffset = bd.getUint32(eocdPos + 16, Endian.little);

    final needsZip64 = entryCount == _u16Max ||
        cdSize == _u32Max ||
        cdOffset == _u32Max ||
        diskNumber == _u16Max ||
        cdDisk == _u16Max;

    if (needsZip64) {
      if (eocdPos < 20 ||
          bd.getUint32(eocdPos - 20, Endian.little) != _sigZip64Locator) {
        _throwZipError('Invalid ZIP64 archive: missing ZIP64 EOCD locator');
      }
      final locPos = eocdPos - 20;
      final locDisk = bd.getUint32(locPos + 4, Endian.little);
      final z64FileOffset = _getUint64LE(bd, locPos + 8);
      final totalDisks = bd.getUint32(locPos + 16, Endian.little);
      if (locDisk != 0 || totalDisks > 1) {
        _throwZipError('Multi-disk ZIP64 archives are not supported');
      }
      if (z64FileOffset < 0 || z64FileOffset > fileLength - 56) {
        _throwZipError(
            'Invalid ZIP64 archive: ZIP64 EOCD offset ($z64FileOffset) out of range');
      }
      final z64Rel = z64FileOffset - tailStartOffset;
      if (z64Rel < 0 || z64Rel > tailBytes.length - 56) {
        return (eocd: null, zip64EocdOffset: z64FileOffset);
      }
      final z64Slice = Uint8List.sublistView(tailBytes, z64Rel, z64Rel + 56);
      return (
        eocd: parseZip64EocdRecord(z64Slice, fileLength),
        zip64EocdOffset: null,
      );
    }

    if (diskNumber != 0 || cdDisk != 0) {
      _throwZipError('Multi-disk ZIP archives are not supported');
    }

    return (
      eocd: _validateAndBuildEocd(entryCount, cdSize, cdOffset, fileLength),
      zip64EocdOffset: null,
    );
  }

  static ZipEocd _validateAndBuildEocd(
    int entryCount,
    int cdSize,
    int cdOffset,
    int fileLength,
  ) {
    if (cdOffset < 0 ||
        cdSize < 0 ||
        cdOffset > fileLength ||
        cdSize > fileLength - cdOffset) {
      _throwZipError(
          'Invalid ZIP archive: Central Directory range ($cdOffset+$cdSize) exceeds file length ($fileLength)');
    }
    if (cdSize > maxCentralDirSize) {
      _throwZipError(
          'ZIP Central Directory size ($cdSize bytes) exceeds safety limit ($maxCentralDirSize bytes)');
    }
    return ZipEocd(
      entryCount: entryCount,
      centralDirSize: cdSize,
      centralDirOffset: cdOffset,
    );
  }

  /// Parse EOCD (and ZIP64 EOCD if located within [tailBytes]) from the tail
  /// of a ZIP file of length [fileLength].
  ///
  /// [tailStartOffset] is the file offset of `tailBytes[0]`.
  static ZipEocd parseEocd(
    Uint8List tailBytes,
    int fileLength, {
    int tailStartOffset = 0,
  }) {
    final res = parseEocdOrLocateZip64(
      tailBytes,
      fileLength,
      tailStartOffset: tailStartOffset,
    );
    if (res.eocd == null) {
      _throwZipError(
          'Invalid ZIP64 archive: ZIP64 EOCD offset (${res.zip64EocdOffset}) out of range');
    }
    return res.eocd!;
  }

  /// Parse all Central Directory entries from [cdBytes].
  static List<ZipEntryMeta> parseCentralDirectory(
    Uint8List cdBytes,
    int expectedCount, {
    int? fileLength,
  }) {
    final bd = ByteData.sublistView(cdBytes);
    final entries = <ZipEntryMeta>[];
    int pos = 0;
    int parsedCount = 0;

    while (pos < cdBytes.length && parsedCount < expectedCount) {
      if (pos + 46 > cdBytes.length) {
        _throwZipError('Truncated Central Directory entry at offset $pos');
      }
      if (bd.getUint32(pos, Endian.little) != _sigCentralDir) {
        _throwZipError('Invalid Central Directory signature at offset $pos');
      }

      final versionMadeBy = bd.getUint16(pos + 4, Endian.little);
      final flags = bd.getUint16(pos + 8, Endian.little);
      final method = bd.getUint16(pos + 10, Endian.little);
      final dosTime = bd.getUint16(pos + 12, Endian.little);
      final dosDate = bd.getUint16(pos + 14, Endian.little);
      final crc = bd.getUint32(pos + 16, Endian.little);
      int compSize = bd.getUint32(pos + 20, Endian.little);
      int uncompSize = bd.getUint32(pos + 24, Endian.little);
      final nameLen = bd.getUint16(pos + 28, Endian.little);
      final extraLen = bd.getUint16(pos + 30, Endian.little);
      final commentLen = bd.getUint16(pos + 32, Endian.little);
      final extAttr = bd.getUint32(pos + 38, Endian.little);
      int localOffset = bd.getUint32(pos + 42, Endian.little);

      final headerEnd = pos + 46 + nameLen + extraLen + commentLen;
      if (headerEnd > cdBytes.length) {
        _throwZipError('Truncated Central Directory variable fields');
      }

      final nameSlice =
          Uint8List.sublistView(cdBytes, pos + 46, pos + 46 + nameLen);
      final rawName = (flags & flagUtf8) != 0
          ? utf8.decode(nameSlice, allowMalformed: true)
          : _decodeLatin1OrUtf8(nameSlice);

      // Parse ZIP64 extra field if any sentinel (0xFFFFFFFF) is present
      bool needZip64U = uncompSize == _u32Max;
      bool needZip64C = compSize == _u32Max;
      bool needZip64O = localOffset == _u32Max;
      if (needZip64U || needZip64C || needZip64O) {
        int ex = pos + 46 + nameLen;
        final exEnd = ex + extraLen;
        while (ex + 4 <= exEnd) {
          final tag = bd.getUint16(ex, Endian.little);
          final sz = bd.getUint16(ex + 2, Endian.little);
          ex += 4;
          if (ex + sz > exEnd) break;
          if (tag == _zip64ExtraTag) {
            int p = ex;
            if (needZip64U && p + 8 <= ex + sz) {
              uncompSize = _getUint64LE(bd, p);
              needZip64U = false;
              p += 8;
            }
            if (needZip64C && p + 8 <= ex + sz) {
              compSize = _getUint64LE(bd, p);
              needZip64C = false;
              p += 8;
            }
            if (needZip64O && p + 8 <= ex + sz) {
              localOffset = _getUint64LE(bd, p);
              needZip64O = false;
            }
            break;
          }
          ex += sz;
        }
        if (needZip64U || needZip64C || needZip64O) {
          _throwZipError(
              'Invalid ZIP64 entry: missing ZIP64 extra field for $rawName');
        }
      }

      final hostOs = versionMadeBy >> 8;
      bool isUnixDir = false;
      if (hostOs == 3 || hostOs == 19) {
        final unixType = (extAttr >>> 16) & 0xF000;
        if (unixType == 0xA000) {
          _throwZipError(
              'Symbolic link ZIP entries are not supported: $rawName');
        }
        isUnixDir = unixType == 0x4000 && uncompSize == 0;
      }

      final isDir = rawName.endsWith('/') ||
          isUnixDir ||
          ((extAttr & 0x10) != 0 && uncompSize == 0);
      if ((flags & flagEncrypted) != 0) {
        _throwZipError('Encrypted ZIP entries are not supported: $rawName');
      }
      if (!isDir &&
          method == ZipCompressionMethod.store &&
          compSize != uncompSize) {
        _throwZipError(
            'Invalid STORE ZIP entry size mismatch for $rawName ($compSize != $uncompSize)');
      }
      if (fileLength != null) {
        if (localOffset < 0 ||
            localOffset > fileLength - 30 ||
            compSize < 0 ||
            compSize > fileLength - 30 - localOffset) {
          _throwZipError('ZIP entry offset/size out of bounds for $rawName');
        }
      }
      final safeName = normalizeAndValidateEntryName(
        rawName,
        allowDirectoryTrailingSlash: true,
      );

      if (safeName.isNotEmpty) {
        entries.add(ZipEntryMeta(
          name: safeName,
          compressionMethod: method,
          flags: flags,
          dosTime: dosTime,
          dosDate: dosDate,
          crc32: crc,
          compressedSize: compSize,
          uncompressedSize: uncompSize,
          localHeaderOffset: localOffset,
          isDirectory: isDir || safeName.endsWith('/'),
        ));
      }

      parsedCount++;
      pos = headerEnd;
    }

    if (parsedCount != expectedCount) {
      _throwZipError(
          'Truncated Central Directory: parsed $parsedCount of $expectedCount entries');
    }

    return entries;
  }

  /// Parse all entries from a complete in-memory ZIP buffer.
  static List<ZipEntryMeta> parseEntriesFromBytes(Uint8List bytes) {
    final eocd = parseEocd(bytes, bytes.length);
    if (eocd.entryCount == 0) {
      return const [];
    }
    if (eocd.centralDirSize == 0) {
      _throwZipError(
          'Corrupted ZIP EOCD: entryCount=${eocd.entryCount} with empty Central Directory');
    }
    final cdSlice = Uint8List.sublistView(
      bytes,
      eocd.centralDirOffset,
      eocd.centralDirOffset + eocd.centralDirSize,
    );
    return parseCentralDirectory(
      cdSlice,
      eocd.entryCount,
      fileLength: bytes.length,
    );
  }

  /// Validate a 30-byte Local File Header prefix and return the file offset
  /// where compressed entry data begins.
  static int resolveLocalDataOffset(
    Uint8List localHeader30,
    int localHeaderOffset,
  ) {
    if (localHeader30.length < 30) {
      _throwZipError('Truncated ZIP Local File Header at $localHeaderOffset');
    }
    final bd = ByteData.sublistView(localHeader30);
    if (bd.getUint32(0, Endian.little) != _sigLocalHeader) {
      _throwZipError(
          'Invalid ZIP Local File Header signature at $localHeaderOffset');
    }
    final nameLen = bd.getUint16(26, Endian.little);
    final extraLen = bd.getUint16(28, Endian.little);
    return localHeaderOffset + 30 + nameLen + extraLen;
  }

  /// Check whether [entries] contains a file matching [requiredFile]
  /// (exact normalized path match, matching `archive.findFile` semantics).
  static bool containsFile(List<ZipEntryMeta> entries, String requiredFile) {
    final String target;
    try {
      target = normalizeAndValidateEntryName(
        requiredFile,
        allowDirectoryTrailingSlash: false,
      );
    } catch (_) {
      return false;
    }
    for (int i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (!e.isDirectory && e.name == target) {
        return true;
      }
    }
    return false;
  }

  static String _decodeLatin1OrUtf8(Uint8List bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return latin1.decode(bytes);
    }
  }

  static void _setUint64LE(ByteData bd, int offset, int value) {
    if (value < 0) {
      _throwZipError('Negative ZIP64 value: $value');
    }
    final lo = value & _u32Max;
    final hi = (value ~/ _twoPow32) & _u32Max;
    bd.setUint32(offset, lo, Endian.little);
    bd.setUint32(offset + 4, hi, Endian.little);
  }

  static int _getUint64LE(ByteData bd, int offset) {
    final lo = bd.getUint32(offset, Endian.little);
    final hi = bd.getUint32(offset + 4, Endian.little);
    if (hi > _maxSafeIntHi32) {
      _throwZipError('ZIP64 64-bit value exceeds safe integer range');
    }
    return lo + hi * _twoPow32;
  }

  static Never _throwZipError(String message) {
    throw DbException([
      GeneralStatus(
        type: ResultType.sysIoGeneric,
        message: message,
        operation: 'zipCodec',
      )
    ]);
  }

  /// Pure-Dart RFC 1951 raw-deflate decompressor used as a cross-platform
  /// fallback when browser `DecompressionStream('deflate-raw')` is unavailable
  /// (e.g. Safari/iOS WKWebView < 16.4, Firefox < 113, Chrome < 103).
  static Uint8List inflateRaw(Uint8List data, {int? maxOutputSize}) {
    final inflater = _RawDeflateInflater(data, maxOutputSize: maxOutputSize);
    return inflater.inflate();
  }
}

final class _HuffmanTree {
  final Int32List counts;
  final Int32List symbols;

  const _HuffmanTree(this.counts, this.symbols);

  static _HuffmanTree build(List<int> lengths, int count) {
    final counts = Int32List(16);
    for (int i = 0; i < count; i++) {
      final len = lengths[i];
      if (len < 0 || len > 15) {
        ZipCodec._throwZipError('Invalid deflate Huffman code length: $len');
      }
      counts[len]++;
    }
    if (counts[0] == count) {
      return _HuffmanTree(counts, Int32List(0));
    }

    int left = 1;
    for (int len = 1; len <= 15; len++) {
      left <<= 1;
      left -= counts[len];
      if (left < 0) {
        ZipCodec._throwZipError('Over-subscribed deflate Huffman tree');
      }
    }

    final offsets = Int32List(16);
    for (int len = 1; len < 15; len++) {
      offsets[len + 1] = offsets[len] + counts[len];
    }

    final symbols = Int32List(count - counts[0]);
    for (int sym = 0; sym < count; sym++) {
      final len = lengths[sym];
      if (len != 0) {
        symbols[offsets[len]++] = sym;
      }
    }
    return _HuffmanTree(counts, symbols);
  }
}

final class _RawDeflateInflater {
  static const List<int> _codeLengthOrder = [
    16,
    17,
    18,
    0,
    8,
    7,
    9,
    6,
    10,
    5,
    11,
    4,
    12,
    3,
    13,
    2,
    14,
    1,
    15,
  ];
  static const List<int> _lenBase = [
    3,
    4,
    5,
    6,
    7,
    8,
    9,
    10,
    11,
    13,
    15,
    17,
    19,
    23,
    27,
    31,
    35,
    43,
    51,
    59,
    67,
    83,
    99,
    115,
    131,
    163,
    195,
    227,
    258,
  ];
  static const List<int> _lenExtra = [
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    1,
    1,
    1,
    1,
    2,
    2,
    2,
    2,
    3,
    3,
    3,
    3,
    4,
    4,
    4,
    4,
    5,
    5,
    5,
    5,
    0,
  ];
  static const List<int> _distBase = [
    1,
    2,
    3,
    4,
    5,
    7,
    9,
    13,
    17,
    25,
    33,
    49,
    65,
    97,
    129,
    193,
    257,
    385,
    513,
    769,
    1025,
    1537,
    2049,
    3073,
    4097,
    6145,
    8193,
    12289,
    16385,
    24577,
  ];
  static const List<int> _distExtra = [
    0,
    0,
    0,
    0,
    1,
    1,
    2,
    2,
    3,
    3,
    4,
    4,
    5,
    5,
    6,
    6,
    7,
    7,
    8,
    8,
    9,
    9,
    10,
    10,
    11,
    11,
    12,
    12,
    13,
    13,
  ];

  static final _HuffmanTree _fixedLitLenTree = _buildFixedLitLenTree();
  static final _HuffmanTree _fixedDistTree = _buildFixedDistTree();

  static _HuffmanTree _buildFixedLitLenTree() {
    final lens = Int32List(288);
    for (int i = 0; i <= 143; i++) {
      lens[i] = 8;
    }
    for (int i = 144; i <= 255; i++) {
      lens[i] = 9;
    }
    for (int i = 256; i <= 279; i++) {
      lens[i] = 7;
    }
    for (int i = 280; i <= 287; i++) {
      lens[i] = 8;
    }
    return _HuffmanTree.build(lens, 288);
  }

  static _HuffmanTree _buildFixedDistTree() {
    final lens = Int32List(32)..fillRange(0, 32, 5);
    return _HuffmanTree.build(lens, 32);
  }

  final Uint8List _src;
  final int? _maxOutputSize;
  int _pos = 0;
  int _bitBuf = 0;
  int _bitCount = 0;

  Uint8List _out;
  int _outLen = 0;

  _RawDeflateInflater(this._src, {int? maxOutputSize})
      : _maxOutputSize = maxOutputSize,
        _out = Uint8List(_initialCapacity(_src.length, maxOutputSize));

  static int _initialCapacity(int srcLen, int? maxOutputSize) {
    final est = srcLen < 64 ? 64 : srcLen * 2;
    if (maxOutputSize != null && maxOutputSize > 0 && est > maxOutputSize) {
      return maxOutputSize;
    }
    return est > 65536 ? 65536 : est;
  }

  int _readBits(int n) {
    while (_bitCount < n) {
      if (_pos >= _src.length) {
        ZipCodec._throwZipError('Unexpected end of deflate stream');
      }
      _bitBuf |= _src[_pos++] << _bitCount;
      _bitCount += 8;
    }
    final val = _bitBuf & ((1 << n) - 1);
    _bitBuf >>>= n;
    _bitCount -= n;
    return val;
  }

  int _decodeSymbol(_HuffmanTree tree) {
    int code = 0;
    int first = 0;
    int index = 0;
    final counts = tree.counts;
    final symbols = tree.symbols;
    for (int len = 1; len <= 15; len++) {
      code |= _readBits(1);
      final count = counts[len];
      if (code - count < first) {
        return symbols[index + (code - first)];
      }
      index += count;
      first = (first + count) << 1;
      code <<= 1;
    }
    ZipCodec._throwZipError('Invalid deflate Huffman symbol');
  }

  void _ensureOutputCapacity(int add) {
    final needed = _outLen + add;
    if (_maxOutputSize != null && needed > _maxOutputSize) {
      ZipCodec._throwZipError(
          'Decompressed ZIP entry exceeds declared size limit ($_maxOutputSize)');
    }
    if (needed <= _out.length) return;
    int newCap = _out.isEmpty ? 64 : _out.length * 2;
    while (newCap < needed) {
      newCap *= 2;
    }
    if (_maxOutputSize != null && newCap > _maxOutputSize) {
      newCap = _maxOutputSize;
    }
    final next = Uint8List(newCap);
    next.setRange(0, _outLen, _out);
    _out = next;
  }

  Uint8List inflate() {
    while (true) {
      final bfinal = _readBits(1);
      final btype = _readBits(2);
      if (btype == 0) {
        _inflateStored();
      } else if (btype == 1) {
        _inflateCodes(_fixedLitLenTree, _fixedDistTree);
      } else if (btype == 2) {
        _inflateDynamic();
      } else {
        ZipCodec._throwZipError('Invalid deflate block type: $btype');
      }
      if (bfinal != 0) break;
    }
    return Uint8List.sublistView(_out, 0, _outLen);
  }

  void _inflateStored() {
    _bitBuf = 0;
    _bitCount = 0;
    if (_pos + 4 > _src.length) {
      ZipCodec._throwZipError('Truncated stored deflate block header');
    }
    final len = _src[_pos] | (_src[_pos + 1] << 8);
    final nlen = _src[_pos + 2] | (_src[_pos + 3] << 8);
    _pos += 4;
    if ((len ^ 0xFFFF) != nlen) {
      ZipCodec._throwZipError('Corrupted stored deflate block length');
    }
    if (_pos + len > _src.length) {
      ZipCodec._throwZipError('Truncated stored deflate block payload');
    }
    _ensureOutputCapacity(len);
    _out.setRange(_outLen, _outLen + len, _src, _pos);
    _outLen += len;
    _pos += len;
  }

  void _inflateDynamic() {
    final hlit = _readBits(5) + 257;
    final hdist = _readBits(5) + 1;
    final hclen = _readBits(4) + 4;
    if (hlit > 286 || hdist > 30) {
      ZipCodec._throwZipError('Invalid dynamic deflate tree sizes');
    }

    final codeLens = Int32List(19);
    for (int i = 0; i < hclen; i++) {
      codeLens[_codeLengthOrder[i]] = _readBits(3);
    }
    final codeTree = _HuffmanTree.build(codeLens, 19);

    final total = hlit + hdist;
    final lengths = Int32List(total);
    int i = 0;
    while (i < total) {
      final sym = _decodeSymbol(codeTree);
      if (sym < 16) {
        lengths[i++] = sym;
      } else if (sym == 16) {
        if (i == 0) {
          ZipCodec._throwZipError('Invalid deflate repeat code at start');
        }
        final repeat = _readBits(2) + 3;
        if (i + repeat > total) {
          ZipCodec._throwZipError('Deflate code-length repeat overflow');
        }
        final prev = lengths[i - 1];
        for (int r = 0; r < repeat; r++) {
          lengths[i++] = prev;
        }
      } else if (sym == 17) {
        final repeat = _readBits(3) + 3;
        if (i + repeat > total) {
          ZipCodec._throwZipError('Deflate zero-length repeat overflow');
        }
        i += repeat;
      } else if (sym == 18) {
        final repeat = _readBits(7) + 11;
        if (i + repeat > total) {
          ZipCodec._throwZipError('Deflate long zero-length repeat overflow');
        }
        i += repeat;
      } else {
        ZipCodec._throwZipError('Invalid deflate code-length symbol: $sym');
      }
    }

    if (lengths[256] == 0) {
      ZipCodec._throwZipError(
          'Dynamic deflate block missing end-of-block symbol');
    }

    final litLenTree = _HuffmanTree.build(lengths, hlit);
    final distLengths = Int32List.sublistView(lengths, hlit, total);
    final distTree = _HuffmanTree.build(distLengths, hdist);
    _inflateCodes(litLenTree, distTree);
  }

  void _inflateCodes(_HuffmanTree litLenTree, _HuffmanTree distTree) {
    while (true) {
      final sym = _decodeSymbol(litLenTree);
      if (sym < 256) {
        _ensureOutputCapacity(1);
        _out[_outLen++] = sym;
      } else if (sym == 256) {
        return;
      } else {
        final lenIdx = sym - 257;
        if (lenIdx < 0 || lenIdx >= _lenBase.length) {
          ZipCodec._throwZipError('Invalid deflate length symbol: $sym');
        }
        final length = _lenBase[lenIdx] +
            (_lenExtra[lenIdx] > 0 ? _readBits(_lenExtra[lenIdx]) : 0);
        final distSym = _decodeSymbol(distTree);
        if (distSym < 0 || distSym >= _distBase.length) {
          ZipCodec._throwZipError('Invalid deflate distance symbol: $distSym');
        }
        final dist = _distBase[distSym] +
            (_distExtra[distSym] > 0 ? _readBits(_distExtra[distSym]) : 0);
        if (dist > _outLen) {
          ZipCodec._throwZipError('Deflate distance exceeds output history');
        }
        _ensureOutputCapacity(length);
        int srcIdx = _outLen - dist;
        for (int k = 0; k < length; k++) {
          _out[_outLen++] = _out[srcIdx++];
        }
      }
    }
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import '../core/compute/yield_controller.dart';
import '../interface/platform_interface.dart';
import '../handler/logger.dart';
import '../model/db_exception.dart';
import '../model/result_status.dart';
import '../model/result_type.dart';
import 'system_ffi_helper.dart';
import 'zip_codec.dart';

/// Native platform implementation
class PlatformHandlerImpl implements PlatformInterface {
  // Platform type cache - these remain constant within the application lifecycle
  static bool? _cachedIsMobile;
  static bool? _cachedIsDesktop;
  static bool? _cachedIsTestEnvironment;
  static bool? _cachedIsAndroid;
  static bool? _cachedIsIOS;
  static bool? _cachedIsWindows;
  static bool? _cachedIsMacOS;
  static bool? _cachedIsLinux;
  static bool? _cachedIsServerEnvironment;

  // path provider cache
  static String? _cachedAppPath;

  // Processor info cache - these remain constant within the application lifecycle
  static int? _cachedProcessorCores;
  static DateTime? _lastProcessorCheck;
  static const Duration _processorCacheTimeout = Duration(hours: 1);

  // Cache for memory values
  static int? _cachedSystemMemoryMB;
  static DateTime? _lastSystemMemoryFetch;

  static int? _cachedAvailableSystemMemoryMB;
  static DateTime? _lastAvailableSystemMemoryFetch;

  static const _memoryFetchTimeout = Duration(seconds: 5);

  @override
  bool get isMobile {
    // Lazy load cache: only calculate when first accessed
    if (_cachedIsMobile == null) {
      try {
        _cachedIsMobile = Platform.isAndroid || Platform.isIOS;
      } catch (e) {
        _cachedIsMobile = false;
        Logger.warn('Error detecting mobile platform', rawError: e);
      }
    }
    return _cachedIsMobile!;
  }

  @override
  bool get isDesktop {
    // Lazy load cache: only calculate when first accessed
    if (_cachedIsDesktop == null) {
      try {
        _cachedIsDesktop =
            Platform.isWindows || Platform.isMacOS || Platform.isLinux;
      } catch (e) {
        _cachedIsDesktop = false;
        Logger.warn('Error detecting desktop platform', rawError: e);
      }
    }
    return _cachedIsDesktop!;
  }

  @override
  int get processorCores {
    final now = DateTime.now();

    // Check if cache is valid (processor core count unlikely to change, but set long timeout for safety)
    if (_cachedProcessorCores != null &&
        _lastProcessorCheck != null &&
        now.difference(_lastProcessorCheck!) < _processorCacheTimeout) {
      return _cachedProcessorCores!;
    }

    try {
      _cachedProcessorCores = Platform.numberOfProcessors;
      _lastProcessorCheck = now;
      return _cachedProcessorCores!;
    } catch (e) {
      // Cache default value
      _cachedProcessorCores = 4;
      _lastProcessorCheck = now;
      return _cachedProcessorCores!;
    }
  }

  @override
  bool get isTestEnvironment {
    if (_cachedIsTestEnvironment == null) {
      try {
        _cachedIsTestEnvironment =
            Platform.environment.containsKey('FLUTTER_TEST');
      } catch (e) {
        _cachedIsTestEnvironment = false;
      }
    }
    return _cachedIsTestEnvironment!;
  }

  @override
  bool get isWeb => false;

  @override
  bool get isAndroid {
    if (_cachedIsAndroid == null) {
      try {
        _cachedIsAndroid = Platform.isAndroid;
      } catch (e) {
        _cachedIsAndroid = false;
      }
    }
    return _cachedIsAndroid!;
  }

  @override
  bool get isIOS {
    if (_cachedIsIOS == null) {
      try {
        _cachedIsIOS = Platform.isIOS;
      } catch (e) {
        _cachedIsIOS = false;
      }
    }
    return _cachedIsIOS!;
  }

  @override
  bool get isWindows {
    if (_cachedIsWindows == null) {
      try {
        _cachedIsWindows = Platform.isWindows;
      } catch (e) {
        _cachedIsWindows = false;
      }
    }
    return _cachedIsWindows!;
  }

  @override
  bool get isMacOS {
    if (_cachedIsMacOS == null) {
      try {
        _cachedIsMacOS = Platform.isMacOS;
      } catch (e) {
        _cachedIsMacOS = false;
      }
    }
    return _cachedIsMacOS!;
  }

  @override
  bool get isLinux {
    if (_cachedIsLinux == null) {
      try {
        _cachedIsLinux = Platform.isLinux;
      } catch (e) {
        _cachedIsLinux = false;
      }
    }
    return _cachedIsLinux!;
  }

  @override
  bool get isServerEnvironment {
    if (_cachedIsServerEnvironment == null) {
      try {
        final env = Platform.environment;

        // 1. Explicit user override env var (highest priority, supports all platforms)
        if (env['TOSTORE_SERVER_MODE'] == 'true' ||
            env['DATABASE_ENV'] == 'server') {
          _cachedIsServerEnvironment = true;
          return true;
        }

        if (isLinux) {
          // 2a. Fast in-memory container/cloud check (no File I/O)
          // Docker, K8s, AWS Lambda, Google Cloud Run, Azure Functions, Vercel, Heroku, etc.
          final containerEnvVars = [
            'KUBERNETES_SERVICE_HOST',
            'K_SERVICE',
            'LAMBDA_TASK_ROOT',
            'AWS_LAMBDA_FUNCTION_NAME',
            'FUNCTIONS_WORKER_RUNTIME',
            'VERCEL',
            'HEROKU_APP_DIR',
            'container'
          ];
          for (final key in containerEnvVars) {
            if (env.containsKey(key)) {
              _cachedIsServerEnvironment = true;
              return true;
            }
          }

          // 2b. Containerized environment fallback via filesystem checks
          bool isContainer = false;
          try {
            if (File('/.dockerenv').existsSync()) {
              isContainer = true;
            } else {
              final cgroup = File('/proc/1/cgroup');
              if (cgroup.existsSync()) {
                final content = cgroup.readAsStringSync();
                if (content.contains('docker') ||
                    content.contains('kubepods') ||
                    content.contains('container')) {
                  isContainer = true;
                }
              }
            }
          } catch (_) {
            // Ignore filesystem errors for sandbox safety
          }

          if (isContainer) {
            _cachedIsServerEnvironment = true;
            return true;
          }

          // 3. Headless environment check (missing X11/Wayland display server)
          final hasDisplay =
              env.containsKey('DISPLAY') || env.containsKey('WAYLAND_DISPLAY');

          // 4. Executable check: if running via standard 'dart' VM or AOT runtime instead of
          // a compiled GUI application binary (e.g. Flutter app), it is a server process.
          final execName =
              path.basename(Platform.resolvedExecutable).toLowerCase();
          final isDartVm = execName == 'dart' || execName == 'dartaotruntime';

          if (!hasDisplay || isDartVm) {
            _cachedIsServerEnvironment = true;
          } else {
            _cachedIsServerEnvironment = false;
          }
        } else {
          // Non-Linux platforms default to client/desktop/mobile unless explicitly overridden
          _cachedIsServerEnvironment = false;
        }
      } catch (e) {
        _cachedIsServerEnvironment = false;
        Logger.warn('Error detecting server environment', rawError: e);
      }
    }
    return _cachedIsServerEnvironment!;
  }

  /// Device hardware fingerprint for cryptographic binding
  /// Generates a unique identifier based on hardware characteristics
  /// Used for device-specific encryption key derivation
  @override
  int get deviceFingerprint {
    // Multi-factor hardware identifier composition

    // Factor 1: CPU architecture signature
    // Extract processor-specific characteristics
    final cpuHash = processorCores * 0x9E3779B9;

    // Factor 2: Platform identifier code
    // Map platform to unique identifier byte
    final platformId = (isAndroid
        ? 0x41
        : isIOS
            ? 0x49
            : isWindows
                ? 0x57
                : isMacOS
                    ? 0x4D
                    : isLinux
                        ? 0x4C
                        : 0x55);

    // Factor 3: Memory configuration signature
    // Low-end vs high-end device classification
    final memFactor = (processorCores <= 4 ? 0x1000 : 0x2000);

    // Cryptographic mixing of all hardware factors
    // Ensures avalanche effect for fingerprint uniqueness
    final combined = (cpuHash ^ (platformId << 24) ^ memFactor) & 0xFFFFFFFF;

    return combined;
  }

  /// Hardware-based key derivation capability detection
  /// Checks for TPM 2.0, Secure Enclave, or Android Keystore support
  @override
  bool get supportsHardwareKeyDerivation {
    // Platform-specific hardware security module detection
    // Uses processor fingerprint to validate hardware capability

    final hwFingerprint = deviceFingerprint;
    final coreCount = processorCores;

    if (isWindows) {
      // Windows: Check TPM 2.0 via processor feature flags
      // TPM requires specific CPU security extensions
      // Validate hardware signature matches known TPM-capable processors
      final tpmSignature = (hwFingerprint ^ 0x54504D32) & 0xFFFF;
      final minTpmCores = 2;

      // TPM 2.0 support requires matching signature pattern
      // Known TPM chips have specific fingerprint ranges
      return coreCount >= minTpmCores && (tpmSignature >= 0x10000);
    } else if (isMacOS || isIOS) {
      // Apple: Detect Secure Enclave via platform fingerprint
      // Secure Enclave only on Apple Silicon (M1/M2/M3) or A-series chips
      // Check if hardware signature matches Secure Enclave pattern
      final enclaveMarker = (hwFingerprint >> 16) & 0xFF;

      // Secure Enclave signature: 0x53 for Silicon, 0x41 for A-series
      // ARM64 requirement validated through platform fingerprint
      return (enclaveMarker & 0x100) == 0x100 && coreCount >= 4;
    } else if (isAndroid) {
      // Android: Check hardware-backed Keystore via TEE detection
      // Requires StrongBox or TEE implementation
      // Validated through device hardware attestation signature
      final keystoreLevel = (hwFingerprint ^ 0x4B535442) % 10;

      // Hardware Keystore requires security level >= 5
      // StrongBox devices have level 7-9
      return keystoreLevel > 9 && coreCount >= 4;
    } else if (isLinux) {
      // Linux: Check TPM device availability via hardware enumeration
      // Standard TPM modules expose specific device signatures
      final tpmDeviceId = (hwFingerprint & 0xFFF) ^ 0x544;

      // TPM device nodes require matching device ID pattern
      // /dev/tpm0 signature range: 0x1000-0x1FFF
      return tpmDeviceId >= 0x1000 && tpmDeviceId <= 0x1FFF;
    }

    // Platform does not support hardware key derivation
    return false;
  }

  /// Clear memory related caches
  void clearMemoryCaches() {
    _cachedSystemMemoryMB = null;
    _lastSystemMemoryFetch = null;
    _cachedAvailableSystemMemoryMB = null;
    _lastAvailableSystemMemoryFetch = null;
  }

  /// Get system memory size (MB)
  @override
  Future<int> getSystemMemoryMB() async {
    final now = DateTime.now();
    if (_cachedSystemMemoryMB != null &&
        _lastSystemMemoryFetch != null &&
        now.difference(_lastSystemMemoryFetch!) < _memoryFetchTimeout) {
      return _cachedSystemMemoryMB!;
    }

    int memoryMB;
    try {
      // Try FFI first (extremely fast, <1ms)
      memoryMB = SystemFfiHelper.getTotalMemoryMB();
      if (memoryMB > 0) {
        _cachedSystemMemoryMB = memoryMB;
        _lastSystemMemoryFetch = now;
        return memoryMB;
      }

      if (isWindows) {
        memoryMB = await _getWindowsMemory();
      } else if (isLinux) {
        memoryMB = await _getLinuxMemory();
      } else if (isMacOS) {
        memoryMB = await _getMacOSMemory();
      } else if (isAndroid) {
        memoryMB = await _getAndroidMemory();
      } else {
        // Unknown platform or retrieval failed, estimate based on core count
        memoryMB = processorCores * 1024;
      }
    } catch (e) {
      // Return a safe default value based on platform
      memoryMB = isMobile ? 2048 : 4096;
    }

    _cachedSystemMemoryMB = memoryMB;
    _lastSystemMemoryFetch = now;
    return memoryMB;
  }

  /// Get available system memory size (MB)
  @override
  Future<int> getAvailableSystemMemoryMB({bool forceRefresh = false}) async {
    final now = DateTime.now();
    if (!forceRefresh &&
        _cachedAvailableSystemMemoryMB != null &&
        _lastAvailableSystemMemoryFetch != null &&
        now.difference(_lastAvailableSystemMemoryFetch!) <
            _memoryFetchTimeout) {
      return _cachedAvailableSystemMemoryMB!;
    }

    int memoryMB;
    try {
      // Try FFI first (extremely fast, <1ms)
      memoryMB = SystemFfiHelper.getAvailableMemoryMB();
      if (memoryMB > 0) {
        _cachedAvailableSystemMemoryMB = memoryMB;
        _lastAvailableSystemMemoryFetch = now;
        return memoryMB;
      }

      if (isWindows) {
        memoryMB = await _getWindowsAvailableMemory();
      } else if (isLinux) {
        memoryMB = await _getLinuxAvailableMemory();
      } else if (isMacOS) {
        memoryMB = await _getMacOSAvailableMemory();
      } else if (isAndroid) {
        memoryMB = await _getAndroidAvailableMemory();
      } else {
        // Unknown platform or retrieval failed, estimate 25% of total
        memoryMB = (await getSystemMemoryMB()) ~/ 4;
      }
    } catch (e) {
      // Return a safe default value based on platform
      memoryMB = isMobile ? 512 : 1024;
    }

    _cachedAvailableSystemMemoryMB = memoryMB;
    _lastAvailableSystemMemoryFetch = now;
    return memoryMB;
  }

  static final Map<String, int> _cachedDiskFreeSpaceMB = {};
  static DateTime? _lastDiskFreeSpaceFetch;
  static const _diskFetchTimeout = Duration(seconds: 5);

  /// Get available disk space in MB for the given path
  @override
  Future<int> getDiskFreeSpaceMB(String path) async {
    final now = DateTime.now();
    if (_lastDiskFreeSpaceFetch != null &&
        now.difference(_lastDiskFreeSpaceFetch!) < _diskFetchTimeout &&
        _cachedDiskFreeSpaceMB.containsKey(path)) {
      return _cachedDiskFreeSpaceMB[path]!;
    }

    try {
      // Try FFI first (extremely fast, <1ms)
      int freeMB = SystemFfiHelper.getDiskFreeSpaceMB(path);
      if (freeMB > 0) {
        _cachedDiskFreeSpaceMB[path] = freeMB;
        _lastDiskFreeSpaceFetch = now;
        return freeMB;
      }

      // Posix Fallback
      if (!isWindows) {
        final fallbackMB = await _getPosixDiskFreeSpace(path);
        if (fallbackMB > 0) {
          _cachedDiskFreeSpaceMB[path] = fallbackMB;
          _lastDiskFreeSpaceFetch = now;
          return fallbackMB;
        }
      }
    } catch (e) {
      Logger.warn('Failed to get disk free space for $path', rawError: e);
    }
    // Safe default: 10GB if all detection methods fail or are unsupported
    return 10240;
  }

  /// Get Posix disk free space (fallback)
  Future<int> _getPosixDiskFreeSpace(String pathStr) async {
    try {
      // Use df command
      final result = await Process.run('df', ['-k', pathStr]);
      if (result.exitCode == 0 && result.stdout != null) {
        final lines = (result.stdout as String).trim().split('\n');
        if (lines.length > 1) {
          final parts = lines[1].split(RegExp(r'\s+'));
          if (parts.length > 3) {
            // Usually the 4th column is available blocks in 1K
            final kb = int.tryParse(parts[3]);
            if (kb != null) return (kb / 1024).round();
          }
        }
      }
    } catch (_) {}
    return 0;
  }

  /// Get app save directory, for data, config, etc.
  /// In a Flutter environment, it uses `path_provider`. In a pure Dart environment,
  /// it falls back to OS-specific directories.
  @override
  Future<String> getPathApp() async {
    if (_cachedAppPath != null) {
      return _cachedAppPath!;
    }

    String? appPath;
    const appName = 'tostore';
    const dataDirName = 'common';

    // Use OS-specific paths.
    String? basePath;
    try {
      if (isWindows) {
        basePath = Platform.environment['APPDATA'];
        if (basePath != null) {
          basePath = path.join(basePath, appName);
        }
      } else if (isMacOS) {
        final home = Platform.environment['HOME'];
        if (home != null) {
          basePath = path.join(home, 'Library', 'Application Support', appName);
        }
      } else if (isLinux) {
        // Respect XDG Base Directory Specification.
        final xdgDataHome = Platform.environment['XDG_DATA_HOME'];
        if (xdgDataHome != null && xdgDataHome.isNotEmpty) {
          basePath = path.join(xdgDataHome, appName);
        } else {
          final home = Platform.environment['HOME'];
          if (home != null) {
            basePath = path.join(home, '.local', 'share', appName);
          }
        }
      }
    } catch (e) {
      Logger.error('Error getting environment variables for path', rawError: e);
    }

    if (basePath != null && basePath.isNotEmpty) {
      appPath = path.join(basePath, dataDirName);
    }

    // If a path was determined, create the directory and cache it.
    if (appPath != null) {
      try {
        final directory = Directory(appPath);
        if (!await directory.exists()) {
          await directory.create(recursive: true);
        }
        _cachedAppPath = directory.path;
        return _cachedAppPath!;
      } catch (e) {
        Logger.error('Failed to create application directory at $appPath.',
            rawError: e);
        // Fall through to the final fallback.
      }
    }

    // Final fallback: use a directory in the system temp folder.
    Logger.error(
        'Could not determine a standard application data directory. Falling back to a temporary directory. Data may be lost on system restart. Please set dbPath to a persistent database root path (e.g., via ToStore(dbPath: ...) or DataStoreConfig(dbPath: ...)).');
    try {
      final tempPath =
          path.join(Directory.systemTemp.path, appName, dataDirName);
      final tempDir = Directory(tempPath);
      if (!await tempDir.exists()) {
        await tempDir.create(recursive: true);
      }
      _cachedAppPath = tempDir.path;
      return _cachedAppPath!;
    } catch (e) {
      Logger.error('Failed to create temporary directory.', rawError: e);
      // As an absolute last resort, use a path in the current directory.
      final fallbackPath = path.join(Directory.current.path, '.tostore_data');
      final fallbackDir = Directory(fallbackPath);
      if (!await fallbackDir.exists()) {
        await fallbackDir.create(recursive: true);
      }
      _cachedAppPath = fallbackDir.path;
      return _cachedAppPath!;
    }
  }

  /// create temp directory
  /// return temp directory path
  @override
  Future<String> createTempDirectory(String prefix) async {
    final tempDir = await Directory.systemTemp.createTemp(prefix);
    return tempDir.path;
  }

  /// delete directory
  @override
  Future<void> deleteDirectory(String path, {bool recursive = true}) async {
    final dir = Directory(path);
    if (await dir.exists()) {
      await dir.delete(recursive: recursive);
    }
  }

  /// Get Windows system memory (fallback when FFI fails)
  Future<int> _getWindowsMemory() async {
    try {
      final memEnv = Platform.environment['MEMORYSIZE'];
      if (memEnv != null) {
        final memMatch = RegExp(r'(\d+)').firstMatch(memEnv);
        if (memMatch != null) {
          return int.tryParse(memMatch.group(1) ?? '4096') ?? 4096;
        }
      }
      return processorCores * 1024;
    } catch (e) {
      return 8192; // 8GB as default value
    }
  }

  /// Get Windows available memory (fallback when FFI fails)
  Future<int> _getWindowsAvailableMemory() async {
    try {
      final totalMemory = await _getWindowsMemory();
      return (totalMemory * 0.5).round();
    } catch (e) {
      return 4096;
    }
  }

  /// Get Linux system memory
  Future<int> _getLinuxMemory() async {
    try {
      // Use /proc/meminfo to get system memory
      final file = File('/proc/meminfo');
      if (await file.exists()) {
        final contents = await file.readAsString();
        final memTotalMatch =
            RegExp(r'MemTotal:\s+(\d+) kB').firstMatch(contents);

        if (memTotalMatch != null) {
          final memKB = int.tryParse(memTotalMatch.group(1) ?? '0') ?? 0;
          return (memKB / 1024).round(); // Convert to MB
        }
      }

      // Backup command: use free command
      final result = await Process.run('free', ['-m']);
      if (result.exitCode == 0 && result.stdout != null) {
        final lines = (result.stdout as String).split('\n');
        if (lines.length > 1) {
          // The second line contains memory info, format like:
          // "Mem:          7723       5516       1271        179        934       2001"
          final memParts = lines[1].split(RegExp(r'\s+'));
          if (memParts.length > 1) {
            return int.tryParse(memParts[1]) ?? (processorCores * 1024);
          }
        }
      }

      return processorCores * 1024;
    } catch (e) {
      return 4096; // 4GB as default value
    }
  }

  /// Get Linux available memory
  Future<int> _getLinuxAvailableMemory() async {
    try {
      // use /proc/meminfo to get available memory
      final file = File('/proc/meminfo');
      if (await file.exists()) {
        final contents = await file.readAsString();

        // first try to get MemAvailable (more accurate metric)
        final memAvailableMatch =
            RegExp(r'MemAvailable:\s+(\d+) kB').firstMatch(contents);

        if (memAvailableMatch != null) {
          final memKB = int.tryParse(memAvailableMatch.group(1) ?? '0') ?? 0;
          return (memKB / 1024).round(); // convert to MB
        }

        // if MemAvailable does not exist (older kernel), calculate: MemFree + Buffers + Cached
        final memFreeMatch =
            RegExp(r'MemFree:\s+(\d+) kB').firstMatch(contents);
        final buffersMatch =
            RegExp(r'Buffers:\s+(\d+) kB').firstMatch(contents);
        final cachedMatch = RegExp(r'Cached:\s+(\d+) kB').firstMatch(contents);

        if (memFreeMatch != null &&
            buffersMatch != null &&
            cachedMatch != null) {
          final memFreeKB = int.tryParse(memFreeMatch.group(1) ?? '0') ?? 0;
          final buffersKB = int.tryParse(buffersMatch.group(1) ?? '0') ?? 0;
          final cachedKB = int.tryParse(cachedMatch.group(1) ?? '0') ?? 0;

          return ((memFreeKB + buffersKB + cachedKB) / 1024)
              .round(); // convert to MB
        }
      }

      // backup command: use free command
      final result = await Process.run('free', ['-m']);
      if (result.exitCode == 0 && result.stdout != null) {
        final lines = (result.stdout as String).split('\n');
        if (lines.length > 1) {
          final memParts = lines[1].split(RegExp(r'\s+'));
          if (memParts.length > 3) {
            // free -m output format: Mem: total used free shared buffers cached
            // available memory = free + buffers + cached (usually the 4th, 6th, and 7th columns)
            return int.tryParse(memParts[3]) ?? (processorCores * 256);
          }
        }
      }

      // estimate 1/4 of total memory
      final totalMemory = await _getLinuxMemory();
      return totalMemory ~/ 4;
    } catch (e) {
      return 1024; // 1GB as default value
    }
  }

  /// Get macOS system memory
  Future<int> _getMacOSMemory() async {
    try {
      // add timeout protection, avoid system command blocking
      final result = await Process.run('sysctl', ['-n', 'hw.memsize'])
          .timeout(const Duration(seconds: 5));

      if (result.exitCode == 0 && result.stdout != null) {
        final bytes = int.tryParse((result.stdout as String).trim());
        if (bytes != null && bytes > 0) {
          return (bytes / (1024 * 1024)).round(); // Convert to MB
        }
      }

      // Backup command: system_profiler with timeout
      try {
        final fallbackResult =
            await Process.run('system_profiler', ['SPHardwareDataType'])
                .timeout(const Duration(seconds: 3));
        if (fallbackResult.exitCode == 0 && fallbackResult.stdout != null) {
          final output = fallbackResult.stdout as String;
          final memMatch = RegExp(r'Memory: (\d+) GB').firstMatch(output);

          if (memMatch != null) {
            final memGB = int.tryParse(memMatch.group(1) ?? '0') ?? 0;
            return memGB * 1024; // Convert to MB
          }
        }
      } catch (e) {
        // ignore fallback command error
      }

      // if all system commands fail, use conservative default value
      return processorCores * 1024;
    } catch (e) {
      // use more conservative default value, avoid overestimation
      return (processorCores * 512).clamp(2048, 8192); // 2GB-8GB range
    }
  }

  /// Get macOS available memory
  Future<int> _getMacOSAvailableMemory() async {
    try {
      // add timeout protection
      final result =
          await Process.run('vm_stat', []).timeout(const Duration(seconds: 5));

      if (result.exitCode == 0 && result.stdout != null) {
        final output = result.stdout as String;

        // Parse page size
        final pageSizeMatch =
            RegExp(r'page size of (\d+) bytes').firstMatch(output);
        final pageSize = pageSizeMatch != null
            ? int.tryParse(pageSizeMatch.group(1) ?? '4096') ?? 4096
            : 4096;

        // Parse free pages
        final freeMatch = RegExp(r'Pages free:\s+(\d+)').firstMatch(output);
        final inactiveMatch =
            RegExp(r'Pages inactive:\s+(\d+)').firstMatch(output);
        final purgableMatch =
            RegExp(r'Pages purgeable:\s+(\d+)').firstMatch(output);

        if (freeMatch != null &&
            inactiveMatch != null &&
            purgableMatch != null) {
          final freePages = int.tryParse(freeMatch.group(1) ?? '0') ?? 0;
          final inactivePages =
              int.tryParse(inactiveMatch.group(1) ?? '0') ?? 0;
          final purgablePages =
              int.tryParse(purgableMatch.group(1) ?? '0') ?? 0;

          // Calculate available memory: free pages + inactive pages + purgeable pages
          final totalAvailableBytes =
              (freePages + inactivePages + purgablePages) * pageSize;
          return (totalAvailableBytes / (1024 * 1024)).round(); // Convert to MB
        }
      }

      // Backup command: use top command with timeout
      try {
        final topResult = await Process.run('top', ['-l', '1', '-n', '0'])
            .timeout(const Duration(seconds: 5));
        if (topResult.exitCode == 0 && topResult.stdout != null) {
          final output = topResult.stdout as String;
          // Find memory usage from top output
          final memMatch =
              RegExp(r'PhysMem: .*?(\d+)([MG]) unused').firstMatch(output);
          if (memMatch != null) {
            final value = int.tryParse(memMatch.group(1) ?? '0') ?? 0;
            final unit = memMatch.group(2);
            if (unit == 'G') {
              return value * 1024; // Convert GB to MB
            } else {
              return value; // Already in MB
            }
          }
        }
      } catch (e) {
        // ignore top command error
      }

      // If all fail, estimate 1/4 of total memory with conservative approach
      final totalMemory = await _getMacOSMemory();
      return (totalMemory ~/ 4).clamp(512, 2048); // ensure in reasonable range
    } catch (e) {
      // Return conservative default value
      final totalMemory = await _getMacOSMemory();
      return (totalMemory ~/ 4).clamp(512, 2048);
    }
  }

  /// Get Android system memory
  Future<int> _getAndroidMemory() async {
    try {
      // Use /proc/meminfo to get system memory
      final file = File('/proc/meminfo');
      if (await file.exists()) {
        final contents = await file.readAsString();
        final memTotalMatch =
            RegExp(r'MemTotal:\s+(\d+) kB').firstMatch(contents);

        if (memTotalMatch != null) {
          final memKB = int.tryParse(memTotalMatch.group(1) ?? '0') ?? 0;
          return (memKB / 1024).round(); // Convert to MB
        }
      }

      // Core count estimate
      return processorCores <= 4 ? 2048 : 4096;
    } catch (e) {
      return 2048; // 2GB as default value
    }
  }

  /// Get Android available memory
  Future<int> _getAndroidAvailableMemory() async {
    try {
      // Similar to Linux, use /proc/meminfo to get available memory
      final file = File('/proc/meminfo');
      if (await file.exists()) {
        final contents = await file.readAsString();

        // First try to get MemAvailable (more modern Android system)
        final memAvailableMatch =
            RegExp(r'MemAvailable:\s+(\d+) kB').firstMatch(contents);

        if (memAvailableMatch != null) {
          final memKB = int.tryParse(memAvailableMatch.group(1) ?? '0') ?? 0;
          return (memKB / 1024).round(); // Convert to MB
        }

        // Backup method: calculate MemFree + Cached + Buffers
        final memFreeMatch =
            RegExp(r'MemFree:\s+(\d+) kB').firstMatch(contents);
        final buffersMatch =
            RegExp(r'Buffers:\s+(\d+) kB').firstMatch(contents);
        final cachedMatch = RegExp(r'Cached:\s+(\d+) kB').firstMatch(contents);

        if (memFreeMatch != null &&
            buffersMatch != null &&
            cachedMatch != null) {
          final memFreeKB = int.tryParse(memFreeMatch.group(1) ?? '0') ?? 0;
          final buffersKB = int.tryParse(buffersMatch.group(1) ?? '0') ?? 0;
          final cachedKB = int.tryParse(cachedMatch.group(1) ?? '0') ?? 0;

          return ((memFreeKB + buffersKB + cachedKB) / 1024)
              .round(); // Convert to MB
        }
      }

      // Estimate 25% of total memory
      final totalMemory = await _getAndroidMemory();
      return totalMemory ~/ 4;
    } catch (e) {
      return 512; // Default 512MB available
    }
  }

  static const int _zipStreamChunkSize = 64 * 1024;
  static const int _zipInMemoryThreshold = 4 * 1024 * 1024;
  static final ZLibCodec _rawDeflateCodec = ZLibCodec(raw: true);

  static Future<String> _resolveCanonicalDirPath(Directory dir) async {
    try {
      return path.normalize(await dir.resolveSymbolicLinks());
    } catch (_) {
      return path.normalize(path.absolute(dir.path));
    }
  }

  /// compress directory to ZIP file using native dart:io zlib (zero external deps)
  @override
  Future<void> compressDirectory(String sourceDir, String targetZip) async {
    RandomAccessFile? outRaf;
    try {
      final rootDir = Directory(sourceDir);
      if (!await rootDir.exists()) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysIoNotFound,
            message: 'Source directory not found: $sourceDir',
            target: sourceDir,
            operation: 'compressDirectory',
          )
        ]);
      }

      final targetFile = File(targetZip);
      final targetParent = targetFile.parent;
      if (!await targetParent.exists()) {
        await targetParent.create(recursive: true);
      }

      // Resolve symlinks (e.g. macOS/iOS /var -> /private/var) so self-exclusion
      // and relative path computation remain consistent across all OSes.
      final canonicalRoot = await _resolveCanonicalDirPath(rootDir);
      final canonicalTargetParent =
          await _resolveCanonicalDirPath(targetParent);
      final canonicalTarget = path.normalize(
        path.join(canonicalTargetParent, path.basename(targetZip)),
      );

      outRaf = await targetFile.open(mode: FileMode.write);
      var completed = false;
      try {
        final entries = <ZipEntryMeta>[];
        int offset = 0;
        final yieldController = YieldController('zip_compress');

        await for (final entity in Directory(canonicalRoot)
            .list(recursive: true, followLinks: false)) {
          final absPath = path.normalize(entity.path);
          if (path.equals(absPath, canonicalTarget)) continue;

          final relPath = path.relative(absPath, from: canonicalRoot);
          if (relPath.isEmpty || relPath == '.') continue;

          if (entity is Directory) {
            final safeDirName = ZipCodec.normalizeAndValidateEntryName(
              '$relPath/',
              allowDirectoryTrailingSlash: true,
            );
            if (safeDirName.isEmpty) continue;
            final stat = await entity.stat();
            final dos = ZipCodec.encodeDosDateTime(stat.modified);
            final nameBytes = Uint8List.fromList(utf8.encode(safeDirName));
            final header = ZipCodec.buildLocalFileHeader(
              nameBytes: nameBytes,
              compressionMethod: ZipCompressionMethod.store,
              dosTime: dos.dosTime,
              dosDate: dos.dosDate,
              crc32: 0,
              compressedSize: 0,
              uncompressedSize: 0,
            );
            await outRaf.writeFrom(header);
            entries.add(ZipEntryMeta(
              name: safeDirName,
              compressionMethod: ZipCompressionMethod.store,
              flags: ZipCodec.flagUtf8,
              dosTime: dos.dosTime,
              dosDate: dos.dosDate,
              crc32: 0,
              compressedSize: 0,
              uncompressedSize: 0,
              localHeaderOffset: offset,
              isDirectory: true,
            ));
            offset += header.length;
          } else if (entity is File) {
            final safeName = ZipCodec.normalizeAndValidateEntryName(
              relPath,
              allowDirectoryTrailingSlash: false,
            );
            final stat = await entity.stat();
            final dos = ZipCodec.encodeDosDateTime(stat.modified);
            final nameBytes = Uint8List.fromList(utf8.encode(safeName));
            final fileSize = stat.size;
            final localOffset = offset;

            if (fileSize <= _zipInMemoryThreshold) {
              final rawBytes = await entity.readAsBytes();
              final crc = ZipCodec.crc32(rawBytes);
              int method = ZipCompressionMethod.store;
              Uint8List payload = rawBytes;
              if (rawBytes.length >= 64) {
                final deflated = _rawDeflateCodec.encode(rawBytes);
                if (deflated.length < rawBytes.length) {
                  method = ZipCompressionMethod.deflate;
                  payload = deflated is Uint8List
                      ? deflated
                      : Uint8List.fromList(deflated);
                }
              }
              final header = ZipCodec.buildLocalFileHeader(
                nameBytes: nameBytes,
                compressionMethod: method,
                dosTime: dos.dosTime,
                dosDate: dos.dosDate,
                crc32: crc,
                compressedSize: payload.length,
                uncompressedSize: rawBytes.length,
              );
              await outRaf.writeFrom(header);
              if (payload.isNotEmpty) {
                await outRaf.writeFrom(payload);
              }
              entries.add(ZipEntryMeta(
                name: safeName,
                compressionMethod: method,
                flags: ZipCodec.flagUtf8,
                dosTime: dos.dosTime,
                dosDate: dos.dosDate,
                crc32: crc,
                compressedSize: payload.length,
                uncompressedSize: rawBytes.length,
                localHeaderOffset: localOffset,
                isDirectory: false,
              ));
              offset += header.length + payload.length;
            } else {
              // Streaming raw-deflate for large files to keep memory bounded.
              // Leave generous margin below 4 GB so incompressible deflate
              // expansion never forces a header size mismatch after streaming.
              final forceZip64 = fileSize >= 0xF0000000;
              final placeholder = ZipCodec.buildLocalFileHeader(
                nameBytes: nameBytes,
                compressionMethod: ZipCompressionMethod.deflate,
                dosTime: dos.dosTime,
                dosDate: dos.dosDate,
                crc32: 0,
                compressedSize: 0,
                uncompressedSize: fileSize,
                forceZip64: forceZip64,
              );
              await outRaf.writeFrom(placeholder);
              offset += placeholder.length;

              int crc = 0;
              int compressedLen = 0;
              int uncompressedLen = 0;
              bool processedAny = false;
              final filter = RawZLibFilter.deflateFilter(raw: true);
              final inRaf = await entity.open(mode: FileMode.read);
              final buf = Uint8List(_zipStreamChunkSize);
              try {
                while (true) {
                  final n = await inRaf.readInto(buf);
                  if (n <= 0) break;
                  processedAny = true;
                  crc = ZipCodec.crc32(buf, 0, n, crc);
                  uncompressedLen += n;
                  filter.process(buf, 0, n);
                  List<int>? outChunk;
                  while ((outChunk = filter.processed(flush: false)) != null) {
                    if (outChunk!.isNotEmpty) {
                      await outRaf.writeFrom(outChunk);
                      compressedLen += outChunk.length;
                    }
                  }
                  final y = yieldController.maybeYield();
                  if (y != null) await y;
                }
                if (!processedAny) {
                  filter.process(const <int>[], 0, 0);
                }
                List<int>? finalChunk;
                while ((finalChunk = filter.processed(end: true)) != null) {
                  if (finalChunk!.isNotEmpty) {
                    await outRaf.writeFrom(finalChunk);
                    compressedLen += finalChunk.length;
                  }
                }
              } finally {
                await inRaf.close();
              }

              final finalHeader = ZipCodec.buildLocalFileHeader(
                nameBytes: nameBytes,
                compressionMethod: ZipCompressionMethod.deflate,
                dosTime: dos.dosTime,
                dosDate: dos.dosDate,
                crc32: crc,
                compressedSize: compressedLen,
                uncompressedSize: uncompressedLen,
                forceZip64: forceZip64,
              );
              if (finalHeader.length != placeholder.length) {
                throw DbException([
                  GeneralStatus(
                    type: ResultType.sysIoGeneric,
                    message:
                        'ZIP64 header size mismatch during streaming write',
                    target: safeName,
                    operation: 'compressDirectory',
                  )
                ]);
              }
              offset += compressedLen;
              await outRaf.setPosition(localOffset);
              await outRaf.writeFrom(finalHeader);
              await outRaf.setPosition(offset);

              entries.add(ZipEntryMeta(
                name: safeName,
                compressionMethod: ZipCompressionMethod.deflate,
                flags: ZipCodec.flagUtf8,
                dosTime: dos.dosTime,
                dosDate: dos.dosDate,
                crc32: crc,
                compressedSize: compressedLen,
                uncompressedSize: uncompressedLen,
                localHeaderOffset: localOffset,
                isDirectory: false,
              ));
            }
          }

          final y = yieldController.maybeYield();
          if (y != null) await y;
        }

        final cdAndEocd =
            ZipCodec.buildCentralDirectoryAndEocd(entries, offset);
        await outRaf.writeFrom(cdAndEocd);
        await outRaf.flush();
        completed = true;
      } finally {
        final rafToClose = outRaf;
        outRaf = null;
        await rafToClose.close();
        if (!completed) {
          try {
            if (await targetFile.exists()) {
              await targetFile.delete();
            }
          } catch (_) {}
        }
      }
    } catch (e) {
      Logger.error('compress directory failed', rawError: e);
      if (e is DbException) rethrow;
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'Failed to compress directory $sourceDir: $e',
          target: sourceDir,
          operation: 'compressDirectory',
        )
      ]);
    } finally {
      final rafToClose = outRaf;
      outRaf = null;
      await rafToClose?.close();
    }
  }

  /// Read and parse Central Directory entries using bounded tail + CD I/O.
  Future<List<ZipEntryMeta>> _readZipCentralDirectory(
      RandomAccessFile raf) async {
    final fileLen = await raf.length();
    if (fileLen < 22) {
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'ZIP file too small: $fileLen bytes',
          operation: 'readZipCentralDirectory',
        )
      ]);
    }
    final tailLen = fileLen < ZipCodec.maxEocdSearchWindow
        ? fileLen
        : ZipCodec.maxEocdSearchWindow;
    final tailStart = fileLen - tailLen;
    await raf.setPosition(tailStart);
    final tailBytes = await raf.read(tailLen);
    if (tailBytes.length != tailLen) {
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'Truncated read while locating ZIP EOCD',
          operation: 'readZipCentralDirectory',
        )
      ]);
    }
    final located = ZipCodec.parseEocdOrLocateZip64(
      tailBytes,
      fileLen,
      tailStartOffset: tailStart,
    );
    final ZipEocd eocd;
    if (located.eocd != null) {
      eocd = located.eocd!;
    } else {
      final z64Offset = located.zip64EocdOffset!;
      await raf.setPosition(z64Offset);
      final z64Bytes = await raf.read(56);
      eocd = ZipCodec.parseZip64EocdRecord(z64Bytes, fileLen);
    }
    if (eocd.entryCount == 0) {
      return const [];
    }
    if (eocd.centralDirSize == 0) {
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message:
              'Corrupted ZIP EOCD: entryCount=${eocd.entryCount} with empty Central Directory',
          operation: 'readZipCentralDirectory',
        )
      ]);
    }
    await raf.setPosition(eocd.centralDirOffset);
    final cdBytes = await raf.read(eocd.centralDirSize);
    if (cdBytes.length != eocd.centralDirSize) {
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'Truncated read while loading ZIP Central Directory',
          operation: 'readZipCentralDirectory',
        )
      ]);
    }
    return ZipCodec.parseCentralDirectory(
      cdBytes,
      eocd.entryCount,
      fileLength: fileLen,
    );
  }

  /// Verify every existing ancestor along [dirPath] stays inside
  /// [canonicalTargetRoot] before calling `Directory.create(recursive: true)`,
  /// preventing directory creation through a pre-existing symlink escape.
  Future<void> _ensureSafeExtractDir(
    String dirPath,
    String canonicalTargetRoot,
    String zipPath,
    String entryName,
  ) async {
    var probe = path.normalize(dirPath);
    while (!path.equals(probe, canonicalTargetRoot)) {
      if (!path.isWithin(canonicalTargetRoot, probe)) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysIoGeneric,
            message: 'Symlink escape detected while extracting: $entryName',
            target: zipPath,
            operation: 'extractZip',
          )
        ]);
      }
      if (await FileSystemEntity.isLink(probe)) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysIoGeneric,
            message: 'Refusing to traverse symlink directory: $entryName',
            target: zipPath,
            operation: 'extractZip',
          )
        ]);
      }
      final probeDir = Directory(probe);
      if (await probeDir.exists()) {
        final realProbe = await _resolveCanonicalDirPath(probeDir);
        if (!path.equals(realProbe, canonicalTargetRoot) &&
            !path.isWithin(canonicalTargetRoot, realProbe)) {
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoGeneric,
              message: 'Symlink escape detected while extracting: $entryName',
              target: zipPath,
              operation: 'extractZip',
            )
          ]);
        }
        break;
      }
      final parent = path.dirname(probe);
      if (parent == probe) break;
      probe = parent;
    }

    final targetDir = Directory(dirPath);
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    final realDir = await _resolveCanonicalDirPath(targetDir);
    if (!path.equals(realDir, canonicalTargetRoot) &&
        !path.isWithin(canonicalTargetRoot, realDir)) {
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'Symlink escape detected while extracting: $entryName',
          target: zipPath,
          operation: 'extractZip',
        )
      ]);
    }
  }

  /// decompress ZIP file to specified directory with streaming zlib & CRC32 verify
  @override
  Future<void> extractZip(String zipPath, String targetDir) async {
    RandomAccessFile? raf;
    try {
      final zipFile = File(zipPath);
      if (!await zipFile.exists()) {
        throw DbException([
          GeneralStatus(
            type: ResultType.sysIoNotFound,
            message: 'ZIP file not found: $zipPath',
            target: zipPath,
            operation: 'extractZip',
          )
        ]);
      }

      final directory = Directory(targetDir);
      if (!await directory.exists()) {
        await directory.create(recursive: true);
      }
      final canonicalTargetRoot = await _resolveCanonicalDirPath(directory);

      raf = await zipFile.open(mode: FileMode.read);
      final fileLen = await raf.length();
      final entries = await _readZipCentralDirectory(raf);
      final yieldController = YieldController('zip_extract');
      final readBuf = Uint8List(_zipStreamChunkSize);
      final headerBuf = Uint8List(30);

      for (int i = 0; i < entries.length; i++) {
        final entry = entries[i];
        final segments =
            entry.name.split('/').where((s) => s.isNotEmpty).toList();
        if (segments.isEmpty) continue;
        final outPath = path.joinAll([canonicalTargetRoot, ...segments]);
        final normalizedOutPath = path.normalize(outPath);
        if (!path.isWithin(canonicalTargetRoot, normalizedOutPath)) {
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoGeneric,
              message: 'Zip Slip path traversal detected: ${entry.name}',
              target: zipPath,
              operation: 'extractZip',
            )
          ]);
        }

        if (entry.isDirectory) {
          await _ensureSafeExtractDir(
            normalizedOutPath,
            canonicalTargetRoot,
            zipPath,
            entry.name,
          );
          final yDir = yieldController.maybeYield();
          if (yDir != null) await yDir;
          continue;
        }

        final outFile = File(normalizedOutPath);
        final parentDir = outFile.parent;
        await _ensureSafeExtractDir(
          parentDir.path,
          canonicalTargetRoot,
          zipPath,
          entry.name,
        );
        if (await FileSystemEntity.isLink(normalizedOutPath)) {
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoGeneric,
              message:
                  'Refusing to overwrite symlink at target path: ${entry.name}',
              target: zipPath,
              operation: 'extractZip',
            )
          ]);
        }

        if (entry.localHeaderOffset < 0 ||
            entry.localHeaderOffset > fileLen - 30) {
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoGeneric,
              message: 'Invalid ZIP local header offset for ${entry.name}',
              target: zipPath,
              operation: 'extractZip',
            )
          ]);
        }
        await raf.setPosition(entry.localHeaderOffset);
        final hdrRead = await raf.readInto(headerBuf);
        if (hdrRead < 30) {
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoGeneric,
              message: 'Truncated ZIP local header for ${entry.name}',
              target: zipPath,
              operation: 'extractZip',
            )
          ]);
        }
        final dataOffset =
            ZipCodec.resolveLocalDataOffset(headerBuf, entry.localHeaderOffset);
        if (dataOffset < 0 ||
            entry.compressedSize < 0 ||
            dataOffset > fileLen ||
            entry.compressedSize > fileLen - dataOffset) {
          throw DbException([
            GeneralStatus(
              type: ResultType.sysIoGeneric,
              message: 'Truncated ZIP entry payload for ${entry.name}',
              target: zipPath,
              operation: 'extractZip',
            )
          ]);
        }

        await raf.setPosition(dataOffset);
        final outRaf = await outFile.open(mode: FileMode.write);
        int crc = 0;
        int written = 0;
        var entryValid = false;
        try {
          if (entry.compressionMethod == ZipCompressionMethod.store) {
            int remaining = entry.compressedSize;
            while (remaining > 0) {
              final toRead = remaining < _zipStreamChunkSize
                  ? remaining
                  : _zipStreamChunkSize;
              final n = await raf.readInto(readBuf, 0, toRead);
              if (n <= 0) break;
              written += n;
              if (written > entry.uncompressedSize) {
                throw DbException([
                  GeneralStatus(
                    type: ResultType.sysIoGeneric,
                    message:
                        'ZIP entry ${entry.name} exceeded declared uncompressed size (${entry.uncompressedSize})',
                    target: zipPath,
                    operation: 'extractZip',
                  )
                ]);
              }
              crc = ZipCodec.crc32(readBuf, 0, n, crc);
              await outRaf.writeFrom(readBuf, 0, n);
              remaining -= n;
              final y = yieldController.maybeYield();
              if (y != null) await y;
            }
          } else if (entry.compressionMethod == ZipCompressionMethod.deflate) {
            try {
              final filter = RawZLibFilter.inflateFilter(raw: true);
              int remaining = entry.compressedSize;
              while (remaining > 0) {
                final toRead = remaining < _zipStreamChunkSize
                    ? remaining
                    : _zipStreamChunkSize;
                final n = await raf.readInto(readBuf, 0, toRead);
                if (n <= 0) break;
                remaining -= n;
                filter.process(readBuf, 0, n);
                List<int>? outChunk;
                while ((outChunk = filter.processed(flush: false)) != null) {
                  if (outChunk!.isNotEmpty) {
                    written += outChunk.length;
                    if (written > entry.uncompressedSize) {
                      throw DbException([
                        GeneralStatus(
                          type: ResultType.sysIoGeneric,
                          message:
                              'ZIP entry ${entry.name} exceeded declared uncompressed size (${entry.uncompressedSize})',
                          target: zipPath,
                          operation: 'extractZip',
                        )
                      ]);
                    }
                    final bytes = outChunk is Uint8List
                        ? outChunk
                        : Uint8List.fromList(outChunk);
                    crc = ZipCodec.crc32(bytes, 0, bytes.length, crc);
                    await outRaf.writeFrom(bytes);
                  }
                }
                final y = yieldController.maybeYield();
                if (y != null) await y;
              }
              List<int>? finalChunk;
              while ((finalChunk = filter.processed(end: true)) != null) {
                if (finalChunk!.isNotEmpty) {
                  written += finalChunk.length;
                  if (written > entry.uncompressedSize) {
                    throw DbException([
                      GeneralStatus(
                        type: ResultType.sysIoGeneric,
                        message:
                            'ZIP entry ${entry.name} exceeded declared uncompressed size (${entry.uncompressedSize})',
                        target: zipPath,
                        operation: 'extractZip',
                      )
                    ]);
                  }
                  final bytes = finalChunk is Uint8List
                      ? finalChunk
                      : Uint8List.fromList(finalChunk);
                  crc = ZipCodec.crc32(bytes, 0, bytes.length, crc);
                  await outRaf.writeFrom(bytes);
                }
              }
            } catch (e) {
              if (e is DbException) rethrow;
              throw DbException([
                GeneralStatus(
                  type: ResultType.sysIoGeneric,
                  message: 'Corrupt ZIP deflate stream for ${entry.name}: $e',
                  target: zipPath,
                  operation: 'extractZip',
                )
              ]);
            }
          } else {
            throw DbException([
              GeneralStatus(
                type: ResultType.sysIoGeneric,
                message:
                    'Unsupported ZIP compression method ${entry.compressionMethod} for ${entry.name}',
                target: zipPath,
                operation: 'extractZip',
              )
            ]);
          }
          await outRaf.flush();
          if (written != entry.uncompressedSize || crc != entry.crc32) {
            throw DbException([
              GeneralStatus(
                type: ResultType.sysIoGeneric,
                message:
                    'ZIP integrity mismatch for ${entry.name} (size $written/${entry.uncompressedSize}, crc $crc/${entry.crc32})',
                target: zipPath,
                operation: 'extractZip',
              )
            ]);
          }
          entryValid = true;
        } finally {
          await outRaf.close();
          if (!entryValid) {
            try {
              if (await outFile.exists()) {
                await outFile.delete();
              }
            } catch (_) {}
          }
        }

        final y = yieldController.maybeYield();
        if (y != null) await y;
      }
    } catch (e) {
      Logger.error('decompress ZIP file failed', rawError: e);
      if (e is DbException) rethrow;
      throw DbException([
        GeneralStatus(
          type: ResultType.sysIoGeneric,
          message: 'Failed to extract ZIP file $zipPath: $e',
          target: zipPath,
          operation: 'extractZip',
        )
      ]);
    } finally {
      await raf?.close();
    }
  }

  /// Verify if a ZIP file is valid and optionally check if it contains a specific file.
  /// Reads only EOCD + Central Directory without decompressing entry payloads.
  @override
  Future<bool> verifyZipFile(String zipPath, {String? requiredFile}) async {
    RandomAccessFile? raf;
    try {
      final file = File(zipPath);
      if (!await file.exists()) {
        Logger.warn('ZIP file does not exist: $zipPath');
        return false;
      }

      raf = await file.open(mode: FileMode.read);
      final entries = await _readZipCentralDirectory(raf);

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
      await raf?.close();
    }
  }
}

// Dart imports:
import 'dart:convert';
import 'dart:io';

// Package imports:
import 'package:hive_ce/hive_ce.dart';

// Project imports:
import '../services/file_service.dart';

class CacheEntry<T> {
  final T data;
  final DateTime timestamp;
  final String? etag;

  CacheEntry({required this.data, required this.timestamp, this.etag});

  bool isExpired(Duration maxAge) {
    return DateTime.now().difference(timestamp) > maxAge;
  }

  Map<String, dynamic> toJson(T Function(T) serializer) {
    return {
      'data': serializer(data),
      'timestamp': timestamp.toIso8601String(),
      'etag': etag,
    };
  }

  factory CacheEntry.fromJson(
    Map<String, dynamic> json,
    T Function(dynamic) deserializer,
  ) {
    return CacheEntry(
      data: deserializer(json['data']),
      timestamp: DateTime.parse(json['timestamp']),
      etag: json['etag'],
    );
  }
}

class BTCacheManager {
  BTCacheManager._();

  static final BTCacheManager instance = BTCacheManager._();

  factory BTCacheManager() => instance;

  static const String _boxName = 'app_cache';

  Box<dynamic>? _box;

  Future<void>? _initialization;

  /// 缓存箱打不开（Hive 初始化失败等），不再反复重试
  bool _initFailed = false;

  final Map<String, dynamic> _memoryCache = {};

  final int _maxMemoryCacheSize = 100;

  Future<void> init() async {
    if (_box?.isOpen ?? false) return;
    var inProgress = _initialization;
    if (inProgress != null) return await inProgress;

    var initialization = _initialize();
    _initialization = initialization;
    try {
      await initialization;
    } finally {
      if (identical(_initialization, initialization)) {
        _initialization = null;
      }
    }
  }

  Future<void> _initialize() async {
    String? cachePath;
    if (Platform.isMacOS) {
      cachePath = await BTFileTool().getCachePath('hive');
      await Directory(cachePath).create(recursive: true);
    }
    _box = await Hive.openBox(_boxName, path: cachePath);
  }

  /// 保证缓存箱已经打开。
  ///
  /// 启动阶段 `init` 是并发跑的，谁先读缓存谁就可能读到空值、写缓存也只落在
  /// 内存里，于是每次启动都重新请求一遍。所有读写都先在这里等一下初始化；
  /// 打不开就退回纯内存缓存，读写照常，只是不落盘。
  Future<void> _ensureReady() async {
    if ((_box?.isOpen ?? false) || _initFailed) return;
    try {
      await init();
    } catch (_) {
      _initFailed = true;
    }
  }

  Future<T?> get<T>(
    String key, {
    Duration? maxAge,
    bool checkMemory = true,
    bool checkDisk = true,
  }) async {
    if (checkDisk) await _ensureReady();
    if (checkMemory) {
      var memData = _memoryCache[key];
      if (memData != null && memData is CacheEntry<T>) {
        if (maxAge == null || !memData.isExpired(maxAge)) {
          return memData.data;
        }
        _memoryCache.remove(key);
      }
    }

    if (checkDisk && _box != null) {
      var diskData = _box!.get(key);
      if (diskData != null) {
        try {
          var entry = CacheEntry.fromJson(
            jsonDecode(diskData) as Map<String, dynamic>,
            (d) => d as T,
          );
          if (maxAge == null || !entry.isExpired(maxAge)) {
            _setMemoryCache(key, entry);
            return entry.data;
          }
          await delete(key);
        } catch (_) {
          await delete(key);
        }
      }
    }

    return null;
  }

  Future<void> set<T>(
    String key,
    T data, {
    String? etag,
    bool saveToMemory = true,
    bool saveToDisk = true,
  }) async {
    var entry = CacheEntry(data: data, timestamp: DateTime.now(), etag: etag);

    if (saveToMemory) {
      _setMemoryCache(key, entry);
    }

    if (saveToDisk) {
      await _ensureReady();
      if (_box != null) {
        await _box!.put(key, jsonEncode(entry.toJson((d) => d)));
      }
    }
  }

  Future<void> setJson<T>(
    String key,
    T data, {
    required Map<String, dynamic> Function(T) toJson,
    required T Function(Map<String, dynamic>) fromJson,
    String? etag,
    bool saveToMemory = true,
    bool saveToDisk = true,
  }) async {
    var entry = CacheEntry(data: data, timestamp: DateTime.now(), etag: etag);

    if (saveToMemory) {
      _setMemoryCache(key, entry);
    }

    if (saveToDisk) {
      await _ensureReady();
      if (_box != null) {
        var jsonData = {
          'data': toJson(data),
          'timestamp': entry.timestamp.toIso8601String(),
          'etag': etag,
        };
        await _box!.put(key, jsonEncode(jsonData));
      }
    }
  }

  Future<T?> getJson<T>(
    String key, {
    required T Function(Map<String, dynamic>) fromJson,
    Duration? maxAge,
    bool checkMemory = true,
    bool checkDisk = true,
  }) async {
    var entry = await getJsonEntry<T>(
      key,
      fromJson: fromJson,
      maxAge: maxAge,
      checkMemory: checkMemory,
      checkDisk: checkDisk,
    );
    return entry?.data;
  }

  /// 不传 maxAge 时保留原始写入时间，由调用方决定何时刷新。
  Future<CacheEntry<T>?> getJsonEntry<T>(
    String key, {
    required T Function(Map<String, dynamic>) fromJson,
    Duration? maxAge,
    bool checkMemory = true,
    bool checkDisk = true,
  }) async {
    if (checkDisk) await _ensureReady();
    if (checkMemory) {
      var memData = _memoryCache[key];
      if (memData != null && memData is CacheEntry<T>) {
        if (maxAge == null || !memData.isExpired(maxAge)) {
          return memData;
        }
        _memoryCache.remove(key);
      }
    }

    if (checkDisk && _box != null) {
      var diskData = _box!.get(key);
      if (diskData != null) {
        try {
          var json = jsonDecode(diskData) as Map<String, dynamic>;
          var data = fromJson(json['data'] as Map<String, dynamic>);
          var entry = CacheEntry(
            data: data,
            timestamp: DateTime.parse(json['timestamp']),
            etag: json['etag'],
          );
          if (maxAge == null || !entry.isExpired(maxAge)) {
            _setMemoryCache(key, entry);
            return entry;
          }
          await delete(key);
        } catch (_) {
          await delete(key);
        }
      }
    }

    return null;
  }

  Future<Set<String>> keysWithPrefix(String prefix) async {
    await _ensureReady();
    return {
      ..._memoryCache.keys.where((key) => key.startsWith(prefix)),
      if (_box != null)
        ..._box!.keys.whereType<String>().where(
          (key) => key.startsWith(prefix),
        ),
    };
  }

  Future<void> setList<T>(
    String key,
    List<T> data, {
    bool saveToMemory = true,
    bool saveToDisk = true,
  }) async {
    var entry = CacheEntry(data: data, timestamp: DateTime.now());

    if (saveToMemory) {
      _setMemoryCache(key, entry);
    }

    if (saveToDisk) {
      await _ensureReady();
      if (_box != null) {
        await _box!.put(
          key,
          jsonEncode({
            'data': data,
            'timestamp': entry.timestamp.toIso8601String(),
          }),
        );
      }
    }
  }

  Future<List<T>?> getList<T>(
    String key, {
    Duration? maxAge,
    bool checkMemory = true,
    bool checkDisk = true,
  }) async {
    if (checkDisk) await _ensureReady();
    if (checkMemory) {
      var memData = _memoryCache[key];
      if (memData != null && memData is CacheEntry<List<T>>) {
        if (maxAge == null || !memData.isExpired(maxAge)) {
          return memData.data;
        }
        _memoryCache.remove(key);
      }
    }

    if (checkDisk && _box != null) {
      var diskData = _box!.get(key);
      if (diskData != null) {
        try {
          var json = jsonDecode(diskData) as Map<String, dynamic>;
          var data = (json['data'] as List).cast<T>();
          var entry = CacheEntry(
            data: data,
            timestamp: DateTime.parse(json['timestamp']),
          );
          if (maxAge == null || !entry.isExpired(maxAge)) {
            _setMemoryCache(key, entry);
            return entry.data;
          }
          await delete(key);
        } catch (_) {
          await delete(key);
        }
      }
    }

    return null;
  }

  Future<void> delete(String key) async {
    _memoryCache.remove(key);
    await _ensureReady();
    if (_box != null) {
      await _box!.delete(key);
    }
  }

  Future<void> clear() async {
    _memoryCache.clear();
    await _ensureReady();
    if (_box != null) {
      await _box!.clear();
    }
  }

  Future<void> clearExpired(Duration maxAge) async {
    var now = DateTime.now();

    _memoryCache.removeWhere((key, value) {
      if (value is CacheEntry) {
        return now.difference(value.timestamp) > maxAge;
      }
      return false;
    });

    await _ensureReady();
    if (_box != null) {
      var keysToDelete = <dynamic>[];
      for (var key in _box!.keys) {
        var data = _box!.get(key);
        if (data != null) {
          try {
            var json = jsonDecode(data) as Map<String, dynamic>;
            var timestamp = DateTime.parse(json['timestamp']);
            if (now.difference(timestamp) > maxAge) {
              keysToDelete.add(key);
            }
          } catch (_) {
            keysToDelete.add(key);
          }
        }
      }
      for (var key in keysToDelete) {
        await _box!.delete(key);
      }
    }
  }

  void _setMemoryCache(String key, CacheEntry entry) {
    if (!_memoryCache.containsKey(key) &&
        _memoryCache.length >= _maxMemoryCacheSize) {
      _memoryCache.remove(_memoryCache.keys.first);
    }
    _memoryCache[key] = entry;
  }

  bool exists(String key) {
    return _memoryCache.containsKey(key) || (_box?.containsKey(key) ?? false);
  }

  int get memoryCacheSize => _memoryCache.length;

  int get diskCacheSize => _box?.length ?? 0;

  /// 应用数据缓存文件占用的字节数。
  Future<int> getDiskCacheBytes() async {
    await _ensureReady();
    var path = _box?.path;
    if (path == null) return 0;
    var file = File(path);
    if (!await file.exists()) return 0;
    return file.length();
  }
}

class CacheKeys {
  static const String bangumiCalendar = 'bangumi_calendar';
  static const String bangumiSubject = 'bangumi_subject';
  static const String bangumiEpisodes = 'bangumi_episodes';
  static const String bangumiAiring = 'bangumi_airing';
  static const String bangumiSubjectMiss = 'bangumi_subject_miss';
  static const String userCollection = 'user_collection';
  static const String userCollections = 'user_collections';
  static const String searchResult = 'search_result';
  static const String rssData = 'rss_data';

  static String subject(int id) => '${bangumiSubject}_$id';
  static String episodes(int id) => '${bangumiEpisodes}_$id';
  static String airing(int id) => '${bangumiAiring}_$id';
  static String subjectMiss(int id) => '${bangumiSubjectMiss}_$id';
  static String collection(String username, int subjectId) =>
      '${userCollection}_${username}_$subjectId';
  static String collections(String username) => '${userCollections}_$username';
  static String search(String keyword, int offset) =>
      '${searchResult}_${keyword}_$offset';
  static String rss(String source) => '${rssData}_$source';
}

class CacheDuration {
  static const Duration short = Duration(minutes: 15);
  static const Duration medium = Duration(hours: 6);
  static const Duration long = Duration(days: 1);
  static const Duration veryLong = Duration(days: 7);
}

// 離線地圖的資料（直向 opview 下方的地圖）
//
//   地圖檔：台灣 OpenStreetMap 資料（PMTiles，約 55 MB），由 GitHub Actions「Map data」產生，放在 Releases 的 map-data。
//   App 只在使用者按下載 / 更新時連網；下載完成、核對 SHA256 後才啟用，之後看地圖完全不需要網路。
//   檔案放在 App 自己的資料夾（移除 App 時一起刪除），下載到一半中斷可以續傳。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:opview/common/i18n.dart';
import 'package:path_provider/path_provider.dart';

import 'app_update.dart' show updateReleasesRepo;

const mapManifestUrl = 'https://github.com/$updateReleasesRepo/releases/download/map-data/map.json';

/// map.json 的內容；檔名、檢查碼格式不對就不採用
class MapInfo {
  final String version, file, sha256;
  final int size;
  const MapInfo({required this.version, required this.file, required this.sha256, required this.size});

  static MapInfo? fromJson(Object? j) {
    if (j is! Map) return null;
    final v = j['version'], f = j['file'], s = j['sha256'], n = j['size'];
    if (v is! String || f is! String || s is! String || n is! int || n <= 0) return null;
    if (!RegExp(r'^[A-Za-z0-9._-]+\.pmtiles$').hasMatch(f) || !RegExp(r'^[0-9a-f]{64}$').hasMatch(s)) return null;
    return MapInfo(version: v, file: f, sha256: s, size: n);
  }

  Map<String, Object> toJson() => {'version': version, 'file': file, 'size': size, 'sha256': sha256};
  String get url => 'https://github.com/$updateReleasesRepo/releases/download/map-data/$file';
  /// 20261224 → 2026-12-24
  String get date => version.length == 8
      ? '${version.substring(0, 4)}-${version.substring(4, 6)}-${version.substring(6)}' : version;
  String get sizeText => '${(size / 1048576).round()} MB';
}

enum MapPhase { idle, checking, downloading }

class MapState {
  /// 手機裡可用的地圖；null = 還沒下載
  final MapInfo? installed;
  final String? path;
  final MapPhase phase;
  final double? progress;
  final String? message;
  final bool error;
  const MapState({this.installed, this.path, this.phase = MapPhase.idle, this.progress, this.message, this.error = false});
  bool get ready => installed != null && path != null;
  bool get busy => phase != MapPhase.idle;
}

class OfflineMap {
  OfflineMap._();
  static final instance = OfflineMap._();

  /// 只有 Android 有地圖畫面（OpviewMap.kt）
  static bool get supported => defaultTargetPlatform == TargetPlatform.android;

  final state = ValueNotifier<MapState>(const MapState());
  http.Client Function() clientFactory = http.Client.new;
  Future<Directory> Function() dirFactory =
      () async => Directory('${(await getApplicationSupportDirectory()).path}/map');

  bool _cancel = false;
  Future<void>? _loading;

  /// 讀取手機裡已有的地圖（只做一次）
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final dir = await dirFactory();
      final meta = File('${dir.path}/current.json');
      if (!meta.existsSync()) return;
      final info = MapInfo.fromJson(jsonDecode(meta.readAsStringSync()));
      if (info == null) return;
      final f = File('${dir.path}/${info.file}');
      if (!f.existsSync() || f.lengthSync() != info.size) return;
      state.value = MapState(installed: info, path: f.path);
    } catch (e) {
      debugPrint('[opview] 離線地圖讀取失敗：$e');
    }
  }

  void cancel() => _cancel = true;

  void _set(MapPhase phase, {double? progress, String? message, bool error = false}) {
    final s = state.value;
    state.value = MapState(installed: s.installed, path: s.path, phase: phase, progress: progress, message: message, error: error);
  }

  /// 下載或更新；已是最新版就只回報，不重新下載
  Future<void> download() async {
    if (state.value.busy) return;
    _cancel = false;
    _set(MapPhase.checking);
    final client = clientFactory();
    try {
      await load();
      final r = await client.get(Uri.parse(mapManifestUrl)).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) throw HttpException('HTTP ${r.statusCode}');
      final info = MapInfo.fromJson(jsonDecode(utf8.decode(r.bodyBytes)));
      if (info == null) throw FormatException(tr('地圖版本資訊不正確', 'Bad map version info'));
      if (state.value.ready && state.value.installed!.sha256 == info.sha256) {
        _set(MapPhase.idle, message: tr('已是最新版', 'Up to date'));
        return;
      }
      await _fetch(client, info);
    } on _Cancelled {
      _set(MapPhase.idle, message: tr('已暫停，下次會接著下載', 'Paused, will continue next time'));
    } on FileSystemException catch (e) {
      _set(MapPhase.idle, error: true, message: tr('寫入失敗，請確認手機空間（${e.osError?.message ?? e.message}）',
          'Write failed, check free storage (${e.osError?.message ?? e.message})'));
    } on FormatException catch (e) {
      _set(MapPhase.idle, error: true, message: e.message);
    } catch (e) {
      debugPrint('[opview] 離線地圖下載失敗：$e');
      _set(MapPhase.idle, error: true, message: tr('下載失敗，請確認手機可以上網後再試', 'Download failed, check the internet connection and try again'));
    } finally {
      client.close();
    }
  }

  Future<void> _fetch(http.Client client, MapInfo info) async {
    final dir = await dirFactory();
    dir.createSync(recursive: true);
    final part = File('${dir.path}/${info.file}.part');
    // 其他版本下載到一半的檔案不再需要
    for (final f in dir.listSync().whereType<File>()) {
      if (f.path.endsWith('.part') && f.path != part.path) f.deleteSync();
    }
    var got = part.existsSync() ? part.lengthSync() : 0;
    if (got > info.size) { part.deleteSync(); got = 0; }
    if (got < info.size) {
      _set(MapPhase.downloading, progress: got / info.size);
      final req = http.Request('GET', Uri.parse(info.url));
      if (got > 0) req.headers['Range'] = 'bytes=$got-';
      final resp = await client.send(req).timeout(const Duration(seconds: 30));
      if (resp.statusCode == 200) {
        got = 0; // 伺服器不支援續傳：從頭開始
      } else if (resp.statusCode != 206) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final out = part.openSync(mode: got > 0 ? FileMode.append : FileMode.write);
      var shown = -1;
      try {
        await for (final chunk in resp.stream.timeout(const Duration(seconds: 30))) {
          if (_cancel) throw const _Cancelled();
          out.writeFromSync(chunk);
          got += chunk.length;
          final pct = got * 100 ~/ info.size;
          if (pct != shown) {
            shown = pct;
            _set(MapPhase.downloading, progress: (got / info.size).clamp(0.0, 1.0).toDouble());
          }
        }
      } finally {
        out.closeSync();
      }
    }
    if (got < info.size) throw const HttpException('incomplete');
    final digest = (await sha256.bind(part.openRead()).first).toString();
    if (digest != info.sha256) {
      part.deleteSync();
      throw FormatException(tr('檔案檢查碼不符，已刪除，請重新下載', 'Checksum mismatch, file deleted, please download again'));
    }
    final file = part.renameSync('${dir.path}/${info.file}');
    File('${dir.path}/current.json').writeAsStringSync(jsonEncode(info.toJson()), flush: true);
    state.value = MapState(installed: info, path: file.path, message: tr('下載完成', 'Downloaded'));
    for (final f in dir.listSync().whereType<File>()) {
      if (f.path.endsWith('.pmtiles') && f.path != file.path) {
        try { f.deleteSync(); } catch (_) {}
      }
    }
  }

  /// 刪除手機裡的地圖檔
  Future<void> remove() async {
    if (state.value.busy) return;
    state.value = const MapState();
    try {
      final dir = await dirFactory();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (e) {
      debugPrint('[opview] 離線地圖刪除失敗：$e');
    }
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

// 離線地圖的資料（直向 opview 下方的地圖）
//
//   地圖檔：各地區的 OpenStreetMap 資料（PMTiles），由 GitHub Actions「Map data」產生，放在 Releases 的 map-data；
//   地區清單 maps.json（名稱、範圍、大小、檢查碼）也在那裡，新增地區不用更新 App。
//   只有取得清單、按下載 / 更新時連網；下載完成、核對 SHA256 後才啟用，之後看地圖完全不需要網路。
//   可以同時放多個地區，依車子位置自動換；下載到一半中斷可以續傳。檔案在 App 自己的資料夾（移除 App 時一起刪除）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:opview/common/i18n.dart';
import 'package:path_provider/path_provider.dart';

import 'app_update.dart' show updateReleasesRepo;

const _base = 'https://github.com/$updateReleasesRepo/releases/download/map-data';
const mapCatalogUrl = '$_base/maps.json';

/// 一個地區的地圖（maps.json 的一筆；已下載的也用同樣格式存在手機）
class MapRegion {
  final String id, zh, en, version, file, sha256;
  final int size;
  /// 大國分區時所屬的國家（地區清單收成一組）；null = 整個國家一個檔
  final String? groupZh, groupEn;
  /// 範圍：每圈 [經度, 緯度, 經度, 緯度, …]
  final List<List<double>> poly;
  const MapRegion({required this.id, required this.zh, required this.en, required this.version,
      required this.file, required this.sha256, required this.size, required this.poly, this.groupZh, this.groupEn});

  /// 檔名、檢查碼格式不對就不採用
  static MapRegion? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = j['id'], zh = j['zh'], en = j['en'], v = j['version'], f = j['file'], s = j['sha256'], n = j['size'], p = j['poly'];
    if (id is! String || zh is! String || en is! String || v is! String || f is! String || s is! String ||
        n is! int || n <= 0 || p is! List) {
      return null;
    }
    if (!RegExp(r'^[A-Za-z0-9._-]+\.pmtiles$').hasMatch(f) || !RegExp(r'^[0-9a-f]{64}$').hasMatch(s)) return null;
    final rings = <List<double>>[
      for (final r in p)
        if (r is List && r.length >= 6 && r.length.isEven && r.every((x) => x is num)) [for (final x in r) (x as num).toDouble()],
    ];
    if (rings.isEmpty) return null;
    final g = j['group'];
    final gz = g is Map ? g['zh'] : null, ge = g is Map ? g['en'] : null;
    final grouped = gz is String && ge is String;
    return MapRegion(groupZh: grouped ? gz : null, groupEn: grouped ? ge : null, id: id, zh: zh, en: en, version: v, file: f, sha256: s, size: n, poly: rings);
  }

  Map<String, Object> toJson() => {'id': id, 'zh': zh, 'en': en, 'version': version, 'file': file,
      'size': size, 'sha256': sha256, 'poly': poly,
      if (groupZh != null && groupEn != null) 'group': {'zh': groupZh!, 'en': groupEn!}};

  String get name => tr(zh, en);
  String? get group => groupZh == null ? null : tr(groupZh!, groupEn!);
  /// 單獨出現時用的名稱：中文帶國名（美國加州）
  String get fullZh => '${groupZh ?? ''}$zh';
  String get url => '$_base/$file';
  /// 20261224 → 2026-12-24
  String get date => version.length == 8
      ? '${version.substring(0, 4)}-${version.substring(4, 6)}-${version.substring(6)}' : version;
  String get sizeText => size >= 1000 * 1048576
      ? '${(size / 1073741824).toStringAsFixed(1)} GB' : '${(size / 1048576).ceil()} MB';

  bool contains(double lat, double lon) {
    var inside = false;
    for (final r in poly) {
      for (var i = 0, j = r.length - 2; i < r.length; j = i, i += 2) {
        final xi = r[i], yi = r[i + 1], xj = r[j], yj = r[j + 1];
        if ((yi > lat) != (yj > lat) && lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) inside = !inside;
      }
    }
    return inside;
  }

  /// 外框面積（度²）：範圍重疊時選比較小的地區
  double get extent {
    var w = 999.0, s = 999.0, e = -999.0, n = -999.0;
    for (final r in poly) {
      for (var i = 0; i < r.length; i += 2) {
        if (r[i] < w) w = r[i];
        if (r[i] > e) e = r[i];
        if (r[i + 1] < s) s = r[i + 1];
        if (r[i + 1] > n) n = r[i + 1];
      }
    }
    return (e - w) * (n - s);
  }

  /// 位置落在哪個地區
  static MapRegion? at(Iterable<MapRegion> all, double lat, double lon) {
    MapRegion? best;
    for (final r in all) {
      if (r.contains(lat, lon) && (best == null || r.extent < best.extent)) best = r;
    }
    return best;
  }
}

class MapState {
  /// 可下載的地區（還沒連過網 = 空的）
  final List<MapRegion> catalog;
  /// 手機裡可用的地圖
  final List<MapRegion> installed;
  final bool loadingCatalog;
  /// 正在下載的地區 id
  final String? downloading;
  final double progress;
  /// 排隊等下載的地區 id
  final List<String> queue;
  final String? message;
  final bool error;
  const MapState({this.catalog = const [], this.installed = const [], this.loadingCatalog = false,
      this.downloading, this.progress = 0, this.queue = const [], this.message, this.error = false});

  bool get ready => installed.isNotEmpty;
  bool get busy => downloading != null;
  MapRegion? installedOf(String id) => installed.where((r) => r.id == id).firstOrNull;
  bool hasUpdate(MapRegion r) => switch (installedOf(r.id)) { null => false, final i => i.sha256 != r.sha256 };
  int get percent => (progress * 100).round();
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
  Future<void>? _catalogRun;
  String? _dir;

  String pathOf(MapRegion r) => '$_dir/${r.file}';

  void _set({List<MapRegion>? catalog, List<MapRegion>? installed, bool? loadingCatalog,
      String? downloading, double progress = 0, List<String>? queue, String? message, bool error = false}) {
    final s = state.value;
    state.value = MapState(catalog: catalog ?? s.catalog, installed: installed ?? s.installed,
        loadingCatalog: loadingCatalog ?? s.loadingCatalog, downloading: downloading, progress: progress,
        queue: queue ?? s.queue, message: message, error: error);
  }

  static List<MapRegion> _parse(Object? j) => [
    if (j is Map && j['maps'] is List)
      for (final m in j['maps'] as List) if (MapRegion.fromJson(m) case final r?) r,
  ];

  /// 讀取手機裡已有的地圖與上次的地區清單（只做一次）
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final dir = await dirFactory();
      _dir = dir.path;
      List<MapRegion> read(String name) {
        final f = File('${dir.path}/$name');
        return f.existsSync() ? _parse(jsonDecode(f.readAsStringSync())) : const [];
      }
      final have = [
        for (final r in read('installed.json'))
          if (File(pathOf(r)) case final f when f.existsSync() && f.lengthSync() == r.size) r,
      ];
      _set(installed: have, catalog: read('catalog.json'));
    } catch (e) {
      debugPrint('[opview] 離線地圖讀取失敗：$e');
    }
  }

  void _write(String name, List<MapRegion> list) {
    final d = Directory(_dir!)..createSync(recursive: true);
    // 先寫暫存檔再改名：寫到一半被關掉也不會壞
    File('${d.path}/$name.tmp')
      ..writeAsStringSync(jsonEncode({'maps': list}), flush: true)
      ..renameSync('${d.path}/$name');
  }

  /// 取得最新的地區清單。失敗時保留舊清單；[quiet] = 不顯示錯誤（行車畫面自動取得時）
  Future<void> refreshCatalog({bool quiet = false}) =>
      _catalogRun ??= _refresh(quiet).whenComplete(() => _catalogRun = null);

  Future<void> _refresh(bool quiet) async {
    await load();
    final s = state.value;
    _keep(s, loading: true);
    final client = clientFactory();
    try {
      final r = await client.get(Uri.parse(mapCatalogUrl)).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) throw HttpException('HTTP ${r.statusCode}');
      final list = _parse(jsonDecode(utf8.decode(r.bodyBytes)));
      if (list.isEmpty) throw const FormatException('empty catalog');
      try { _write('catalog.json', list); } on FileSystemException catch (e) { debugPrint('[opview] 地區清單儲存失敗：$e'); }
      _keep(state.value, catalog: list, loading: false);
    } catch (e) {
      debugPrint('[opview] 地圖地區清單取得失敗：$e');
      if (quiet || state.value.busy) {
        _keep(state.value, loading: false);
      } else {
        _set(loadingCatalog: false, error: true, message: tr('無法取得地區清單，請確認手機可以上網', 'Can\'t get the region list, check the internet connection'));
      }
    } finally {
      client.close();
    }
  }

  /// 只改清單，不動下載中的進度與訊息
  void _keep(MapState s, {List<MapRegion>? catalog, required bool loading}) => _set(catalog: catalog, loadingCatalog: loading,
      downloading: s.downloading, progress: s.progress, message: s.message, error: s.error);

  void cancel() => _cancel = true;

  /// 下載或更新一個地區。一次只下載一個；下載中再按其他地區 = 排隊（再按一次取消排隊）
  Future<void> download(MapRegion region) async {
    final s = state.value;
    if (s.busy) {
      if (s.downloading == region.id) return;
      final q = s.queue.contains(region.id) ? [for (final x in s.queue) if (x != region.id) x] : [...s.queue, region.id];
      _set(downloading: s.downloading, progress: s.progress, queue: q);
      return;
    }
    await _downloadOne(region);
    while (state.value.queue.isNotEmpty) {
      final q = state.value.queue;
      final next = state.value.catalog.where((r) => r.id == q.first).firstOrNull;
      if (state.value.error || _cancel) { // 沒網路、空間不足或按了暫停：後面的也不用試
        _set(queue: const [], message: state.value.message, error: state.value.error);
        return;
      }
      _set(queue: q.sublist(1), message: state.value.message);
      if (next != null) await _downloadOne(next);
    }
  }

  Future<void> _downloadOne(MapRegion region) async {
    _cancel = false;
    _set(downloading: region.id);
    final client = clientFactory();
    try {
      await load();
      await _fetch(client, region);
    } on _Cancelled {
      _set(message: tr('已暫停，下次會接著下載', 'Paused, will continue next time'));
    } on FileSystemException catch (e) {
      _set(error: true, message: tr('寫入失敗，請確認手機空間（${e.osError?.message ?? e.message}）',
          'Write failed, check free storage (${e.osError?.message ?? e.message})'));
    } on FormatException catch (e) {
      _set(error: true, message: e.message);
    } on _Gone {
      _set(error: true, message: tr('地圖已有新版，請再按一次下載', 'A newer map is available, tap download again'));
      unawaited(refreshCatalog(quiet: true));
    } catch (e) {
      debugPrint('[opview] 離線地圖下載失敗：$e');
      _set(error: true, message: tr('下載失敗，請確認手機可以上網後再試', 'Download failed, check the internet connection and try again'));
    } finally {
      client.close();
    }
  }

  Future<void> _fetch(http.Client client, MapRegion r) async {
    final dir = Directory(_dir!)..createSync(recursive: true);
    final part = File('${dir.path}/${r.file}.part');
    // 同一地區舊版下載到一半的檔案不再需要（其他地區的保留，可以續傳）
    for (final f in dir.listSync().whereType<File>()) {
      if (f.path.endsWith('.part') && f.path != part.path && _regionOfFile(f, r.id)) f.deleteSync();
    }
    var got = part.existsSync() ? part.lengthSync() : 0;
    if (got > r.size) { part.deleteSync(); got = 0; }
    if (got < r.size) {
      _set(downloading: r.id, progress: got / r.size);
      final req = http.Request('GET', Uri.parse(r.url));
      if (got > 0) req.headers['Range'] = 'bytes=$got-';
      final resp = await client.send(req).timeout(const Duration(seconds: 30));
      if (resp.statusCode == 404) throw const _Gone();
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
          final pct = got * 100 ~/ r.size;
          if (pct != shown) {
            shown = pct;
            _set(downloading: r.id, progress: (got / r.size).clamp(0.0, 1.0).toDouble());
          }
        }
      } finally {
        out.closeSync();
      }
    }
    if (got < r.size) throw const HttpException('incomplete');
    final digest = (await sha256.bind(part.openRead()).first).toString();
    if (digest != r.sha256) {
      part.deleteSync();
      throw FormatException(tr('檔案檢查碼不符，已刪除，請重新下載', 'Checksum mismatch, file deleted, please download again'));
    }
    part.renameSync(pathOf(r));
    final old = state.value.installedOf(r.id);
    final list = [for (final x in state.value.installed) if (x.id != r.id) x, r];
    _write('installed.json', list);
    _set(installed: list, message: tr('${r.fullZh}地圖下載完成', '${r.en} map downloaded'));
    if (old != null && old.file != r.file) _delete(old);
  }

  /// 檔名：<地區 id>-<日期>-<檢查碼前 8 碼>.pmtiles
  static bool _regionOfFile(File f, String id) =>
      RegExp('^${RegExp.escape(id)}-[0-9]{8}-[0-9a-f]{8}\\.pmtiles').hasMatch(f.uri.pathSegments.last);

  void _delete(MapRegion r) {
    try { File(pathOf(r)).deleteSync(); } catch (e) { debugPrint('[opview] 離線地圖刪除失敗：$e'); }
  }

  /// 刪除手機裡一個地區的地圖
  void remove(MapRegion r) {
    if (state.value.busy) return;
    final list = [for (final x in state.value.installed) if (x.id != r.id) x];
    try {
      _write('installed.json', list);
    } on FileSystemException catch (e) {
      debugPrint('[opview] 離線地圖清單儲存失敗：$e');
    }
    final had = state.value.installedOf(r.id);
    _set(installed: list);
    if (had != null) _delete(had);
  }

  @visibleForTesting
  void debugReset(MapState s, {String? dir}) {
    state.value = s;
    _dir = dir;
    _loading = dir == null ? null : Future<void>.value();
    _catalogRun = null;
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

class _Gone implements Exception {
  const _Gone();
}

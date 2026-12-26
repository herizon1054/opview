// 直向 opview 下方的離線地圖：跟著車子移動，車頭朝上（或北方朝上），日夜自動換色
//
//   畫圖：Android MapLibre（OpviewMap.kt），地圖檔、樣式、字型都在手機裡（services/offline_map.dart）
//   定位：手機 GPS，每秒一次；鏡頭用 1 秒等速滑到預估位置
//   地區：依位置選手機裡的地圖；沒有的話，用地區清單建議要下載哪一個
//   車子箭頭疊在固定位置，移動的是地圖。不能用手拖曳（避免行車中操作），只有 ＋、－、方向三個按鈕
//   地圖只供參考：不會傳給 comma，也不影響車輛控制
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/services/map_follow.dart';
import 'package:opview/services/map_roads.dart';
import 'package:opview/services/offline_map.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:opview/selfdrive/ui/ui_palette.dart';
import 'package:opview/selfdrive/ui/settings/map_regions.dart' show showMapRegions;

/// 車子在地圖上的高度比例（和 OpviewMap.kt 的 CAR_Y 相同）
const mapCarY = .68;

class OfflineMapView extends StatefulWidget {
  final ViewerSettings settings;
  /// 地圖最小高度：不到就不顯示
  static const double minHeight = 130;
  /// 原版版面（沒有儀表卡片）：外框用中性灰，不跟介面配色
  final bool classic;
  /// 橫向混合樣式：左右交換按鈕；null = 不顯示
  final VoidCallback? onSwap;
  /// 地圖畫到螢幕邊緣時，按鈕和文字要避開的範圍（瀏海、系統列）
  final EdgeInsets safe;
  /// 貼齊螢幕邊緣（全螢幕）：不用圓角
  final bool square;
  const OfflineMapView({super.key, required this.settings, this.classic = false, this.onSwap,
      this.safe = EdgeInsets.zero, this.square = false});

  static const double frameWidth = 2, radius = 14; // 圓角同儀表卡片、語音按鈕

  /// 外框顏色：跟介面配色；白天地圖底色淺 → 加深，夜間 → 降亮度避免刺眼。
  /// 不用啟用狀態的綠 / 藍 / 灰，避免和道路畫面的啟用外框混淆。
  static Color frameColor({required bool night, required bool classic}) {
    if (classic) return night ? const Color(0xFF66707A) : const Color(0xFF7D858C);
    return Color.lerp(UiPalette.current.accent, Colors.black, night ? .4 : .35)!;
  }

  /// 測試用：取代原生地圖與定位
  @visibleForTesting
  static Widget Function(String style, MapCamera camera)? debugMapBuilder;
  @visibleForTesting
  static Stream<Position>? debugPositions;
  @visibleForTesting
  static bool? debugNight;

  // 直向 / 橫向切換時畫面會重建：位置、縮放、走過的路線留在這裡（App 重開才清空）
  static MapFollow _follow = MapFollow();
  static double _zoomOffset = 0;
  static MapTrail trail = MapTrail();
  static RoadSnap _snap = RoadSnap();
  static final _roads = RoadTiles();
  /// 測試用：取代地圖檔裡的道路
  @visibleForTesting
  static List<RoadLine>? debugRoads;
  @visibleForTesting
  static void debugReset() { _follow = MapFollow(); _zoomOffset = 0; trail = MapTrail(); _snap = RoadSnap(); debugRoads = null; }

  @override
  State<OfflineMapView> createState() => _OfflineMapViewState();
}

enum _Gps { waiting, ok, weak, denied, deniedForever, off }

class _OfflineMapViewState extends State<OfflineMapView> with WidgetsBindingObserver {
  static const _viewType = 'org.dragonpilot.opview/map';

  MapFollow get _follow => OfflineMapView._follow;
  int _sentTrail = -1;
  final _data = OfflineMap.instance;
  MethodChannel? _channel;
  StreamSubscription<Position>? _sub;
  Timer? _tick;
  _Gps _gps = _Gps.waiting;
  DateTime? _lastFix;
  bool _night = false;
  double get _zoomOffset => OfflineMapView._zoomOffset;
  bool _starting = false;
  String? _styleDay, _styleNight;
  String? _mapError;
  bool? _sentNight, _sentEn;
  String? _madeFor;
  /// 目前顯示的地區（手機裡的地圖）
  MapRegion? _shown;
  /// 車子所在、但手機裡沒有的地區；null 且 [_outside] = 清單裡也沒有
  MapRegion? _suggest;
  bool _outside = false;
  bool _askedCatalog = false;

  bool get _headingUp => widget.settings.mapHeadingUp;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _night = _nightNow();
    unawaited(_init());
    _tick = Timer.periodic(const Duration(seconds: 5), (_) => _everyFewSeconds());
  }

  Future<void> _init() async {
    await _data.load();
    if (!mounted) return;
    _data.state.addListener(_onData);
    _pickRegion();
    unawaited(_startGps());
    try {
      final d = await rootBundle.loadString('assets/map/style_day.json');
      final n = await rootBundle.loadString('assets/map/style_night.json');
      if (!mounted) return;
      setState(() { _styleDay = d; _styleNight = n; });
    } catch (e) {
      debugPrint('[opview] 地圖樣式讀取失敗：$e');
    }
  }

  void _onData() { if (mounted) _pickRegion(); }

  /// 依車子位置選地區（位置改變、下載完成、取得清單時）
  void _pickRegion() {
    final st = _data.state.value;
    final la = _follow.lat, lo = _follow.lon;
    MapRegion? shown, suggest;
    var outside = false;
    if (la == null || lo == null) {
      shown = st.installed.where((r) => r.id == _shown?.id).firstOrNull ?? st.installed.firstOrNull;
    } else {
      final here = MapRegion.at(st.installed, la, lo);
      // 開出範圍：先保留原本的地圖，另外提示
      shown = here ?? st.installed.where((r) => r.id == _shown?.id).firstOrNull ?? st.installed.firstOrNull;
      if (here == null) {
        suggest = MapRegion.at(st.catalog, la, lo);
        outside = suggest == null && st.catalog.isNotEmpty;
        if (!_askedCatalog && suggest == null) {
          _askedCatalog = true;
          unawaited(_data.refreshCatalog(quiet: true));
        }
      }
    }
    if (shown?.file != _shown?.file || suggest?.file != _suggest?.file || outside != _outside) {
      setState(() { _shown = shown; _suggest = suggest; _outside = outside; });
    }
  }

  bool _nightNow() => OfflineMapView.debugNight ?? isNight(DateTime.now(), _follow.lat ?? 23.7, _follow.lon ?? 121);

  Future<void> _startGps({bool ask = true}) async {
    if (_sub != null || _starting) return;
    final test = OfflineMapView.debugPositions;
    if (test != null) { _sub = test.listen(_onPosition); return; }
    _starting = true;
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return _setGps(_Gps.off);
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied && ask) perm = await Geolocator.requestPermission();
      if (perm == LocationPermission.deniedForever) return _setGps(_Gps.deniedForever);
      if (perm != LocationPermission.always && perm != LocationPermission.whileInUse) return _setGps(_Gps.denied);
      if (!mounted) return;
      _setGps(_Gps.waiting);
      // 先用上次的位置把地圖移過去，不用等 GPS
      final last = await Geolocator.getLastKnownPosition();
      if (!mounted) return;
      if (last != null && !_follow.hasFix) {
        _follow.update(lat: last.latitude, lon: last.longitude, speed: 0, heading: -1);
        setState(() => _night = _nightNow());
        _pickRegion();
        _push(0);
      }
      _sub = Geolocator.getPositionStream(locationSettings: AndroidSettings(
        accuracy: LocationAccuracy.bestForNavigation, distanceFilter: 0,
        intervalDuration: const Duration(seconds: 1),
      )).listen(_onPosition, onError: (Object e) {
        debugPrint('[opview] 地圖定位中斷：$e');
        _stopGps();
        _setGps(_Gps.off);
      });
    } catch (e) {
      debugPrint('[opview] 地圖定位失敗：$e');
      _setGps(_Gps.off);
    } finally {
      _starting = false;
    }
  }

  void _stopGps() { _sub?.cancel(); _sub = null; }

  void _setGps(_Gps g) { if (mounted && g != _gps) setState(() => _gps = g); }

  void _onPosition(Position p) {
    if (!mounted || p.accuracy > 100) return; // 誤差太大：位置會亂跳，不採用
    final first = _lastFix == null;
    _lastFix = DateTime.now();
    _follow.update(lat: p.latitude, lon: p.longitude, speed: p.speed, heading: p.heading);
    if (_gps != _Gps.ok || !_headingUp || first) setState(() => _gps = _Gps.ok);
    if (first) _pickRegion();
    if (p.accuracy <= 30 && _addTrail(p)) _pushTrail();
    _push(first ? 0 : 1000);
  }

  /// 走過的路線只畫在道路上：對到離線地圖的道路，附近沒有路就不畫。回傳 true = 路線有變
  bool _addTrail(Position p) {
    final region = _shown;
    final roads = OfflineMapView.debugRoads ??
        (region == null ? null : OfflineMapView._roads.near(_data.pathOf(region), p.latitude, p.longitude));
    if (roads == null) return false;
    final s = OfflineMapView._snap.add(p.latitude, p.longitude, speed: p.speed, heading: p.heading, roads: roads);
    if (s == null) return false;
    var changed = false;
    for (final (i, (lon, lat)) in s.points.indexed) {
      // 路口轉折點要留著，間距只要 1 公尺
      if (OfflineMapView.trail.add(lat, lon, fresh: s.fresh && i == 0, step: 1)) changed = true;
    }
    return changed;
  }

  void _everyFewSeconds() {
    if (!mounted) return;
    final n = _nightNow();
    if (n != _night) { setState(() => _night = n); _sendStyle(); }
    _pickRegion();
    final last = _lastFix;
    if (_gps == _Gps.ok && last != null && DateTime.now().difference(last) > const Duration(seconds: 8)) _setGps(_Gps.weak);
    // 使用者從系統設定打開定位後回來：自動恢復
    if (_sub == null && _gps == _Gps.off) unawaited(_startGps(ask: false));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.paused) {
      _stopGps(); // 離開 App：不看地圖就不用 GPS
    } else if (s == AppLifecycleState.resumed) {
      _askedCatalog = false; // 回到 App 可能剛連上網：需要時再取一次清單
      unawaited(_startGps(ask: false));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _data.state.removeListener(_onData);
    _tick?.cancel();
    _stopGps();
    super.dispose();
  }

  // ───── 原生地圖 ─────

  String? _style() {
    final s = _night ? _styleNight : _styleDay;
    final region = _shown;
    if (s == null || region == null) return null;
    final path = _data.pathOf(region);
    return s.replaceAll('"__NAME__"', AppLang.isEn ? '["coalesce",["get","name_en"],["get","name"]]' : '["get","name"]')
        .replaceAll('"__SHOP__"', _shopLabel(AppLang.isEn))
        .replaceAll('__PMTILES__', 'file://$path');
  }

  /// 加油站、超市、便利商店、醫院、警察局、停車場的標籤：品牌（短）→ 名稱 → 種類（停車場只顯示 P）
  static String _shopLabel(bool en) => en
      ? '["coalesce",["get","brand_en"],["get","brand"],["get","name_en"],["get","name"],'
          '["match",["get","kind"],"fuel","Gas station","supermarket","Supermarket",'
          '"hospital","Hospital","police","Police","parking","","Convenience store"]]'
      : '["coalesce",["get","brand"],["get","name"],'
          '["match",["get","kind"],"fuel","加油站","supermarket","超市",'
          '"hospital","醫院","police","警察局","parking","","便利商店"]]';

  void _sendStyle() {
    final s = _style();
    if (s == null || _channel == null || (_sentNight == _night && _sentEn == AppLang.isEn)) return;
    _sentNight = _night; _sentEn = AppLang.isEn;
    unawaited(_channel!.invokeMethod<void>('style', s).catchError((Object _) {}));
  }

  Map<String, Object> _args(MapCamera c, [int ms = 0]) =>
      {'lat': c.lat, 'lon': c.lon, 'zoom': c.zoom, 'bearing': c.bearing, 'ms': ms};

  MapCamera get _camera => _follow.camera(headingUp: _headingUp, zoomOffset: _zoomOffset);

  void _push(int ms) {
    if (!_follow.hasFix) return;
    if (OfflineMapView.debugMapBuilder != null) setState(() {});
    unawaited(_channel?.invokeMethod<void>('camera', _args(_camera, ms)).catchError((Object _) {}));
  }

  void _pushTrail({bool all = false}) {
    final t = OfflineMapView.trail;
    final done = all || t.doneRev != _sentTrail;
    if (_channel == null) return;
    _sentTrail = t.doneRev;
    unawaited(_channel!.invokeMethod<void>('trail', {if (done) 'trail': t.doneJson, 'trail-live': t.liveJson})
        .catchError((Object _) {}));
  }

  void _created(int id) {
    final ch = _channel = MethodChannel('$_viewType/$id');
    ch.setMethodCallHandler((call) async {
      if (!mounted) return;
      if (call.method == 'error') {
        debugPrint('[opview] 地圖載入失敗：${call.arguments}');
        setState(() => _mapError = '${call.arguments}');
      } else if (call.method == 'ready' && _mapError != null) {
        setState(() => _mapError = null);
      }
    });
    _push(0);
    _pushTrail(all: true);
  }

  Widget _map() {
    final style = _style();
    if (style == null) return const SizedBox.expand();
    final test = OfflineMapView.debugMapBuilder;
    if (test != null) return test(style, _camera);
    if (_channel == null || _madeFor != _shown?.file) { _madeFor = _shown?.file; _sentNight = _night; _sentEn = AppLang.isEn; }
    return IgnorePointer(child: AndroidView(
      key: ValueKey(_shown?.file),
      viewType: _viewType,
      creationParams: {..._args(_camera), 'style': style},
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: _created,
    ));
  }

  // ───── 畫面 ─────

  void _zoom(double d) {
    setState(() => OfflineMapView._zoomOffset = (_zoomOffset + d).clamp(-3.0, 2.0).toDouble());
    _push(250);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_data.state, widget.settings, AppLang.instance]),
    builder: (context, _) {
      final st = _data.state.value;
      return ClipRRect(
        borderRadius: BorderRadius.circular(widget.square ? 0 : OfflineMapView.radius),
        child: Container(
          key: const ValueKey('map-frame'),
          color: _night ? const Color(0xFF10161D) : const Color(0xFFF3F1EC),
          // 外框畫在地圖上面（原生地圖會蓋住下層）
          foregroundDecoration: BoxDecoration(
            borderRadius: BorderRadius.circular(widget.square ? 0 : OfflineMapView.radius),
            border: Border.all(width: OfflineMapView.frameWidth,
                color: OfflineMapView.frameColor(night: _night, classic: widget.classic)),
          ),
          child: _shown != null ? _ready(st) : _needDownload(st),
        ),
      );
    },
  );

  Widget _ready(MapState st) {
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _sendStyle(); }); // 語言切換
    final fg = _night ? Colors.white : const Color(0xFF2B2F36);
    final msg = _message(st);
    return LayoutBuilder(builder: (context, box) {
      const car = 46.0;
      return Stack(fit: StackFit.expand, children: [
        _map(),
        if (_follow.hasFix)
          Positioned(
            left: box.maxWidth / 2 - car / 2, top: box.maxHeight * mapCarY - car / 2,
            child: IgnorePointer(child: Transform.rotate(
              angle: _headingUp ? 0 : _follow.heading * math.pi / 180,
              child: CustomPaint(size: const Size(car, car), painter: _CarPainter(active: _gps == _Gps.ok)),
            )),
          ),
        // OpenStreetMap 授權要求標示來源
        Positioned(left: 8 + widget.safe.left, bottom: 5 + widget.safe.bottom, child: IgnorePointer(child: Text('© OpenStreetMap',
            style: TextStyle(fontSize: 9.5, color: fg.withValues(alpha: .7))))),
        Positioned(right: 8 + widget.safe.right, top: 8 + widget.safe.top, child: Column(children: [
          _button(_headingUp ? Icons.navigation : Icons.explore_outlined,
              _headingUp ? tr('車頭朝上', 'Heading up') : tr('北方朝上', 'North up'), () {
            widget.settings.setMapHeadingUp(!_headingUp);
            _push(400);
          }),
          const SizedBox(height: 6),
          _button(Icons.add, tr('放大', 'Zoom in'), () => _zoom(.6)),
          const SizedBox(height: 6),
          _button(Icons.remove, tr('縮小', 'Zoom out'), () => _zoom(-.6)),
          if (widget.onSwap case final swap?) ...[
            const SizedBox(height: 6),
            _button(Icons.swap_horiz, tr('左右交換', 'Swap sides'), swap),
          ],
        ])),
        if (msg != null)
          Positioned(left: 8 + widget.safe.left, top: 8 + widget.safe.top, right: 60 + widget.safe.right, child: Align(alignment: Alignment.topLeft, child: _chip(msg))),
      ]);
    });
  }

  (String, VoidCallback?)? _message(MapState st) {
    if (_mapError != null) return (tr('地圖載入失敗，點這裡刪除後重新下載', 'Map failed to load, tap to delete and download it again'), () => unawaited(showMapRegions(context)));
    if (st.busy && (_outside || _suggest != null)) return (tr('下載地圖中 ${st.percent}%', 'Downloading map ${st.percent}%'), null);
    if (_suggest case final r?) {
      return (tr('這裡沒有地圖，點這裡下載${r.fullZh}（${r.sizeText}）', 'No map here, tap to download ${r.en} (${r.sizeText})'), () => unawaited(_data.download(r)));
    }
    if (_outside) return (tr('這個地區還沒有地圖', 'No map for this area yet'), null);
    return switch (_gps) {
      _Gps.ok => null,
      _Gps.waiting => (tr('GPS 定位中…', 'Waiting for GPS…'), null),
      _Gps.weak => (tr('GPS 訊號弱', 'Weak GPS signal'), null),
      _Gps.off => (tr('請開啟手機定位', 'Turn on location'), () => unawaited(Geolocator.openLocationSettings())),
      _Gps.denied => (tr('需要定位權限，點這裡允許', 'Location permission needed, tap to allow'), () => unawaited(_startGps())),
      _Gps.deniedForever => (tr('需要定位權限，點這裡開啟設定', 'Location permission needed, tap to open settings'),
          () => unawaited(Geolocator.openAppSettings())),
    };
  }

  Widget _chip((String, VoidCallback?) m) => Material(
    color: const Color(0xCC1B222B), borderRadius: BorderRadius.circular(9),
    child: InkWell(onTap: m.$2, borderRadius: BorderRadius.circular(9),
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Text(m.$1, style: const TextStyle(fontSize: 13, color: Colors.white)))),
  );

  Widget _button(IconData icon, String label, VoidCallback onTap) => Semantics(
    button: true, label: label,
    child: Material(
      color: _night ? const Color(0xCC26313B) : const Color(0xE6FFFFFF),
      borderRadius: BorderRadius.circular(11),
      child: InkWell(onTap: onTap, borderRadius: BorderRadius.circular(11),
        child: SizedBox(width: 40, height: 34, child: Icon(icon, size: 21, color: _night ? Colors.white : const Color(0xFF2B2F36)))),
    ),
  );

  Widget _needDownload(MapState st) {
    final fg = _night ? Colors.white : const Color(0xFF2B2F36);
    final r = _suggest;
    final gps = _gps == _Gps.ok || _gps == _Gps.weak ? null : _message(st);
    final title = st.busy ? tr('下載地圖中 ${st.percent}%', 'Downloading map ${st.percent}%')
        : r != null ? tr('下載${r.fullZh}離線地圖？', 'Download the ${r.en} map?')
        : _outside ? tr('這個地區還沒有地圖', 'No map for this area yet')
        : tr('還沒有離線地圖', 'No offline map yet');
    final note = st.message ?? (r != null ? tr('${r.sizeText}，下載一次，之後不需要網路', '${r.sizeText}. Download once, no internet needed after that')
        : gps?.$1 ?? tr('選擇要下載的地區', 'Choose a region to download'));
    return Center(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 20) + widget.safe, child: FittedBox(fit: BoxFit.scaleDown,
      child: SizedBox(width: 300, child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(title, textAlign: TextAlign.center, style: TextStyle(fontSize: 16, color: fg)),
        const SizedBox(height: 8),
        if (st.busy)
          LinearProgressIndicator(value: st.progress)
        else ...[
          GestureDetector(onTap: st.message == null && r == null ? gps?.$2 : null, child: Text(note, textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: st.error ? const Color(0xFFE5484D) : fg.withValues(alpha: .75)))),
          const SizedBox(height: 10),
          if (r != null)
            FilledButton.icon(onPressed: () => unawaited(_data.download(r)),
              icon: const Icon(Icons.download, size: 18), label: Text(tr('下載地圖', 'Download map'))),
          TextButton(onPressed: () => unawaited(showMapRegions(context)),
            child: Text(r != null ? tr('選擇其他地區', 'Choose another region') : tr('選擇地區', 'Choose a region'),
              style: TextStyle(color: fg))),
        ],
      ])))));
  }
}

/// 自己的車：導航箭頭（白邊藍底）；沒有即時定位時變灰
class _CarPainter extends CustomPainter {
  final bool active;
  const _CarPainter({required this.active});
  @override
  void paint(Canvas canvas, Size s) {
    final w = s.width, h = s.height;
    final p = Path()
      ..moveTo(w * .5, h * .1)..lineTo(w * .82, h * .84)
      ..quadraticBezierTo(w * .5, h * .62, w * .18, h * .84)..close();
    canvas.drawShadow(p, Colors.black, 3, true);
    canvas.drawPath(p, Paint()..color = Colors.white..style = PaintingStyle.stroke
      ..strokeWidth = w * .13..strokeJoin = StrokeJoin.round);
    canvas.drawPath(p, Paint()..color = active ? const Color(0xFF1A73E8) : const Color(0xFF8A939C));
  }
  @override
  bool shouldRepaint(_CarPainter o) => o.active != active;
}

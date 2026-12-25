// 離線地圖、橫向混合樣式的模擬器測試流程（只給 .github/workflows/map-emulator.yml 用，不會包進正式 APK）
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/selfdrive/ui/onroad/augmented_road_view.dart';
import 'package:opview/selfdrive/ui/onroad/offline_map_view.dart';
import 'package:opview/services/offline_map.dart';
import 'package:opview/services/viewer_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test/golden/mock_ui_state.dart';

/// 等速行駛；turn > 0 = 每隔這麼多秒右轉一次（看走過的路線）
Stream<Position> _drive(double lat, double lon, double heading, double speed, {int turn = 0}) {
  final c = StreamController<Position>.broadcast();
  var i = 0;
  Timer.periodic(const Duration(seconds: 1), (_) {
    if (turn > 0 && i > 0 && i % turn == 0) {
      lat += speed * i * math.cos(heading * math.pi / 180) / 111320;
      lon += speed * i * math.sin(heading * math.pi / 180) / 111320 / math.cos(lat * math.pi / 180);
      heading = (heading + 90) % 360;
      i = 0;
    }
    final d = speed * i++;
    c.add(Position(
      latitude: lat + d * math.cos(heading * math.pi / 180) / 111320,
      longitude: lon + d * math.sin(heading * math.pi / 180) / 111320 / math.cos(lat * math.pi / 180),
      timestamp: DateTime.now(), accuracy: 5, altitude: 0, altitudeAccuracy: 0,
      heading: heading, headingAccuracy: 1, speed: speed, speedAccuracy: 0));
  });
  return c.stream;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  AppLang.instance.debugSet(LangMode.zh);
  final settings = ViewerSettings();
  await settings.load();
  settings.setMapEnabled(true);
  await OfflineMap.instance.load();
  final had = OfflineMap.instance.state.value.ready;
  final state = createMockUIState()..modernOverlay = true;

  // 模擬持續收到行車資料，車速、MAX 才會顯示
  Timer.periodic(const Duration(milliseconds: 500), (_) {
    state.lastModelAt = DateTime.now();
    // ignore: invalid_use_of_protected_member
    state.notifyListeners();
  });

  final phase = ValueNotifier(0);
  void go(int p) {
    // 第一次開：1 台中白天（建議下載）、2 香港夜晚、5 東京（沒下載 → 提示）
    // 第二次開（飛航模式）：0 台中夜晚、4 英文、3 真的 GPS
    AppLang.instance.debugSet(p == 4 ? LangMode.en : LangMode.zh);
    OfflineMapView.debugNight = p == 0 || p == 2 || p == 4 || p == 7;
    OfflineMapView.debugPositions = switch (p) {
      0 || 1 || 4 => _drive(24.1640, 120.6415, 122, 13),
      6 => _drive(24.1640, 120.6415, 30, 13, turn: 12),
      7 || 8 || 9 => _drive(24.1640, 120.6415, 122, 13, turn: 15),
      2 => _drive(22.3010, 114.1720, 5, 12),
      5 => _drive(35.6812, 139.7671, 0, 12),
      _ => null,
    };
    // 各版面、配色的外框：1 青綠儀表、2 糖果色、5 原版白天、0 香檳金詳細、4 原版夜間、3 簡約黑
    // 6、7：橫向混合（白天儀表、夜間原版）
    if (p >= 6) SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft]);
    settings.setLandscapeHud(p >= 6 ? LandscapeHud.split : LandscapeHud.off);
    settings.setSplitSwapped(p == 7 || p == 9);
    final classic = p == 5 || p == 4 || p == 7;
    settings.setLayout(classic ? ViewerLayout.classic : p == 0 ? ViewerLayout.detailed : ViewerLayout.dashboard);
    settings.setPalette(switch (p) { 2 => 'candy', 0 => 'gold', 3 => 'black', _ => 'teal' });
    state.modernOverlay = !classic;
    state.leftBlinker = p >= 6;
    state.rightBlinker = p >= 6;
    phase.value = p;
    debugPrint('MAPDEMO phase $p');
  }

  final m = OfflineMap.instance;
  Future<void> get(String id) async {
    await m.download(m.state.value.catalog.firstWhere((r) => r.id == id));
    debugPrint('MAPDEMO download $id ${m.state.value.installedOf(id)?.sizeText} ${m.state.value.message}');
  }
  Future<void> wait(int s) => Future<void>.delayed(Duration(seconds: s));

  // 第三次開：直接進橫向混合全螢幕（和連續切換畫面後的結果對照）
  final prefs = await SharedPreferences.getInstance();
  final run = (prefs.getInt('demo_run') ?? 0) + 1;
  await prefs.setInt('demo_run', run);
  final third = run >= 3;

  go(third ? 8 : had ? 0 : 1);
  runApp(ValueListenableBuilder(valueListenable: phase, builder: (_, p, __) => MaterialApp(
    debugShowCheckedModeBanner: false, theme: ThemeData.dark(),
    home: AugmentedRoadView(key: ValueKey(p), uiState: state, settings: settings,
        initialRailVisible: p < 8, onExit: () {}))));
  debugPrint('MAPDEMO start installed=${m.state.value.installed.map((r) => r.id)}');
  if (third) {
    await wait(70);
    go(9);
  } else if (!had) {
    await wait(30); // 地區清單由畫面自己取得，先截「建議下載」
    debugPrint('MAPDEMO catalog ${m.state.value.catalog.map((r) => '${r.id}:${r.sizeText}')}');
    await get('taiwan');
    await wait(40);
    await get('hong-kong');
    go(2);
    await wait(40);
    go(5);
  } else {
    await wait(40);
    go(4);
    await wait(40);
    go(3);
    await wait(45);
    go(6);
    await wait(50);
    go(7);
    await wait(45);
    go(8);
    await wait(40);
    go(9);
  }
}

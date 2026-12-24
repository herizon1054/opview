import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:opview/services/offline_map.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await OfflineMap.instance.download();
  final path = OfflineMap.instance.state.value.path;
  debugPrint('MAPVAR download $path');
  final base = (await rootBundle.loadString('assets/map/style_day.json')).replaceAll('"__NAME__"', '["get","name"]').replaceAll('__PMTILES__', 'file://$path');
  Map<String, dynamic> mk(bool Function(Map) keep, [void Function(Map)? edit]) {
    final s = jsonDecode(base) as Map<String, dynamic>;
    s['layers'] = [for (final l in s['layers'] as List) if (keep(l as Map)) l];
    if (edit != null) for (final l in s['layers'] as List) { if ((l as Map)['type'] == 'symbol') edit(l); }
    return s;
  }
  bool sym(Map l) => l['type'] == 'symbol';
  final v = {
    'full': mk((l) => true),
    'nooneway': mk((l) => l['id'] != 'oneway'),
    'nopoi': mk((l) => !'${l['id']}'.startsWith('poi')),
    'names': mk((l) => !sym(l) || '${l['id']}'.startsWith('name')),
    'nohalo': mk((l) => !sym(l) || '${l['id']}'.startsWith('name'), (l) => (l['paint'] as Map).removeWhere((k, _) => '$k'.contains('halo'))),
    'poionly': mk((l) => !sym(l) || '${l['id']}'.startsWith('poi')),
  };
  MethodChannel? ch;
  runApp(MaterialApp(home: AndroidView(viewType: 'org.dragonpilot.opview/map',
    creationParams: {'lat': 25.0478, 'lon': 121.517, 'zoom': 16.6, 'bearing': 0.0, 'style': jsonEncode(v['full'])},
    creationParamsCodec: const StandardMessageCodec(),
    onPlatformViewCreated: (id) => ch = MethodChannel('org.dragonpilot.opview/map/$id'))));
  await Future<void>.delayed(const Duration(seconds: 15));
  for (final e in v.entries) {
    await ch!.invokeMethod('style', jsonEncode(e.value));
    await Future<void>.delayed(const Duration(seconds: 8));
    debugPrint('MAPVAR show ${e.key}');
    await Future<void>.delayed(const Duration(seconds: 8));
  }
}

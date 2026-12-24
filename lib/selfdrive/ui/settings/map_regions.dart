// 離線地圖的地區：下載 / 更新 / 刪除（顯示設定「行車畫面 → 離線地圖」與行車畫面的地圖共用）
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:opview/common/i18n.dart';
import 'package:opview/services/offline_map.dart';

const _warn = Colors.orangeAccent;

Future<void> showMapRegions(BuildContext context) {
  unawaited(OfflineMap.instance.refreshCatalog());
  return showDialog<void>(context: context, builder: (_) => const MapRegionsDialog());
}

class MapRegionsDialog extends StatelessWidget {
  const MapRegionsDialog({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([OfflineMap.instance.state, AppLang.instance]),
    builder: (context, _) {
      final m = OfflineMap.instance;
      final st = m.state.value;
      // 已下載的排前面；清單裡已經沒有的地區也要能刪除
      final all = [
        for (final r in st.installed) st.catalog.where((c) => c.id == r.id).firstOrNull ?? r,
        for (final r in st.catalog) if (st.installedOf(r.id) == null) r,
      ];
      // 分區的國家（美國各州）收成一組；已下載、下載中的州直接列在外面
      bool outside(MapRegion r) => r.group == null || st.installedOf(r.id) != null || st.downloading == r.id || st.queue.contains(r.id);
      final groups = <String, List<MapRegion>>{};
      for (final r in all) { if (!outside(r)) (groups[r.group!] ??= []).add(r); }
      return AlertDialog(
        title: Text(tr('地圖地區', 'Map regions')),
        contentPadding: const EdgeInsets.fromLTRB(20, 12, 12, 0),
        content: SizedBox(width: 380, child: SingleChildScrollView(child: Column(
          mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (st.message != null)
              Padding(padding: const EdgeInsets.only(bottom: 6),
                child: Text(st.message!, style: TextStyle(fontSize: 13, color: st.error ? _warn : Colors.white70))),
            if (all.isEmpty)
              Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Center(child: st.loadingCatalog
                  ? const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 3))
                  : OutlinedButton(onPressed: () => unawaited(m.refreshCatalog()), child: Text(tr('重試', 'Try again'))))),
            for (final r in all) if (outside(r)) _Row(region: r, state: st, full: true),
            for (final g in groups.entries)
              ExpansionTile(key: PageStorageKey(g.key), tilePadding: EdgeInsets.zero, childrenPadding: const EdgeInsets.only(left: 14),
                shape: const Border(), collapsedShape: const Border(),
                title: Text(g.key, style: const TextStyle(fontSize: 16)),
                subtitle: Text(tr('${g.value.length} 個地區，選擇要下載的州', '${g.value.length} regions, choose by state'),
                    style: const TextStyle(fontSize: 12.5, color: Colors.white54)),
                children: [for (final r in g.value) _Row(region: r, state: st)]),
            Padding(padding: const EdgeInsets.only(top: 8), child: Text(
              tr('可以一次選多個地區，會排隊下載，並依位置自動切換。下載時請留在 opview。\n地圖資料 © OpenStreetMap contributors',
                 'You can pick several regions, they download one after another and the map switches by location. Stay in opview while downloading.\nMap data © OpenStreetMap contributors'),
              style: const TextStyle(fontSize: 12, color: Colors.white54))),
          ]))),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('關閉', 'Close')))],
      );
    },
  );
}

class _Row extends StatelessWidget {
  final MapRegion region;
  final MapState state;
  /// 帶國名（列在群組外面時）
  final bool full;
  const _Row({required this.region, required this.state, this.full = false});

  @override
  Widget build(BuildContext context) {
    final m = OfflineMap.instance;
    final have = state.installedOf(region.id);
    final now = state.downloading == region.id;
    final update = state.hasUpdate(region);
    final waiting = state.queue.contains(region.id);
    final sub = waiting ? tr('排隊中｜${region.sizeText}', 'Waiting | ${region.sizeText}') : now ? tr('下載中 ${state.percent}%', 'Downloading ${state.percent}%')
        : have == null ? region.sizeText
        : update ? tr('有新版 ${region.date}｜${region.sizeText}', 'Update ${region.date} | ${region.sizeText}')
        : tr('已下載 ${have.date}｜${have.sizeText}', 'Downloaded ${have.date} | ${have.sizeText}');
    return Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(full ? tr(region.fullZh, region.en) : region.name, style: const TextStyle(fontSize: 16)),
            Text(sub, style: TextStyle(fontSize: 12.5, color: update && !now ? const Color(0xFF2EAD4B) : Colors.white54)),
          ])),
          if (now)
            TextButton(onPressed: m.cancel, child: Text(tr('暫停', 'Pause')))
          else ...[
            if (have == null || update)
              IconButton(tooltip: waiting ? tr('取消排隊', 'Remove from queue') : have == null ? tr('下載', 'Download') : tr('更新', 'Update'),
                onPressed: () => unawaited(m.download(region)),
                icon: Icon(waiting ? Icons.hourglass_top : have == null ? Icons.download : Icons.refresh)),
            if (have != null)
              IconButton(tooltip: tr('刪除', 'Delete'), onPressed: state.busy ? null : () => m.remove(have),
                icon: const Icon(Icons.delete_outline)),
          ],
        ]),
        if (now) Padding(padding: const EdgeInsets.only(right: 8, top: 2), child: LinearProgressIndicator(value: state.progress)),
      ]));
  }
}

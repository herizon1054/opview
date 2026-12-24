#!/usr/bin/env python3
"""製作一個地區的離線地圖檔（.github/workflows/map-data.yml 呼叫）。

build_region.py list [地區 id …]      → 印出 matrix JSON（不給 = 全部，missing = 還沒做過的）
build_region.py build <地區 id>       → 下載 Geofabrik 資料、產生 out/<檔名>.pmtiles 與 out/<id>.json
build_region.py catalog <舊 maps.json> <meta 資料夾> → 合併成 maps.json
build_region.py notes <maps.json>       → 印出 Releases 頁面的說明（中英文地區清單）
"""
import datetime
import glob
import hashlib
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REGIONS = json.load(open(os.path.join(HERE, "regions.json"), encoding="utf-8"))
INDEX = "https://download.geofabrik.de/index-v1-nogeom.json"
MAPS = f"https://github.com/{os.environ.get('GITHUB_REPOSITORY', 'herizon1054/opview')}/releases/download/map-data/maps.json"
MAX = 2 * 1024 ** 3 - 1  # GitHub Releases 單檔要小於 2 GiB


def curl(url, out):
    subprocess.run(["curl", "-fsSL", "--retry", "15", "--retry-delay", "40", "--retry-all-errors", "--connect-timeout", "30", "-o", out, url], check=True)


def simplify(pts, tol=.004):
    """Douglas-Peucker：邊界只用來判斷車子在哪個地區，不需要很細"""
    if len(pts) < 5:
        return pts
    keep = {0, len(pts) - 1}
    # 封閉線：先找離起點最遠的點當第二個固定點
    far = max(range(len(pts)), key=lambda i: (pts[i][0] - pts[0][0]) ** 2 + (pts[i][1] - pts[0][1]) ** 2)
    keep.add(far)
    stack = [(0, far), (far, len(pts) - 1)]
    while stack:
        a, b = stack.pop()
        (x1, y1), (x2, y2) = pts[a], pts[b]
        dx, dy = x2 - x1, y2 - y1
        n = (dx * dx + dy * dy) ** .5
        best, at = tol, None
        for i in range(a + 1, b):
            x, y = pts[i]
            d = abs(dy * (x - x1) - dx * (y - y1)) / n if n else ((x - x1) ** 2 + (y - y1) ** 2) ** .5
            if d > best:
                best, at = d, i
        if at is not None:
            keep.add(at)
            stack += [(a, at), (at, b)]
    return [pts[i] for i in sorted(keep)]


def read_poly(path):
    """Osmosis .poly → [[lon, lat, lon, lat, …], …]（只取外框）"""
    rings, cur, hole = [], None, False
    for line in open(path, encoding="utf-8").read().splitlines()[1:]:
        t = line.split()
        if not t:
            continue
        if cur is None:
            if t[0] == "END":
                break
            cur, hole = [], t[0].startswith("!")
        elif t[0] == "END":
            if not hole and len(cur) > 3:
                rings.append([round(v, 3) for p in simplify(cur) for v in p])
            cur = None
        else:
            cur.append((float(t[0]), float(t[1])))
    return rings


def build(rid):
    r = next(x for x in REGIONS if x["id"] == rid)
    os.makedirs("data", exist_ok=True)
    os.makedirs("out", exist_ok=True)
    curl(INDEX, "data/index.json")
    want = r.get("geofabrik", rid)
    props = [f["properties"] for f in json.load(open("data/index.json"))["features"]]
    hit = [p for p in props if p["id"] == want] or [p for p in props if p["id"].endswith("/" + want)]
    if not hit:
        near = [p["id"] for p in props if any(w in p["id"] for w in want.replace("/", "-").split("-"))]
        sys.exit(f"::error::Geofabrik 沒有 {want}，相近的：{near[:20]}")
    pbf = hit[0]["urls"]["pbf"]
    print("source", pbf, flush=True)
    curl(pbf, "data/region.osm.pbf")
    curl(pbf.replace("-latest.osm.pbf", ".poly"), "data/region.poly")
    poly = read_poly("data/region.poly")
    if not poly:
        sys.exit("::error::邊界檔是空的")
    print("osm size", os.path.getsize("data/region.osm.pbf") >> 20, "MB, boundary points", sum(len(p) // 2 for p in poly), flush=True)
    subprocess.run(["java", "-Xmx9g", "-jar", "planetiler.jar", "generate-custom", f"--schema={HERE}/opview-map.yml",
                    "--maxzoom=14", "--force", "--output=out/region.pmtiles"], check=True)
    size = os.path.getsize("out/region.pmtiles")
    if size > MAX:
        sys.exit(f"::error::{rid} 超過 GitHub 單檔上限（{size >> 20} MB），請改成分區")
    if size < 1_000_000:
        sys.exit(f"::error::{rid} 的地圖檔太小（{size}）")
    h = hashlib.sha256()
    with open("out/region.pmtiles", "rb") as f:
        while b := f.read(1 << 20):
            h.update(b)
    sha, ver = h.hexdigest(), datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d")
    name = f"{rid}-{ver}-{sha[:8]}.pmtiles"
    os.rename("out/region.pmtiles", f"out/{name}")
    json.dump({"id": rid, "zh": r["zh"], "en": r["en"], "version": ver, "file": name, "size": size, "sha256": sha, "poly": poly},
              open(f"out/{rid}.json", "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
    print(f"RESULT {rid} {size / 1048576:.0f} MB")


def catalog(old, folder):
    have = {}
    if os.path.exists(old):
        have = {m["id"]: m for m in json.load(open(old, encoding="utf-8"))["maps"]}
    for f in glob.glob(os.path.join(folder, "**", "*.json"), recursive=True):
        m = json.load(open(f, encoding="utf-8"))
        have[m["id"]] = m
    out = []
    for r in REGIONS:  # 順序、名稱以 regions.json 為準；從清單拿掉的地區不再提供
        if r["id"] in have:
            m = {k: v for k, v in have[r["id"]].items() if k != "group"}
            out.append({**m, "zh": r["zh"], "en": r["en"], **({"group": r["group"]} if "group" in r else {})})
    json.dump({"maps": out}, open("maps.json", "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
    for m in out:
        print(m["id"], m["version"], f'{m["size"] / 1048576:.0f} MB', "poly", sum(len(p) // 2 for p in m["poly"]))


def notes(path):
    maps = json.load(open(path, encoding="utf-8"))["maps"]

    def mb(n):
        return f"{n / 1024 ** 3:.1f} GB" if n >= 1000 * 1024 ** 2 else f"{-(-n // 1024 ** 2)} MB"

    def day(v):
        return f"{v[:4]}-{v[4:6]}-{v[6:]}"

    single = [m for m in maps if "group" not in m]
    groups = {}
    for m in maps:
        if "group" in m:
            groups.setdefault((m["group"]["zh"], m["group"]["en"]), []).append(m)

    def section(zh):
        k, g = ("zh", 0) if zh else ("en", 1)
        head = "| 地區 | 大小 | 更新日期 |" if zh else "| Region | Size | Updated |"
        rows = lambda ms: [head, "|---|---|---|", *(f"| {m[k]} | {mb(m['size'])} | {day(m['version'])} |" for m in ms), ""]
        out = rows(single)
        for name, ms in groups.items():
            total = mb(sum(m["size"] for m in ms))
            title = f"{name[g]}（{len(ms)} 個地區，共 {total}）" if zh else f"{name[g]} ({len(ms)} regions, {total} in total)"
            out += [f"<details><summary><b>{title}</b></summary>", "", *rows(ms), "</details>", ""]
        return out

    names = lambda k, g, sep: sep.join([m[k] for m in single] + [n[g] for n in groups])
    print("\n".join([
        "**中文** | [English](#english)", "",
        "## 離線地圖",
        "opview 離線地圖用的資料。**請在 App 內下載，不需要從這裡手動下載**：顯示設定 → 行車畫面 → 地圖地區。", "",
        f"**目前支援**：{names('zh', 0, '、')}", "", *section(True),
        "地圖資料 © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright)（ODbL 1.0）", "",
        "---", "", '<a id="english"></a>', "",
        "## Offline maps",
        "Map data for opview. **Download maps inside the app, not from this page**: Display settings → Driving view → Map regions.", "",
        f"**Available now:** {names('en', 1, ', ')}", "", *section(False),
        "Map data © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright) (ODbL 1.0)"]))


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "list":
        ids = [r["id"] for r in REGIONS]
        bad = [a for a in args if a not in ids and a != "missing"]
        if bad:
            sys.exit(f"::error::regions.json 沒有 {bad}")
        if args == ["missing"]:  # 還沒做過的地區（新增一行到 regions.json 後推送時）
            curl(MAPS, "maps-now.json")
            have = {m["id"] for m in json.load(open("maps-now.json", encoding="utf-8"))["maps"]}
            args = [i for i in ids if i not in have]
            print(json.dumps(args))
        else:
            print(json.dumps(args or ids))
    elif cmd == "build":
        build(args[0])
    elif cmd == "catalog":
        catalog(*args)
    elif cmd == "notes":
        notes(args[0])

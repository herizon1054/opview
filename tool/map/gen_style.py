#!/usr/bin/env python3
"""產生離線地圖樣式：assets/map/style_day.json、style_night.json

改配色或線寬改這裡，再執行 python3 tool/map/gen_style.py。
App 載入時會替換兩個記號：__PMTILES__（地圖檔路徑）、"__NAME__"（中文或英文名稱）、"__SHOP__"（加油站 / 超市 / 便利商店的標籤）。
"""
import json
import os

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "assets", "map")

DAY = dict(
    land="#F3F1EC", green="#D3E6C8", water="#A9CFE8", building="#E4E0D9", rail="#A8A39B",
    case="#C9C3B8", minor="#FFFFFF", mid="#FFFFFF", secondary="#FFE9A8", primary="#FFD777",
    trunk="#FFBF5E", motorway="#F59A4A", tunnel="#E9E5DD",
    text="#2B2F36", halo="#FFFFFF", place="#3A4150", water_text="#3B7199", poi="#5C6370", arrow="#8A857C",
    fuel="#C2410C", market="#15803D", conv="#7C3AED", charge="#0E7490", hospital="#DC2626", police="#1E3A8A", parking="#0369A1", public="#9D174D", station="#2563EB",
    trail="#A9AFB6", ref_m="#0F7A43", ref_t="#1D4ED8", ref_text="#FFFFFF",
)
NIGHT = dict(
    land="#10161D", green="#15261E", water="#0E2A3F", building="#1A222B", rail="#47515C",
    case="#0A0F14", minor="#36434F", mid="#43525F", secondary="#52606C", primary="#6B6A57",
    trunk="#8A7448", motorway="#B07A3A", tunnel="#1E2730",
    text="#E3E8ED", halo="#0B1015", place="#F2F5F8", water_text="#6FA5C9", poi="#A5B0BB", arrow="#8E9BA7",
    fuel="#FB923C", market="#4ADE80", conv="#C4B5FD", charge="#67E8F9", hospital="#F87171", police="#93A8FF", parking="#38BDF8", public="#F9A8D4", station="#60A5FA",
    trail="#C9CFD5", ref_m="#0F6B3C", ref_t="#1E40AF", ref_text="#FFFFFF",
)

FONT = ["opview"]
EMPTY = {"type": "FeatureCollection", "features": []}
NAME = "__NAME__"
SHOP = "__SHOP__"  # 品牌 → 店名 → 種類


def zoom(*stops):
    return ["interpolate", ["exponential", 1.5], ["zoom"], *stops]


def kinds(*k):
    return ["match", ["get", "kind"], list(k), True, False]


# 由下往上；(id, 種類, 顏色, 線寬(zoom,px…), 外框加寬, 最小縮放)
ROADS = [
    ("track", ["track", "pedestrian"], "minor", (13, .5, 16, 3, 18, 9), 1, 14),
    ("service", ["service"], "minor", (13, .5, 16, 4, 18, 12), 1.5, 14),
    ("minor", ["unclassified", "residential", "living_street"], "minor", (12, .5, 15, 5, 16, 9, 18, 26), 2, 12),
    ("tertiary", ["tertiary", "tertiary_link"], "mid", (10, .5, 13, 2.5, 16, 12, 18, 30), 2, 10),
    ("secondary", ["secondary", "secondary_link"], "secondary", (9, .5, 13, 3.2, 16, 13, 18, 32), 2, 9),
    ("primary", ["primary", "primary_link"], "primary", (8, .6, 13, 3.6, 16, 14, 18, 34), 2, 8),
    ("trunk", ["trunk", "trunk_link"], "trunk", (6, .6, 13, 4, 16, 14, 18, 34), 2, 6),
    ("motorway", ["motorway", "motorway_link"], "motorway", (6, .8, 13, 4.5, 16, 15, 18, 36), 2, 6),
]


def style(c):
    layers = [{"id": "land", "type": "background", "paint": {"background-color": c["land"]}}]

    def add(i, t, src, paint, layout=None, flt=None, minzoom=None):
        d = {"id": i, "type": t, "source": "map", "source-layer": src, "paint": paint}
        if layout:
            d["layout"] = layout
        if flt:
            d["filter"] = flt
        if minzoom is not None:
            d["minzoom"] = minzoom
        layers.append(d)

    add("green", "fill", "green", {"fill-color": c["green"], "fill-antialias": False})
    add("waterway", "line", "waterway", {"line-color": c["water"], "line-width": zoom(9, .5, 14, 2, 18, 10)},
        {"line-cap": "round", "line-join": "round"})
    add("water", "fill", "water", {"fill-color": c["water"], "fill-antialias": False})
    add("building", "fill", "building", {"fill-color": c["building"],
        "fill-opacity": ["interpolate", ["linear"], ["zoom"], 14, 0, 15, 1]}, minzoom=14)

    bridge = ["==", ["get", "bridge"], 1]
    tunnel = ["==", ["get", "tunnel"], 1]
    cap = {"line-cap": "round", "line-join": "round"}
    butt = {"line-cap": "butt", "line-join": "round"}

    def width(w, extra=0):
        out = list(w)
        for i in range(1, len(out), 2):
            out[i] = round(out[i] + (extra if out[i] >= 1.5 else 0), 2)
        return zoom(*out)

    # 隧道 / 地下道（最下面、淡色虛線框）
    for i, k, col, w, e, mz in ROADS:
        add(f"tunnel-{i}", "line", "road", {"line-color": c["case"], "line-width": width(w, e * 2), "line-dasharray": [1, .6]},
            butt, ["all", kinds(*k), tunnel], mz)
        add(f"tunnel-{i}-in", "line", "road", {"line-color": c["tunnel"], "line-width": width(w)}, butt,
            ["all", kinds(*k), tunnel], mz)
    # 平面道路：全部外框先畫，路口才不會被框線切開
    ground = ["all", ["!=", ["get", "bridge"], 1], ["!=", ["get", "tunnel"], 1]]
    for i, k, col, w, e, mz in ROADS:
        add(f"case-{i}", "line", "road", {"line-color": c["case"], "line-width": width(w, e)}, cap,
            ["all", kinds(*k), *ground[1:]], mz)
    for i, k, col, w, e, mz in ROADS:
        add(f"road-{i}", "line", "road", {"line-color": c[col], "line-width": width(w)}, cap,
            ["all", kinds(*k), *ground[1:]], mz)
    rail_f = ["!=", ["get", "tunnel"], 1]
    add("rail", "line", "rail", {"line-color": c["rail"], "line-width": zoom(11, .8, 16, 3)}, None, rail_f)
    add("rail-dash", "line", "rail", {"line-color": c["land"], "line-width": zoom(13, .4, 16, 1.8), "line-dasharray": [4, 4]},
        None, rail_f, 13)
    # 高架 / 橋
    for i, k, col, w, e, mz in ROADS:
        add(f"bridge-case-{i}", "line", "road", {"line-color": c["case"], "line-width": width(w, e * 1.6)}, butt,
            ["all", kinds(*k), bridge], mz)
    for i, k, col, w, e, mz in ROADS:
        add(f"bridge-{i}", "line", "road", {"line-color": c[col], "line-width": width(w)}, cap,
            ["all", kinds(*k), bridge], mz)

    # 走過的路線（淺灰）：畫在道路上、文字下；資料由 App 送進來（OpviewMap.kt）
    for src in ("trail", "trail-live"):
        layers.append({"id": src, "type": "line", "source": src, "layout": {"line-cap": "round", "line-join": "round"},
                       "paint": {"line-color": c["trail"], "line-width": zoom(10, 3, 14, 5, 16, 7.5, 18, 13)}})
    halo = {"text-halo-color": c["halo"], "text-halo-width": 1.6}
    # 單行道箭頭
    add("oneway", "symbol", "road", {"text-color": c["arrow"]},
        {"symbol-placement": "line", "symbol-spacing": 110, "text-field": "\u203a", "text-font": FONT, "text-size": 24,
         "text-rotate": ["match", ["get", "oneway"], -1, 180, 0], "text-keep-upright": False,
         "text-rotation-alignment": "map", "text-pitch-alignment": "map", "text-padding": 0},
        ["has", "oneway"], 16)
    for i, k, col, w, e, mz in ROADS[1:]:
        big = i in ("primary", "trunk", "motorway", "secondary")
        add(f"name-{i}", "symbol", "road", {"text-color": c["text"], **halo},
            {"symbol-placement": "line", "symbol-spacing": 170, "text-field": NAME, "text-font": FONT,
             "text-size": ["interpolate", ["linear"], ["zoom"], 13, 14 if big else 12, 17, 20 if big else 17],
             "text-max-angle": 35, "text-rotation-alignment": "map", "text-pitch-alignment": "viewport",
             "text-padding": 6}, kinds(*k), {"service": 16, "minor": 15, "tertiary": 14}.get(i, 13))
    for i, k, col in (("trunk", ["trunk", "primary"], "ref_t"), ("motorway", ["motorway"], "ref_m")):
        add(f"ref-{i}", "symbol", "road", {"text-color": c["ref_text"], "text-halo-color": c[col], "text-halo-width": 4},
            {"symbol-placement": "line", "symbol-spacing": 280, "text-field": ["get", "ref"], "text-font": FONT, "text-size": 13,
             "text-rotation-alignment": "viewport", "text-pitch-alignment": "viewport", "text-padding": 4},
            ["all", kinds(*k), ["has", "ref"]], 10)
    poi_color = ["match", ["get", "kind"], "charging_station", c["charge"],
                 "station", c["station"], c["poi"]]
    # 標籤位置不夠時，後面的圖層優先：一般地標 < 車站等 < 地名 < 停車場 < 大型公共場所
    #   < 警察局 < 醫院 < 便利商店 < 超市 < 加油站
    public = ("townhall", "courthouse", "university", "college", "library", "theatre", "arts_centre", "exhibition_centre",
              "conference_centre", "marketplace", "bus_station", "ferry_terminal", "museum", "theme_park", "zoo", "aquarium",
              "mall", "department_store", "stadium", "sports_centre", "park", "aerodrome", "terminal")
    shops = ("fuel", "supermarket", "convenience", "hospital", "police", "parking", *public)
    important = kinds("charging_station", "station", "motorway_junction", "rest_area", "services")
    for i, flt, mz in (("poi", ["all", ["!", important], ["!", kinds(*shops)]], 16), ("poi-main", important, 14)):
        add(i, "symbol", "poi", {"text-color": poi_color, **halo},
            {"text-field": ["concat", "\u2022\n", NAME], "text-font": FONT, "text-size": 13.5, "text-max-width": 8,
             "text-anchor": "top", "text-offset": [0, -.8], "text-padding": 8}, flt, mz)
    add("place-small", "symbol", "place", {"text-color": c["poi"], **halo},
        {"text-field": NAME, "text-font": FONT, "text-size": 13, "text-padding": 10},
        kinds("suburb", "village", "quarter", "neighbourhood", "hamlet"), 12)
    add("place", "symbol", "place", {"text-color": c["place"], **halo},
        {"text-field": NAME, "text-font": FONT, "text-padding": 10,
         "text-size": ["match", ["get", "kind"], ["city", "county"], 19, 16]}, kinds("city", "county", "town"))
    # 太靠近街道層級時，縣市 / 鄉鎮名稱沒有用
    layers[-1]["maxzoom"] = 15
    # 停車場：藍色 P，名稱小一點（很多沒有名稱，只顯示 P）
    add("shop-parking", "symbol", "poi", {"text-color": c["parking"], **halo},
        {"text-field": ["format", "P", {"font-scale": 1.5}, ["case", ["has", "name"], "\n", ""], {}, SHOP, {"font-scale": .9}],
         "text-font": FONT, "text-size": 13.5, "text-max-width": 8, "text-line-height": 1.1, "text-anchor": "top",
         "text-offset": [0, -.9], "text-padding": 16}, kinds("parking"), 15.5)
    add("shop-public", "symbol", "poi", {"text-color": c["public"], **halo},
        {"text-field": ["concat", "\u2022\n", NAME], "text-font": FONT, "text-size": 14.5, "text-max-width": 8,
         "text-anchor": "top", "text-offset": [0, -.8], "text-padding": 8}, kinds(*public), 14.5)
    for k, col, mz, pad in (("police", "police", 15, 6), ("hospital", "hospital", 14, 6), ("convenience", "conv", 15.2, 14), ("supermarket", "market", 14.8, 8), ("fuel", "fuel", 14, 4)):
        add(f"shop-{k}", "symbol", "poi", {"text-color": c[col], **halo},
            {"text-field": ["format", "\u2022", {"font-scale": 2.2}, "\n", {}, SHOP, {}], "text-font": FONT, "text-size": 14.5,
             "text-max-width": 8, "text-line-height": 1, "text-anchor": "top", "text-offset": [0, -1.2],
             "text-padding": pad}, kinds(k), mz)

    return {"version": 8, "name": "opview", "glyphs": "asset://flutter_assets/assets/map/fonts/{fontstack}/{range}.pbf",
            "sources": {"map": {"type": "vector", "url": "pmtiles://__PMTILES__",
                                "attribution": "\u00a9 OpenStreetMap contributors"},
                        "trail": {"type": "geojson", "data": EMPTY, "tolerance": 0},
                        "trail-live": {"type": "geojson", "data": EMPTY, "tolerance": 0}},
            "layers": layers}


os.makedirs(OUT, exist_ok=True)
for n, c in (("day", DAY), ("night", NIGHT)):
    with open(os.path.join(OUT, f"style_{n}.json"), "w", encoding="utf-8") as f:
        json.dump(style(c), f, ensure_ascii=False, separators=(",", ":"))
        f.write("\n")

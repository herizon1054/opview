#!/bin/bash
# 在模擬器跑 map_demo.dart，截圖印到 log（由 map-emulator.yml 呼叫）
PKG=org.dragonpilot.opview
shot() {
  adb exec-out screencap -p > "$1.png"
  convert "$1.png" -resize "$(case $1 in *split*) echo 900x;; *) echo 420x;; esac)" -quality 62 "$1.jpg"
  echo "SHOT $1 $(base64 -w0 "$1.jpg")"
}
adb install -r build/app/outputs/flutter-apk/app-profile.apk || exit 1
adb shell pm grant $PKG android.permission.ACCESS_FINE_LOCATION
adb shell pm grant $PKG android.permission.ACCESS_COARSE_LOCATION
adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS
adb logcat -c
adb shell am start -n $PKG/.MainActivity
wait_log() { for _ in $(seq 100); do adb logcat -d | grep -q "MAPDEMO $1" && return; sleep 2; done; echo "TIMEOUT $1"; }
sleep 20; shot 1_suggest
wait_log "download taiwan"; sleep 22; shot 2_taichung_day
wait_log "phase 2"; sleep 25; shot 3_hongkong_night
wait_log "phase 5"; sleep 14; shot 4_tokyo_suggest
adb shell am force-stop $PKG
adb shell cmd connectivity airplane-mode enable; sleep 4
adb logcat -c
adb shell am start -n $PKG/.MainActivity
sleep 28; shot 5_offline_night
wait_log "phase 4"; sleep 22; shot 6_offline_english
wait_log "phase 3"
adb emu geo fix 121.5170 25.0478
sleep 6; adb emu geo fix 121.5172 25.0479
sleep 14; shot 7_offline_real_gps
wait_log "phase 6"; sleep 38; shot 8_split_day
wait_log "phase 7"; sleep 38; shot 9_split_night
wait_log "phase 8"; sleep 28; shot A_split_full
wait_log "phase 9"; sleep 28; shot B_split_full_swapped
diag() { echo "DIAG $1 mapviews=$(adb shell dumpsys activity top | grep -c 'maplibre.*MapView') load=$(adb shell cat /proc/loadavg)"; adb shell top -b -n1 -H -m 14 -o %CPU,TID,CMD | tail -14; }
diag session2
adb shell am force-stop $PKG; sleep 3
adb shell am start -n $PKG/.MainActivity
sleep 35; diag full35; shot C_fresh_split_full
sleep 22; shot D_fresh_split_full57
wait_log "phase 9"; sleep 10; sleep 25; diag swap35; shot E_fresh_swapped
adb shell dumpsys gfxinfo $PKG | grep -i "janky\|percentile" | head -8
adb shell dumpsys meminfo $PKG | grep -i "TOTAL PSS\|Graphics\|Native Heap" | head -5
echo "=== log"; adb logcat -d | grep -iE "flutter|opview-map|Mbgl|maplibre|AndroidRuntime|FATAL" | grep -v "SHOT" | grep -v "EGLConfig\|Connectivity" | tail -90

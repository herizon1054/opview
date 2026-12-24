#!/bin/bash
# 在模擬器跑 map_demo.dart，截圖印到 log（由 map-emulator.yml 呼叫）
PKG=org.dragonpilot.opview
shot() {
  adb exec-out screencap -p > "$1.png"
  convert "$1.png" -resize 420x -quality 62 "$1.jpg"
  echo "SHOT $1 $(base64 -w0 "$1.jpg")"
}
adb install -r "$(find build/app/outputs -name '*x86_64*profile*.apk' -o -name 'app-profile.apk' | head -1)" || exit 1
adb shell pm grant $PKG android.permission.ACCESS_FINE_LOCATION
adb shell pm grant $PKG android.permission.ACCESS_COARSE_LOCATION
adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS
adb logcat -c
adb shell am start -n $PKG/.MainActivity
sleep 18; shot 1_need_download
for i in $(seq 60); do adb logcat -d | grep -q "MAPDEMO download" && break; sleep 3; done
sleep 25; shot 2_city_day
for i in $(seq 40); do adb logcat -d | grep -q "MAPDEMO phase 2" && break; sleep 3; done
sleep 22; shot 3_highway_night
adb shell am force-stop $PKG
adb shell cmd connectivity airplane-mode enable; sleep 4
adb shell ping -c1 -W2 8.8.8.8 | tail -2
adb shell am start -n $PKG/.MainActivity
sleep 30; shot 4_offline_city_night
for i in $(seq 40); do adb logcat -d | grep -q "MAPDEMO phase 3" && break; sleep 3; done
adb emu geo fix 121.5170 25.0478
sleep 6; adb emu geo fix 121.5172 25.0479
sleep 12; shot 5_offline_real_gps
adb shell dumpsys gfxinfo $PKG | grep -i "janky\|percentile" | head -8
adb shell dumpsys meminfo $PKG | grep -i "TOTAL PSS\|Graphics\|Native Heap" | head -5
echo "=== log"; adb logcat -d | grep -iE "flutter|opview-map|Mbgl|maplibre|AndroidRuntime|FATAL" | grep -v "SHOT" | tail -90

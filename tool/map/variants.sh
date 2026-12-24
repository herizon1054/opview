PKG=org.dragonpilot.opview
adb install -r build/app/outputs/flutter-apk/app-x86_64-profile.apk || adb install -r build/app/outputs/flutter-apk/app-profile.apk || exit 1
adb logcat -c; adb shell am start -n $PKG/.MainActivity
for v in full nooneway nopoi names nohalo poionly; do
  for i in $(seq 90); do adb logcat -d | grep -q "MAPVAR show $v" && break; sleep 1; done
  adb exec-out screencap -p > $v.png; convert $v.png -resize 300x -quality 60 $v.jpg; echo "SHOT $v $(base64 -w0 $v.jpg)"
done
adb logcat -d | grep -iE "MAPVAR|Mbgl|opview-map|FATAL" | tail -40

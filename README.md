<p align="center">
  <img src="assets/logo.png" width="128" alt="opview">
</p>

# opview

**繁體中文** | [English](#english)

在手機上即時顯示 [openpilot](https://github.com/commaai/openpilot) 的行車畫面：道路影像、預測路徑、車道線、前車與警示，並加上儀表介面、行車提醒和語音助理。支援 Android，介面有繁體中文與英文。

> 畫面與提醒僅供參考，駕駛責任仍在駕駛人。opview 不是 comma.ai 官方產品。

## 功能

- **行車畫面**：儀表介面、openpilot 原版介面、儀表介面＋資訊框，直向與橫向都能用。
- **橫向 HUD**：吉米、樣式1、樣式2、樣式3、混合（行車畫面和地圖並排，可左右交換）。
- **3D 道路畫面**：用手機辨識周圍車輛，畫成三線道 3D 模型（Android）。
- **離線地圖**：直向畫面下方顯示地圖，跟著車子移動，下載所在地區後不需要網路（Android）。目前有台灣、日本、韓國、香港、中國大陸、澳洲、紐西蘭、英國、西班牙、葡萄牙、加拿大（分省）、美國（分州）。地圖資料 © OpenStreetMap contributors。
- **行車提醒**：前車起步、綠燈起步、停等計時、近距離警示、巡航解除提示。提醒聲可選 Google 語音或提示音。
- **AI 語音助理**：語音截圖、錄影，查車速、天氣、所在道路，或打開 Google 地圖找附近地點。其他問題由 Gemini 回答，需自備免費金鑰。
- **離開 APP 時**：背景保留連線與提醒聲，也可顯示懸浮窗，看前車距離與停等狀態。
- **尋找愛車**：打 P 檔時自動記錄位置，用 Google 地圖標出。
- **車型選擇**：在主畫面讀取、設定 comma 的車型。
- **介面配色**：八種配色，質感與簡約兩種樣式。
- **App 更新**：直接在 App 內檢查並安裝新版。

## 語言

預設跟隨手機系統語言：中文系統顯示繁體中文，其他語言顯示英文。

要自己指定，點主畫面右上的地球按鈕，或到「顯示設定 → 語言、帳號與工具 → 介面語言」。切換後立即生效，語音與通知也會跟著換。

## 安裝

1. 從 [Releases](https://github.com/herizon1054/opview/releases) 下載 APK 並安裝（Android 5.0 以上）。
2. 手機和 comma 連到同一個 Wi-Fi，或讓 comma 連上手機熱點。
3. 在 comma 開啟 opview：sunnypilot 系是 `OpviewEnabled`，dragonpilot 系是 `dp_dev_opview`。
4. 打開 opview，找到 comma 後按「進入 opview」。車輛發動後就會出現畫面。

找不到 comma 時，可以在主畫面手動輸入 IP。

## comma 端需求

comma 要能從區網連到 `webrtcd`（port 5001）。車型選擇另外使用 port 5088。

要讓其他 openpilot 分支支援 opview，請看 **[移植說明](OPVIEW_PORTING_zh-TW.md)**，參考程式在 `docs/comma_reference/`。

## 建置

需要 Flutter 3.38.x。

```bash
flutter pub get
flutter analyze --no-fatal-infos
flutter test --exclude-tags golden
flutter build apk --release
```

也可以在 GitHub 的 Actions → CI → Run workflow 建置，APK 在該次執行的 Artifacts。

### 固定簽章

要能直接覆蓋安裝舊版，請在 Settings → Secrets and variables → Actions 設定：

| Secret | 內容 |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | keystore 檔案的 base64 |
| `ANDROID_KEYSTORE_PASSWORD` | keystore 密碼 |
| `ANDROID_KEY_ALIAS` | 金鑰別名 |
| `ANDROID_KEY_PASSWORD` | 金鑰密碼，與 keystore 密碼相同時可省略 |

沒有設定時，每次建置都用不同的臨時金鑰，安裝前要先移除舊版。

### 發佈新版

```bash
scripts/release.sh          # 修訂版號 +1；也可用 minor、major 或指定版號
```

腳本會更新版號、建立標籤並推送，GitHub Actions 再建立 Release。有設定固定簽章時，已安裝的 App 會收到更新。

## 授權

- **opview**：Copyright (c) 2026, Rick Lan（[eFiniLan/opview](https://github.com/eFiniLan/opview)）。限**非商業用途**，修改與散布須保留版權聲明，全文見 [LICENSE](LICENSE)。本專案的修改依同樣條款散布。
- **第三方元件**：openpilot、flutter_webrtc、LiteRT、EfficientDet 等，見 [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES) 與 `assets/licenses/`。

---

## English

opview shows [openpilot](https://github.com/commaai/openpilot)'s driving view live on your phone: road video, predicted path, lane lines, lead car and alerts, plus a dashboard, driving alerts and a voice assistant. It runs on Android, in English and Traditional Chinese.

> The display and alerts are for reference only. The driver is always responsible. opview is not an official comma.ai product.

### Features

- **Driving view:** dashboard, stock openpilot, or dashboard with an info box, in portrait and landscape.
- **Landscape HUD:** Jimmy, Style 1, Style 2, Style 3 and Split (camera and map side by side, sides can be swapped).
- **3D road view:** detects nearby vehicles on the phone and draws them on a three-lane 3D road (Android).
- **Offline map:** a map below the video in portrait that follows the car. Download your region once, no internet needed after that (Android). Available now: Taiwan, Japan, South Korea, Hong Kong, mainland China, Australia, New Zealand, the United Kingdom, Spain, Portugal, Canada (by province) and the United States (by state). Map data © OpenStreetMap contributors.
- **Driving alerts:** lead car moving, green light, stop timer, close-range warning and cruise disengaged, with Google voice or a tone.
- **AI voice assistant:** take screenshots, record, ask for speed, weather or the current road, or find nearby places in Google Maps. Gemini answers other questions with your own free API key.
- **Outside the app:** keeps the connection and alert sounds in the background, with an optional floating window.
- **More:** find my car, car model selection, color themes and in-app updates.

### Language

opview follows the phone's system language: Traditional Chinese on Chinese systems, English on all others. To choose one yourself, tap the globe on the home screen, or go to Display settings → Language & tools → Display language.

### Install

1. Download the APK from [Releases](https://github.com/herizon1054/opview/releases) (Android 5.0 or later).
2. Put the phone and the comma on the same Wi-Fi, or connect the comma to the phone's hotspot.
3. Turn on opview on the comma: `OpviewEnabled` on sunnypilot-based branches, `dp_dev_opview` on dragonpilot-based ones.
4. Open opview and tap "Enter opview" once it finds the comma.

To add opview support to another openpilot branch, see the [porting guide](OPVIEW_PORTING_zh-TW.md) (in Chinese) and the reference code in `docs/comma_reference/`.

### License

Copyright (c) 2026, Rick Lan ([eFiniLan/opview](https://github.com/eFiniLan/opview)). **Non-commercial use only**; keep the copyright notice when you modify or share it. See [LICENSE](LICENSE), [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES) and `assets/licenses/`.

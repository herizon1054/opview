package org.dragonpilot.opview

import android.app.Activity
import android.content.Context
import android.graphics.Color
import android.util.Log
import android.view.View
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import org.maplibre.android.MapLibre
import org.maplibre.android.camera.CameraPosition
import org.maplibre.android.camera.CameraUpdateFactory
import org.maplibre.android.geometry.LatLng
import org.maplibre.android.maps.MapLibreMap
import org.maplibre.android.maps.MapLibreMapOptions
import org.maplibre.android.maps.MapView
import org.maplibre.android.maps.Style
import org.maplibre.android.style.sources.GeoJsonSource

/**
 * 直向 opview 下方的離線地圖（MapLibre Native）。
 *
 * 地圖檔（PMTiles）、樣式、字型全部在手機裡，不連網路。
 * 只負責畫圖與移動鏡頭；定位、車頭朝上、日夜切換在 Dart（offline_map_view.dart）。
 * 車子箭頭由 Dart 疊在固定位置（畫面高度的 [CAR_Y]），地圖在底下移動。
 */
class OpviewMap private constructor(
    context: Context, messenger: BinaryMessenger, id: Int, args: Map<*, *>, private val lifecycle: Lifecycle?,
) : PlatformView, MethodChannel.MethodCallHandler, DefaultLifecycleObserver {

    companion object {
        private const val TAG = "opview-map"
        private const val VIEW_TYPE = "org.dragonpilot.opview/map"
        /** 每秒最多重畫次數：旁邊還有影像在解碼，不需要 60 */
        private const val MAX_FPS = 30
        /** 車子在地圖上的高度比例（和 Dart 的 mapCarY 相同） */
        private const val CAR_Y = .68

        fun register(engine: FlutterEngine, activity: Activity) {
            val messenger = engine.dartExecutor.binaryMessenger
            engine.platformViewsController.registry.registerViewFactory(VIEW_TYPE,
                object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
                    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
                        OpviewMap(activity, messenger, viewId, args as? Map<*, *> ?: emptyMap<Any, Any>(),
                            (activity as? LifecycleOwner)?.lifecycle)
                })
        }
    }

    private val channel = MethodChannel(messenger, "$VIEW_TYPE/$id")
    private val mapView: MapView
    private var map: MapLibreMap? = null
    private var style: String? = args["style"] as? String
    /** 最後一次的鏡頭（地圖還沒準備好、或高度改變時重套） */
    private var last: Map<*, *> = args
    /** 走過的路線（GeoJSON）：固定部分、最新一段；換日夜樣式後要重套 */
    private val trail = HashMap<String, String>()
    private var started = false
    private var resumed = false
    private var disposed = false

    init {
        MapLibre.getInstance(context.applicationContext)
        // 不管手機有沒有網路都照常載入（全部是本機檔案）
        MapLibre.setConnected(true)
        val options = MapLibreMapOptions()
            .textureMode(true)               // 和 Flutter 畫面合成
            .logoEnabled(false)
            .attributionEnabled(false)       // 資料來源由 Dart 顯示在角落
            .compassEnabled(false)
            .localIdeographFontFamily("sans-serif") // 中文用手機字型，不用附中文字型檔
            .foregroundLoadColor(Color.TRANSPARENT)
            .camera(position(args, null))
        mapView = MapView(context, options)
        mapView.onCreate(null)
        mapView.addOnDidFailLoadingMapListener { msg ->
            Log.w(TAG, "load failed: $msg")
            send("error", msg)
        }
        channel.setMethodCallHandler(this)
        mapView.getMapAsync { m ->
            if (disposed) return@getMapAsync
            map = m
            m.uiSettings.setAllGesturesEnabled(false)
            m.setMinZoomPreference(8.0)
            m.setMaxZoomPreference(19.0)
            mapView.setMaximumFps(MAX_FPS)
            style?.let { applyStyle(it) }
            move(last, 0)
        }
        // 高度改變（語音按鈕出現、全螢幕）：車子位置要重算
        mapView.addOnLayoutChangeListener { _, _, t, _, b, _, ot, _, ob ->
            if (b - t != ob - ot) mapView.post { if (!disposed) move(last, 0) }
        }
        if (lifecycle != null) lifecycle.addObserver(this) else { start(); resume() }
    }

    override fun getView(): View = mapView

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "camera" -> {
                val a = call.arguments as? Map<*, *>
                if (a != null) {
                    last = a
                    move(a, (a["ms"] as? Number)?.toInt() ?: 0)
                }
                result.success(null)
            }
            "style" -> {
                style = call.arguments as? String
                style?.let { applyStyle(it) }
                result.success(null)
            }
            "trail" -> {
                val a = call.arguments as? Map<*, *>
                for (k in arrayOf("trail", "trail-live")) (a?.get(k) as? String)?.let { trail[k] = it; applyTrail(k) }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun applyStyle(json: String) {
        map?.setStyle(Style.Builder().fromJson(json)) {
            if (!disposed) {
                trail.keys.forEach { applyTrail(it) }
                send("ready", null)
            }
        }
    }

    private fun applyTrail(id: String) {
        val s = map?.style ?: return // 樣式還在載入：載入完會重套
        if (s.isFullyLoaded) s.getSourceAs<GeoJsonSource>(id)?.setGeoJson(trail[id] ?: return)
    }

    private fun position(a: Map<*, *>, h: Int?): CameraPosition {
        fun d(k: String, or: Double) = (a[k] as? Number)?.toDouble() ?: or
        val b = CameraPosition.Builder().target(LatLng(d("lat", 23.7), d("lon", 120.95)))
            .zoom(d("zoom", 15.0)).bearing(d("bearing", 0.0)).tilt(0.0)
        // 上方留白 → 地圖中心（車子位置）往下移到 CAR_Y
        if (h != null && h > 0) b.padding(0.0, h * (2 * CAR_Y - 1), 0.0, 0.0)
        return b.build()
    }

    private fun move(a: Map<*, *>, ms: Int) {
        val m = map ?: return
        val u = CameraUpdateFactory.newCameraPosition(position(a, mapView.height))
        // 每秒一次定位：等速滑過去，看起來是連續移動
        if (ms > 0 && resumed) m.easeCamera(u, ms, false) else m.moveCamera(u)
    }

    private fun send(method: String, arg: Any?) {
        try { channel.invokeMethod(method, arg) } catch (_: Exception) {}
    }

    // ---- 生命週期：離開 App 就停止畫圖 ----
    private fun start() { if (!started) { started = true; mapView.onStart() } }
    private fun resume() { if (!resumed) { resumed = true; mapView.onResume() } }
    private fun pause() { if (resumed) { resumed = false; mapView.onPause() } }
    private fun stop() { if (started) { started = false; mapView.onStop() } }

    override fun onStart(owner: LifecycleOwner) = start()
    override fun onResume(owner: LifecycleOwner) = resume()
    override fun onPause(owner: LifecycleOwner) = pause()
    override fun onStop(owner: LifecycleOwner) = stop()

    override fun dispose() {
        if (disposed) return
        disposed = true
        lifecycle?.removeObserver(this)
        channel.setMethodCallHandler(null)
        map = null
        pause()
        stop()
        mapView.onDestroy()
    }
}

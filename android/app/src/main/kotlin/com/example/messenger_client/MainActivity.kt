package com.example.messenger_client

import android.Manifest
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// MainActivity + четыре MethodChannel:
// - tiho/notifications: requestPermission, show, getInitialChatId,
//   notificationTap (тап по уведомлению при уже запущенном приложении),
//   showCall/cancelCall (уведомление о входящем звонке), callAction
//   (кнопки «Отклонить»/«Завершить» из CallActionReceiver и «Принять» из
//   intent'а запуска) и getInitialCallAction (холодный старт по «Принять»);
// - tiho/background: start/stop foreground service (держит сокет в фоне);
// - tiho/call: startCallForeground/stopCallForeground — foreground service
//   активного звонка (тип microphone, Модуль 5); pinCallAudio/releaseCallAudio
//   — «закрепление» и отпускание аудио-менеджера flutter_webrtc (гонка
//   AudioSwitchManager.stop() при быстром перезвоне); requestCallPermissions —
//   RECORD_AUDIO + BLUETOOTH_CONNECT до getUserMedia; startCallSound/
//   stopCallSound — гудок исходящего и рингтон входящего (TihoCallSounds);
//   hasExternalAudioRoute — подключены ли наушники/Bluetooth (дефолт громкой
//   связи видеозвонка, см. TihoCallAudio.hasExternalRoute);
//   enableProximityLock/disableProximityLock — датчик приближения (экран гаснет
//   у уха, см. TihoProximityLock);
// - tiho/battery: статус оптимизации батареи, системный диалог её отключения
//   и OEM-страница «Автозапуск» (без этого HyperOS/MIUI морозят FGS в фоне).
class MainActivity : FlutterActivity() {
    private var notificationsChannel: MethodChannel? = null

    // chatId из intent запуска (тап по уведомлению на холодном старте).
    private var initialChatId: String? = null

    // Действие кнопки «Принять» из intent запуска (холодный старт по
    // уведомлению о входящем звонке): отдаётся один раз через
    // getInitialCallAction.
    private var initialCallAction: Map<String, String>? = null

    // Ожидающий ответ на requestPermission: системный диалог асинхронный.
    private var permissionResult: MethodChannel.Result? = null

    // Ожидающий ответ на requestCallPermissions (разрешения звонка:
    // RECORD_AUDIO + BLUETOOTH_CONNECT) — диалог тоже асинхронный.
    private var callPermissionResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Холодный старт по тапу на уведомление: MainActivity запущена с
        // extra chatId. Отдадим его Dart-стороне через getInitialChatId.
        initialChatId = intent?.getStringExtra(TihoNotifications.EXTRA_CHAT_ID)
        // Холодный старт по кнопке «Принять» уведомления о звонке.
        initialCallAction = readCallAction(intent)
        TihoNotifications.ensureChannels(this)
    }

    override fun onDestroy() {
        // Колбэк кнопок уведомления о звонке ссылается на эту activity:
        // при пересоздании его переустановит новый configureFlutterEngine.
        TihoNotifications.onCallAction = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        notificationsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "tiho/notifications",
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestPermission" -> requestNotificationPermission(result)
                    "show" -> {
                        val title = call.argument<String>("title")
                        val body = call.argument<String>("body")
                        val chatId = call.argument<String>("chatId") ?: ""
                        // Путь к файлу аватарки отправителя/группы (может не быть).
                        val avatarPath = call.argument<String>("avatarPath")
                        if (title == null || body == null) {
                            result.error("bad_args", "title and body are required", null)
                        } else {
                            TihoNotifications.showMessage(
                                this@MainActivity,
                                title,
                                body,
                                chatId,
                                avatarPath,
                            )
                            result.success(null)
                        }
                    }
                    "getInitialChatId" -> {
                        // Отдаём один раз: повторный запрос вернёт null.
                        val id = initialChatId
                        initialChatId = null
                        result.success(id)
                    }
                    "getInitialCallAction" -> {
                        // Кнопка «Принять» на холодном старте: action + callId.
                        // Отдаём один раз (аналогично getInitialChatId).
                        val action = initialCallAction
                        initialCallAction = null
                        result.success(action)
                    }
                    "showCall" -> {
                        // Входящий звонок (Модуль 4): уведомление с кнопками.
                        val callId = call.argument<String>("callId") ?: ""
                        val peerName = call.argument<String>("peerName") ?: ""
                        val avatarPath = call.argument<String>("avatarPath")
                        val video = call.argument<Boolean>("video") ?: false
                        if (callId.isEmpty()) {
                            result.error("bad_args", "callId is required", null)
                        } else {
                            TihoNotifications.showCall(
                                this@MainActivity,
                                callId,
                                peerName,
                                avatarPath,
                                video,
                            )
                            result.success(null)
                        }
                    }
                    "cancelCall" -> {
                        // Звонок принят/отклонён/завершён — убираем уведомление.
                        val callId = call.argument<String>("callId") ?: ""
                        if (callId.isNotEmpty()) {
                            TihoNotifications.cancelCall(this@MainActivity, callId)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // Кнопки «Принять»/«Отклонить» уведомления о звонке приходят из
        // CallActionReceiver — передаём действие в Dart (callAction).
        TihoNotifications.onCallAction = { action, callId ->
            runOnUiThread {
                notificationsChannel?.invokeMethod(
                    "callAction",
                    mapOf("action" to action, "callId" to callId),
                )
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "tiho/background",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    startBackgroundService()
                    result.success(null)
                }
                "stop" -> {
                    stopBackgroundService()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        // Активный звонок (Модуль 5): foreground service типа microphone
        // с постоянным уведомлением «Активный звонок · {имя}».
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "tiho/call",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "startCallForeground" -> {
                    val callId = call.argument<String>("callId") ?: ""
                    val peerName = call.argument<String>("peerName") ?: ""
                    val video = call.argument<Boolean>("video") ?: false
                    if (callId.isEmpty()) {
                        result.error("bad_args", "callId is required", null)
                    } else {
                        TihoCallService.start(this, callId, peerName, video)
                        result.success(null)
                    }
                }
                "stopCallForeground" -> {
                    TihoCallService.stop(this)
                    result.success(null)
                }
                // Закрепление аудио за звонком: переактивация
                // AudioSwitchManager + маршрут (см. TihoCallAudio).
                "pinCallAudio" -> {
                    val speakerOn = call.argument<Boolean>("speakerOn") ?: false
                    result.success(TihoCallAudio.pin(speakerOn))
                }
                // Звонок завершён — отпускаем аудио-менеджер (фокус/режим/маршрут).
                "releaseCallAudio" -> {
                    TihoCallAudio.release()
                    result.success(null)
                }
                // Подключены ли наушники/внешний маршрут вывода (проводные,
                // Bluetooth, USB, слуховой аппарат, BLE): видеозвонок включает
                // громкую связь по умолчанию только без них.
                "hasExternalAudioRoute" -> {
                    result.success(TihoCallAudio.hasExternalRoute(this))
                }
                // RECORD_AUDIO (+ BLUETOOTH_CONNECT на Android 12+) — до
                // getUserMedia, чтобы ADM/PeerConnection не поднимались раньше
                // разрешения на микрофон.
                "requestCallPermissions" -> requestCallPermissions(result)
                // Звуковые сигналы звонка: гудок исходящего (`dial`) и рингтон
                // входящего (`ring`). Нативный MediaPlayer, аудиофокус WebRTC
                // не трогает (см. TihoCallSounds).
                "startCallSound" -> {
                    val kind = call.argument<String>("kind") ?: ""
                    TihoCallSounds.start(this, kind)
                    result.success(null)
                }
                "stopCallSound" -> {
                    TihoCallSounds.stop()
                    result.success(null)
                }
                // Датчик приближения во время разговора: экран гаснет у уха
                // (PROXIMITY_SCREEN_OFF_WAKE_LOCK, см. TihoProximityLock).
                // Держим только в connected и не на громкой связи; при
                // наушниках/Bluetooth нативная сторона wakelock не берёт.
                "enableProximityLock" -> {
                    TihoProximityLock.enable(this)
                    result.success(null)
                }
                "disableProximityLock" -> {
                    TihoProximityLock.disable()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        // Оптимизация батареи и OEM-«Автозапуск»: без отключённой оптимизации
        // прошивки вроде HyperOS/MIUI морозят foreground service и сообщения
        // в фоне не приходят.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "tiho/battery",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "isIgnoringBatteryOptimizations" -> {
                    result.success(isIgnoringBatteryOptimizations())
                }
                "requestDisableBatteryOptimization" -> {
                    result.success(requestDisableBatteryOptimization())
                }
                "openAutoStartSettings" -> {
                    result.success(openAutoStartSettings())
                }
                else -> result.notImplemented()
            }
        }
    }

    // Исключено ли приложение из оптимизации батареи (true — система не
    // ограничивает фоновую работу).
    private fun isIgnoringBatteryOptimizations(): Boolean {
        val pm = getSystemService(PowerManager::class.java) ?: return false
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    // Системный диалог «Отключить оптимизацию батареи?». Возвращает true,
    // если диалог (или список настроек оптимизации) удалось открыть.
    private fun requestDisableBatteryOptimization(): Boolean {
        if (isIgnoringBatteryOptimizations()) return true
        try {
            val intent = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName"),
            )
            startActivity(intent)
            return true
        } catch (e: Exception) {
            Log.w("Tiho", "requestIgnoreBatteryOptimizations failed: ${e.javaClass.simpleName}")
        }
        // Прошивка не поддержала диалог (или нет разрешения) — открываем
        // общий список «Оптимизация батареи»: приложение пользователь найдёт сам.
        return try {
            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            true
        } catch (e: Exception) {
            Log.w("Tiho", "battery optimization settings failed: ${e.javaClass.simpleName}")
            false
        }
    }

    // OEM-страница «Автозапуск» (Xiaomi/HyperOS, Huawei, Oppo, Vivo, Samsung
    // и др.). Если ни одна OEM-активность не открылась — фоллбек на страницу
    // приложения в системных настройках (там тоже есть «Батарея»/«Автозапуск»).
    private fun openAutoStartSettings(): Boolean {
        val components = listOf(
            // Xiaomi / HyperOS / MIUI.
            ComponentName(
                "com.miui.securitycenter",
                "com.miui.permcenter.autostart.AutoStartManagementActivity",
            ),
            // Huawei / Honor.
            ComponentName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            ),
            ComponentName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.optimize.process.ProtectActivity",
            ),
            // Oppo / Realme / ColorOS.
            ComponentName(
                "com.oppo.safe",
                "com.oppo.safe.permission.startup.StartupAppListActivity",
            ),
            ComponentName(
                "com.coloros.safecenter",
                "com.coloros.safecenter.permission.startup.StartupAppListActivity",
            ),
            // Vivo.
            ComponentName(
                "com.vivo.permissionmanager",
                "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
            ),
            // Samsung.
            ComponentName(
                "com.samsung.android.lool",
                "com.samsung.android.sm.ui.battery.BatteryActivity",
            ),
            // Asus.
            ComponentName(
                "com.asus.mobilemanager",
                "com.asus.mobilemanager.autostart.AutoStartActivity",
            ),
        )
        for (component in components) {
            try {
                // Проверяем именно запуском: resolveActivity на Android 11+
                // вернёт null для «невидимых» пакетов без <queries>.
                val intent = Intent().apply {
                    this.component = component
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(intent)
                return true
            } catch (e: Exception) {
                // Этой активности нет на прошивке — пробуем следующую.
            }
        }
        return try {
            startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName"),
                ),
            )
            true
        } catch (e: Exception) {
            Log.w("Tiho", "app details settings failed: ${e.javaClass.simpleName}")
            false
        }
    }

    // Тап по уведомлению, когда приложение уже запущено: activity поднимается
    // с extra chatId, launchMode=singleTop → приходит onNewIntent. Сюда же
    // приходит кнопка «Принять» уведомления о звонке (extra callAction).
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val callAction = readCallAction(intent)
        if (callAction != null) {
            notificationsChannel?.invokeMethod("callAction", callAction)
            return
        }
        val chatId = intent.getStringExtra(TihoNotifications.EXTRA_CHAT_ID) ?: return
        if (chatId.isEmpty()) return
        notificationsChannel?.invokeMethod("notificationTap", mapOf("chatId" to chatId))
    }

    // Действие кнопки «Принять» уведомления о звонке из intent'а: extra
    // `callId` + `callAction`. null — intent не про звонок (тап по чату и т.п.).
    private fun readCallAction(intent: Intent?): Map<String, String>? {
        val callId = intent?.getStringExtra(TihoNotifications.EXTRA_CALL_ID) ?: return null
        val action = intent.getStringExtra(TihoNotifications.EXTRA_CALL_ACTION) ?: return null
        if (callId.isEmpty() || action.isEmpty()) return null
        return mapOf("action" to action, "callId" to callId)
    }

    // Android 13+ требует явного разрешения POST_NOTIFICATIONS; на старых
    // версиях разрешение выдаётся при установке.
    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        // Диалог асинхронный — ответ отдаём в onRequestPermissionsResult.
        permissionResult = result
        @Suppress("DEPRECATION")
        requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQ_POST_NOTIFICATIONS,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_CALL_PERMISSIONS) {
            // Звонок решает только RECORD_AUDIO: без него нет микрофона.
            // Отказ в BLUETOOTH_CONNECT звонок не срывает — просто не будет
            // Bluetooth-гарнитуры в маршрутах вывода.
            val audioGranted = checkSelfPermission(
                Manifest.permission.RECORD_AUDIO,
            ) == PackageManager.PERMISSION_GRANTED
            callPermissionResult?.success(audioGranted)
            callPermissionResult = null
            return
        }
        if (requestCode != REQ_POST_NOTIFICATIONS) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        permissionResult?.success(granted)
        permissionResult = null
    }

    // Разрешения звонка (Android): RECORD_AUDIO — обязательно, BLUETOOTH_CONNECT
    // (Android 12+) — для Bluetooth-гарнитур (отказ звонок не ломает). Ответ —
    // выдан ли RECORD_AUDIO; если всё уже выдано, отвечаем сразу без диалога.
    private fun requestCallPermissions(result: MethodChannel.Result) {
        val needed = mutableListOf<String>()
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            needed.add(Manifest.permission.RECORD_AUDIO)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            needed.add(Manifest.permission.BLUETOOTH_CONNECT)
        }
        if (needed.isEmpty()) {
            result.success(true)
            return
        }
        // Один системный запрос за раз: если диалог звонка уже открыт
        // (двойной тап по «Принять»), отвечаем текущим состоянием разрешения.
        if (callPermissionResult != null) {
            result.success(
                checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
                    PackageManager.PERMISSION_GRANTED,
            )
            return
        }
        callPermissionResult = result
        requestPermissions(needed.toTypedArray(), REQ_CALL_PERMISSIONS)
    }

    private fun startBackgroundService() {
        val intent = Intent(this, TihoForegroundService::class.java)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        } catch (e: Exception) {
            // Android 12+ может запретить старт FGS из фона
            // (ForegroundServiceStartNotAllowedException) — не роняем
            // приложение: при следующем входе/открытии сервис поднимется.
            Log.w("Tiho", "startBackgroundService failed: ${e.javaClass.simpleName}")
        }
    }

    private fun stopBackgroundService() {
        try {
            stopService(Intent(this, TihoForegroundService::class.java))
        } catch (e: Exception) {
            Log.w("Tiho", "stopBackgroundService failed: ${e.javaClass.simpleName}")
        }
    }

    companion object {
        private const val REQ_POST_NOTIFICATIONS = 1001
        private const val REQ_CALL_PERMISSIONS = 1002
    }
}


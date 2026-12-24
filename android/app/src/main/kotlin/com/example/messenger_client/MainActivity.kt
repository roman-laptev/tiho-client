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

// MainActivity + три MethodChannel:
// - tiho/notifications: requestPermission, show, getInitialChatId,
//   notificationTap (тап по уведомлению при уже запущенном приложении),
//   showCall/cancelCall (уведомление о входящем звонке) и callAction
//   (кнопки «Принять»/«Отклонить» из CallActionReceiver);
// - tiho/background: start/stop foreground service (держит сокет в фоне);
// - tiho/battery: статус оптимизации батареи, системный диалог её отключения
//   и OEM-страница «Автозапуск» (без этого HyperOS/MIUI морозят FGS в фоне).
class MainActivity : FlutterActivity() {
    private var notificationsChannel: MethodChannel? = null

    // chatId из intent запуска (тап по уведомлению на холодном старте).
    private var initialChatId: String? = null

    // Ожидающий ответ на requestPermission: системный диалог асинхронный.
    private var permissionResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Холодный старт по тапу на уведомление: MainActivity запущена с
        // extra chatId. Отдадим его Dart-стороне через getInitialChatId.
        initialChatId = intent?.getStringExtra(TihoNotifications.EXTRA_CHAT_ID)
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
                    "showCall" -> {
                        // Входящий звонок (Модуль 4): уведомление с кнопками.
                        val callId = call.argument<String>("callId") ?: ""
                        val peerName = call.argument<String>("peerName") ?: ""
                        val avatarPath = call.argument<String>("avatarPath")
                        if (callId.isEmpty()) {
                            result.error("bad_args", "callId is required", null)
                        } else {
                            TihoNotifications.showCall(
                                this@MainActivity,
                                callId,
                                peerName,
                                avatarPath,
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
    // с extra chatId, launchMode=singleTop → приходит onNewIntent.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val chatId = intent.getStringExtra(TihoNotifications.EXTRA_CHAT_ID) ?: return
        if (chatId.isEmpty()) return
        notificationsChannel?.invokeMethod("notificationTap", mapOf("chatId" to chatId))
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
        if (requestCode != REQ_POST_NOTIFICATIONS) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        permissionResult?.success(granted)
        permissionResult = null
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
    }
}


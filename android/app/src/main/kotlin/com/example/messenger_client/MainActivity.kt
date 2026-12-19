package com.example.messenger_client

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// MainActivity + два MethodChannel:
// - tiho/notifications: requestPermission, show, getInitialChatId,
//   notificationTap (тап по уведомлению при уже запущенном приложении);
// - tiho/background: start/stop foreground service (держит сокет в фоне).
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
                    else -> result.notImplemented()
                }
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


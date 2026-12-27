package com.example.messenger_client

import android.Manifest
import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.os.Build
import android.os.IBinder
import android.util.Log

// Foreground service активного звонка (Модуль 5).
//
// Тип `microphone` (видеозвонок — `microphone|camera`, docs/video/07): пока
// идёт разговор, микрофон (и камера) должны оставаться доступны,
// а процесс — не заморожен системой (в т.ч. когда приложение свёрнуто).
// Постоянное уведомление «Активный звонок · {имя}» с кнопкой «Завершить»:
// она уходит broadcast'ом в CallActionReceiver → `callAction("hangup")` в Dart
// (тот же путь, что у кнопок уведомления о входящем).
//
// Важно: Android 14+ запрещает старт FGS типа microphone из фона, поэтому
// сервис поднимается, только когда приложение на переднем плане (accept из
// уведомления о входящем открывает MainActivity).
class TihoCallService : Service() {
    override fun onCreate() {
        super.onCreate()
        TihoNotifications.ensureChannels(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        val callId = intent?.getStringExtra(TihoNotifications.EXTRA_CALL_ID).orEmpty()
        if (callId.isEmpty()) {
            // Сервис перезапущен системой без данных звонка — активного звонка
            // уже нет, показывать уведомление нельзя.
            stopSelf()
            return START_NOT_STICKY
        }
        val peerName = intent?.getStringExtra(EXTRA_PEER_NAME).orEmpty()
        val video = intent?.getBooleanExtra(EXTRA_VIDEO, false) ?: false
        startInForeground(callId, peerName, video)
        // Звонок не переживает смерть процесса: перезапуск «вслепую» не нужен.
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        @Suppress("DEPRECATION")
        stopForeground(true)
        // Страховка: активного звонка больше нет — датчик приближения
        // (PROXIMITY_SCREEN_OFF_WAKE_LOCK) отпускаем, даже если Dart не успел
        // вызвать disableProximityLock.
        TihoProximityLock.disable()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // Выводит сервис в foreground: аудиозвонок — тип microphone, видеозвонок —
    // camera|microphone (docs/video/07). На API 29+ тип задаётся явно, на
    // более старых — обычный startForeground.
    //
    // Тип camera на Android 14+ требует выданного разрешения CAMERA, иначе
    // startForeground бросает SecurityException: в этом случае (и при любой
    // другой ошибке) откатываемся на microphone — звук звонка не теряем.
    private fun startInForeground(callId: String, peerName: String, video: Boolean) {
        val notification = buildNotification(callId, peerName)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            try {
                startForeground(NOTIFICATION_ID, notification)
            } catch (e: Exception) {
                Log.w("Tiho", "call FGS start failed: ${e.javaClass.simpleName}")
                stopSelf()
            }
            return
        }
        if (video && hasCameraPermission()) {
            try {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA,
                )
                return
            } catch (e: Exception) {
                Log.w("Tiho", "call FGS camera type failed: ${e.javaClass.simpleName}")
            }
        }
        try {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            )
        } catch (e: Exception) {
            Log.w("Tiho", "call FGS start failed: ${e.javaClass.simpleName}")
            stopSelf()
        }
    }

    // Выдано ли разрешение CAMERA: без него FGS-тип camera запрещён.
    private fun hasCameraPermission(): Boolean =
        checkSelfPermission(Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED

    // Постоянное уведомление «Активный звонок · {имя}». Тап открывает
    // приложение (экран звонка — оверлей `CallOverlay`), кнопка «Завершить»
    // завершает звонок через Dart.
    private fun buildNotification(callId: String, peerName: String): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            putExtra(TihoNotifications.EXTRA_CALL_ID, callId)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(
            this,
            callId.hashCode(),
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val hangupIntent = Intent(this, CallActionReceiver::class.java).apply {
            action = TihoNotifications.ACTION_CALL_HANGUP
            putExtra(TihoNotifications.EXTRA_CALL_ID, callId)
        }
        val hangupPending = PendingIntent.getBroadcast(
            this,
            (TihoNotifications.ACTION_CALL_HANGUP + callId).hashCode(),
            hangupIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val hangupAction = Notification.Action.Builder(
            Icon.createWithResource(this, android.R.drawable.ic_menu_close_clear_cancel),
            "Завершить",
            hangupPending,
        ).build()

        val title = if (peerName.isEmpty()) {
            "Активный звонок"
        } else {
            "Активный звонок · $peerName"
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, TihoNotifications.CALL_ACTIVE_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setContentTitle(title)
            .setCategory(Notification.CATEGORY_CALL)
            .setOngoing(true)
            .setContentIntent(contentPending)
            .addAction(hangupAction)
            .build()
    }

    companion object {
        const val NOTIFICATION_ID = 1003
        const val EXTRA_PEER_NAME = "peerName"
        const val EXTRA_VIDEO = "video"
        const val ACTION_STOP = "com.example.messenger_client.STOP_CALL_SERVICE"

        // Поднимает сервис активного звонка ([video] — видеозвонок: тип
        // camera|microphone). Ошибку старта (например, запрет фонового старта
        // FGS типа microphone на Android 14+) логируем — звонок при этом
        // продолжается, просто без foreground-сервиса.
        fun start(context: Context, callId: String, peerName: String, video: Boolean = false) {
            val intent = Intent(context, TihoCallService::class.java).apply {
                putExtra(TihoNotifications.EXTRA_CALL_ID, callId)
                putExtra(EXTRA_PEER_NAME, peerName)
                putExtra(EXTRA_VIDEO, video)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                Log.w("Tiho", "call foreground service start failed: ${e.javaClass.simpleName}")
            }
        }

        // Останавливает сервис (звонок завершён/отклонён/оборвался).
        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, TihoCallService::class.java))
            } catch (e: Exception) {
                Log.w("Tiho", "call foreground service stop failed: ${e.javaClass.simpleName}")
            }
        }
    }
}

package com.example.messenger_client

import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder

// Foreground service: держит процесс и WebSocket живыми, пока приложение в
// фоне (собственные пуши без FCM). Android 8+ требует для фонового сервиса
// постоянное уведомление — показываем «тихое» (канал IMPORTANCE_LOW).
class TihoForegroundService : Service() {
    override fun onCreate() {
        super.onCreate()
        TihoNotifications.ensureChannels(this)
        startForeground(
            TihoNotifications.SERVICE_NOTIFICATION_ID,
            buildNotification(),
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        // Если система убьёт процесс, сервис перезапустится сам — и
        // приложение снова поднимет соединение после входа.
        return START_STICKY
    }

    // Пользователь смахнул приложение из недавних — сервис останавливаем,
    // чтобы не висеть в строке состояния без нужды: при следующем открытии
    // приложение поднимет его заново после auth_ok.
    override fun onTaskRemoved(rootIntent: Intent?) {
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        @Suppress("DEPRECATION")
        stopForeground(true)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // Постоянное тихое уведомление сервиса. Тап открывает приложение.
    private fun buildNotification(): Notification {
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pending = PendingIntent.getActivity(
            this,
            0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, TihoNotifications.SERVICE_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle("Тихий")
            .setContentText("Сообщения приходят в фоне")
            .setContentIntent(pending)
            .setOngoing(true)
            .build()
    }

    companion object {
        const val ACTION_STOP = "com.example.messenger_client.ACTION_STOP_BACKGROUND"
    }
}

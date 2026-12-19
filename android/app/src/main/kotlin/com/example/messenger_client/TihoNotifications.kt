package com.example.messenger_client

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.os.Build
import java.io.File

// Каналы уведомлений и показ системных уведомлений о сообщениях.
//
// Каналов два:
// - tiho_notifications (IMPORTANCE_HIGH) — новые сообщения в фоне;
// - tiho_background (IMPORTANCE_LOW) — постоянное тихое уведомление
//   foreground service, который держит WebSocket в фоне (без FCM).
object TihoNotifications {
    const val MESSAGES_CHANNEL_ID = "tiho_notifications"
    const val SERVICE_CHANNEL_ID = "tiho_background"
    const val EXTRA_CHAT_ID = "chatId"
    const val SERVICE_NOTIFICATION_ID = 1002

    // Регистрирует каналы уведомлений. Повторный вызов безопасен.
    fun ensureChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return

        // Сообщения: высокий приоритет (звук/вибрация/попап).
        if (manager.getNotificationChannel(MESSAGES_CHANNEL_ID) == null) {
            val channel = NotificationChannel(
                MESSAGES_CHANNEL_ID,
                "Сообщения",
                NotificationManager.IMPORTANCE_HIGH,
            )
            channel.description = "Новые сообщения в мессенджере"
            manager.createNotificationChannel(channel)
        }

        // Фоновая работа: минимальный приоритет, без звука и бейджа —
        // постоянное уведомление, обязательное для foreground service.
        if (manager.getNotificationChannel(SERVICE_CHANNEL_ID) == null) {
            val channel = NotificationChannel(
                SERVICE_CHANNEL_ID,
                "Фоновая работа",
                NotificationManager.IMPORTANCE_LOW,
            )
            channel.description = "Держит соединение, чтобы сообщения приходили в фоне"
            channel.setShowBadge(false)
            manager.createNotificationChannel(channel)
        }
    }

    // Показывает системное уведомление о новом сообщении. Тап открывает
    // MainActivity с extra `chatId` — клиент откроет этот чат.
    //
    // [avatarPath] — локальный файл аватарки отправителя (1:1) или группы
    // (кэш клиента `avatars/<version>.jpg`). Файла нет/не читается —
    // фоллбек: большая иконка уведомления = иконка приложения.
    fun showMessage(
        context: Context,
        title: String,
        body: String,
        chatId: String,
        avatarPath: String? = null,
    ) {
        ensureChannels(context)
        val manager = context.getSystemService(NotificationManager::class.java) ?: return

        val intent = Intent(context, MainActivity::class.java).apply {
            putExtra(EXTRA_CHAT_ID, chatId)
            // Если приложение уже открыто — переиспользуем activity
            // (launchMode=singleTop → onNewIntent), иначе создаём заново.
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        // requestCode — hash от chatId: у разных чатов разные PendingIntent,
        // чтобы тап по старому уведомлению открывал именно свой чат.
        val pending = PendingIntent.getActivity(
            context,
            chatId.hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        // Большая иконка: аватарка отправителя/группы; если её нет — иконка
        // приложения (фоллбек).
        val largeIcon = loadAvatar(avatarPath) ?: loadAppIcon(context)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, MESSAGES_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        if (largeIcon != null) builder.setLargeIcon(largeIcon)
        val notification = builder
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build()

        // id уведомления — тоже hash от chatId: новое сообщение того же чата
        // заменяет старое уведомление, сообщения разных чатов не затирают
        // друг друга.
        manager.notify(chatId.hashCode(), notification)
    }

    // Аватарка из файла кэша клиента (JPEG 512×512). null — пути нет,
    // файла нет или файл не декодируется (тогда сработает фоллбек).
    private fun loadAvatar(path: String?): Bitmap? {
        if (path.isNullOrEmpty()) return null
        return try {
            val file = File(path)
            if (!file.exists()) return null
            // Для уведомления хватает 256×256 (вдвое меньше) — экономим память.
            val opts = BitmapFactory.Options().apply { inSampleSize = 2 }
            BitmapFactory.decodeFile(file.absolutePath, opts)
        } catch (e: Exception) {
            null
        }
    }

    // Фоллбек большой иконки, когда аватарки нет: иконка приложения.
    // На API 26+ R.mipmap.ic_launcher — adaptive-icon (XML), который
    // BitmapFactory.decodeResource не декодирует (вернёт null). Поэтому
    // берём Drawable иконки приложения через PackageManager (он сам
    // собирает adaptive-слои) и рисуем его в Bitmap.
    private fun loadAppIcon(context: Context): Bitmap? {
        return try {
            val drawable = context.packageManager.getApplicationIcon(context.packageName)
            // 108dp — стандартный размер adaptive-иконки; для уведомления
            // система уменьшит её сама.
            val size = (108 * context.resources.displayMetrics.density).toInt()
            val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap)
            drawable.setBounds(0, 0, size, size)
            drawable.draw(canvas)
            bitmap
        } catch (e: Exception) {
            null
        }
    }
}

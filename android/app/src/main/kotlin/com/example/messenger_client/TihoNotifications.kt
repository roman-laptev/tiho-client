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
import android.graphics.drawable.Icon
import android.os.Build
import java.io.File

// Каналы уведомлений и показ системных уведомлений о сообщениях.
//
// Каналы:
// - tiho_notifications (IMPORTANCE_HIGH) — новые сообщения в фоне;
// - tiho_background (IMPORTANCE_LOW) — постоянное тихое уведомление
//   foreground service, который держит WebSocket в фоне (без FCM);
// - tiho_calls_v2 (IMPORTANCE_HIGH, без звука) — входящие звонки с кнопками;
//   звучит свой рингтон (TihoCallSounds: системный RingtoneManager, loop) —
//   прежний канал tiho_calls со звуком больше не используется;
// - tiho_call_active (IMPORTANCE_LOW) — постоянное уведомление активного
//   звонка (foreground service типа microphone, Модуль 5).
object TihoNotifications {
    const val MESSAGES_CHANNEL_ID = "tiho_notifications"
    const val SERVICE_CHANNEL_ID = "tiho_background"
    // v2: отдельный id, потому что звук уже созданного канала Android менять
    // не даёт (у пользователей канал tiho_calls остался со звуком).
    const val CALLS_CHANNEL_ID = "tiho_calls_v2"
    const val CALL_ACTIVE_CHANNEL_ID = "tiho_call_active"
    const val EXTRA_CHAT_ID = "chatId"
    const val EXTRA_CALL_ID = "callId"
    const val EXTRA_CALL_ACTION = "callAction"

    // Признак запуска MainActivity полноэкранным уведомлением о входящем
    // звонке (fullScreenIntent): по нему activity показывает экран звонка
    // поверх keyguard (см. MainActivity.applyCallLockScreenFlags).
    const val EXTRA_CALL_FULL_SCREEN = "callFullScreen"
    const val SERVICE_NOTIFICATION_ID = 1002

    // Действие кнопки «Принять» уведомления о звонке: кнопка открывает
    // приложение (PendingIntent.getActivity), а не шлёт broadcast — на Android
    // 14+ FGS типа microphone нельзя запустить из фона, поэтому accept должен
    // прийти в Dart уже на переднем плане.
    const val CALL_ACTION_ACCEPT = "accept"

    // Действия кнопок уведомлений (BroadcastReceiver → CallActionReceiver):
    // «Отклонить» у входящего звонка и «Завершить» у активного (Модуль 5).
    const val ACTION_CALL_REJECT = "com.example.messenger_client.CALL_REJECT"
    const val ACTION_CALL_HANGUP = "com.example.messenger_client.CALL_HANGUP"

    // Колбэк кнопок «Принять»/«Отклонить»/«Завершить»: MainActivity вешает сюда
    // отправку события в Dart (MethodChannel `tiho/notifications`, метод
    // `callAction`).
    var onCallAction: ((String, String) -> Unit)? = null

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

        // Входящие звонки: высокий приоритет (heads-up + вибрация), но БЕЗ
        // своего звука — звучит наш рингтон (TihoCallSounds: системный
        // RingtoneManager, loop, silent mode), иначе звук был бы двойным.
        if (manager.getNotificationChannel(CALLS_CHANNEL_ID) == null) {
            val channel = NotificationChannel(
                CALLS_CHANNEL_ID,
                "Входящие звонки",
                NotificationManager.IMPORTANCE_HIGH,
            )
            channel.description = "Входящие голосовые звонки (звук — рингтон звонка)"
            channel.setSound(null, null)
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

        // Активный звонок (Модуль 5): постоянное уведомление foreground service
        // типа microphone — тихое (звук разговора важнее, лишних сигналов не
        // нужно), без бейджа.
        if (manager.getNotificationChannel(CALL_ACTIVE_CHANNEL_ID) == null) {
            val channel = NotificationChannel(
                CALL_ACTIVE_CHANNEL_ID,
                "Активный звонок",
                NotificationManager.IMPORTANCE_LOW,
            )
            channel.description = "Держит микрофон и звонок, пока идёт разговор"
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

    // Разрешено ли полноэкранное уведомление (звонок на заблокированном
    // экране). До Android 14 разрешение USE_FULL_SCREEN_INTENT установочное —
    // всегда true. На Android 14+ пользователь может его не выдать
    // (NotificationManager.canUseFullScreenIntent); тогда false — вызывающий
    // код показывает обычное уведомление с кнопками «Принять»/«Отклонить».
    fun canUseFullScreenIntent(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return true
        return try {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager?.canUseFullScreenIntent() ?: false
        } catch (e: Exception) {
            false
        }
    }

    // Показывает уведомление о входящем звонке с кнопками «Принять» /
    // «Отклонить» (Модуль 4). Тап по уведомлению открывает приложение.
    //
    // «Принять» — PendingIntent.getActivity: открывает MainActivity с extra
    // `callId` + `callAction=accept` (приложение выходит на передний план, и
    // Dart поднимает FGS микрофона — с фона это запрещено на Android 14+).
    // «Отклонить» — PendingIntent.getBroadcast на CallActionReceiver: отменяет
    // уведомление и передаёт действие в Dart (MethodChannel `callAction`).
    //
    // Звонок на заблокированном экране: если полноэкранные уведомления
    // разрешены, ставим fullScreenIntent — система сама поднимает MainActivity
    // поверх keyguard, где уже рисуется экран звонка (CallOverlay). Не
    // разрешено — обычное уведомление с кнопками (fallback).
    @Suppress("DEPRECATION")
    fun showCall(
        context: Context,
        callId: String,
        peerName: String,
        avatarPath: String? = null,
        video: Boolean = false,
    ) {
        ensureChannels(context)
        val manager = context.getSystemService(NotificationManager::class.java) ?: return

        val intent = Intent(context, MainActivity::class.java).apply {
            putExtra(EXTRA_CALL_ID, callId)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(
            context,
            callId.hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        // «Принять» открывает приложение: MainActivity заберёт extra'ы
        // `callId` + `callAction=accept` и передаст их в Dart (`callAction`).
        val acceptIntent = Intent(context, MainActivity::class.java).apply {
            putExtra(EXTRA_CALL_ID, callId)
            putExtra(EXTRA_CALL_ACTION, CALL_ACTION_ACCEPT)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val acceptAction = Notification.Action.Builder(
            Icon.createWithResource(context, android.R.drawable.ic_menu_call),
            "Принять",
            PendingIntent.getActivity(
                context,
                (CALL_ACTION_ACCEPT + callId).hashCode(),
                acceptIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            ),
        ).build()
        val rejectAction = Notification.Action.Builder(
            Icon.createWithResource(context, android.R.drawable.ic_menu_close_clear_cancel),
            "Отклонить",
            callActionPending(context, callId, ACTION_CALL_REJECT),
        ).build()

        // Полноэкранное уведомление (звонок на заблокированном экране): система
        // сама поднимает MainActivity поверх keyguard. Работает только на
        // канале IMPORTANCE_HIGH (tiho_calls_v2) и только с разрешением
        // USE_FULL_SCREEN_INTENT; на Android 14+ пользователь мог его не дать —
        // тогда оставляем обычное уведомление с кнопками (fallback).
        val fullScreenPending = PendingIntent.getActivity(
            context,
            (EXTRA_CALL_FULL_SCREEN + callId).hashCode(),
            Intent(context, MainActivity::class.java).apply {
                putExtra(EXTRA_CALL_ID, callId)
                putExtra(EXTRA_CALL_FULL_SCREEN, true)
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_NEW_TASK
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val largeIcon = loadAvatar(avatarPath) ?: loadAppIcon(context)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, CALLS_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        if (largeIcon != null) builder.setLargeIcon(largeIcon)
        // Экран звонка поверх keyguard: показываем содержимое уведомления и на
        // заблокированном экране (VISIBILITY_PUBLIC) и просим систему поднять
        // activity (setFullScreenIntent). Приоритет HIGH — для Android 7 и ниже,
        // где каналов нет.
        builder.setVisibility(Notification.VISIBILITY_PUBLIC)
        @Suppress("DEPRECATION")
        builder.setPriority(Notification.PRIORITY_HIGH)
        if (canUseFullScreenIntent(context)) {
            builder.setFullScreenIntent(fullScreenPending, true)
        }
        val notification = builder
            .setSmallIcon(android.R.drawable.ic_menu_call)
            // Видеозвонок (docs/video/06, Модуль 4): свой заголовок.
            .setContentTitle(if (video) "Входящий видеозвонок" else "Входящий звонок")
            .setContentText("$peerName звонит")
            .setCategory(Notification.CATEGORY_CALL)
            // Висит, пока звонок не примут/отклонят (свайпом не убрать).
            .setOngoing(true)
            .setContentIntent(contentPending)
            .addAction(acceptAction)
            .addAction(rejectAction)
            .build()

        // id — hash от callId: уведомления разных звонков не затирают друг
        // друга, а повторный показ того же звонка подменяет уведомление.
        manager.notify(callId.hashCode(), notification)
    }

    // Убирает уведомление о входящем звонке (принят/отклонён/завершён).
    fun cancelCall(context: Context, callId: String) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        manager.cancel(callId.hashCode())
    }

    // PendingIntent кнопки-действия уведомления о звонке («Отклонить»).
    private fun callActionPending(
        context: Context,
        callId: String,
        action: String,
    ): PendingIntent {
        val intent = Intent(context, CallActionReceiver::class.java).apply {
            this.action = action
            putExtra(EXTRA_CALL_ID, callId)
        }
        // requestCode включает действие: у «Принять» и «Отклонить» одного
        // звонка разные PendingIntent (иначе перезаписали бы друг друга).
        return PendingIntent.getBroadcast(
            context,
            (action + callId).hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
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

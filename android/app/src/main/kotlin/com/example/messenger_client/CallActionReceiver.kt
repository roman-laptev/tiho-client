package com.example.messenger_client

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

// Кнопки «Принять» / «Отклонить» уведомления о входящем звонке (Модуль 4).
//
// Система запускает этот receiver по PendingIntent.getBroadcast из
// TihoNotifications.showCall: отменяем уведомление и передаём действие в
// Dart-сторону (MainActivity → MethodChannel `tiho/notifications`,
// метод `callAction`).
class CallActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val callId = intent?.getStringExtra(TihoNotifications.EXTRA_CALL_ID) ?: return
        val action = intent.action ?: return
        val name = when (action) {
            TihoNotifications.ACTION_CALL_ACCEPT -> "accept"
            TihoNotifications.ACTION_CALL_REJECT -> "reject"
            else -> return
        }
        TihoNotifications.cancelCall(context, callId)
        TihoNotifications.onCallAction?.invoke(name, callId)
    }
}

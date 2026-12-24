package com.example.messenger_client

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

// Кнопки уведомлений о звонке (Модуль 4 и Модуль 5):
// - «Отклонить» уведомления о входящем звонке (TihoNotifications.showCall);
// - «Завершить» уведомления активного звонка (TihoCallService).
//
// Система запускает этот receiver по PendingIntent.getBroadcast: для входящего
// звонка отменяем уведомление и передаём действие в Dart-сторону (MainActivity →
// MethodChannel `tiho/notifications`, метод `callAction`). Кнопка «Принять»
// сюда не попадает: она открывает приложение (PendingIntent.getActivity).
class CallActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val callId = intent?.getStringExtra(TihoNotifications.EXTRA_CALL_ID) ?: return
        val action = intent.action ?: return
        val name = when (action) {
            TihoNotifications.ACTION_CALL_REJECT -> "reject"
            TihoNotifications.ACTION_CALL_HANGUP -> "hangup"
            else -> return
        }
        // Уведомление о входящем звонке снимаем только при отклонении:
        // уведомление активного звонка живёт, пока звонок идёт (его убирает
        // остановка сервиса после завершения).
        if (name == "reject") TihoNotifications.cancelCall(context, callId)
        TihoNotifications.onCallAction?.invoke(name, callId)
    }
}

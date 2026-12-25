package com.example.messenger_client

import android.util.Log
import com.cloudwebrtc.webrtc.audio.AudioSwitchManager

// «Закрепление» аудио за звонком (Модуль 5, Android).
//
// flutter_webrtc держит один статический AudioSwitchManager на процесс:
// start() плагин зовёт только из getUserMedia и onAddTrack, а stop() — сам,
// когда закрыт последний PeerConnection (MethodCallHandlerImpl
// .peerConnectionDispose). Из Dart start() недоступен (Helper.ensureAudioSession
// — только iOS/macOS), поэтому звоним его отсюда: перед getUserMedia, после
// создания PeerConnection, после setRemoteDescription, при приходе удалённого
// трека, при смене микрофона/динамика — чтобы гонка stop() от прошлого звонка
// (оба вызова идут через handler.postAtFrontOfQueue) не оставила активный
// звонок без аудио: без фокуса, со сброшенным режимом и снятым маршрутом.
object TihoCallAudio {
    private const val TAG = "Tiho"

    // Переактивирует аудио-менеджер и повторно применяет маршрут вывода:
    // speakerOn=true — динамик; false — Bluetooth/проводные наушники → ухо
    // (enableSpeakerphone(false) сам выбирает BT → проводные → ухо).
    fun pin(speakerOn: Boolean): Boolean {
        val manager = AudioSwitchManager.instance ?: return false
        return try {
            // start() ставит задачу в начало очереди главного потока — она
            // выполнится раньше постановки маршрута ниже.
            manager.start()
            manager.enableSpeakerphone(speakerOn)
            true
        } catch (e: Throwable) {
            Log.w(TAG, "pinCallAudio failed: ${e.javaClass.simpleName}")
            false
        }
    }

    // Отпускает аудио-менеджер (звонок завершён): то же, что плагин делает при
    // dispose последнего PeerConnection — снять аудиофокус, вернуть режим и
    // маршрут. Нужно и для случая, когда PeerConnection не успел создаться
    // (например, не выдан RECORD_AUDIO): иначе аудиорежим остался бы
    // «звонковым».
    fun release() {
        val manager = AudioSwitchManager.instance ?: return
        try {
            manager.stop()
        } catch (e: Throwable) {
            Log.w(TAG, "releaseCallAudio failed: ${e.javaClass.simpleName}")
        }
    }
}

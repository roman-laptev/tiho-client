package com.example.messenger_client

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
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

    // Маршруты вывода «в наушники»: телефон не у уха, и видеозвонок не должен
    // перебивать их громкой связью. Значения — константы AudioDeviceInfo
    // (инлайнятся компилятором, поэтому безопасны и на API ниже, чем появился
    // тип).
    private val externalRoutes = setOf(
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
        AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_HEARING_AID,
        AudioDeviceInfo.TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_BLE_SPEAKER,
    )

    // Подключены ли наушники/внешний маршрут вывода (проводные, Bluetooth, USB,
    // слуховой аппарат, BLE). Нужно для дефолта громкой связи в видеозвонке:
    // наушники есть — маршрут не перебиваем. Ошибка запроса — false (считаем,
    // что наушников нет: для видео безопаснее громкая связь).
    fun hasExternalRoute(context: Context): Boolean {
        val app = context.applicationContext
        val am = app.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return false
        return try {
            am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
                it.type in externalRoutes
            }
        } catch (e: Throwable) {
            Log.w(TAG, "audio devices query failed: ${e.javaClass.simpleName}")
            false
        }
    }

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

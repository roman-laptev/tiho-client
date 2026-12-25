package com.example.messenger_client

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.net.Uri
import android.util.Log

// Звуковые сигналы звонка: гудок исходящего (`calling`) и рингтон входящего
// (`ringing`).
//
// Аудиофокус WebRTC не трогаем: requestAudioFocus не зовём, поэтому
// AudioSwitchManager плагина (MODE_IN_COMMUNICATION) продолжает работать, а
// сигнал микшируется системой.
// - ring: системный рингтон (RingtoneManager.TYPE_RINGTONE) с
//   USAGE_NOTIFICATION_RINGTONE — громкость звонка. Входящий звонок приходит до
//   создания PeerConnection, то есть WebRTC ещё не активен.
// - dial: короткий гудок из res/raw/dialtone.wav с USAGE_VOICE_COMMUNICATION —
//   идёт в разговорный маршрут (наушники/ухо/динамик), loop.
// Silent mode: RINGER_MODE_SILENT — не играем ничего; RINGER_MODE_VIBRATE —
// рингтон не играем (вибрацию даёт уведомление о входящем), гудок играем
// (звонит сам пользователь).
object TihoCallSounds {
    private const val TAG = "Tiho"
    const val KIND_DIAL = "dial"
    const val KIND_RING = "ring"

    // Текущий плеер и вид сигнала (null — тишина).
    private var player: MediaPlayer? = null
    private var playing: String? = null

    // Запускает сигнал [kind] (loop). Повторный вызов с тем же видом ничего не
    // делает; смена вида перезапускает плеер.
    @Synchronized
    fun start(context: Context, kind: String) {
        if (kind != KIND_DIAL && kind != KIND_RING) return
        if (playing == kind && player?.isPlaying == true) return
        stop()
        val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        val ringerMode = am?.ringerMode ?: AudioManager.RINGER_MODE_NORMAL
        // «Без звука»: не играем ничего. Вибрация: рингтон не играем.
        if (ringerMode == AudioManager.RINGER_MODE_SILENT) return
        if (kind == KIND_RING && ringerMode == AudioManager.RINGER_MODE_VIBRATE) return
        try {
            val attrs = AudioAttributes.Builder()
                .setUsage(
                    if (kind == KIND_RING) {
                        AudioAttributes.USAGE_NOTIFICATION_RINGTONE
                    } else {
                        AudioAttributes.USAGE_VOICE_COMMUNICATION
                    },
                )
                .setContentType(
                    if (kind == KIND_RING) {
                        AudioAttributes.CONTENT_TYPE_SONIFICATION
                    } else {
                        AudioAttributes.CONTENT_TYPE_SPEECH
                    },
                )
                .build()
            val mp = MediaPlayer()
            mp.setAudioAttributes(attrs)
            mp.setDataSource(context, sourceUri(context, kind))
            mp.isLooping = true
            mp.prepare()
            mp.start()
            player = mp
            playing = kind
        } catch (e: Throwable) {
            Log.w(TAG, "call sound start failed: ${e.javaClass.simpleName}")
            stop()
        }
    }

    // Останавливает сигнал и отпускает плеер (идемпотентно).
    @Synchronized
    fun stop() {
        val mp = player
        player = null
        playing = null
        if (mp == null) return
        try {
            mp.stop()
        } catch (_: Throwable) {
        }
        try {
            mp.release()
        } catch (_: Throwable) {
        }
    }

    // Источник сигнала: системный рингтон (ring) или гудок из res/raw (dial).
    private fun sourceUri(context: Context, kind: String): Uri =
        if (kind == KIND_RING) {
            RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        } else {
            Uri.parse("android.resource://${context.packageName}/${R.raw.dialtone}")
        }
}

package com.example.messenger_client

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log

// Датчик приближения во время разговора (Модуль 5, Android).
//
// PROXIMITY_SCREEN_OFF_WAKE_LOCK: пока идёт набор (calling) или звонок соединён
// (connected) и телефон у уха, система сама гасит экран (и не ловит тач щекой);
// убрали телефон от уха — экран вернулся.
//
// Wakelock НЕ держим (экран не гаснет):
// - громкая связь (speakerOn=true) — телефон не у уха;
// - разговор идёт в наушники/Bluetooth/USB-гарнитуру — тоже не у уха;
// - входящий звонок (ringing) — экран должен оставаться активным, чтобы было
//   видно, кто звонит, и можно было нажать «Принять»/«Отклонить».
// Маршрут меняется на лету (наушники подключили/отключили во время звонка),
// поэтому подписываемся на AudioManager.AudioDeviceCallback и пересчитываем
// состояние при каждом изменении списка устройств вывода.
//
// Управление — канал `tiho/call`: enableProximityLock (набор или звонок
// соединён и не громкая связь) / disableProximityLock (громкая связь, звонок
// завершён, dispose). Оба метода идемпотентны.
object TihoProximityLock {
    private const val TAG = "Tiho"

    // Имя wakelock'а в dumpsys power (системный отладочный вывод).
    private const val LOCK_TAG = "tiho:call-proximity"

    // Текущий wakelock (null — не держим / ещё не создавали).
    private var wakeLock: PowerManager.WakeLock? = null

    // Звонок соединён и разрешено гасить экран по датчику (enable/disable).
    private var active = false

    // Application-контекст (для AudioManager/PowerManager в колбэках).
    private var appContext: Context? = null

    // Подписка на изменение аудио-устройств вывода (подключение наушников).
    private var deviceCallback: AudioDeviceCallback? = null

    // Маршруты вывода, при которых телефон не у уха: экран не гасим.
    // Значения — константы AudioDeviceInfo (инлайнятся компилятором, поэтому
    // безопасны и на API ниже, чем появился тип).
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

    // Звонок соединён и не громкая связь: разрешаем датчик приближения.
    // Решение «держать ли wakelock» принимает refresh() — он же проверяет
    // наушники/Bluetooth.
    @Synchronized
    fun enable(context: Context) {
        val app = context.applicationContext
        appContext = app
        active = true
        registerDeviceCallback(app)
        refresh(app)
    }

    // Экран гасить больше нельзя (громкая связь, звонок завершён, dispose):
    // отпускаем wakelock и снимаем слежение за устройствами. Идемпотентно.
    @Synchronized
    fun disable() {
        active = false
        unregisterDeviceCallback()
        release()
    }

    // Пересчёт состояния: wakelock держим, только если звонок соединён,
    // не громкая связь и вывод не в наушники/Bluetooth.
    @Synchronized
    private fun refresh(app: Context) {
        if (!active) {
            release()
            return
        }
        val am = app.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        if (am == null || screenMustStayOn(am)) {
            release()
            return
        }
        acquire(app)
    }

    // Экран должен оставаться включённым: громкая связь или внешний вывод.
    private fun screenMustStayOn(am: AudioManager): Boolean {
        // Громкая связь: основную проверку делает Dart (disableProximityLock),
        // здесь — страховка от рассинхрона с AudioSwitchManager.
        @Suppress("DEPRECATION")
        if (am.isSpeakerphoneOn) return true
        return try {
            am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
                it.type in externalRoutes
            }
        } catch (e: Throwable) {
            Log.w(TAG, "audio devices query failed: ${e.javaClass.simpleName}")
            false
        }
    }

    // Берёт PROXIMITY_SCREEN_OFF_WAKE_LOCK (если ещё не взят).
    @SuppressLint("WakelockTimeout")
    private fun acquire(app: Context) {
        val lock = wakeLock
        if (lock?.isHeld == true) return
        val pm = app.getSystemService(Context.POWER_SERVICE) as? PowerManager
        if (pm == null) return
        try {
            val l = lock ?: pm.newWakeLock(
                PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK,
                LOCK_TAG,
            ).apply {
                // Без счётчика ссылок: повторный acquire/release не копит
                // состояние (release() идемпотентен).
                setReferenceCounted(false)
            }
            wakeLock = l
            l.acquire()
        } catch (e: Throwable) {
            Log.w(TAG, "proximity wake lock failed: ${e.javaClass.simpleName}")
        }
    }

    private fun release() {
        val lock = wakeLock
        if (lock == null) return
        // Помечаем свободным до release: если release бросит, следующий
        // acquire создаст новый wakelock.
        wakeLock = null
        try {
            if (lock.isHeld) lock.release()
        } catch (e: Throwable) {
            Log.w(TAG, "proximity wake lock release failed: ${e.javaClass.simpleName}")
        }
    }

    // Слежение за устройствами вывода: наушники могли подключить или
    // отключить уже во время звонка — пересчитываем сразу.
    private fun registerDeviceCallback(app: Context) {
        if (deviceCallback != null) return
        val am = app.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        val cb = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                onDevicesChanged()
            }

            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                onDevicesChanged()
            }
        }
        try {
            am.registerAudioDeviceCallback(cb, Handler(Looper.getMainLooper()))
            deviceCallback = cb
        } catch (e: Throwable) {
            Log.w(TAG, "audio device callback failed: ${e.javaClass.simpleName}")
        }
    }

    private fun unregisterDeviceCallback() {
        val cb = deviceCallback ?: return
        deviceCallback = null
        val app = appContext ?: return
        val am = app.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        try {
            am.unregisterAudioDeviceCallback(cb)
        } catch (_: Throwable) {
        }
    }

    @Synchronized
    private fun onDevicesChanged() {
        val app = appContext ?: return
        refresh(app)
    }
}

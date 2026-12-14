package ru.audio2txt.android

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.ServiceCompat
import java.io.FileOutputStream
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private fun Service.appIntent() = PendingIntent.getActivity(this,0,
    Intent(this,MainActivity::class.java),PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
private fun Service.action(code: Int, name: String, row: String? = null) =
    PendingIntent.getService(this,code,Intent(this,javaClass).setAction(name).putExtra("row",row),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
private fun Service.notifications(channel: String, title: String): NotificationManager =
    getSystemService(NotificationManager::class.java).apply {
        createNotificationChannel(NotificationChannel(channel,title,NotificationManager.IMPORTANCE_LOW))
    }

// Use the platform overload so an Android 15 mediaProcessing bit is passed
// through even with the AndroidX version used by older devices.
private fun Service.startTyped(id: Int, notice: Notification, kind: Int) {
    if (Build.VERSION.SDK_INT >= 29) startForeground(id,notice,kind)
    else startForeground(id,notice)
}

data class Take(val id: String, val dictated: Boolean, val paused: Boolean = false,
    val seconds: Double = 0.0, val level: Double = 0.0)
data class Work(val label: String, val row: String? = null, val percent: Int = -1)

/** AudioRecord is read and written in one IO coroutine. A pause stops the
 * physical input and keeps the file open. The timer reflects stored samples,
 * so it excludes pauses and any stalls in the microphone driver. */
class RecorderService : Service() {
    private val app get() = application as AudioApp
    private val channel = "record"
    private val notification = 170
    @Volatile private var paused = false
    @Volatile private var closing = false
    @Volatile private var recording: AudioRecord? = null
    private var task: Job? = null
    private var take: Take? = null
    private var lastUpdate = 0L

    override fun onBind(intent: Intent?): IBinder? = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val existing = take
        when (intent?.action) {
            "pause", "resume", "stop" -> {
                if (existing == null) stopSelf()
                else if (intent.getStringExtra("row") == null || intent.getStringExtra("row") == existing.id) {
                    if (intent.action == "stop") closing = true
                    else {
                        paused = intent.action == "pause"
                        lastUpdate = 0L
                    }
                    // Unblock a pending read when switching to pause or stop.
                    if (closing || paused) runCatching { recording?.stop() }
                    app.capture?.let {
                        if (!closing) app.setTake(it.copy(paused=paused, level=0.0))
                        display(app.capture ?: it)
                    }
                }
            }
            "start" -> if (existing == null) {
                val dictated = intent.getBooleanExtra("dictation",false)
                val row = Recording(if (dictated) "Диктовка" else "Запись на Android · " + app.dateTitle(),
                    file="audio.wav",localOwner=intent.getStringExtra("localOwner"))
                val first = Take(row.id,dictated)
                take = first
                try {
                    notifications(channel,"Запись Audio2TXT")
                    startTyped(notification,notice(first),ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
                    app.setTake(first)
                    record(row,first)
                } catch (_: SecurityException) {
                    app.message("Разрешите микрофон и начните запись из открытого приложения.")
                    done()
                }
            }
            else -> if (existing == null) stopSelf()
        }
        // Never start the microphone again automatically after process death.
        return START_NOT_STICKY
    }

    private fun notice(state: Take): Notification {
        val pause = if (state.paused) "Продолжить" else "Пауза"
        return Notification.Builder(this,channel).setSmallIcon(R.drawable.status)
            .setContentTitle(if (state.dictated) "Диктовка Audio2TXT" else "Запись Audio2TXT")
            .setContentText(if (closing) "Сохранение записи" else if (state.paused) "Пауза" else "Микрофон включён")
            .setContentIntent(appIntent()).setOngoing(true).setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setUsesChronometer(!state.paused && !closing)
            .setWhen(System.currentTimeMillis() - (state.seconds * 1000).toLong())
            .addAction(Notification.Action.Builder(null,pause,action(171,if (state.paused) "resume" else "pause",state.id)).build())
            .addAction(Notification.Action.Builder(null,"Стоп",action(172,"stop",state.id)).build())
            .build()
    }

    private fun display(state: Take) {
        getSystemService(NotificationManager::class.java).notify(notification,notice(state))
    }

    @SuppressLint("MissingPermission")
    private fun record(row: Recording, initial: Take) {
        task = app.scope.launch {
            var seconds = 0L
            var failure: String? = null
            try {
                seconds = withContext(Dispatchers.IO) {
                    val wake = getSystemService(PowerManager::class.java)
                        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK,"audio2txt:record")
                    // The lock spans only active recording. The same six-hour
                    // limit applies to the shared decoder on every client.
                    wake.acquire(21601000L)
                    val file = app.library.beginCapture(row)
                    try {
                        FileOutputStream(file).use { output ->
                            output.write(ByteArray(Wave.HEADER))
                            val min = AudioRecord.getMinBufferSize(Wave.RATE,AudioFormat.CHANNEL_IN_MONO,AudioFormat.ENCODING_PCM_16BIT)
                            val recorder = AudioRecord(MediaRecorder.AudioSource.MIC,Wave.RATE,
                                AudioFormat.CHANNEL_IN_MONO,AudioFormat.ENCODING_PCM_16BIT,maxOf(4096,min*2))
                            recording = recorder
                            val callback = if (Build.VERSION.SDK_INT >= 29) observeMicrophone(recorder) else null
                            try {
                                if (recorder.state != AudioRecord.STATE_INITIALIZED) throw IOException("Не удалось открыть микрофон.")
                                val samples = ShortArray(1024)
                                val bytes = ByteArray(samples.size * 2)
                                var written = 0L
                                var framesSinceSync = 0L
                                while (!closing && written < Wave.RATE * 21600L) {
                                    if (paused) {
                                        if (recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) recorder.stop()
                                        kotlinx.coroutines.delay(60)
                                        continue
                                    }
                                    if (recorder.recordingState != AudioRecord.RECORDSTATE_RECORDING) recorder.startRecording()
                                    val n = recorder.read(samples,0,samples.size,AudioRecord.READ_BLOCKING)
                                    if (closing || paused) continue
                                    if (n < 0) throw IOException("Android прервал доступ к микрофону.")
                                    var rms = 0.0
                                    for (i in 0 until n) {
                                        val sample = samples[i].toInt()
                                        rms += sample.toDouble()*sample
                                        bytes[2*i] = sample.toByte()
                                        bytes[2*i+1] = (sample shr 8).toByte()
                                    }
                                    output.write(bytes,0,n*2)
                                    written += n
                                    framesSinceSync += n
                                    if (framesSinceSync >= Wave.RATE*5) {
                                        output.fd.sync()
                                        framesSinceSync = 0
                                    }
                                    val state = initial.copy(seconds=written.toDouble()/Wave.RATE,
                                        level=(kotlin.math.sqrt(rms/maxOf(1,n))/12000).coerceIn(0.0,1.0))
                                    withContext(Dispatchers.Main.immediate) {
                                        if (!closing && !paused) {
                                            app.setTake(state)
                                            val now = android.os.SystemClock.elapsedRealtime()
                                            if (now-lastUpdate >= 1000) {
                                                display(state)
                                                lastUpdate = now
                                            }
                                        }
                                    }
                                }
                            } finally {
                                recording = null
                                if (Build.VERSION.SDK_INT >= 29 && callback != null)
                                    recorder.unregisterAudioRecordingCallback(callback)
                                runCatching { recorder.stop() }
                                recorder.release()
                            }
                            output.fd.sync()
                        }
                    } catch (e: Exception) {
                        if (e is CancellationException) throw e
                        failure = e.localizedMessage
                    } finally {
                        if (wake.isHeld) wake.release()
                    }
                    app.library.finishCapture(row)
                }
                if (seconds == 0L) app.message(failure ?: "Запись не содержит звука.")
                else {
                    if (failure != null) app.message("Сохранил записанную часть. " + failure)
                    app.captured(row.id,initial.dictated)
                }
            } catch (e: Exception) {
                if (e !is CancellationException) app.message(e.localizedMessage ?: "Не удалось сохранить запись.")
            } finally { done() }
        }
    }

    @android.annotation.TargetApi(29)
    private fun observeMicrophone(recorder: AudioRecord): AudioManager.AudioRecordingCallback {
        val callback = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
                // Android can silence a still-running recorder if a call
                // takes audio input. Pause the take at the last written
                // position. The user can resume when the input is free.
                if (recording !== recorder || paused || closing) return
                if (configs.any { it.clientAudioSessionId == recorder.audioSessionId && it.isClientSilenced }) {
                    paused = true
                    runCatching { recorder.stop() }
                    app.capture?.copy(paused=true,level=0.0)?.let {
                        app.setTake(it)
                        display(it)
                    }
                    app.message("Микрофон занят. Продолжите запись, когда он освободится.")
                }
            }
        }
        recorder.registerAudioRecordingCallback(mainExecutor,callback)
        return callback
    }

    private fun done() {
        take = null
        app.setTake(null)
        ServiceCompat.stopForeground(this,ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        closing = true
        // Leave the IO coroutine time to close and finalize a recoverable WAV.
        runCatching { recording?.stop() }
        super.onDestroy()
    }
}

/** A foreground operation accepted while the UI was visible. The same
 * token owns progress, cancellation and stopSelf across Activity rotation.
 * Stopping upload polling leaves its server ID intact for a later resume. */
class ProcessingService : Service() {
    private val app get() = application as AudioApp
    private val channel = "process"
    private val notification = 180
    private var token: String? = null
    private var task: Job? = null
    private var wake: PowerManager.WakeLock? = null
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "cancel") {
            if (intent.getStringExtra("row") == token) task?.cancel()
            if (task == null) stopSelf()
            return START_NOT_STICKY
        }
        val ticket = app.ticket
        if (ticket == null || intent?.getStringExtra("row") != ticket.id) {
            if (task == null) stopSelf()
            return START_NOT_STICKY
        }
        if (task != null) return START_NOT_STICKY
        token = ticket.id
        notifications(channel,"Обработка Audio2TXT")
        val type = if (Build.VERSION.SDK_INT >= 35 && ticket.inference)
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING else ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        try {
            startTyped(notification,notice(ticket.work),type)
        } catch (_: SecurityException) {
            app.complete(ticket)
            app.message("Android не разрешил фоновую обработку.")
            stopSelf()
            return START_NOT_STICKY
        }
        if (ticket.inference) wake = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK,"audio2txt:process").apply { acquire(21600000L) }
        task = app.scope.launch {
            try {
                ticket.run { label, percent ->
                    // This callback can originate from an IO or WebView
                    // thread. Capture the ticket so a late callback is ignored.
                    app.scope.launch {
                        if (app.ticket?.id == ticket.id) {
                            val current = Work(label,ticket.work.row,percent)
                            app.progress(current)
                            getSystemService(NotificationManager::class.java).notify(notification,notice(current))
                        }
                    }
                }
            } catch (e: Exception) {
                if (e !is CancellationException && !ticket.quiet)
                    app.message(e.localizedMessage ?: "Обработка прервалась.")
            } finally {
                wake?.takeIf { it.isHeld }?.release()
                ServiceCompat.stopForeground(this@ProcessingService,ServiceCompat.STOP_FOREGROUND_REMOVE)
                app.complete(ticket)
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }

    private fun notice(state: Work) = Notification.Builder(this,channel)
        .setSmallIcon(R.drawable.status).setContentTitle("Audio2TXT").setContentText(state.label)
        .setContentIntent(appIntent()).setOngoing(true).setOnlyAlertOnce(true)
        .setVisibility(Notification.VISIBILITY_PRIVATE)
        .setProgress(100,state.percent.coerceIn(0,100),state.percent < 0)
        .addAction(Notification.Action.Builder(null,"Остановить",action(181,"cancel",token)).build()).build()

    override fun onTimeout(startId: Int, fgsType: Int) {
        task?.cancel()
        stopSelf()
    }

    override fun onDestroy() {
        task?.cancel()
        wake?.takeIf { it.isHeld }?.release()
        super.onDestroy()
    }
}

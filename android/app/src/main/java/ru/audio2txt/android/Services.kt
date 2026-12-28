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
import android.media.MediaRecorder
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.ServiceCompat
import java.io.FileOutputStream
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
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
    @Volatile private var playback: AudioRecord? = null
    private var projection: android.media.projection.MediaProjection? = null
    private var meeting = false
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
                    if (closing || paused) {
                        runCatching { recording?.stop() }
                        runCatching { playback?.stop() }
                    }
                    app.capture?.let {
                        if (!closing) app.setTake(it.copy(paused=paused, level=0.0))
                        display(app.capture ?: it)
                    }
                }
            }
            "start" -> if (existing == null) {
                @Suppress("DEPRECATION")
                val permission = intent.getParcelableExtra<Intent>("projection")
                meeting = permission != null && Build.VERSION.SDK_INT >= 29
                val row = Recording("Запись на Android · " + app.dateTitle(),
                    file=if (meeting) "meeting.wav" else "audio.wav",localOwner=intent.getStringExtra("localOwner"))
                val first = Take(row.id,false)
                take = first
                try {
                    notifications(channel,"Запись Audio2TXT")
                    val type = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                    if (permission != null && Build.VERSION.SDK_INT >= 29) {
                        // Сначала foreground с нужным типом и только затем
                        // погашение токена. Видеодисплей не создаётся.
                        startTyped(notification,notice(first),type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
                        projection = getSystemService(android.media.projection.MediaProjectionManager::class.java)
                            .getMediaProjection(android.app.Activity.RESULT_OK,permission)
                            ?: throw SecurityException()
                        projection?.registerCallback(object : android.media.projection.MediaProjection.Callback() {
                            override fun onStop() {
                                if (take?.id != first.id || closing) return
                                closing = true
                                runCatching { recording?.stop() }
                                runCatching { playback?.stop() }
                                app.message("Android остановил захват. Сохраняю записанную часть.")
                            }
                        },android.os.Handler(mainLooper))
                    } else startTyped(notification,notice(first),type)
                    app.setTake(first)
                    record(row,first)
                } catch (_: SecurityException) {
                    app.message(if (meeting) "Не удалось получить разрешение на захват звука." else "Разрешите микрофон и начните запись из открытого приложения.")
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
            .setContentText(if (closing) "Сохранение записи" else if (state.paused) "Пауза" else if (meeting) "Микрофон и звук приложений" else "Микрофон включён")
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

    @android.annotation.TargetApi(29)
    @SuppressLint("MissingPermission")
    private fun openPlayback(source: android.media.projection.MediaProjection, size: Int): AudioRecord {
        // Только доступные сторонним приложениям типы воспроизведения.
        // Android не отдаёт таким способом канал голосовой связи.
        val capture = android.media.AudioPlaybackCaptureConfiguration.Builder(source)
            .addMatchingUsage(android.media.AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(android.media.AudioAttributes.USAGE_GAME)
            .addMatchingUsage(android.media.AudioAttributes.USAGE_UNKNOWN).build()
        val format = AudioFormat.Builder().setSampleRate(Wave.RATE)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(AudioFormat.CHANNEL_IN_MONO).build()
        return AudioRecord.Builder().setAudioFormat(format).setBufferSizeInBytes(size)
            .setAudioPlaybackCaptureConfig(capture).build()
    }

    @SuppressLint("MissingPermission")
    private fun record(row: Recording, initial: Take) {
        task = app.scope.launch {
            var seconds = 0L
            var failure: String? = null
            var systemHeard = false
            var micHeard = false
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
                            output.write(Wave.header(0,meeting))
                            val min = AudioRecord.getMinBufferSize(Wave.RATE,AudioFormat.CHANNEL_IN_MONO,AudioFormat.ENCODING_PCM_16BIT)
                            val recorder = AudioRecord(MediaRecorder.AudioSource.MIC,Wave.RATE,
                                AudioFormat.CHANNEL_IN_MONO,AudioFormat.ENCODING_PCM_16BIT,maxOf(4096,min*2))
                            recording = recorder
                            val callback = if (Build.VERSION.SDK_INT >= 29) observeMicrophone(recorder) else null
                            try {
                                if (recorder.state != AudioRecord.STATE_INITIALIZED) throw IOException("Не удалось открыть микрофон.")
                                val second = if (Build.VERSION.SDK_INT >= 29)
                                    projection?.let { openPlayback(it,maxOf(8192,min*2)) } else null
                                playback = second
                                val samples = ShortArray(1024)
                                val remote = ShortArray(samples.size)
                                val stride = if (second != null) 4 else 2
                                val bytes = ByteArray(samples.size * stride)
                                var written = 0L
                                var framesSinceSync = 0L
                                while (!closing && written < Wave.RATE * 21600L) {
                                    if (paused) {
                                        if (recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) recorder.stop()
                                        if (second?.recordingState == AudioRecord.RECORDSTATE_RECORDING) second.stop()
                                        kotlinx.coroutines.delay(60)
                                        continue
                                    }
                                    if (recorder.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                                        second?.startRecording()
                                        recorder.startRecording()
                                    }
                                    val n = recorder.read(samples,0,samples.size,AudioRecord.READ_BLOCKING)
                                    if (closing || paused) continue
                                    if (n < 0) throw IOException("Android прервал доступ к микрофону.")
                                    // Запрашиваем столько же кадров, сколько получено
                                    // с микрофона. Пауза прерывает оба блокирующих чтения.
                                    val count = second?.read(remote,0,n,AudioRecord.READ_BLOCKING) ?: 0
                                    if (paused || closing) continue
                                    if (count < 0) throw IOException("Прервалась запись звука приложений.")
                                    var rms = 0.0
                                    for (i in 0 until n) {
                                        val sample = samples[i].toInt()
                                        rms += sample.toDouble()*sample
                                        val pos = stride*i
                                        bytes[pos] = sample.toByte()
                                        bytes[pos+1] = (sample shr 8).toByte()
                                        if (second != null) {
                                            val y = if (i < count) remote[i].toInt() else 0
                                            bytes[pos+2] = y.toByte()
                                            bytes[pos+3] = (y shr 8).toByte()
                                            rms += y.toDouble()*y
                                            systemHeard = systemHeard || y != 0
                                            micHeard = micHeard || sample != 0
                                        }
                                    }
                                    output.write(bytes,0,n*stride)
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
                                runCatching { playback?.stop() }
                                playback?.release()
                                playback = null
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
                    else if (meeting && !systemHeard && !micHeard) app.message("Обе дорожки без звука. Импортируйте запись встречи.")
                    else if (meeting && !systemHeard) app.message("Звук приложений недоступен. Сохранён только микрофон.")
                    else if (meeting && !micHeard) app.message("Микрофон без звука. Сохранён только звук приложений.")
                    app.update()
                }
            } catch (e: Exception) {
                if (e !is CancellationException) app.message(e.localizedMessage ?: "Не удалось сохранить запись.")
            } finally { done() }
        }
    }

    @android.annotation.TargetApi(29)
    private fun observeMicrophone(recorder: AudioRecord): AudioManager.AudioRecordingCallback {
        // Обычную запись можно продолжить с последней записанной позиции.
        // Обновление уведомления и экрана остаётся на главном потоке.
        return recorder.observeSilence(mainExecutor) {
            if (recording !== recorder || paused || closing) return@observeSilence
            if (meeting) {
                app.message("Микрофон занят. Продолжаю запись доступного звука приложений.")
                return@observeSilence
            }
            paused = true
            runCatching { recorder.stop() }
            app.capture?.copy(paused=true,level=0.0)?.let {
                app.setTake(it)
                display(it)
            }
            app.message("Микрофон занят. Продолжите запись, когда он освободится.")
        }
    }

    private fun done() {
        take = null
        projection?.stop()
        projection = null
        app.setTake(null)
        ServiceCompat.stopForeground(this,ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        closing = true
        // Leave the IO coroutine time to close and finalize a recoverable WAV.
        runCatching { recording?.stop() }
        runCatching { playback?.stop() }
        super.onDestroy()
    }
}

/** Несколько облачных расшифровок используют одну foreground-службу.
 * Отдельная корутина на запись не задерживает загрузку следующего файла
 * на время опроса первого. Уведомление живёт до конца последней задачи. */
class ProcessingService : Service() {
    private val app get() = application as AudioApp
    private val channel = "process"
    private val notification = 180
    private val tasks = mutableMapOf<String,Job>()
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val id = intent?.getStringExtra("row")
        val ticket = app.processing[id]
        if (intent?.action == "cancel" || ticket == null) {
            if (intent?.action == "cancel" && ticket != null) {
                app.stopped(ticket)
                tasks[id]?.cancel()
            }
            if (!app.processing.busy) stopSelf(startId)
            return START_NOT_STICKY
        }
        if (ticket.id in tasks) return START_NOT_STICKY
        notifications(channel,"Обработка Audio2TXT")
        val type = if (Build.VERSION.SDK_INT >= 35 && ticket.inference)
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING else ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        try {
            startTyped(notification,notice(ticket,tasks.size + 1),type)
        } catch (_: SecurityException) {
            app.processing.dropWaiting()
            app.complete(ticket)
            app.message("Android не разрешил фоновую обработку.")
            refreshNotification()
            return START_NOT_STICKY
        }
        runTicket(ticket)
        return START_NOT_STICKY
    }

    private fun runTicket(ticket: Ticket) {
        val wake = if (ticket.inference) getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK,"audio2txt:process").apply { acquire(21600000L) } else null
        // Регистрируем Job до старта. Даже синхронное завершение на
        // Main.immediate должно удалить её из таблицы в finally.
        val job = app.scope.launch(start=CoroutineStart.LAZY) {
            try {
                // Входим в try синхронно, чтобы даже немедленная отмена
                // до запуска движка гарантированно прошла через finally.
                kotlinx.coroutines.yield()
                ticket.run { label, percent ->
                    // Запоздалое событие от старого WebView или сети не
                    // должно обновлять повторную попытку той же записи.
                    app.scope.launch {
                        if (ticket.id in tasks) {
                            val wasDownload = ticket.work.modelDownload
                            ticket.work = ticket.work.copy(label=label,percent=percent,
                                modelDownload=wasDownload && percent != 100)
                            if (wasDownload && percent == 100 && app.changed == null &&
                                (Build.VERSION.SDK_INT < 33 || checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
                                android.content.pm.PackageManager.PERMISSION_GRANTED)) {
                                getSystemService(NotificationManager::class.java).notify(181,
                                    Notification.Builder(this@ProcessingService,channel)
                                        .setSmallIcon(R.drawable.status).setContentTitle("Audio2TXT")
                                        .setContentText("Локальные модели готовы").setAutoCancel(true)
                                        .setContentIntent(appIntent()).build())
                            }
                            app.update()
                            if (tasks.size == 1) refreshNotification()
                        }
                    }
                }
            } catch (e: Exception) {
                val owner = ticket.cloudAccount
                if (e !is CancellationException && !ticket.quiet && (owner == null || app.isCurrentAccount(owner))) {
                    val error = e.localizedMessage ?: "Обработка прервалась."
                    val title = ticket.work.row?.takeIf { it != app.selected }
                        ?.let { app.library.get(it)?.title }
                    app.message(if (title == null) error else "«$title». $error")
                }
            } finally {
                wake?.takeIf { it.isHeld }?.release()
                tasks.remove(ticket.id)
                // Следующая локальная задача остаётся в той же foreground-службе.
                // Запуск через очередь Looper исключает рекурсию при серии ошибок.
                val next = app.complete(ticket)
                if (next != null) runTicket(next)
                refreshNotification()
            }
        }
        tasks[ticket.id] = job
        job.start()
    }

    private fun refreshNotification() {
        // Между отправкой Intent и его обработкой служба ещё не знает
        // о следующей Job, но Application уже держит её в очереди.
        if (!app.processing.busy) {
            ServiceCompat.stopForeground(this,ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
        } else {
            val current = app.processing[tasks.keys.firstOrNull()] ?: return
            getSystemService(NotificationManager::class.java).notify(notification,notice(current,tasks.size))
        }
    }

    private fun notice(ticket: Ticket, count: Int): Notification {
        val state = ticket.work
        val builder = Notification.Builder(this,channel)
            .setSmallIcon(R.drawable.status).setContentTitle("Audio2TXT")
            .setContentIntent(appIntent()).setOngoing(true).setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
        // Групповое уведомление ведёт в список. Остановка конкретного
        // задания доступна из его карточки и не затрагивает остальные.
        if (count > 1) return builder.setContentText("Заданий в облаке: $count").setProgress(100,0,true).build()
        return builder.setContentText(state.label)
            .setProgress(100,state.percent.coerceIn(0,100),state.percent < 0)
            .addAction(Notification.Action.Builder(null,state.cancelLabel,
                action(ticket.id.hashCode(),"cancel",ticket.id)).build()).build()
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        app.processing.dropWaiting()
        tasks.values.toList().forEach { it.cancel() }
        stopSelf()
    }

    override fun onDestroy() {
        app.processing.dropWaiting()
        tasks.values.toList().forEach { it.cancel() }
        super.onDestroy()
    }
}

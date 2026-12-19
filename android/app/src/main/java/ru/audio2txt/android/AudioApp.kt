package ru.audio2txt.android

import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.media.AudioAttributes
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.net.Uri
import android.provider.OpenableColumns
import androidx.core.content.ContextCompat
import java.io.File
import java.io.IOException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.isActive
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** Состояние интерфейса и очереди живёт дольше Activity.
 * Библиотека сериализует изменения на диске для всех записей. */
class AudioApp : Application() {
    val scope = CoroutineScope(SupervisorJob()+Dispatchers.Main.immediate)
    val library by lazy { Library(File(noBackupFilesDir,"recordings")) }
    private val models by lazy { Models(File(noBackupFilesDir,"models")) }
    private val engine by lazy { LocalEngine(this,models) }
    private val api = Api()
    private val sync by lazy { Sync(library,api,UploadAudio(cacheDir,engine::extractAudio)) }
    private val vault by lazy { Vault(this) }
    private val prefs by lazy { getSharedPreferences("audio2txt",MODE_PRIVATE) }
    private val usage by lazy { UsageStatistics(
        { prefs.getLong("usageLastDay",0L) },
        { day -> prefs.edit().putLong("usageLastDay",day).apply() }
    ) }
    // Локальная настройка устройства доступна и гостю. В профиль и обмен
    // настроек аккаунта она не попадает. В отладочной сборке запросов нет.
    private val sendUsage get() = prefs.getBoolean("sendUsage",true)
    private fun reportUsage(event: UsageEvent) {
        if (!BuildConfig.DEBUG) usage.record(event,sendUsage)
    }
    private val dictionaries by lazy {
        DictionaryStore({ key -> prefs.getString(key,null) }) { fields ->
            val editor = prefs.edit()
            for ((key,value) in fields) editor.putString(key,value)
            editor.apply()
        }
    }

    // До обновления настройки были общими для всего приложения. Берём
    // их как стартовые значения отдельно для каждого профиля.
    private fun profileKey(id: String?) = if (id == null) "common" else "common.$id"
    private fun profile(id: String? = account?.id) = prefs.getString(profileKey(id),null)
        ?.let { CommonPreferences.read(JSONObject(it)) } ?: CommonPreferences(
            theme=prefs.getString("theme","system") ?: "system",
            exportSpeakers=prefs.getBoolean("speakerExport",true),
            exportTimes=prefs.getBoolean("timeExport",false))

    private var ready = false
    private var attaching = false
    private var inlineJob = false
    private var auto: Job? = null
    @Volatile private var account: Account? = null
    // Готовность возобновить задание показываем только после GET этого
    // аккаунта. При смене профиля его статус нельзя перенести в другой.
    private val readyJobs = mutableMapOf<String,String>()
    internal val processing = ProcessingQueue()
    private var dictation: String? = null
    private var pendingDictation: String? = null
    private var alert: String? = null
    private var nowPlaying: String? = null
    private var player: MediaPlayer? = null
    private var playback: Playback? = null
    private var playerTick: Job? = null
    var capture: Take? = null
        private set
    var changed: (() -> Unit)? = null
    var metered: (() -> Unit)? = null
    var selected: String? = null
        private set

    fun dateTitle(): String = SimpleDateFormat("d MMM, HH:mm",Locale.forLanguageTag("ru"))
        .format(Date())
    fun update() = changed?.invoke()
    fun message(text: String) { alert = text; update() }
    fun clearMessage() { alert = null; update() }
    fun clearDictation() { dictation = null; update() }
    fun setTake(state: Take?) {
        val previous = capture
        capture = state
        if (previous?.id != state?.id || previous?.paused != state?.paused) update()
        else metered?.invoke()
    }
    fun open(id: String?) {
        selected = id
        // Плеер принадлежит открытой карточке. Освобождаем его и во время
        // подготовки или перемотки. Поздние ответы от старого MediaPlayer
        // отсекаются по экземпляру в обработчиках onPrepared и onSeekComplete.
        if (nowPlaying != null && nowPlaying != id) stopPlayer() else update()
    }

    suspend fun initialize() {
        if (ready || attaching) return
        attaching = true
        try {
            val user = withContext(Dispatchers.IO) {
                library.load()
                // If Keystore invalidates an old key, the local library
                // still opens. The browser sign-in starts a fresh session.
                runCatching { vault.read("account")?.let(Account::read) }.getOrNull()
            }
            account = user?.takeIf { it.expires > System.currentTimeMillis() }
            account?.let { dictionaries.signIn(it.id) }
            ready = true
        } catch (e: Exception) {
            message(e.localizedMessage ?: "Не удалось открыть библиотеку.")
        } finally { attaching = false; update() }
    }

    private val retention get() = prefs.getInt("retention",365)
    private fun autoKey() = account?.let { "auto."+it.id }
    private fun autoEnabled() = autoKey()?.let { prefs.getBoolean(it,false) } == true
    val isDark get() = when (profile().theme) {
        "dark" -> true
        "light" -> false
        else -> resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    }
    private fun dictionary() = dictionaries.current(account?.id)

    fun setting(name: String, data: JSONObject) {
        when (name) {
            "dictationHints","dictationSpelling" -> dictionaries.edit(account?.id,name,data.getString("value"))
            "theme","textSize","diarize","speakerExport","timeExport" -> {
                val key = when (name) {
                    "speakerExport" -> "exportSpeakers"
                    "timeExport" -> "exportTimes"
                    else -> name
                }
                val next = profile().json().put(key,data.get("value"))
                prefs.edit().putString(profileKey(account?.id),next.toString()).apply()
            }
            "sendUsage" -> {
                val enabled = data.getBoolean("value")
                prefs.edit().putBoolean(name,enabled).apply()
                if (!enabled) usage.stop()
            }
            "retention" -> {
                prefs.edit().putInt(name,data.getInt("value")).apply()
                maintenance()
            }
            "auto" -> autoKey()?.let { prefs.edit().putBoolean(it,data.getBoolean("value")).apply(); foreground() }
        }
        update()
    }

    private fun maintenance() = scope.launch {
        if (!ready) return@launch
        try {
            val busy = processing.rows + setOfNotNull(nowPlaying)
            // While syncing a whole account, defer cleanup to its next
            // foreground visit so it cannot remove an audio file in use.
            if (processing.libraryBusy) return@launch
            withContext(Dispatchers.IO) { library.maintenance(retention,busy) }
            update()
        } catch (e: Exception) { if (e !is CancellationException) message(e.localizedMessage ?: "Не удалось очистить старые записи.") }
    }

    fun foreground() {
        reportUsage(UsageEvent.ACTIVE)
        // Инициализация библиотеки и вход могут завершиться, пока окно
        // свёрнуто. В таком случае запуск отложен до следующего onResume.
        if (!ready || changed == null) return
        maintenance()
        pendingDictation?.let { id ->
            if (!processing.busy) {
                pendingDictation = null
                transcribe(id,false,true)
            }
        }
        auto?.cancel()
        if (autoEnabled()) auto = scope.launch {
            // Первый запрос сразу при возврате. Синхронизация занимает
            // всю библиотеку, поэтому таймер не дублирует ручной обмен.
            while (true) {
                synchronize(quiet=true)
                delay(120000)
            }
        }
    }

    fun background() { auto?.cancel(); auto = null }
    internal fun complete(finished: Ticket) {
        processing.finish(finished)
        update()
    }

    private fun work(state: Work, inference: Boolean = false, quiet: Boolean = false,
                     cloudAccount: String? = null, run: suspend (Progress) -> Unit) {
        val next = Ticket(state,inference,quiet,cloudAccount,run)
        if (inlineJob || !processing.start(next)) {
            if (!quiet) message("Дождитесь окончания текущей операции.")
            return
        }
        try {
            ContextCompat.startForegroundService(this,Intent(this,ProcessingService::class.java).putExtra("row",next.id))
            update()
        } catch (e: RuntimeException) {
            complete(next)
            if (!quiet) message("Откройте Audio2TXT и повторите операцию.")
        }
    }
    fun cancelWork(id: String) {
        if (processing[id] == null) return
        startService(Intent(this,ProcessingService::class.java).setAction("cancel").putExtra("row",id))
    }

    fun row(id: String): Recording {
        check(ready) { "Библиотека ещё открывается." }
        return library.require(id).also { check(it.visible(account?.id)) { "Запись принадлежит другому аккаунту." } }
    }
    private fun active(id: String) = row(id).also { check(it.deleted == null) { "Запись в корзине." } }
    private fun requireIdle(id: String) {
        check(id !in processing.rows && !processing.libraryBusy) { "Дождитесь окончания обработки записи." }
    }

    private fun change(block: suspend () -> Unit) = scope.launch {
        try {
            withContext(Dispatchers.IO) { block() }
            update()
        } catch (e: Exception) { if (e !is CancellationException) message(e.localizedMessage ?: "Не удалось сохранить изменение.") }
    }

    fun rename(id: String, title: String) {
        active(id)
        val clean = title.trim()
        val owner = account?.id
        if (clean.isNotEmpty()) change { library.change(id) { it.copy(title=clean).mark(owner,"title") } }
    }
    fun trash(id: String) {
        active(id)
        requireIdle(id)
        if (nowPlaying == id) stopPlayer()
        val owner = account?.id
        change { library.change(id) { it.withTrashDate(owner, System.currentTimeMillis()) } }
        if (selected == id) open(null)
    }
    fun restore(id: String) {
        row(id)
        val owner = account?.id
        change { library.change(id) { it.withTrashDate(owner, null) } }
    }
    fun resolve(id: String, keepLocal: Boolean) {
        row(id)
        val owner = user().id
        change { library.change(id) { it.resolve(owner,keepLocal) } }
    }
    fun erase(id: String) {
        row(id)
        requireIdle(id)
        change { library.erase(id) }
    }

    fun record(dictate: Boolean) {
        check(ready) { "Библиотека ещё открывается." }
        if (dictate && !models.ready(false)) {
            message("Сначала скачайте локальные модели в настройках Audio2TXT.")
            return
        }
        if (capture != null) return
        stopPlayer()
        ContextCompat.startForegroundService(this,Intent(this,RecorderService::class.java)
            .setAction("start").putExtra("dictation",dictate).putExtra("localOwner",account?.id))
    }
    fun captureAction(action: String) {
        val current = capture ?: return
        startService(Intent(this,RecorderService::class.java).setAction(action).putExtra("row",current.id))
    }
    fun captured(id: String, dictated: Boolean) {
        update()
        if (!dictated || library.get(id)?.visible(account?.id) != true) return
        // Android may disallow a second foreground service when the
        // recording was stopped from the lock screen. Defer that case to
        // the next visible visit. The WAV itself was already committed.
        if (changed != null && !processing.busy) transcribe(id,false,true)
        else pendingDictation = id
    }

    suspend fun importFiles(sources: List<Uri>) {
        if (sources.isEmpty()) return
        if (inlineJob || processing.exclusive != null) { message("Дождитесь окончания текущей операции и повторите импорт."); return }
        inlineJob = true
        update()
        val owner = account?.id
        var imported = 0
        var issue: String? = null
        try {
            for (source in sources) {
                // URI grants are scoped to this import. A shared file is
                // copied into private storage while the grant is current.
                try {
                    val entry = withContext(Dispatchers.IO) { importFile(source,owner) }
                    imported++
                    open(entry.id)
                } catch (e: Exception) {
                    if (e is CancellationException) throw e
                    issue = e.localizedMessage ?: "Не удалось прочитать аудиофайл."
                }
            }
        } finally {
            inlineJob = false
            update()
            if (issue != null) message(if (imported == 0) issue else "Добавлено файлов: $imported. $issue")
        }
    }

    private fun importFile(source: Uri, owner: String?): Recording {
        check(source.scheme == "content") { "Выберите файл через системное меню Android." }
        val name = contentResolver.query(source,arrayOf(OpenableColumns.DISPLAY_NAME),null,null,null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "Аудиозапись"
        val extension = name.substringAfterLast('.',"").lowercase().takeIf { it.matches(Regex("[a-z0-9]{1,8}")) }
            ?: when (contentResolver.getType(source)) {
                "audio/mpeg" -> "mp3"
                "audio/ogg","application/ogg" -> "ogg"
                "audio/wav","audio/x-wav" -> "wav"
                "audio/aac" -> "aac"
                "video/webm","audio/webm" -> "webm"
                else -> "m4a"
            }
        val row = Recording(name.substringBeforeLast('.',name).ifBlank { "Аудиозапись" },file="original.$extension",localOwner=owner)
        val dir = library.folder(row.id).apply { mkdirs() }
        val output = checkNotNull(library.audio(row))
        try {
            val stream = contentResolver.openInputStream(source) ?: throw IOException("Файл больше недоступен.")
            stream.use { input -> output.outputStream().use { out -> input.copyTo(out); out.fd.sync() } }
            if (output.length() == 0L) throw IOException("Файл пуст.")
            // FFmpeg can decode media codecs Android's player does not know.
            // Import the original even when metadata or seeking is unavailable.
            val media = MediaMetadataRetriever()
            val duration = try {
                media.setDataSource(output.absolutePath)
                media.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            } catch (_: RuntimeException) { 0L }
            finally { media.release() }
            return row.copy(duration=duration).also(library::add)
        } catch (e: Exception) { dir.deleteRecursively(); throw e }
    }

    fun play(id: String, at: Int? = null) {
        playbackFor(id)?.play(at)
        metered?.invoke()
    }

    fun beginSeek(id: String) {
        // До первого запуска движение пальца не открывает файл.
        if (nowPlaying == id) playback?.beginSeek()
        metered?.invoke()
    }

    fun seek(id: String, position: Int?) {
        val session = if (position == null) playback?.takeIf { nowPlaying == id } else playbackFor(id)
        session?.finishSeek(position)
        metered?.invoke()
    }

    private fun playbackFor(id: String): Playback? {
        // Отпускание ползунка может прийти из WebView после команды «Назад».
        // Такое событие не должно заново открывать уже закрытый файл.
        if (selected != id) return null
        val file = library.audio(active(id)) ?: return null
        if (nowPlaying == id) return playback
        stopPlayer()
        val instance = MediaPlayer()
        val session = Playback(
            setPlaying = { if (it) instance.start() else instance.pause() },
            seekTo = { ms -> instance.seekTo(ms.coerceIn(0,instance.duration).toLong(), MediaPlayer.SEEK_CLOSEST) }
        )
        player = instance
        playback = session
        nowPlaying = id
        try {
            instance.setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            instance.setDataSource(file.absolutePath)
            instance.setOnPreparedListener {
                if (player !== it) return@setOnPreparedListener
                session.prepared()
                metered?.invoke()
            }
            instance.setOnSeekCompleteListener {
                if (player !== it) return@setOnSeekCompleteListener
                session.seekComplete()
                metered?.invoke()
            }
            instance.setOnCompletionListener {
                if (player !== it) return@setOnCompletionListener
                session.completed()
                metered?.invoke()
            }
            instance.setOnErrorListener { failed,_,_ ->
                if (player === failed) {
                    stopPlayer()
                    message("Не удалось воспроизвести файл. Попробуйте локальную расшифровку.")
                }
                true
            }
            instance.prepareAsync()
            playerTick = scope.launch {
                while (true) {
                    delay(250)
                    if (session.playing) metered?.invoke()
                }
            }
        } catch (e: Exception) { stopPlayer(); throw e }
        return session
    }
    private fun stopPlayer() {
        playerTick?.cancel()
        player?.release()
        player = null
        playback = null
        nowPlaying = null
        update()
    }

    fun getModels() = work(Work("Загрузка моделей",modelDownload=true)) { report ->
        withContext(Dispatchers.IO) { models.download(true,report) }
    }
    fun transcribe(id: String, speakers: Boolean, dictated: Boolean = false) {
        val item = active(id)
        val file = library.audio(item) ?: throw IOException("Аудиозапись недоступна на телефоне.")
        if (!models.ready(speakers)) {
            message("Сначала скачайте локальные модели в настройках Audio2TXT.")
            return
        }
        work(Work("Подготовка аудио",id,0),inference=true) { report ->
            // Повторная расшифровка берёт текущие настройки и аудио с нуля.
            // Уже сохранённый текст, включая ручные изменения, не служит входом словаря.
            val owner = account?.id
            val document = try {
                val result = engine.run(file,speakers,dictated,dictionary(),report)
                val document = result.document
                withContext(Dispatchers.IO) {
                    library.change(id) { it.copy(local=document,localEdited=false,duration=result.duration,
                        localOwner=if (it.owner == null) owner else it.localOwner,
                        saved=System.currentTimeMillis()).mark(owner,"document") }
                }
                document
            } catch (e: Exception) {
                // Отмена пользователем не является сбоем движка.
                if (e !is CancellationException && kotlinx.coroutines.currentCoroutineContext().isActive)
                    reportUsage(if (dictated) UsageEvent.DICTATION_ERROR else UsageEvent.TRANSCRIPT_ERROR)
                throw e
            }
            reportUsage(if (dictated) UsageEvent.DICTATION_OK else UsageEvent.TRANSCRIPT_OK)
            if (owner == account?.id) {
                if (dictated) dictation = document.cues.joinToString(" ") { it.text }
                open(id)
            }
        }
    }

    suspend fun beginLogin(): String {
        val pending = Login.pending()
        withContext(Dispatchers.IO) { vault.save("pending",pending) }
        return Login.browser(pending)
    }
    fun loginCallback(uri: Uri) {
        val reply = uri.buildUpon().clearQuery().fragment(null).build().toString()
        val state = uri.getQueryParameter("state")
        scope.launch {
            try {
                val user = withContext(Dispatchers.IO) {
                    val pending = vault.read("pending")
                    if (uri.fragment != null || !Login.matches(pending,reply,state)) return@withContext null
                    vault.save("pending",null)
                    if (uri.getQueryParameter("error") == "access_denied") return@withContext null
                    val code = uri.getQueryParameter("code") ?: throw IOException("Сайт не вернул код входа.")
                    api.exchange(checkNotNull(pending).getString("verifier"),code).also { vault.save("account",it.json()) }
                }
                if (user != null) {
                    val previous = account
                    if (account?.id != user.id) {
                        stopPlayer()
                        selected = null
                        readyJobs.clear()
                        dictation = null
                        pendingDictation = null
                    }
                    dictionaries.signIn(user.id)
                    account = user
                    foreground()
                    update()
                    // Новая сессия уже сохранена. Отзываем только прежнюю,
                    // без очистки хранилища, как при полном выходе.
                    if (previous != null && previous.bearer != user.bearer) withContext(Dispatchers.IO) {
                        try { api.revoke(previous) } catch (_: IOException) { }
                    }
                }
            } catch (e: Exception) { if (e !is CancellationException) message(e.localizedMessage ?: "Не удалось войти в Audio2TXT.") }
        }
    }
    fun logout() {
        val user = user()
        work(Work("Выход из кабинета")) {
            try { withContext(Dispatchers.IO) { api.revoke(user) } }
            finally {
                withContext(Dispatchers.IO) { vault.save("account",null); vault.save("pending",null) }
                stopPlayer()
                account = null
                dictation = null
                pendingDictation = null
                readyJobs.clear()
                selected = null
                background()
                update()
            }
        }
    }
    internal fun isCurrentAccount(id: String) = account?.id == id
    private fun user() = account ?: throw IOException("Войдите в Audio2TXT для работы с кабинетом.")
    fun editor(id: String): String {
        val remote = active(id).cloud(user().id) ?: throw IOException("Запись не сохранена в кабинете.")
        return "$ORIGIN/audio/editor/" + Uri.encode(remote.id)
    }
    fun synchronize(quiet: Boolean = false) {
        val user = user()
        work(Work("Синхронизация"),quiet=quiet) { report ->
            // Один и тот же обмен для жеста, кнопки и таймера. Настройки
            // обновляются даже на устройстве с пустой библиотекой.
            val id = user.id
            val sent = dictionaries.current(id)
            val base = dictionaries.base(id)
            val dictionaryResult = withContext(Dispatchers.IO) { api.synchronizeDictionary(user,sent,base) }
            dictionaryResult?.let { dictionaries.accept(id,sent,it) }
            val common = profile(id)
            val previous = prefs.getString("commonBase.$id",null)?.let { CommonPreferences.read(JSONObject(it)) }
            val profileResult = withContext(Dispatchers.IO) { api.synchronizePreferences(user,common,previous) }
            profileResult?.let { saved ->
                val fresh = profile(id).afterSync(common,saved)
                prefs.edit().putString(profileKey(id),fresh.json().toString())
                    .putString("commonBase.$id",saved.json().toString()).apply()
            }
            withContext(Dispatchers.IO) { sync.synchronize(user,report) }
            if (account?.id == id) {
                if (selected?.let { library.get(it)?.deleted } != null) open(null)
                if (library.items.any { it.cloud(id)?.conflicts?.isNotEmpty() == true })
                    message("Есть разные версии. Выберите нужную в записи или в корзине.")
                else if (!quiet && (dictionaryResult == null || profileResult == null))
                    message("Кабинет пока не поддерживает полную синхронизацию. Локальные изменения сохранены.")
                else if (!quiet) message("Синхронизация завершена.")
            }
        }
    }
    fun downloadAudio(id: String) {
        val user = user()
        val row = active(id)
        if (row.file != null || row.cloud(user.id)?.audio != true) return
        work(Work("Загрузка аудио",id)) { withContext(Dispatchers.IO) { sync.download(user,row) } }
    }
    fun cloud(id: String, speakers: Boolean) {
        val user = user()
        val row = active(id)
        val terms = dictionaries.current(user.id)
        val resume = readyJobs[id]?.takeIf { it == row.jobs[user.id] }
        work(Work("Проверка задания",id),cloudAccount=user.id) { report ->
            readyJobs.remove(id)
            val ready = withContext(Dispatchers.IO) {
                sync.transcribe(user,row,speakers,terms,resume,{ account === user },report)
            }
            if (ready != null && account === user) readyJobs[id] = ready
        }
    }

    fun exporter(id: String, preferCloud: Boolean): TranscriptExport {
        val row = active(id)
        val doc = row.readingText(account?.id,preferCloud) ?: throw IOException("Расшифровки пока нет.")
        val options = profile()
        return TranscriptExport(row.title,doc,options.exportSpeakers,options.exportTimes)
    }

    suspend fun prepareAudioExport(id: String): File {
        val row = active(id)
        val source = library.audio(row) ?: throw IOException("Аудиофайл этой записи больше недоступен.")
        val staged = withContext(Dispatchers.IO) {
            val root = File(cacheDir, "exports/audio")
            val cutoff = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
            // Some recipients read the granted URI after the chooser closes.
            // Purge only old staged audio, never the library or transcript exports.
            root.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }
            val dir = File(root, UUID.randomUUID().toString())
            val stem = exportFileStem(row.title, "Аудиозапись")
            val name = if (source.extension.isEmpty()) stem else "$stem.${source.extension}"
            try {
                // copyTo streams even a long WAV. The staged file is independent
                // of library retention while a picker or recipient still uses it.
                source.copyTo(File(dir, name))
            } catch (error: IOException) {
                dir.deleteRecursively()
                throw error
            }
        }
        // The user can sign out while the copy is running. An account-owned
        // download must still be visible before opening a system picker.
        if (!row.visible(account?.id)) {
            withContext(Dispatchers.IO) { staged.parentFile?.deleteRecursively() }
            throw IOException("Запись принадлежит другому аккаунту.")
        }
        return staged
    }

    /** Meter and position updates run several times a second. Only the
     * meter payload crosses the bridge on those ticks, even for long text. */
    fun meters(): JSONObject {
        val p = player?.takeIf { playback?.ready == true }
        return obj("take" to capture?.let {
            obj("id" to it.id,"dictation" to it.dictated,"paused" to it.paused,"seconds" to it.seconds,"level" to it.level)
        }, "player" to nowPlaying?.let {
            obj("id" to it,"position" to (playback?.target ?: p?.currentPosition ?: 0),
                "duration" to (p?.duration ?: 0),"playing" to (playback?.playing == true))
        })
    }

    fun snapshot(): JSONObject {
        val me = account
        val rows = library.items.filter { it.visible(me?.id) }
        val ticket = processing.exclusive
        val current = rows.firstOrNull { it.id==selected && it.deleted==null }
        val cloudJobs = processing.cloudProgress(me?.id)
        val metrics = meters()
        val dictionary = dictionary()
        val options = profile()
        return obj("ready" to ready,"rows" to JSONArray(rows.map { row ->
            row.view(me?.id,false)
        }),
            "selected" to current?.view(me?.id,true)?.apply {
                if (me != null && current.jobs[me.id]?.let { it == readyJobs[current.id] } == true)
                    put("readyToStart",true)
            },
            "take" to metrics.opt("take"),
            "work" to if (inlineJob) Work("Импорт файлов").json() else ticket?.work?.json(ticket.id),
            "cloudJobs" to JSONObject(cloudJobs),
            "player" to metrics.opt("player"),
            "alert" to alert, "dictation" to dictation,
            "dictationHints" to dictionary.hints, "dictationSpelling" to dictionary.spelling,
            "sendUsage" to sendUsage, "account" to me?.email,"auto" to autoEnabled(),"retention" to retention,
            "giga" to models.ready(false),"models" to models.ready(true),
            "theme" to options.theme,"dark" to isDark,"textSize" to options.textSize,"diarize" to options.diarize,
            "speakerExport" to options.exportSpeakers,"timeExport" to options.exportTimes)
    }
}

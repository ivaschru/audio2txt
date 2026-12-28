package ru.audio2txt.android

import android.Manifest
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.webkit.JavascriptInterface
import android.webkit.MimeTypeMap
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebView
import android.widget.Toast
import androidx.core.content.FileProvider
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File

class MainActivity : ComponentActivity() {
    private val app get() = application as AudioApp
    private lateinit var screen: WebView
    private var loaded = false
    private var resumeDictation = false
    private var includePlayback = false
    private val KEYBOARD_MIC = 7019
    private var editing: EditSession? = null
    private var editNumber = 0
    private data class PendingSave(val file: File, val audio: Boolean)
    private var pendingSave: PendingSave? = null
    private var preparingAudioExport = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        savedInstanceState?.getString("exportFile")?.let { path ->
            pendingSave = PendingSave(File(path), savedInstanceState.getBoolean("exportAudio"))
        }
        WindowCompat.setDecorFitsSystemWindows(window,false)
        installScreen()
        // Один и тот же обработчик принимает кнопку и жест «Назад».
        // Сначала даём редактору закрыть реплику или сохранить черновик.
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (!loaded) {
                    moveTaskToBack(true)
                    return
                }
                screen.evaluateJavascript("window.nativeBack()") { handled ->
                    if (handled != "true" && !isDestroyed) moveTaskToBack(true)
                }
            }
        })
        // Don't read the same share intent again on Activity recreation.
        val incoming = intent.takeIf { savedInstanceState == null }
        app.scope.launch {
            app.initialize()
            incoming?.let(::receive)
            app.foreground()
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        // The system can recreate this activity before the document picker
        // returns. Keep the staging path, independent of the selected row.
        pendingSave?.let { save ->
            outState.putString("exportFile", save.file.path)
            outState.putBoolean("exportAudio", save.audio)
        }
        super.onSaveInstanceState(outState)
    }

    private fun installScreen() {
        loaded = false
        screen = WebView(this)
        screen.localOnly(object : PackagedClient(this) {
            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                // Inference can exhaust an older WebView renderer. Rebuild
                // the main surface from Kotlin's retained state and library.
                view.destroy()
                if (!isFinishing && !isDestroyed) {
                    installScreen()
                    app.message("Android перезапустил экран. Записи сохранены.")
                }
                return true
            }
        })
        screen.isVerticalScrollBarEnabled = false
        screen.overScrollMode = android.view.View.OVER_SCROLL_NEVER
        screen.addJavascriptInterface(object {
            // Called by the asset page only. No account data or tokens are
            // returned directly to Javascript, only the library projection.
            @JavascriptInterface fun action(json: String) {
                app.scope.launch {
                    if (isDestroyed) return@launch
                    try { command(JSONObject(json)) }
                    catch (e: Exception) {
                        if (e !is CancellationException) app.message(e.localizedMessage ?: "Действие не выполнено.")
                    }
                }
            }
        },"NativeAudio")
        // WebView рисует страницу под собственным padding. Отступы
        // у контейнера действительно сокращают область движка на Android 15.
        val frame = android.widget.FrameLayout(this).apply { addView(screen) }
        ViewCompat.setOnApplyWindowInsetsListener(frame) { view, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val keyboard = insets.getInsets(WindowInsetsCompat.Type.ime())
            view.setPadding(bars.left,bars.top,bars.right,maxOf(bars.bottom,keyboard.bottom))
            insets
        }
        setContentView(frame)
        sendState()
        screen.loadUrl(UI_PAGE)
    }

    private fun sendState() {
        if (isDestroyed) return
        val dark = app.isDark
        screen.setBackgroundColor(Color.parseColor(if (dark) "#1C1C1E" else "#FCFAF7"))
        WindowCompat.getInsetsController(window,screen).apply {
            isAppearanceLightStatusBars = !dark
            isAppearanceLightNavigationBars = !dark
        }
        if (loaded) {
            val payload = JSONObject.quote(app.snapshot().toString()).replace("\u2028","\\u2028").replace("\u2029","\\u2029")
            screen.evaluateJavascript("window.updateNative(JSON.parse($payload))",null)
        }
    }

    private fun sendMeters() {
        if (loaded && !isDestroyed)
            screen.evaluateJavascript("window.updateMeters(" + app.meters().toString() + ")",null)
    }

    override fun onStart() {
        super.onStart()
        app.changed = ::sendState
        app.metered = ::sendMeters
    }
    override fun onResume() { super.onResume(); app.foreground(); sendState() }
    override fun onStop() {
        app.changed = null
        app.metered = null
        app.background()
        super.onStop()
    }

    override fun onDestroy() {
        screen.removeJavascriptInterface("NativeAudio")
        screen.destroy()
        super.onDestroy()
    }
    override fun onConfigurationChanged(configuration: Configuration) {
        super.onConfigurationChanged(configuration)
        sendState()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        receive(intent)
    }

    @Suppress("DEPRECATION")
    private fun receive(incoming: Intent) {
        // Возврат из списка недавних приложений не является новым нажатием.
        // При уже идущей записи возвращаемся к её обычным кнопкам управления.
        if (incoming.component == RecordingTile.entry(packageName)) {
            if (incoming.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0 && app.capture == null) {
                mic(false, meeting = true)
            }
            return
        }
        if (incoming.action == Intent.ACTION_VIEW && incoming.data?.scheme == "ru.audio2txt.android") {
            app.loginCallback(checkNotNull(incoming.data))
            return
        }
        val uris = buildList {
            when (incoming.action) {
                Intent.ACTION_SEND -> incoming.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let(::add)
                Intent.ACTION_SEND_MULTIPLE -> addAll(incoming.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty())
                Intent.ACTION_VIEW -> incoming.data?.let(::add)
            }
            incoming.clipData?.let { clip ->
                if (incoming.action in listOf(Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE,Intent.ACTION_VIEW))
                    for (i in 0 until clip.itemCount) clip.getItemAt(i).uri?.let(::add)
            }
        }.distinct()
        if (uris.isNotEmpty()) app.scope.launch { app.importFiles(uris) }
    }

    private fun chooseFiles() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            type = "*/*"
            addCategory(Intent.CATEGORY_OPENABLE)
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE,true)
            putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("audio/*","video/*","application/ogg"))
        }
        startActivityForResult(intent,FILES)
    }

    @Deprecated("The document provider still returns a URI grant through this callback")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode,resultCode,data)
        if (requestCode == SAVE) {
            val save = pendingSave ?: return
            pendingSave = null
            val uri = data?.data?.takeIf { resultCode == RESULT_OK }
            app.scope.launch {
                try {
                    if (uri != null) {
                        withContext(Dispatchers.IO) {
                            save.file.inputStream().use { input ->
                                val target = contentResolver.openOutputStream(uri,"wt") ?: error("Файл недоступен.")
                                target.use { output -> input.copyTo(output) }
                            }
                        }
                        val notice = if (save.audio) "Аудио сохранено" else "Документ сохранён"
                        Toast.makeText(this@MainActivity, notice, Toast.LENGTH_SHORT).show()
                    }
                } catch (e: Exception) {
                    if (e !is CancellationException) app.message(e.localizedMessage ?: "Не удалось сохранить файл.")
                } finally {
                    if (save.audio) withContext(Dispatchers.IO) { save.file.parentFile?.deleteRecursively() }
                }
            }
            return
        }
        if (resultCode != RESULT_OK || data == null) return
        if (requestCode == MEETING) {
            // Одноразовый результат системного диалога передаём только
            // своей foreground-службе. Не сохраняем его при перезапуске.
            app.record(false, data)
            return
        }
        if (requestCode == FILES) {
            val list = buildList {
                data.data?.let(::add)
                data.clipData?.let { clip -> for (i in 0 until clip.itemCount) add(clip.getItemAt(i).uri) }
            }
            app.scope.launch { app.importFiles(list.distinct()) }
        }
    }

    private fun beginRecording(dictated: Boolean) {
        if (!includePlayback) { app.record(dictated); return }
        val manager = getSystemService(android.media.projection.MediaProjectionManager::class.java)
        startActivityForResult(manager.createScreenCaptureIntent(), MEETING)
    }

    private fun mic(dictated: Boolean, meeting: Boolean = false) {
        includePlayback = meeting
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
            notifyThenRecord(dictated)
        else {
            resumeDictation = dictated
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO),MIC)
        }
    }

    private fun notifyThenRecord(dictated: Boolean) {
        if (dictated) { app.record(true); return }
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !getPreferences(MODE_PRIVATE).getBoolean("askedRecordNotice",false)) {
            resumeDictation = dictated
            getPreferences(MODE_PRIVATE).edit().putBoolean("askedRecordNotice",true).apply()
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS),NOTICE)
        } else beginRecording(dictated)
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<String>, results: IntArray) {
        super.onRequestPermissionsResult(code,permissions,results)
        try {
            when (code) {
                KEYBOARD_MIC -> {
                    if (results.firstOrNull() != PackageManager.PERMISSION_GRANTED)
                        app.message("Разрешите микрофон в настройках Audio2TXT в Android.")
                    sendState()
                }
                MIC -> if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED) notifyThenRecord(resumeDictation)
                    else app.message("Разрешите микрофон в настройках Android, чтобы начать запись.")
                // Android allows foreground recording even when its
                // notification permission is denied.
                NOTICE -> beginRecording(resumeDictation)
            }
        } catch (_: RuntimeException) { app.message("Не удалось начать запись. Откройте приложение и повторите.") }
    }

    private fun browser(address: String) {
        val uri = Uri.parse(address)
        check(uri.scheme == "https" && uri.encodedAuthority == "audio2txt.ru") { "Адрес кабинета изменился." }
        startActivity(Intent(Intent.ACTION_VIEW,uri))
    }

    private fun clip(value: String) {
        getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Audio2TXT", value))
        if (Build.VERSION.SDK_INT < 33) Toast.makeText(this,"Текст скопирован",Toast.LENGTH_SHORT).show()
    }

    private fun presentExport(file: File, mime: String, save: Boolean, audio: Boolean = false) {
        if (save) {
            check(pendingSave == null) { "Окно сохранения уже открыто." }
            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).setType(mime)
                .addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_TITLE, file.name)
            pendingSave = PendingSave(file, audio)
            try {
                startActivityForResult(intent, SAVE)
            } catch (error: RuntimeException) {
                pendingSave = null
                throw error
            }
        } else {
            val uri = FileProvider.getUriForFile(this, packageName + ".export", file)
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = mime
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = ClipData.newRawUri(file.name, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(intent, "Поделиться"))
        }
    }

    private suspend fun exportAudio(id: String, save: Boolean) {
        if (preparingAudioExport) return
        preparingAudioExport = true
        try {
            val file = app.prepareAudioExport(id)
            try {
                val mime = when (val extension = file.extension.lowercase()) {
                    "wav" -> "audio/wav"
                    "m4a" -> "audio/mp4"
                    else -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
                }
                // The old activity may finish while the copy is being written.
                if (isDestroyed) withContext(Dispatchers.IO) { file.parentFile?.deleteRecursively() }
                else presentExport(file, mime, save, audio = true)
            } catch (error: RuntimeException) {
                withContext(Dispatchers.IO) { file.parentFile?.deleteRecursively() }
                throw error
            }
        } finally {
            preparingAudioExport = false
        }
    }

    private suspend fun command(request: JSONObject) {
        val id = request.optString("id")
        val prefer = request.optBoolean("alternative")
        val speakers = request.optBoolean("speakers",true)
        when (request.getString("action")) {
            "ready" -> { loaded = true; sendState() }
            "select" -> app.open(id.ifBlank { null })
            "import" -> chooseFiles()
            "record" -> mic(request.optBoolean("dictation"))
            "pause","resume","stop","cancelPhrase" -> app.captureAction(request.getString("action"))
            "play" -> app.play(id,request.longOrNull("position")?.toInt())
            "beginSeek" -> app.beginSeek(id)
            "seek" -> app.seek(id,request.longOrNull("position")?.toInt())
            "openEdit" -> {
                val session = app.edit(id,prefer)
                editing = session
                val data = session.json().put("number",++editNumber)
                val json = JSONObject.quote(data.toString()).replace("\u2028","\\u2028").replace("\u2029","\\u2029")
                screen.evaluateJavascript("window.openEdit(JSON.parse($json))",null)
            }
            "closeEdit" -> if (request.getInt("number") == editNumber) editing = null
            "saveEdit" -> {
                val number = request.getInt("number")
                val session = editing
                try {
                    check(session != null && number == editNumber) { "Откройте редактор заново." }
                    app.save(session,request)
                    if (editing === session) {
                        editing = null
                        screen.evaluateJavascript("window.editResult($number,true)",null)
                    }
                } catch (error: Exception) {
                    if (!isDestroyed) screen.evaluateJavascript("window.editResult($number,false)",null)
                    throw error
                }
            }
            "rename" -> app.rename(id,request.getString("title"))
            "trash" -> app.trash(id)
            "restore" -> app.restore(id)
            "resolve" -> app.resolve(id,request.getBoolean("keepLocal"))
            "erase" -> app.erase(id)
            "keyboardSettings" -> startActivity(Intent(android.provider.Settings.ACTION_INPUT_METHOD_SETTINGS))
            "keyboardPicker" -> getSystemService(android.view.inputmethod.InputMethodManager::class.java).showInputMethodPicker()
            "keyboardMic" -> if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO),KEYBOARD_MIC)
            "models" -> app.getModels()
            "dictationModels" -> app.getModels(speakers = false, editor = true)
            "transcribe" -> app.transcribe(id,speakers,request.optBoolean("install"))
            "cancelWork" -> app.cancelWork(request.getString("ticket"))
            "setting" -> app.setting(request.getString("name"),request)
            "dismiss" -> app.clearMessage()
            "clearDictation" -> app.clearDictation()
            "login" -> browser(app.beginLogin())
            "logout" -> app.logout()
            "cabinet" -> browser("$ORIGIN/audio/library")
            "privacy" -> browser("$ORIGIN/audio/legal/privacy")
            "requestDeletion" -> {
                // ACTION_SENDTO только открывает черновик. Адрес получателя задаёт
                // приложение. Не передаём WebView выбор адресата, токен или файлы.
                val subject = Uri.encode("Удаление аккаунта Audio2TXT")
                val body = Uri.encode("Прошу удалить мой аккаунт Audio2TXT и связанные с ним данные, включая записи и тексты.")
                val address = Uri.parse("mailto:info@ravelin-ai.ru?subject=$subject&body=$body")
                try {
                    startActivity(Intent(Intent.ACTION_SENDTO, address))
                } catch (_: android.content.ActivityNotFoundException) {
                    // На планшете может не быть почтового клиента. Адрес и порядок
                    // запроса остаются на экране, чтобы письмо можно было отправить с другого устройства.
                    Toast.makeText(this, "Напишите на info@ravelin-ai.ru из своей почты.", Toast.LENGTH_LONG).show()
                }
            }
            "editor" -> browser(app.editor(id))
            "sync" -> app.synchronize()
            "downloadAudio" -> app.downloadAudio(id)
            "exportAudio" -> exportAudio(id, request.optBoolean("save"))
            "cloud" -> app.cloud(id,speakers)
            "copy" -> clip(app.exporter(id,prefer).plain)
            "copyDictation" -> { clip(app.snapshot().getString("dictation")); app.clearDictation() }
            "shareDictation" -> {
                val intent = Intent(Intent.ACTION_SEND).setType("text/plain")
                    .putExtra(Intent.EXTRA_TEXT,app.snapshot().getString("dictation"))
                startActivity(Intent.createChooser(intent,"Диктовка"))
            }
            "export" -> {
                val format = Format.valueOf(request.getString("format"))
                val writer = app.exporter(id,prefer)
                val file = withContext(Dispatchers.IO) { writer.prepare(cacheDir,format) }
                presentExport(file, format.mime, request.optBoolean("save"))
            }
        }
    }

    companion object {
        private const val FILES = 11
        private const val SAVE = 12
        private const val MIC = 13
        private const val NOTICE = 14
        private const val MEETING = 15
    }
}

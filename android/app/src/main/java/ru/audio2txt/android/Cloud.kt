package ru.audio2txt.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.math.roundToLong
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.json.JSONObject

const val ORIGIN = "https://audio2txt.ru"
const val CALLBACK = "ru.audio2txt.android://oauth/callback"
const val CLIENT_ID = "audio2txt-android"

class CloudError(val status: Int, message: String) : IOException(message)

class Account(val id: String, val email: String, val bearer: String, val expires: Long) {
    fun json() = obj("account" to id, "email" to email, "token" to bearer, "expires" to expires)
    companion object {
        fun read(data: JSONObject) = Account(data.getString("account"),data.getString("email"),
            data.getString("token"),data.getLong("expires"))
    }
}

/** Only encrypted bytes leave the keystore boundary. A browser handoff can
 * survive an Activity/process recreation without a verifier in the intent,
 * logs, browser storage or a plaintext preference. */
class Vault(context: Context) {
    private val dir = File(context.noBackupFilesDir,"session")
    private val alias = "ru.audio2txt.android.login"
    private val key: SecretKey by lazy {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        ks.getKey(alias,null) as? SecretKey ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generateKey()
        }
    }

    @Synchronized fun save(name: String, value: JSONObject?) {
        val target = File(dir,name)
        if (value == null) {
            if (target.exists() && !target.delete()) throw IOException("Не удалось удалить локальный сеанс.")
            return
        }
        val aes = Cipher.getInstance("AES/GCM/NoPadding")
        aes.init(Cipher.ENCRYPT_MODE,key)
        aes.updateAAD(name.toByteArray())
        target.atomicBytes(aes.iv + aes.doFinal(value.toString().toByteArray()))
    }

    @Synchronized fun read(name: String): JSONObject? {
        val target = File(dir,name)
        if (!target.exists()) return null
        val bytes = target.readBytes()
        val aes = Cipher.getInstance("AES/GCM/NoPadding")
        aes.init(Cipher.DECRYPT_MODE,key,GCMParameterSpec(128,bytes,0,12))
        aes.updateAAD(name.toByteArray())
        return JSONObject(aes.doFinal(bytes,12,bytes.size-12).decodeToString())
    }
}

object Login {
    private fun encode(bytes: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    private fun nonce() = encode(ByteArray(32).also { SecureRandom().nextBytes(it) })
    fun pending() = obj("state" to nonce(),"verifier" to nonce())
    fun browser(pending: JSONObject): String {
        val hash = MessageDigest.getInstance("SHA-256").digest(pending.getString("verifier").toByteArray())
        return "$ORIGIN/api/v1/macos/authorize".toHttpUrl().newBuilder()
            .addQueryParameter("response_type","code").addQueryParameter("client_id",CLIENT_ID)
            .addQueryParameter("redirect_uri",CALLBACK).addQueryParameter("state",pending.getString("state"))
            .addQueryParameter("code_challenge",encode(hash)).addQueryParameter("code_challenge_method","S256")
            .addQueryParameter("browser_handoff","1").build().toString()
    }
    fun matches(pending: JSONObject?, target: String, state: String?) =
        target == CALLBACK && pending != null && pending.getString("state") == state
}

/** One client, one origin, no browser cookies and no redirect of a bearer.
 * A write with an unknown outcome is not automatically repeated. For audio
 * the server's fingerprint/offset and for texts the local UUID allow resume. */
class Api(private val origin: String = ORIGIN) {
    private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
        .retryOnConnectionFailure(false).readTimeout(80,TimeUnit.SECONDS).build()
    private val library = "/api/v1/macos/library"
    private val jsonType = "application/json".toMediaType()
    private val binary = "application/octet-stream".toMediaType()

    private fun request(url: String, user: Account?) = Request.Builder().url(origin + url).apply {
        if (user != null) header("Authorization","Bearer " + user.bearer)
    }
    private fun failure(response: Response, body: JSONObject?): Nothing {
        val fallback = when (response.code) {
            401 -> "Сеанс истёк. Войдите в Audio2TXT снова."
            403 -> "Нет доступа к этой записи."
            404 -> "Запись или задание отсутствует в кабинете."
            else -> "Кабинет не выполнил запрос. Код HTTP " + response.code
        }
        throw CloudError(response.code,body?.stringOrNull("message") ?: body?.stringOrNull("error") ?: fallback)
    }

    private fun call(path: String, user: Account? = null, method: String = "GET", data: JSONObject? = null,
                     block: ByteArray? = null, offset: Long = 0): JSONObject {
        val body = when {
            block != null -> block.toRequestBody(binary)
            method == "POST" || method == "PUT" || method == "PATCH" -> (data ?: JSONObject()).toString().toRequestBody(jsonType)
            else -> null
        }
        val req = request(path, user).apply {
            if (block != null) header("Upload-Offset",offset.toString())
        }.method(method,body).build()
        return client.newCall(req).execute().use { response ->
            val raw = response.body?.string().orEmpty()
            val parsed = runCatching { JSONObject(raw) }.getOrNull()
            val resuming = block != null && response.code == 409 && parsed?.has("offset") == true
            if (!response.isSuccessful && !resuming) failure(response,parsed)
            parsed ?: throw IOException("Не удалось прочитать ответ Audio2TXT.")
        }
    }

    fun exchange(verifier: String, code: String): Account {
        val reply = call("/api/v1/macos/token",method="POST",data=obj("client_id" to CLIENT_ID,
            "grant_type" to "authorization_code","redirect_uri" to CALLBACK,"code" to code,"code_verifier" to verifier))
        return Account(reply.getString("account_id"),reply.getString("email"),reply.getString("access_token"),
            System.currentTimeMillis() + reply.getLong("expires_in") * 1000)
    }
    fun revoke(user: Account) { call("/api/v1/macos/revoke",user,"POST") }
    fun entries(user: Account, after: String?) = call(library + (after?.let { "?after=$it" } ?: ""),user)
        .getJSONArray("entries")
    fun get(user: Account, id: String) = call("$library/$id",user)
    // JSONObject.put с null оставляет поле за пределами запроса. Для старой
    // облачной копии это сохраняет различие между датой записи и загрузки.
    fun put(user: Account, row: Recording) = call(library + "/" + row.id,user,"PUT",obj(
        "title" to row.title,"duration" to row.duration,"document" to checkNotNull(row.local).json())
        .put("recordedAt", row.recordedAt)).getString("id")
    fun setRecordedAt(user: Account, id: String, seconds: Double) =
        call("$library/$id/recorded-at", user, "PATCH", obj("recordedAt" to seconds))
    fun remove(user: Account, id: String) {
        if (!call("$library/$id",user,"DELETE").getBoolean("ok")) throw IOException("Кабинет не подтвердил удаление.")
    }
    fun job(user: Account,id: String) = call("/api/v1/jobs/$id",user)
    fun start(user: Account,id: String) { call("/api/v1/macos/jobs/$id/start",user,"POST") }

    suspend fun download(user: Account,id: String, dest: File) {
        val context = currentCoroutineContext()
        val tmp = File(dest.parentFile,dest.name + ".part")
        dest.parentFile!!.mkdirs()
        try {
            client.newCall(request("$library/$id/audio",user).build()).execute().use { r ->
                if (!r.isSuccessful) failure(r,null)
                val source = checkNotNull(r.body).byteStream()
                tmp.outputStream().use { sink ->
                    val buffer = ByteArray(128*1024)
                    while (true) {
                        context.ensureActive()
                        val size = source.read(buffer)
                        if (size == -1) break
                        sink.write(buffer,0,size)
                    }
                    sink.fd.sync()
                }
            }
            dest.replaceWith(tmp)
        } finally { tmp.delete() }
    }

    suspend fun upload(user: Account, row: Recording, file: File, speakers: Boolean, report: Progress): String {
        val size = file.length()
        val context = currentCoroutineContext()
        val fingerprint = file.sha256()
        context.ensureActive()
        val upload = call("/api/v1/uploads",user,"POST",obj("name" to (row.title.take(140) + "." + file.extension),
            "size" to size, "fingerprint" to fingerprint,"speakers" to speakers).put("recordedAt", row.recordedAt))
        val url = "/api/v1/uploads/" + upload.getString("uploadId")
        var offset = upload.getLong("offset")
        val chunk = upload.getLong("chunkSize")
        RandomAccessFile(file,"r").use { input ->
            while (offset < size) {
                context.ensureActive()
                input.seek(offset)
                val block = ByteArray(minOf(size-offset,chunk).toInt())
                input.readFully(block)
                val next = call(url,user,"PATCH",block=block,offset=offset).getLong("offset")
                if (next <= offset || next > size) throw IOException("Кабинет не подтвердил следующий фрагмент.")
                offset = next
                report("Отправка аудио", (offset*100/size).toInt())
            }
        }
        context.ensureActive()
        return call("$url/finish",user,"POST").getString("jobId")
    }
}

data class Price(val row: String, val account: String, val job: String, val kopecks: Long)

/** Network work runs sequentially in the foreground service. The UI can
 * still rename unrelated records; read the latest row at each commit. */
class Sync(private val db: Library, private val api: Api, private val audio: UploadAudio) {
    // Сохраняем дату оригинала на устройстве. Для записей из кабинета
    // заменяем прежнее время загрузки, только когда источник сообщил дату.
    private fun Recording.withRecordedAt(entry: JSONObject): Recording {
        if (owner == null || entry.isNull("recordedAt")) return this
        val seconds = entry.getDouble("recordedAt")
        if (cloudRecordedAt == seconds) return this
        return copy(created = (seconds * 1000).roundToLong(), cloudRecordedAt = seconds)
    }

    private fun accept(user: Account, result: JSONObject, match: String? = null) {
        val entry = result.getJSONObject("entry")
        val text = Transcript.read(result.getJSONObject("document"))
        val copy = CabinetCopy(entry.getString("id"),entry.getLong("version"),entry.getBoolean("audio"),text)
        val local = entry.stringOrNull("localId")?.let { UUID.fromString(it).toString() }
        synchronized(db) {
            val row = db.items.firstOrNull { it.visible(user.id) && (it.id == match ||
                it.cloud(user.id)?.id == copy.id || (match == null && it.id == local)) }
            if (row?.deleted != null) return
            if (row != null) {
                db.change(row.id) {
                    it.withRecordedAt(entry).copy(cabinet=it.cabinet + (user.id to copy),suppressed=it.suppressed - user.id,
                        saved=it.saved ?: System.currentTimeMillis().takeIf { text.cues.isNotEmpty() })
                }
            } else {
                // A server localId may refer to a different account's cached
                // row. Never use it to reveal or overwrite that user's audio.
                val id = local?.takeIf { db.get(it) == null } ?: UUID.randomUUID().toString()
                db.add(Recording(entry.getString("title"),id=id,created=(entry.getDouble("created")*1000).roundToLong(),
                    duration=entry.getLong("duration"),owner=user.id,cabinet=mapOf(user.id to copy)).withRecordedAt(entry))
            }
        }
    }

    fun send(user: Account, row: Recording) {
        val id = api.put(user,row)
        // The server can return an existing, edited document for this UUID.
        // Fetch its real version rather than assuming it equals our own text.
        accept(user,api.get(user,id),row.id)
    }

    suspend fun synchronize(user: Account, report: Progress) {
        var after: String? = null
        val context = currentCoroutineContext()
        // Link by native UUID before deciding what still needs uploading.
        // A trashed row must never be recreated by background sync.
        while (true) {
            context.ensureActive()
            val page = api.entries(user,after)
            if (page.length() == 0) break
            for (i in 0 until page.length()) {
                context.ensureActive()
                var entry = page.getJSONObject(i)
                val id = entry.getString("id")
                val match = db.items.firstOrNull { it.visible(user.id) &&
                    (it.cloud(user.id)?.id == id || it.id == entry.stringOrNull("localId") || it.jobs[user.id] == id) }
                if (match?.deleted != null) continue
                // Только новый сервер запрашивает дозаполнение. Скачанное аудио
                // и локальная расшифровка копии не превращают её в оригинал.
                if (match != null && match.owner == null && entry.optBoolean("needsRecordedAt")) {
                    entry = api.setRecordedAt(user, id, match.created / 1000.0)
                }
                val cached = match?.cloud(user.id)
                if (cached != null && cached.id == id && cached.version == entry.getLong("version")
                    && cached.audio == entry.getBoolean("audio")) {
                    // Дата не меняет версию текста. Обновляем её из списка,
                    // не скачивая документ заново и не затирая переименование.
                    if (match.withRecordedAt(entry) !== match) {
                        db.change(match.id) { it.withRecordedAt(entry) }
                    }
                    continue
                }
                accept(user,api.get(user,id), match?.id)
                if (match?.jobs?.get(user.id) == id) db.change(match.id) { it.copy(jobs=it.jobs - user.id) }
            }
            val next = page.getJSONObject(page.length()-1).getString("id")
            if (next == after) break
            after = next
        }
        val candidates = db.items.filter { it.visible(user.id) && it.deleted == null && it.local != null &&
            it.cloud(user.id) == null && user.id !in it.suppressed && user.id !in it.jobs }
        for ((index,candidate) in candidates.withIndex()) {
            context.ensureActive()
            val row = db.get(candidate.id) ?: continue
            if (row.deleted != null) continue
            report("Синхронизация текстов",index*100/candidates.size)
            send(user,row)
        }
    }

    suspend fun download(user: Account,row: Recording) {
        val remote = checkNotNull(row.cloud(user.id))
        val name = "cabinet-" + UUID.randomUUID() + ".mp3"
        api.download(user,remote.id,File(db.folder(row.id),name))
        db.change(row.id) { it.copy(file=name) }
    }

    fun remove(user: Account,row: Recording,both: Boolean) {
        val copy = checkNotNull(row.cloud(user.id))
        api.remove(user,copy.id)
        // No local change until DELETE is acknowledged. Avoid recreating a
        // deleted remote document on the next automatic text sync.
        db.change(row.id) {
            it.copy(cabinet=it.cabinet - user.id, suppressed=it.suppressed + user.id,
                local=it.local ?: copy.text, localEdited=if (it.local == null) copy.version > 0 else it.localEdited,
                deleted=if (both) System.currentTimeMillis() else it.deleted)
        }
    }

    suspend fun transcribe(user: Account,row: Recording,speakers: Boolean,approved: Price?,report: Progress): Price? {
        val existing = row.jobs[user.id]
        if (approved != null) check(approved.account == user.id && approved.job == existing && approved.row == row.id) {
            "Задание изменилось. Снова проверьте стоимость."
        }
        // Проверка цены и повторный опрос уже созданного задания не требуют
        // повторного чтения файла или извлечения звука.
        val id = existing ?: audio.withAudio(checkNotNull(db.audio(row)), report) { file ->
            api.upload(user, row, file, speakers, report)
        }.also { job ->
            // Persist first, before any status read, charge or cancellation.
            db.change(row.id) { it.copy(jobs=it.jobs + (user.id to job)) }
        }
        var consent = approved
        repeat(90) {
            currentCoroutineContext().ensureActive()
            val state = try { api.job(user,id) } catch (e: CloudError) {
                if (e.status == 404 && consent == null && existing != null)
                    db.change(row.id) { r -> r.copy(jobs=r.jobs - user.id) }
                throw e
            }
            when (state.getString("state")) {
                "done" -> {
                    accept(user,api.get(user,id),row.id)
                    db.change(row.id) { r -> r.copy(jobs=r.jobs - user.id) }
                    return null
                }
                "priced" -> {
                    val amount = state.longOrNull("priceKopecks") ?: throw IOException("Не удалось получить стоимость.")
                    val current = Price(row.id,user.id,id,amount)
                    if (consent != current) return current
                    // A stale price, account or job always needs its own click.
                    // Even a lost response must not trigger a second POST.
                    currentCoroutineContext().ensureActive()
                    consent = null
                    api.start(user,id)
                    report("Расшифровка в облаке",-1)
                }
                "failed","cancelled" -> {
                    db.change(row.id) { r -> r.copy(jobs=r.jobs - user.id) }
                    throw IOException(state.getString("message"))
                }
                else -> report(state.optString("message","Обработка в облаке"),-1)
            }
            delay(4000)
        }
        throw IOException("Сервер ещё обрабатывает запись. Проверьте статус в её карточке.")
    }
}

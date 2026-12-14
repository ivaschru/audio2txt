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

class CloudError(val status: Int, message: String, val conflict: JSONObject? = null) : IOException(message)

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
        throw CloudError(response.code,body?.stringOrNull("message") ?: body?.stringOrNull("error") ?: fallback,
            body.takeIf { response.code == 409 })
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
    fun changes(user: Account, cursor: String?) = call(
        "$library?sync=1" + (cursor?.let { "&cursor=" + java.net.URLEncoder.encode(it,"UTF-8") } ?: ""),user)
    fun legacyPage(user: Account, after: String) = call("$library?after=$after",user)
    fun get(user: Account, id: String) = call("$library/$id",user)
    // JSONObject.put с null оставляет поле за пределами запроса. Для старой
    // облачной копии это сохраняет различие между датой записи и загрузки.
    fun put(user: Account, row: Recording) = call(library + "/" + row.id,user,"PUT",obj(
        "title" to row.title,"duration" to row.duration,"document" to checkNotNull(row.local).json())
        .put("recordedAt", row.recordedAt)
        .put("trashedAt", row.deleted?.takeIf { row.trashAccount == user.id }?.div(1000.0))).getString("id")
    fun setRecordedAt(user: Account, id: String, seconds: Double) =
        call("$library/$id/recorded-at", user, "PATCH", obj("recordedAt" to seconds))
    fun remove(user: Account, id: String) {
        if (!call("$library/$id",user,"DELETE").getBoolean("ok")) throw IOException("Кабинет не подтвердил удаление.")
    }
    fun job(user: Account,id: String) = call("/api/v1/jobs/$id",user)
    fun patch(user: Account, id: String, data: JSONObject) = call("$library/$id", user, "PATCH", data)

    // У словаря и настроек одинаковый протокол сравнения версий. При
    // конфликте повторяем только явный отказ сервера, а не сетевые ошибки.
    private suspend fun reconcile(user: Account, path: String, method: String,
                                  delta: (JSONObject) -> JSONObject?): JSONObject? {
        var remote = try {
            call(path,user)
        } catch (e: CloudError) {
            // Старый кабинет не знает маршрут. Оставляем локальную копию
            // и последнюю общую базу без изменений до обновления сервера.
            if (e.status == 404 || e.status == 405) return null
            throw e
        }
        while (true) {
            currentCoroutineContext().ensureActive()
            val changes = delta(remote) ?: return remote
            try {
                return call(path,user,method,changes)
            } catch (e: CloudError) {
                val fresh = e.conflict ?: throw e
                if (fresh.getLong("revision") == remote.getLong("revision")) throw e
                remote = fresh
            }
        }
    }

    internal suspend fun synchronizeDictionary(user: Account, local: DictationDictionary,
                                               base: DictionaryRevision?): DictionaryRevision? =
        reconcile(user,"/api/v1/macos/dictionary","POST") { result ->
            val remote = DictionaryRevision.read(result)
            val merged = local.merge(remote.value, base?.value)
            if (merged == remote.value) null else DictionaryRevision(remote.revision,merged).json()
        }?.let(DictionaryRevision::read)

    internal suspend fun synchronizePreferences(user: Account, local: CommonPreferences,
                                                base: CommonPreferences?): CommonPreferences? =
        reconcile(user,"/api/v1/macos/preferences","PATCH") { result ->
            local.patch(base,CommonPreferences.read(result),result.getLong("revision")).takeIf { it.length() > 1 }
        }?.let(CommonPreferences::read)

    internal fun start(user: Account, id: String, dictionary: DictationDictionary) {
        // Без снимка сервер подставит словарь кабинета. Передаём даже
        // пустые поля, чтобы учитывался выбор на телефоне при отключённой
        // синхронизации, включая отказ от встроенных замен.
        val body = obj("dictionary" to dictionary.json())
        call("/api/v1/macos/jobs/$id/start",user,"POST",body)
    }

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

/** Разные записи могут загружаться одновременно. Обновляем свежую
 * строку в Library при каждом сохранении, чтобы не потерять другие
 * изменения во время сетевого запроса. */
class Sync(private val db: Library, private val api: Api, private val audio: UploadAudio) {
    // Сохраняем дату оригинала на устройстве. Для записей из кабинета
    // заменяем прежнее время загрузки, только когда источник сообщил дату.
    private fun Recording.withRecordedAt(entry: JSONObject): Recording {
        if (owner == null || entry.isNull("recordedAt")) return this
        val seconds = entry.getDouble("recordedAt")
        if (cloudRecordedAt == seconds) return this
        return copy(created = (seconds * 1000).roundToLong(), cloudRecordedAt = seconds)
    }

    private fun snapshot(entry: JSONObject, text: Transcript): CabinetCopy {
        val version = entry.getLong("version")
        return CabinetCopy(entry.getString("id"),version,entry.getBoolean("audio"),text,
            documentVersion=entry.optLong("documentVersion",version),
            title=entry.stringOrNull("title"),
            trashedAt=if (entry.isNull("trashedAt")) null else (entry.getDouble("trashedAt")*1000).roundToLong())
    }

    /** Сопоставляем каждое поле с последней общей версией. Если два
     * устройства меняли разные поля, они объединяются автоматически.
     * Одинаковые изменения, включая повтор после потери ответа, погашают
     * очередь. Изменения одного поля с разным результатом храним обеими
     * версиями, пока пользователь сам не выберет одну из них. */
    private fun Recording.receive(account: String, entry: JSONObject, remote: CabinetCopy,
                                  acknowledged: Recording? = null): Recording {
        // Если PUT успел создать запись, а ответ потерялся, у нас ещё нет
        // CabinetCopy. Привязываем изменения к отправленному снимку. Для
        // локального удаления с выключенной синхронизацией не создаём PATCH.
        val sent = initial?.takeIf { localOwner == account && (
            entry.stringOrNull("localId")?.equals(id,ignoreCase=true) == true || acknowledged?.initial != null) }
        val old = cloud(account)?.takeIf { it.id == remote.id } ?: sent?.let { base ->
            val changes = buildSet {
                if (title != base.title) add("title")
                if (local != base.text) add("document")
                if (deleted != base.deleted && (trashAccount == account || deleted == null)) add("trashedAt")
            }
            CabinetCopy(remote.id,0,false,base.text,title=base.title,trashedAt=base.deleted,pending=changes)
        }
        val pending = old?.pending.orEmpty().toMutableSet()
        val conflicts = old?.conflicts.orEmpty().toMutableSet()
        fun field(name: String, here: Any?, there: Any?, previous: Any?, sent: Any?): Boolean {
            if (here == there) {
                pending.remove(name)
                conflicts.remove(name)
                return true
            }
            if (name in conflicts) return false
            if (name !in pending) return true
            // Сохраняем изменения, сделанные во время HTTP-запроса.
            if (acknowledged != null && name in acknowledged.cloud(account)?.pending.orEmpty()) {
                if (sent != here) return false
                pending.remove(name)
                return true
            }
            // У старой библиотеки нет предыдущего названия. Нельзя
            // считать различие безопасным для перезаписи после 409.
            if (there != previous) {
                pending.remove(name)
                conflicts.add(name)
            }
            return false
        }
        val takeTitle = field("title",title,remote.title,old?.title,acknowledged?.title)
        val takeTrash = field("trashedAt",deleted,remote.trashedAt,old?.trashedAt,acknowledged?.deleted)
        val takeDocument = field("document",local,remote.text,old?.text,acknowledged?.local)
        val next = remote.copy(pending=pending,conflicts=conflicts,preferCloud=takeDocument &&
            (old?.preferCloud == true || old?.text != remote.text || old.documentVersion != remote.documentVersion))
        // Старую корзину Android нельзя автоматически выталкивать в кабинет
        // или оживлять при переименовании записи на другом устройстве.
        val localTrash = deleted != null && old?.trashedAt == null && trashAccount == null
        return withRecordedAt(entry).copy(
            title=if (takeTitle && entry.has("documentVersion")) remote.title ?: title else title,
            deleted=if (takeTrash && !localTrash && entry.has("trashedAt")) remote.trashedAt else deleted,
            trashAccount=if (entry.has("trashedAt")) null else trashAccount,
            initial=if (sent != null) null else initial,
            cabinet=cabinet + (account to next),suppressed=suppressed - account,
            jobs=if (jobs[account] == remote.id) jobs - account else jobs,
            saved=saved ?: System.currentTimeMillis().takeIf { remote.text.cues.isNotEmpty() })
    }

    private fun accept(user: Account, result: JSONObject, match: String? = null, sent: Recording? = null) {
        val entry = result.getJSONObject("entry")
        val text = Transcript.read(result.getJSONObject("document"))
        val copy = snapshot(entry,text)
        val local = entry.stringOrNull("localId")?.let { UUID.fromString(it).toString() }
        synchronized(db) {
            val row = db.items.firstOrNull { it.visible(user.id) && (it.id == match ||
                it.cloud(user.id)?.id == copy.id || (match == null && it.id == local)) }
            if (row != null) {
                db.change(row.id) { live ->
                    live.receive(user.id,entry,copy,sent)
                }
            } else {
                // A server localId may refer to a different account's cached
                // row. Never use it to reveal or overwrite that user's audio.
                val id = local?.takeIf { db.get(it) == null } ?: UUID.randomUUID().toString()
                db.add(Recording(entry.getString("title"),id=id,created=(entry.getDouble("created")*1000).roundToLong(),
                    duration=entry.getLong("duration"),owner=user.id,deleted=copy.trashedAt,cabinet=mapOf(user.id to copy)).withRecordedAt(entry))
            }
        }
    }

    private suspend fun send(user: Account, row: Recording) {
        val marked = db.change(row.id) { it.startSync(user.id) }
        val first = checkNotNull(marked.initial)
        // Повторяем то же создание по локальному UUID. Новые правки
        // отправляются отдельно после сверки с фактической версией.
        val request = marked.copy(title=first.title,local=first.text,duration=first.duration,
            deleted=first.deleted,trashAccount=user.id.takeIf { first.deleted != null })
        val id = api.put(user,request)
        accept(user,api.get(user,id),row.id,request)
        publish(user,row.id)
    }

    // Значения в одной выдаче могут прийти на разных страницах. Храним
    // последнее событие каждого документа, включая удаление. Если сервер
    // сбросил курсор, только его новый полный снимок определяет наличие.
    private class Changes(var cursor: String?) {
        val entries = mutableMapOf<String,JSONObject>()
        val removed = mutableSetOf<String>()
        var snapshot = false
    }

    private suspend fun changes(user: Account): Changes {
        val context = currentCoroutineContext()
        val batch = Changes(db.cursor(user.id))
        var after: String? = null
        do {
            context.ensureActive()
            val page = after?.let { api.legacyPage(user,it) } ?: api.changes(user,batch.cursor)
            val rows = page.getJSONArray("entries")
            // Старый API игнорирует sync=1 и возвращает первую страницу
            // без курсора. Переиспользуем её и продолжаем по after.
            val legacy = !page.has("nextCursor")
            if ((legacy && after == null) || (!legacy && page.getBoolean("reset"))) {
                batch.snapshot = true
                batch.entries.clear()
                batch.removed.clear()
            }
            for (i in 0 until rows.length()) {
                val entry = rows.getJSONObject(i)
                val id = entry.getString("id")
                batch.entries[id] = entry
                batch.removed.remove(id)
            }
            if (legacy) {
                batch.cursor = null
                if (rows.length() == 0) break
                val next = rows.getJSONObject(rows.length()-1).getString("id")
                if (next == after) throw IOException("Кабинет повторил страницу записей.")
                after = next
            } else {
                val removed = page.getJSONArray("removedIds")
                for (i in 0 until removed.length()) {
                    val id = removed.getString(i)
                    batch.entries.remove(id)
                    batch.removed.add(id)
                }
                val next = page.getString("nextCursor")
                val more = page.getBoolean("hasMore")
                // Страница удалений может вообще не содержать entries.
                if (more && next == batch.cursor) throw IOException("Кабинет повторил страницу изменений.")
                batch.cursor = next
                if (!more) break
            }
        } while (true)
        return batch
    }

    private suspend fun pull(user: Account) {
        val batch = changes(user)
        val context = currentCoroutineContext()
        context.ensureActive()
        val account = user.id
        if (!batch.snapshot && batch.entries.isEmpty() && batch.removed.isEmpty()) {
            db.applySync(account,batch.cursor) { it }
            return
        }

        // Для большой первой загрузки индексируем локальные идентификаторы
        // один раз. Сетевые запросы не удерживают блокировку библиотеки.
        val current = db.items.associateBy { it.id }
        val byJob = mutableMapOf<String,Recording>()
        for (row in current.values) if (row.visible(account)) {
            row.cabinet[account]?.let { byJob[it.id] = row }
            row.jobs[account]?.let { byJob[it] = row }
        }
        val added = mutableListOf<Recording>()
        val updates = mutableMapOf<String,(Recording) -> Recording>()
        for ((id,listed) in batch.entries) {
            context.ensureActive()
            val local = listed.stringOrNull("localId")?.let { UUID.fromString(it).toString() }
            val row = byJob[id] ?: current[local]?.takeIf { it.visible(account) }
            var entry = listed
            // Только исходное устройство знает недостающую дату. Дата и
            // доступность аудио могут смениться без правок расшифровки.
            if (row != null && row.owner == null && row.deleted == null && entry.optBoolean("needsRecordedAt")) {
                entry = api.setRecordedAt(user,id,row.created / 1000.0)
            }
            val cached = row?.cloud(account)
            val unchanged = cached?.takeIf { it.id == id && it.version == entry.getLong("version") }
            val copy = if (unchanged != null) {
                val audioAvailable = entry.getBoolean("audio")
                if (unchanged.audio == audioAvailable && row.withRecordedAt(entry) === row && row.jobs[account] != id) continue
                unchanged.copy(audio=audioAvailable)
            } else {
                val result = api.get(user,id)
                entry = result.getJSONObject("entry")
                snapshot(entry,Transcript.read(result.getJSONObject("document")))
            }
            if (row == null) {
                // localId другого аккаунта не даёт права открыть его файл.
                added += Recording(entry.getString("title"),id=local?.takeUnless { it in current } ?: UUID.randomUUID().toString(),
                    created=(entry.getDouble("created")*1000).roundToLong(),duration=entry.getLong("duration"),
                    owner=account,deleted=copy.trashedAt,cabinet=mapOf(account to copy)).withRecordedAt(entry)
            } else {
                // Применяем правку к актуальной строке, сохраняя переименование
                // и состояние корзины, даже если они изменились во время запроса.
                updates[row.id] = { live ->
                    if (unchanged == null) live.receive(account,entry,copy)
                    else live.withRecordedAt(entry).copy(
                        cabinet=live.cabinet + (account to (live.cloud(account) ?: copy).copy(audio=copy.audio)),
                        jobs=if (live.jobs[account] == id) live.jobs - account else live.jobs)
                }
            }
        }
        context.ensureActive()
        db.applySync(account,batch.cursor) { rows ->
            // Только полный успешный обход даёт право считать отсутствие
            // записи удалением. В обычной порции нужны явные removedIds.
            var changed = false
            val merged = rows.map { row ->
                val updated = updates[row.id]?.invoke(row) ?: row
                val remote = updated.cloud(account)
                val result = if (remote != null && (remote.id in batch.removed ||
                        (batch.snapshot && remote.id !in batch.entries))) {
                    // Больше нет объекта, к которому можно отправить
                    // отложенные изменения. Сохраняем обе версии текста.
                    updated.copy(suppressed=updated.suppressed + account,
                        cabinet=updated.cabinet + (account to remote.copy(pending=emptySet(),conflicts=emptySet())))
                } else updated
                if (result !== row) changed = true
                result
            }
            if (added.isNotEmpty()) added + merged else if (changed) merged else rows
        }
    }

    private suspend fun publish(user: Account, id: String) {
        while (true) {
            currentCoroutineContext().ensureActive()
            val row = db.require(id)
            val old = row.cloud(user.id) ?: return
            if (old.pending.isEmpty()) return
            val data = obj("version" to old.version)
            if ("title" in old.pending) data.put("title",row.title)
            if ("document" in old.pending) data.put("document",checkNotNull(row.local).json())
            // JSON null означает восстановление. Отсутствие поля означает
            // отсутствие действия с корзиной, даже при изменении текста.
            if ("trashedAt" in old.pending) data.put("trashedAt",row.deleted?.div(1000.0) ?: JSONObject.NULL)
            val entry = try {
                api.patch(user,old.id,data)
            } catch (e: CloudError) {
                if (e.status == 404 || e.status == 405) return // Удаление или старый API. Сверяем в pull.
                if (e.status != 409) throw e
                val result = api.get(user,old.id)
                if (result.getJSONObject("entry").getLong("version") == old.version) throw e
                accept(user,result,row.id)
                continue
            }
            val saved = snapshot(entry,if ("document" in old.pending) checkNotNull(row.local) else old.text)
            db.change(id) { it.receive(user.id,entry,saved,row) }
            return
        }
    }

    suspend fun synchronize(user: Account, report: Progress) {
        val context = currentCoroutineContext()
        // Сначала отправляем изменения относительно сохранённой версии.
        // Устройство без локальных правок всё равно получает дельту.
        for (row in db.items) if (row.visible(user.id) && row.cloud(user.id)?.pending?.isNotEmpty() == true)
            publish(user,row.id)
        val interrupted = db.items.filter { it.initial != null && it.localOwner == user.id }
        pull(user)
        // Если дельта уже содержит созданный localId, не нужен повторный
        // PUT. Завершаем обмен новыми изменениями в этом же цикле.
        for (row in interrupted) if (db.get(row.id)?.cloud(user.id) != null) publish(user,row.id)
        val candidates = db.items.filter { it.visible(user.id) && (it.deleted == null || it.trashAccount == user.id) && it.local != null &&
            it.cloud(user.id) == null && user.id !in it.suppressed && user.id !in it.jobs }
        for ((index,candidate) in candidates.withIndex()) {
            context.ensureActive()
            val row = db.get(candidate.id) ?: continue
            if (row.deleted != null && row.trashAccount != user.id) continue
            report("Синхронизация",index*100/candidates.size)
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
                local=it.local ?: copy.text, localEdited=if (it.local == null) copy.documentVersion > 0 else it.localEdited,
                deleted=if (both) System.currentTimeMillis() else it.deleted)
        }
    }

    internal suspend fun transcribe(user: Account, row: Recording, speakers: Boolean, approved: Price?,
                                    dictionary: DictationDictionary = DictationDictionary("", ""),
                                    report: Progress): Price? {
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
            db.change(row.id) { it.copy(jobs=it.jobs + (user.id to job),
                localOwner=if (it.owner == null) user.id else it.localOwner) }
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
                    // Сервер сохраняет готовый текст с заменами. При получении
                    // и синхронизации его повторно через словарь не пропускаем.
                    api.start(user,id,dictionary)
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

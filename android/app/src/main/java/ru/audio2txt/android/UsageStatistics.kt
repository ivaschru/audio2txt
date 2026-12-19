package ru.audio2txt.android

import java.io.IOException
import java.time.LocalDate
import java.time.ZoneId
import java.util.concurrent.TimeUnit
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

/** Коды общие с остальными клиентами. Никогда не передаём текст
 * исключения, параметры файла или данные авторизованного кабинета. */
internal enum class UsageEvent(val code: String) {
    ACTIVE("active"), TRANSCRIPT_OK("transcript_ok"), TRANSCRIPT_ERROR("transcript_error"),
    DICTATION_OK("dictation_ok"), DICTATION_ERROR("dictation_error")
}

internal class UsageStatistics(
    private val lastDay: () -> Long, private val saveDay: (Long) -> Unit,
    private val endpoint: String = "https://audio2txt.ru/api/v1/android/usage"
) {
    // Собственный диспетчер позволяет выключить отправку, не прерывая
    // скачивание моделей, вход или синхронизацию с сервером.
    private val client = OkHttpClient.Builder().followRedirects(false)
        .retryOnConnectionFailure(false).callTimeout(10, TimeUnit.SECONDS).build()

    fun stop() = client.dispatcher.cancelAll()

    fun record(event: UsageEvent, enabled: Boolean,
               day: Long = LocalDate.now(ZoneId.of("Europe/Moscow")).toEpochDay()) {
        if (!enabled) return
        if (event == UsageEvent.ACTIVE) {
            if (lastDay() >= day) return
            saveDay(day)
        }
        val request = Request.Builder().url(endpoint).header("User-Agent","Audio2TXT")
            .post(event.code.toByteArray(Charsets.US_ASCII).toRequestBody("application/octet-stream".toMediaType())).build()
        client.newCall(request).enqueue(object : Callback {
            // Отчёт приблизительный. Потеря сети не задерживает выдачу текста.
            override fun onFailure(call: Call, e: IOException) = Unit
            override fun onResponse(call: Call, response: Response) = response.close()
        })
    }
}

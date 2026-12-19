package ru.audio2txt.android

import java.util.concurrent.TimeUnit
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.*
import org.junit.Test

class UsageStatisticsTest {
    @Test fun onlyEnabledEventsAndOneOpenPerDay() {
        MockWebServer().use { server ->
            var last = 0L
            val stats = UsageStatistics({ last }, { last = it }, server.url("/api/v1/android/usage").toString())
            // Отказ не расходует дневное открытие и не создаёт запрос.
            for (event in UsageEvent.entries) stats.record(event,false,1)
            assertEquals(0L,last)
            for (event in UsageEvent.entries + UsageEvent.ACTIVE) {
                server.enqueue(MockResponse().setResponseCode(204))
                stats.record(event,true,if (last == 1L && event == UsageEvent.ACTIVE) 2L else 1L)
                val req = server.takeRequest(3, TimeUnit.SECONDS)!!
                assertEquals("/api/v1/android/usage",req.path)
                assertEquals(event.code,req.body.readUtf8())
                assertEquals("application/octet-stream",req.getHeader("Content-Type"))
                assertNull(req.getHeader("Cookie"))
                assertNull(req.getHeader("Authorization"))
                stats.record(UsageEvent.ACTIVE,true,last)
            }
            assertEquals(2L,last)
            assertNull(server.takeRequest(150,TimeUnit.MILLISECONDS))
        }
    }
}

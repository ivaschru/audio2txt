package ru.audio2txt.android

import org.junit.Assert.*
import org.junit.Test

class StreamTest {
    @Test fun noByteFromNextModelRange() {
        val raw = ByteArray(100) { it.toByte() }.inputStream()
        raw.skip(7)
        val window = WindowStream(raw,20)
        assertEquals(7,window.read())
        assertArrayEquals(ByteArray(19) { (it+8).toByte() },window.readBytes())
        assertEquals(-1,window.read())
        assertEquals(27,raw.read())
    }
}

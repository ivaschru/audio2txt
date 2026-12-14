package ru.audio2txt.android

import org.junit.Assert.*
import org.junit.Test

class PlaybackTest {
    private val calls = mutableListOf<String>()
    private val session = Playback(
        setPlaying = { calls.add(if (it) "start" else "pause") },
        seekTo = { calls.add("seek $it") }
    )

    @Test fun dragWaitsForFinalSeekBeforeResume() {
        session.play(null)
        session.prepared()
        session.beginSeek()
        assertEquals(listOf("start","pause"), calls)
        session.finishSeek(15040)
        assertEquals(15040, session.target)
        assertEquals("seek 15040", calls.last())
        session.seekComplete()
        assertNull(session.target)
        assertEquals(listOf("start","pause","seek 15040","start"), calls)
    }

    @Test fun seekBeforeFirstPlayAndFromPauseStaysSilent() {
        session.finishSeek(2000)
        session.prepared()
        session.seekComplete()
        assertEquals(listOf("seek 2000"), calls)
        session.play(null)
        session.play(null)
        session.beginSeek()
        session.finishSeek(8000)
        session.seekComplete()
        assertEquals(listOf("seek 2000","start","pause","seek 8000"), calls)
    }

    @Test fun cancelDuringPreparationDoesNotMovePlayback() {
        session.play(null)
        session.beginSeek()
        session.prepared()
        assertTrue(calls.isEmpty())
        session.finishSeek(null)
        assertEquals(listOf("start"), calls)
    }

    @Test fun secondDragCannotResumeFromEarlierTimestamp() {
        session.play(1234)
        session.prepared()
        session.beginSeek()
        session.finishSeek(9000)
        assertEquals(9000, session.target)
        session.seekComplete()
        assertEquals(listOf("seek 1234","seek 9000"), calls)
        session.seekComplete()
        assertEquals("start", calls.last())
        session.completed()
        session.finishSeek(500)
        session.seekComplete()
        assertEquals("seek 500", calls.last())
    }
}

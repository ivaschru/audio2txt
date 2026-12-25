package ru.audio2txt.android

import org.junit.Assert.assertThrows
import org.junit.Test

class PhraseSignalTest {
    @Test fun digitalSilenceCannotBecomeDictation() {
        val signal = PhraseSignal()
        repeat(64) { signal.accept(0.0) }
        assertThrows(IllegalStateException::class.java) { signal.finish() }
    }

    @Test fun pausesAndQuietSpeechAreValid() {
        val signal = PhraseSignal()
        repeat(64) { signal.accept(0.0) }
        signal.accept(1.0)
        repeat(64) { signal.accept(0.0) }
        signal.finish()
    }

    @Test fun interruptedPhraseIsRejectedEvenOnConcurrentStop() {
        val signal = PhraseSignal()
        signal.accept(100.0)
        signal.interrupt()
        assertThrows(IllegalStateException::class.java) { signal.checkInput() }
        signal.accept(100.0)
        assertThrows(IllegalStateException::class.java) { signal.finish() }
    }
}

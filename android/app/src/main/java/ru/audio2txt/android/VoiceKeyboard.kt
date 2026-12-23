package ru.audio2txt.android

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.inputmethodservice.InputMethodService
import android.text.InputType
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal fun passwordField(type: Int): Boolean {
    val variation = type and InputType.TYPE_MASK_VARIATION
    return when (type and InputType.TYPE_MASK_CLASS) {
        InputType.TYPE_CLASS_NUMBER -> variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD
        InputType.TYPE_CLASS_TEXT -> variation == InputType.TYPE_TEXT_VARIATION_PASSWORD ||
            variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD ||
            variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD
        else -> false
    }
}

/** IME не читает содержимое поля. Фразу отправляем один раз через commitText
 * тому же редактору. Скрытие панели и смена поля отменяют и запись, и
 * распознавание. Клавиша ввода никогда не нажимается после вставки сама. */
class VoiceKeyboard : InputMethodService() {
    private val app get() = application as AudioApp
    private lateinit var status: TextView
    private lateinit var action: Button
    private lateinit var cancel: Button
    private var phrase: VoicePhrase? = null
    private var task: Job? = null
    private var repeatDelete: Job? = null
    private var secure = false
    private fun dp(value: Int) = (value*resources.displayMetrics.density).toInt()

    override fun onEvaluateFullscreenMode() = false
    override fun onCreateInputView(): View {
        val dark = app.isDark
        val ink = Color.parseColor(if (dark) "#F2EFEB" else "#202623")
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(6),dp(6),dp(6),dp(8))
            setBackgroundColor(Color.parseColor(if (dark) "#1C1C1E" else "#F2EEE8"))
        }
        // В режиме жестов и при трёх системных клавишах высота нижней
        // панели различается, особенно при обязательном edge-to-edge.
        androidx.core.view.ViewCompat.setOnApplyWindowInsetsListener(panel) { view, insets ->
            val bars=insets.getInsets(androidx.core.view.WindowInsetsCompat.Type.navigationBars())
            view.setPadding(dp(6)+bars.left,dp(6),dp(6)+bars.right,dp(8)+bars.bottom)
            insets
        }
        fun line() = LinearLayout(this).also { panel.addView(it,-1,dp(58)) }
        fun LinearLayout.key(label: String, title: String = label, weight: Float = 1f,
                             primary: Boolean = false, button: Button = Button(this@VoiceKeyboard),
                             press: () -> Unit): Button {
            val key = button.apply {
                text = label
                contentDescription = title
                isAllCaps = false
                textSize = if (label.length == 1) 23f else 16f
                setTextColor(if (primary) Color.WHITE else ink)
                setPadding(0,0,0,0)
                background = GradientDrawable().apply {
                    cornerRadius = dp(13).toFloat()
                    setColor(Color.parseColor(if (primary) "#A43D1D" else if (dark) "#353437" else "#FCFAF7"))
                }
                setOnClickListener { press() }
            }
            addView(key,LinearLayout.LayoutParams(0,-1,weight).apply { setMargins(dp(3),dp(3),dp(3),dp(3)) })
            return key
        }
        status = TextView(this).apply {
            textSize = 14f
            gravity = Gravity.CENTER
            setTextColor(ink)
            setPadding(dp(6),dp(5),dp(6),dp(5))
        }
        panel.addView(status,-1,-2)
        line().apply {
            action = key("Диктовать",weight=4f,primary=true) {
                val current = phrase
                if (current == null) begin() else {
                    action.isEnabled = false
                    current.stop()
                }
            }
            cancel = key("×","Отменить диктовку") { reset() }
        }
        line().apply {
            for (p in listOf(",",".","?","!","–",":")) key(p) { currentInputConnection?.commitText(p,1) }
        }
        line().apply {
            key("🌐","Сменить клавиатуру") {
                reset()
                getSystemService(InputMethodManager::class.java).showInputMethodPicker()
            }
            key("Пробел",weight=3f) { currentInputConnection?.commitText(" ",1) }
            key("⌫","Удалить символ",button=DeleteButton()) { eraseCharacter() }
            key("↵","Ввод") {
                if (!sendDefaultEditorAction(true)) currentInputConnection?.commitText("\n",1)
            }
        }
        idle()
        return panel
    }

    // Короткое нажатие и TalkBack удаляют ровно один символ через
    // performClick. Удержание повторяет действие, пока палец над кнопкой.
    private inner class DeleteButton : Button(this@VoiceKeyboard) {
        override fun performClick() = super.performClick()
        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    isPressed = true
                    performClick()
                    repeatDelete?.cancel()
                    repeatDelete = app.scope.launch {
                        delay(400)
                        var interval = 150L
                        while (true) {
                            eraseCharacter()
                            delay(interval)
                            interval = maxOf(36L,interval-9)
                        }
                    }
                }
                MotionEvent.ACTION_MOVE -> if (event.x<0 || event.y<0 || event.x>=width || event.y>=height)
                    stopDelete(this)
                MotionEvent.ACTION_UP,MotionEvent.ACTION_CANCEL -> stopDelete(this)
            }
            return true
        }
    }

    private fun eraseCharacter() = sendDownUpKeyEvents(KeyEvent.KEYCODE_DEL)
    private fun stopDelete(view: View) { repeatDelete?.cancel(); view.isPressed=false }
    private fun caption(label: String) {
        action.text=label
        action.contentDescription=label
    }
    private fun idle(message: String? = null) {
        if (!::action.isInitialized) return
        caption("Диктовать")
        action.isEnabled = !secure
        cancel.visibility = View.GONE
        status.text = message ?: if (secure) "Диктовка в поле пароля отключена" else "Audio2TXT · На устройстве"
    }
    private fun reset() {
        repeatDelete?.cancel()
        phrase=null
        task?.cancel()
        task=null
        idle()
    }
    private fun begin() {
        val target = currentInputConnection ?: return
        if (secure) return
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
            return idle("Разрешите микрофон в приложении Audio2TXT")
        if (!app.canDictate) return idle("Скачайте GigaAM в приложении Audio2TXT")
        if (app.capture != null) return idle("Сначала завершите запись в Audio2TXT")
        val mic = VoicePhrase()
        phrase=mic
        status.text="Включаю микрофон…"
        action.isEnabled=false
        cancel.visibility=View.VISIBLE
        task=app.scope.launch {
            var failure: String? = null
            try {
                app.initialize()
                var started=false
                val wav=mic.record { take ->
                    if (!started) {
                        caption("Вставить текст")
                        action.isEnabled=true
                        started=true
                    }
                    status.text=getString(R.string.voice_seconds,take.seconds.toInt())
                }
                status.text="Распознавание речи…"
                val text=app.recognizePhrase(wav)
                if (phrase === mic && currentInputConnection === target && isInputViewShown &&
                    !target.commitText(text,1)) failure="Поле не приняло текст"
            } catch (e: Exception) {
                if (e !is CancellationException) failure=e.localizedMessage ?: "Диктовка прервана"
            } finally {
                if (phrase === mic) {
                    phrase=null
                    idle(failure)
                }
            }
        }
    }
    override fun onStartInput(attribute: EditorInfo, restarting: Boolean) {
        super.onStartInput(attribute,restarting)
        secure=passwordField(attribute.inputType)
        reset()
    }
    override fun onFinishInputView(finishingInput: Boolean) { reset(); super.onFinishInputView(finishingInput) }
    override fun onFinishInput() { reset(); super.onFinishInput() }
    override fun onWindowHidden() { reset(); super.onWindowHidden() }
    override fun onDestroy() { reset(); super.onDestroy() }
}

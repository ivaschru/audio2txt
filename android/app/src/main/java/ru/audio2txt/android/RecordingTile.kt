package ru.audio2txt.android

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Intent
import android.os.Build
import android.service.quicksettings.TileService

// Ничего не закрепляем в шторке и не предлагаем добавить плитку при старте.
// Как и у системной трансляции на iPhone, только явное действие пользователя
// вне обычной записи даёт повод запросить разовое разрешение на захват.
class RecordingTile : TileService() {
    override fun onClick() {
        super.onClick()
        if (isLocked) unlockAndRun { openRecorder() } else openRecorder()
    }

    @Suppress("DEPRECATION")
    private fun openRecorder() {
        // Системный запрос показывает уже открытая Activity. Служба плитки
        // не получает микрофон, разрешение MediaProjection или файл записи.
        val open = Intent().setComponent(entry(packageName))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, open, PendingIntent.FLAG_IMMUTABLE))
        } else {
            startActivityAndCollapse(open)
        }
    }

    companion object {
        fun entry(applicationId: String) = ComponentName(applicationId, "ru.audio2txt.android.PlaybackCapture")
    }
}

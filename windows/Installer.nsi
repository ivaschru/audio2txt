Unicode true
RequestExecutionLevel user
Name "Audio2TXT"
OutFile "${OUTPUT}"
InstallDir "$LOCALAPPDATA\Programs\Audio2TXT"
Icon "Resources\Audio2TXT.ico"
UninstallIcon "Resources\Audio2TXT.ico"
SetCompressor /SOLID zlib
VIProductVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "Audio2TXT"
; VIProductVersion заполняет числовое поле. Для сверки при подписи
; установщику и программе удаления нужна и текстовая версия продукта.
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "FileDescription" "Audio2TXT для Windows x64"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "Audio2TXT"

!include "MUI2.nsh"
!include "FileFunc.nsh"
; NSIS generates the uninstaller inside the build. Sign its temporary
; executable before it is embedded so upgrades preserve publisher identity.
!ifdef SIGN_TOOL
    !uninstfinalize '"${SIGN_TOOL}" "%1"' = 0
!endif
!include "nsDialogs.nsh"
Var UpdateMode
Var DisableUsageBox
Var DisableUsage

; Вместо отдельного согласия после запуска показываем правила на первом
; экране. Установка по умолчанию не меняет прежний выбор. В тихом режиме
; этот экран пропускается, переменная DisableUsage остаётся пустой.
Page custom ShowPrivacy LeavePrivacy

!insertmacro MUI_PAGE_INSTFILES
; После обычной установки программу можно запустить сразу. При /S
; страницу пропускаем. /UPDATE отдельно запускает клиент в трее.
!define MUI_FINISHPAGE_RUN "$INSTDIR\Versions\${VERSION}\Audio2TXT.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Запустить Audio2TXT"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "Russian"

Function ShowPrivacy
    !insertmacro MUI_HEADER_TEXT "Установка Audio2TXT" "Программа будет доступна в вашем профиле Windows."
    nsDialogs::Create 1018
    Pop $0
    ${NSD_CreateLabel} 0 0 100% 29u "Локальная расшифровка выполняется на компьютере. Звук передаётся в облако, только если вы выбрали облачную обработку."
    Pop $0
    ${NSD_CreateLabel} 0 32u 100% 52u "При первой установке статистика включена. При обновлении сохраняется ваш выбор. На audio2txt.ru передаётся только код события — открытие за день, успех или ошибка расшифровки или диктовки. В статистике нет звука, текста и идентификатора устройства."
    Pop $0
    ${NSD_CreateCheckbox} 0 87u 100% 17u "Отключить отправку статистики на этом компьютере"
    Pop $DisableUsageBox
    ${NSD_CreateLink} 0 111u 100% 15u "Политика конфиденциальности Audio2TXT"
    Pop $0
    ${NSD_OnClick} $0 OpenPolicy
    nsDialogs::Show
FunctionEnd

Function OpenPolicy
    Pop $0
    ExecShell "open" "https://audio2txt.ru/audio/legal/privacy"
FunctionEnd

Function LeavePrivacy
    ${NSD_GetState} $DisableUsageBox $DisableUsage
FunctionEnd

Section "Audio2TXT" SecMain
    SetShellVarContext current
    ; Беты с одинаковым номером X.Y.Z используют один каталог. При
    ; автообновлении ждём выхода приложения до первой записи в него.
    ; У обычной установки нет /UPDATE и нет автоматического перезапуска.
    ${GetParameters} $0
    ClearErrors
    ${GetOptions} $0 "/UPDATE" $1
    IfErrors CopyFilesNow
    StrCpy $UpdateMode "1"
    System::Call 'kernel32::OpenMutexW(i 0x100000, i 0, w "Local\Audio2TXT.Library") p.r2'
    StrCmp $2 0 CopyFilesNow
    System::Call 'kernel32::WaitForSingleObject(p r2, i 60000) i.r3'
    System::Call 'kernel32::CloseHandle(p r2)'
    StrCmp $3 0 CopyFilesNow
    StrCmp $3 128 CopyFilesNow CopyFailed
CopyFilesNow:
    SetOutPath "$INSTDIR\Versions\${VERSION}"
    ClearErrors
    ; A new version gets its own directory. A failed copy does not
    ; replace the shortcut to a different, working version.
    File /r "${PAYLOAD}\*"
    IfErrors CopyFailed
    ; Статистика хранится только на этом ПК. Существующий settings.json
    ; читает сам клиент при следующем запуске. NSIS не должен затирать
    ; горячие клавиши и словарь и не пишет ничего при отмене мастера.
    ${If} $DisableUsage == ${BST_CHECKED}
        ClearErrors
        CreateDirectory "$LOCALAPPDATA\Audio2TXT"
        FileOpen $0 "$LOCALAPPDATA\Audio2TXT\disable-usage.once" w
        IfErrors PrivacyFailed
        FileClose $0
    ${EndIf}
    WriteUninstaller "$INSTDIR\Uninstall.exe"
    ; Upgrade only an existing opt-in. Do not enable startup by installing.
    ReadRegStr $0 HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "Audio2TXT"
    StrCmp $0 "" +2
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "Audio2TXT" '"$INSTDIR\Versions\${VERSION}\Audio2TXT.exe" --tray'
    CreateDirectory "$SMPROGRAMS\Audio2TXT"
    CreateShortcut "$SMPROGRAMS\Audio2TXT\Audio2TXT.lnk" "$INSTDIR\Versions\${VERSION}\Audio2TXT.exe"
    CreateShortcut "$SMPROGRAMS\Audio2TXT\Удалить Audio2TXT.lnk" "$INSTDIR\Uninstall.exe"
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Audio2TXT" "DisplayName" "Audio2TXT"
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Audio2TXT" "DisplayVersion" "${VERSION}"
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Audio2TXT" "UninstallString" '"$INSTDIR\Uninstall.exe"'
!ifdef NEEDS_RUNTIME
    DetailPrint "Для запуска нужен Microsoft Windows Desktop Runtime 10 x64."
!endif
    StrCmp $UpdateMode "1" 0 Done
    Exec '"$INSTDIR\Versions\${VERSION}\Audio2TXT.exe" --tray'
    Goto Done
PrivacyFailed:
    MessageBox MB_OK|MB_ICONSTOP "Не удалось отключить статистику. Проверьте доступ к папке данных Audio2TXT и повторите установку." /SD IDOK
    Abort
CopyFailed:
    MessageBox MB_OK|MB_ICONSTOP "Не удалось записать файлы Audio2TXT. Закройте приложение и повторите установку." /SD IDOK
    Abort
Done:
SectionEnd

Section "Uninstall"
    SetShellVarContext current
    Delete "$SMPROGRAMS\Audio2TXT\Audio2TXT.lnk"
    Delete "$SMPROGRAMS\Audio2TXT\Удалить Audio2TXT.lnk"
    RMDir "$SMPROGRAMS\Audio2TXT"
    ; Data is stored separately at LOCALAPPDATA\Audio2TXT.
    RMDir /r "$INSTDIR\Versions"
    Delete "$INSTDIR\Uninstall.exe"
    RMDir "$INSTDIR"
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "Audio2TXT"
    DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Audio2TXT"
SectionEnd

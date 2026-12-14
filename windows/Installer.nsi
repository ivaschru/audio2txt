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
VIAddVersionKey "FileDescription" "Audio2TXT для Windows x64"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "Audio2TXT"

!include "MUI2.nsh"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "Russian"

Section "Audio2TXT" SecMain
    SetShellVarContext current
    SetOutPath "$INSTDIR\Versions\${VERSION}"
    ClearErrors
    ; A new version gets its own directory. A failed copy does not
    ; replace the shortcut to a different, working version.
    File /r "${PAYLOAD}\*"
    IfErrors CopyFailed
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
    Goto Done
CopyFailed:
    MessageBox MB_OK|MB_ICONSTOP "Не удалось записать файлы Audio2TXT. Закройте приложение и повторите установку."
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

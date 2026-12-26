; Amai 加在 Tauri 的安装模板（tauri-bundler 的 installer.nsi）里的部分，经 `installerHooks` 插入。模板照原样用，这里只改几处与
; Amai 不合的：
;
;   - 程序装在 %LOCALAPPDATA%\Programs\<名字>。模板缺省的 %LOCALAPPDATA%\<名字> 正是 Amai 存数据的地方。
;   - 替换或删除文件之前，先请正在运行的 Amai 正常退出：停止采集，保存已经采到的，关掉它的 Hub。模板自己的做法是强行结束。
;   - 卸载从不删除数据。模板的"删除应用数据"删的是 Tauri 的缺省目录，Amai 不用它们；去掉这一项，改成说明数据留在哪里。
;
; 这个文件在模板的开头被包含，那时还没有 PRODUCTNAME 等定义，用到它们的都写在后面才展开的宏里。

!define RUNKEY "Software\Microsoft\Windows\CurrentVersion\Run"
!define MUI_CUSTOMFUNCTION_GUIINIT Prepare

; 开始安装时登录启动的登记，没有登记时是空的。
Var OpenAtLogin
; 让开的文件改成的名字。
Var Aside

; 模板的确认页，去掉那个选项，加上说明。
!macroundef MUI_UNPAGE_CONFIRM
!macro MUI_UNPAGE_CONFIRM
  !undef MUI_PAGE_CUSTOMFUNCTION_SHOW
  !undef MUI_PAGE_CUSTOMFUNCTION_LEAVE
  !define MUI_UNCONFIRMPAGE_TEXT_TOP "$(keepsData)"
  !insertmacro MUI_UNPAGE_INIT
  !insertmacro MUI_PAGEDECLARATION_CONFIRM
!macroend

!macro NSIS_HOOK_PREFINISHPAGE
  ; 开始菜单里已经有了；要不要再放一个到桌面上由用户勾选。
  !define MUI_FINISHPAGE_SHOWREADME_NOTCHECKED

  ; 数据目录的名字，与 src/node/core/src/instance.rs 相同："Amai"、"Amai-Dev"。
  !searchreplace DATAFOLDER "${PRODUCTNAME}" " " "-"

  ; 语言文件还没有载入，只能写语言的编号。英语在最前面：系统是其他语言时用第一个。
  LangString keepsData 1033 "${PRODUCTNAME} will be uninstalled from the folder below. Your data is not deleted: it stays in $LOCALAPPDATA\${DATAFOLDER}, and ${PRODUCTNAME} finds it again if you reinstall. Delete that folder yourself if you no longer want it."
  LangString keepsData 2052 "将从下面的文件夹卸载 ${PRODUCTNAME}。你的数据不会被删除：它留在 $LOCALAPPDATA\${DATAFOLDER}，重新安装之后 ${PRODUCTNAME} 会接着使用。不再需要时，请自己删除那个文件夹。"
  LangString keepsData 1041 "以下のフォルダから ${PRODUCTNAME} をアンインストールします。データは削除されず、$LOCALAPPDATA\${DATAFOLDER} に残ります。再インストールすると、そのまま引き続き使えます。不要な場合は、このフォルダをご自身で削除してください。"

  ; 窗口出现之前。
  Function Prepare
    ReadRegStr $OpenAtLogin HKCU "${RUNKEY}" "${PRODUCTNAME}"
    ${If} $INSTDIR == "$LOCALAPPDATA\${PRODUCTNAME}"
      StrCpy $INSTDIR "$LOCALAPPDATA\Programs\${PRODUCTNAME}"
    ${EndIf}
  FunctionEnd

  ; 在选择目录的页面上，每次改动之后调用；Abort 表示不能装在这里。
  Function .onVerifyInstDir
    ${If} $INSTDIR == "$LOCALAPPDATA\${DATAFOLDER}"
      Abort
    ${EndIf}
  FunctionEnd
!macroend

; 正在运行的程序不能覆盖，也不能删除，但可以改名。先试临时目录；它与程序不在同一个卷上时，留在原处，下一次再清理。
!macro MOVE_ASIDE program
  ClearErrors
  Delete "$INSTDIR\${program}"
  ${If} ${Errors}
    GetTempFileName $Aside
    Delete $Aside
    ClearErrors
    Rename "$INSTDIR\${program}" $Aside
    ${If} ${Errors}
      GetTempFileName $Aside $INSTDIR
      Delete $Aside
      Rename "$INSTDIR\${program}" $Aside
    ${EndIf}
  ${EndIf}
!macroend

!macro FREE_FILES
  ; 由已经安装的那一份去请正在运行的退出，它等到对方收尾完（最多 20 秒）。没有退出的，模板接着处理。
  ${If} ${FileExists} "$INSTDIR\${MAINBINARYNAME}.exe"
    ExecWait '"$INSTDIR\${MAINBINARYNAME}.exe" --quit'
  ${EndIf}
  ; amai-mcp.exe 是外部的 Agent 启动的，它们不知道要升级，会一直开着。
  Delete "$INSTDIR\ns*.tmp"
  !insertmacro MOVE_ASIDE amai-hub.exe
  !insertmacro MOVE_ASIDE amai-mcp.exe
!macroend

!macro NSIS_HOOK_PREINSTALL
  ; 静默安装没有窗口，也就没有调用过 Prepare，而且模板已经建好了缺省的目录。
  ${If} ${Silent}
    StrCpy $Aside $INSTDIR
    Call Prepare
    ${If} $INSTDIR != $Aside
      SetOutPath $INSTDIR
      RMDir $Aside
    ${EndIf}
  ${EndIf}
  !insertmacro FREE_FILES
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ; 手动升级时，模板建议先卸载旧版本，登录启动的登记会跟着去掉。用户没有要改这个设置。
  ${If} $OpenAtLogin != ""
    WriteRegStr HKCU "${RUNKEY}" "${PRODUCTNAME}" '"$INSTDIR\${MAINBINARYNAME}.exe" --background'
  ${EndIf}
  ; 卸载程序用同一种语言。静默安装时模板不会记下来，卸载就会先弹出选择语言的窗口。
  WriteRegStr HKCU "${MANUPRODUCTKEY}" "Installer Language" $LANGUAGE
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  !insertmacro FREE_FILES
!macroend

!macro NSIS_HOOK_POSTUNINSTALL
  ; 模板只在删除数据时才去掉安装的记录。
  ${If} $UpdateMode <> 1
    DeleteRegKey HKCU "${MANUPRODUCTKEY}"
    DeleteRegKey /ifempty HKCU "${MANUKEY}"
  ${EndIf}
!macroend

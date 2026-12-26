; Amai 加在 Tauri 的安装模板（tauri-bundler 的 installer.nsi）里的部分，经 `installerHooks` 插入。模板照原样用，这里只改几处与
; Amai 不合的：
;
;   - 程序装在 %LOCALAPPDATA%\Programs\<名字>。模板缺省的 %LOCALAPPDATA%\<名字> 正是 Amai 存数据的地方。
;   - 替换或删除文件之前，先请正在运行的 Amai 正常退出：停止采集，保存已经采到的，关掉它的 Hub。模板自己的做法是强行结束。
;   - 旧的程序先改名让开，装好之后才删除。中途失败时改回来，不会留下一个缺了 Hub 的应用。
;   - 卸载从不删除数据。模板的"删除应用数据"删的是 Tauri 的缺省目录，Amai 不用它们；去掉这一项，改成说明数据留在哪里。
;
; 这个文件在模板的开头被包含，那时还没有 PRODUCTNAME 等定义，用到它们的都写在后面才展开的宏里。

!define RUNKEY "Software\Microsoft\Windows\CurrentVersion\Run"
!define MUI_CUSTOMFUNCTION_GUIINIT Prepare

; 开始安装时登录启动的登记，没有登记时是空的。
Var OpenAtLogin
; 模板建好的缺省目录。
Var DefaultDirectory
; 三个程序让开之后的完整路径，没有让开时是空的。
Var AsideApp
Var AsideHub
Var AsideMcp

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

  ; 语言文件还没有载入，只能写语言的编号。英语在最前面：系统是其他语言时用第一个。这里最多显示三行，路径单独一行。
  LangString keepsData 1033 "Your data is not deleted. It stays in this folder until you delete it yourself:$\r$\n$LOCALAPPDATA\${DATAFOLDER}"
  LangString keepsData 2052 "你的数据不会被删除。它留在下面的文件夹里，不再需要时请自己删除：$\r$\n$LOCALAPPDATA\${DATAFOLDER}"
  LangString keepsData 1041 "データは削除されず、次のフォルダに残ります。不要な場合はご自身で削除してください：$\r$\n$LOCALAPPDATA\${DATAFOLDER}"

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

  Function .onInstFailed
    !insertmacro PUT_BACK_PROGRAMS
    ; 应用内升级时用户没有在看安装程序，应用已经为它退出了：重新打开原来的，由它说明没有升级成功。
    ${If} $UpdateMode = 1
    ${AndIf} ${FileExists} "$INSTDIR\${MAINBINARYNAME}.exe"
      nsis_tauri_utils::RunAsUser "$INSTDIR\${MAINBINARYNAME}.exe" "--background"
      Pop $0
    ${EndIf}
  FunctionEnd

  Function un.onUninstFailed
    !insertmacro PUT_BACK_PROGRAMS
  FunctionEnd
!macroend

; 正在运行的程序不能覆盖，也不能删除，但可以改名。安全软件刚好在检查它时改名也会失败，过一会儿再试。
!macro SET_ASIDE program aside
  ${If} ${FileExists} "$INSTDIR\${program}"
    GetTempFileName ${aside} $INSTDIR
    Delete ${aside}
    StrCpy ${aside} "${aside}.amai"
    ${For} $0 1 20
      ClearErrors
      Rename "$INSTDIR\${program}" ${aside}
      ${IfNot} ${Errors}
        ${ExitFor}
      ${EndIf}
      Sleep 250
    ${Next}
    ${IfNot} ${FileExists} ${aside}
      StrCpy ${aside} ""
    ${EndIf}
  ${EndIf}
!macroend

!macro PUT_BACK program aside
  ${If} ${aside} != ""
    Delete "$INSTDIR\${program}"
    Rename ${aside} "$INSTDIR\${program}"
    StrCpy ${aside} ""
  ${EndIf}
!macroend

; 还在运行的删不掉，移到临时目录，下一次安装或卸载时清理。
!macro DISCARD aside
  ${If} ${aside} != ""
    ClearErrors
    Delete ${aside}
    ${If} ${Errors}
      GetTempFileName $0
      Delete $0
      Rename ${aside} "$0.amai"
    ${EndIf}
    StrCpy ${aside} ""
  ${EndIf}
!macroend

!macro FREE_PROGRAMS
  Delete "$TEMP\ns*.tmp.amai"
  Delete "$INSTDIR\ns*.tmp.amai"
  ; 由已经安装的那一份去请正在运行的退出，它等到对方收尾完（最多 20 秒）。
  StrCpy $0 0
  ${If} ${FileExists} "$INSTDIR\${MAINBINARYNAME}.exe"
    ClearErrors
    ExecWait '"$INSTDIR\${MAINBINARYNAME}.exe" --quit' $0
    ${If} ${Errors}
      StrCpy $0 0
    ${EndIf}
  ${EndIf}
  ; 没有退出时不动它，由模板接着处理：问过用户之后强行结束。
  ${If} $0 = 0
    !insertmacro SET_ASIDE "${MAINBINARYNAME}.exe" $AsideApp
  ${EndIf}
  ; amai-mcp.exe 是外部的 Agent 启动的，它又启动了一个 amai-hub.exe。它们不知道要升级，会一直开着。
  !insertmacro SET_ASIDE amai-hub.exe $AsideHub
  !insertmacro SET_ASIDE amai-mcp.exe $AsideMcp
!macroend

!macro PUT_BACK_PROGRAMS
  !insertmacro PUT_BACK "${MAINBINARYNAME}.exe" $AsideApp
  !insertmacro PUT_BACK amai-hub.exe $AsideHub
  !insertmacro PUT_BACK amai-mcp.exe $AsideMcp
!macroend

!macro DISCARD_PROGRAMS
  !insertmacro DISCARD $AsideApp
  !insertmacro DISCARD $AsideHub
  !insertmacro DISCARD $AsideMcp
!macroend

!macro NSIS_HOOK_PREINSTALL
  ; 静默安装没有窗口，也就没有调用过 Prepare，而且模板已经建好了缺省的目录。
  ${If} ${Silent}
    StrCpy $DefaultDirectory $INSTDIR
    Call Prepare
    ${If} $INSTDIR != $DefaultDirectory
      SetOutPath $INSTDIR
      RMDir $DefaultDirectory
    ${EndIf}
  ${EndIf}
  !insertmacro FREE_PROGRAMS
!macroend

!macro NSIS_HOOK_POSTINSTALL
  !insertmacro DISCARD_PROGRAMS
  ; 手动升级时，模板建议先卸载旧版本，登录启动的登记会跟着去掉。用户没有要改这个设置。
  ${If} $OpenAtLogin != ""
    WriteRegStr HKCU "${RUNKEY}" "${PRODUCTNAME}" '"$INSTDIR\${MAINBINARYNAME}.exe" --background'
  ${EndIf}
  ; 卸载程序用同一种语言。静默安装时模板不会记下来，卸载就会先弹出选择语言的窗口。
  WriteRegStr HKCU "${MANUPRODUCTKEY}" "Installer Language" $LANGUAGE
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  !insertmacro FREE_PROGRAMS
!macroend

!macro NSIS_HOOK_POSTUNINSTALL
  !insertmacro DISCARD_PROGRAMS
  ; 模板删它的时候，让开的几个还在里面。
  RMDir "$INSTDIR"
  ; 模板只在删除数据时才去掉安装的记录。
  ${If} $UpdateMode <> 1
    DeleteRegKey HKCU "${MANUPRODUCTKEY}"
    DeleteRegKey /ifempty HKCU "${MANUKEY}"
  ${EndIf}
!macroend

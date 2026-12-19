var
  PythonRoot, PythonPrevious: String;
  PythonStarted, PythonMoved, PythonVerified: Boolean;

function PythonText(const English, Chinese: String): String;
begin
  if ActiveLanguage = 'cn' then Result := Chinese else Result := English;
end;

function PythonPathIsLink(const Path: String): Boolean;
var Info: TFindRec;
begin
  Result := False;
  if FindFirst(Path, Info) then begin
    Result := (Info.Attributes and $400) <> 0;
    FindClose(Info);
  end;
end;

function PythonPathUnsafe: Boolean;
begin
  Result := PythonPathIsLink(ExpandConstant('{app}')) or
            PythonPathIsLink(ExpandConstant('{app}\runtime')) or
            PythonPathIsLink(PythonRoot) or PythonPathIsLink(PythonPrevious);
end;

function PythonUpgradeError: String;
var AppDir, Runtime: String;
begin
  AppDir := ExpandConstant('{app}');
  Runtime := AppDir + '\runtime';
  PythonRoot := Runtime + '\python';
  PythonPrevious := PythonRoot + '.igemini-previous';
  Result := '';
  if PythonPathUnsafe then
    Result := PythonText('Unsafe link in the iGemini runtime path: ', '运行时目录包含链接，请检查：') + PythonRoot
  else if FileOrDirExists(PythonPrevious) then
    Result := PythonText('Previous upgrade not finalized. Check: ', '上次升级未完成，请先检查备份：') + PythonPrevious
  else if FileOrDirExists(PythonRoot) and
          not (FileExists(AppDir + '\run-server.ps1') and
               FileExists(AppDir + '\shell\iGemini.exe') and
               FileExists(PythonRoot + '\python.exe') and
               FileExists(PythonRoot + '\python3.dll')) then
    Result := PythonText('Not an iGemini embedded Python directory: ', '无法确认此目录属于 iGemini，已停止安装：') + PythonRoot;
end;

procedure BeginPythonUpgrade;
var Problem: String;
begin
  Problem := PythonUpgradeError;
  if Problem <> '' then RaiseException(Problem);
  ExtractTemporaryFile('python-manifest.py');
  if DirExists(PythonRoot) then begin
    if not RenameFile(PythonRoot, PythonPrevious) then
      RaiseException(PythonText('Close applications using iGemini Python and retry: ', '请关闭使用 iGemini Python 的程序后重试：') + PythonRoot);
    PythonMoved := True;
    Log('Set aside the previous iGemini Python runtime.');
  end;
  PythonStarted := True;
end;

procedure VerifyPythonRuntime;
var ReturnCode: Integer;
begin
  if PythonPathUnsafe then exit;
  WizardForm.StatusLabel.Caption := PythonText('Verifying iGemini Python...', '正在校验 iGemini 的 Python 运行时…');
  PythonVerified := Exec(PythonRoot + '\python.exe',
    '-IBS "' + ExpandConstant('{tmp}\python-manifest.py') + '" verify "' +
    PythonRoot + '" "' + ExpandConstant('{app}\runtime\python.sha256') + '"',
    ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, ReturnCode) and (ReturnCode = 0);
  Log(Format('Embedded Python verification exit code: %d', [ReturnCode]));
  if PythonVerified then
    PythonVerified := DeleteFile(ExpandConstant('{app}\runtime\python.sha256'));
end;

procedure RollbackPythonUpgrade;
begin
  if not PythonStarted then exit;
  PythonStarted := False;
  if PythonPathUnsafe then begin
    Log('Unsafe path during rollback; kept the previous runtime at: ' + PythonPrevious);
    exit;
  end;
  if DirExists(PythonRoot) and not DelTree(PythonRoot, True, True, True) then
    Log('Could not remove the incomplete Python runtime.');
  if not PythonMoved then exit;
  if RenameFile(PythonPrevious, PythonRoot) then
    Log('Restored the previous iGemini Python runtime.')
  else begin
    Log('Could not restore Python from: ' + PythonPrevious);
    SuppressibleMsgBox(PythonText('Restore the previous Python runtime from: ', '请从此目录恢复旧版 Python：') + PythonPrevious, mbError, MB_OK, IDOK);
  end;
end;

procedure CommitPythonUpgrade;
begin
  if not PythonVerified then begin
    Log('iGemini Python verification failed.');
    RollbackPythonUpgrade;
    SuppressibleMsgBox(PythonText('iGemini Python verification failed. Run Setup again.', 'Python 校验失败，请重新运行安装程序。'), mbError, MB_OK, IDOK);
    exit;
  end;
  PythonStarted := False;
  if not PythonMoved then exit;
  if PythonPathUnsafe then begin
    Log('Unsafe path after upgrade; kept backup at: ' + PythonPrevious);
    exit;
  end;
  if not DelTree(PythonPrevious, True, True, True) then
    Log('Could not completely remove the inactive Python runtime: ' + PythonPrevious);
end;

function PythonReady: Boolean;
begin
  Result := PythonVerified;
end;

function GetCustomSetupExitCode: Integer;
begin
  if PythonReady then Result := 0 else Result := 10;
end;

# 在 Windows 的登录桌面上运行 E29。只用合成窗口；不改系统设置，不联网，不装东西。
# 用法：双击 run.cmd，或 powershell -ExecutionPolicy Bypass -File run-windows.ps1
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$session = [Diagnostics.Process]::GetCurrentProcess().SessionId
if ($session -eq 0 -or -not (Get-Process explorer -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session)) {
  Write-Host "This is not an interactive desktop session (session $session). Sign in and run it from the desktop." -ForegroundColor Red
  exit 2
}
$out = Join-Path $PSScriptRoot 'results'
New-Item -ItemType Directory -Force $out | Out-Null
$os = Get-CimInstance Win32_OperatingSystem
[ordered]@{
  os = $os.Caption; build = [Environment]::OSVersion.Version.ToString(); arch = $env:PROCESSOR_ARCHITECTURE
  cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
  gpu = @(Get-CimInstance Win32_VideoController | ForEach-Object { "$($_.Name) $($_.DriverVersion)" })
  session = $session; remote_desktop = ($env:SESSIONNAME -like 'RDP*')
  started = (Get-Date).ToUniversalTime().ToString('s') + 'Z'
} | ConvertTo-Json | Set-Content -Encoding UTF8 (Join-Path $out 'environment.json')

$fixture = Start-Process (Join-Path $PSScriptRoot 'fixture.exe') -ArgumentList 420 -WorkingDirectory $PSScriptRoot -NoNewWindow -PassThru
try {
  Start-Sleep 3
  if ($fixture.HasExited) { throw 'fixture.exe did not start' }
  foreach ($name in 'winprobe-rs', 'winprobe-go', 'winprobe-rs', 'winprobe-go', 'winprobe-go-sizebug') {
    $n = 1; while (Test-Path "$out\$name-$n.json") { $n++ }
    Write-Host "running $name ($n)..."
    # 经 cmd 重定向，保留原始的 UTF-8 字节。
    $p = Start-Process cmd.exe -ArgumentList "/c .\$name.exe > results\$name-$n.json 2> results\$name-$n.err" -WorkingDirectory $PSScriptRoot -NoNewWindow -PassThru
    $null = $p.Handle
    if (-not $p.WaitForExit(90000)) { & taskkill /T /F /PID $p.Id | Out-Null; "timeout" | Add-Content "$out\$name-$n.err" }
    else { "exit $($p.ExitCode)" | Add-Content "$out\$name-$n.err" }
  }
} finally {
  if (-not $fixture.HasExited) { Stop-Process -Id $fixture.Id }
}
Write-Host "Done. Results are in $out" -ForegroundColor Green

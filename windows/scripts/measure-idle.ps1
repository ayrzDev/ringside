<#
Starts Ringside, waits for it to settle, then reads the CPU time and memory of codenotch.exe and the
WebView2 processes under it over a sampling window. It reports and never judges: it exits 0 whatever
the numbers are, and stops only the processes it counted.

  pwsh scripts/measure-idle.ps1 -ExePath "$env:LOCALAPPDATA\Ringside\codenotch.exe"
#>
param(
  [Parameter(Mandatory = $true)][string]$ExePath,
  [int]$SettleSeconds = 15,
  [int]$SampleSeconds = 30
)

function Say([string]$line) {
  Write-Host $line
  if ($env:GITHUB_STEP_SUMMARY) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $line }
}

# The app and everything it started: WebView2's renderers are children of its browser process
function Get-Tree([int]$root) {
  $all = Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, Name
  $ids = @($root)
  for ($i = 0; $i -lt $ids.Count; $i++) {
    $ids += @($all | Where-Object { $_.ParentProcessId -eq $ids[$i] -and $ids -notcontains $_.ProcessId } | ForEach-Object { [int]$_.ProcessId })
  }
  @(Get-Process -Id $ids -ErrorAction SilentlyContinue | Where-Object { $_.Id -eq $root -or $_.ProcessName -eq 'msedgewebview2' })
}

$app = $null
$seen = @{}
try {
  Say "### Idle cost of $ExePath"
  $app = Start-Process -FilePath $ExePath -PassThru
  Start-Sleep -Seconds $SettleSeconds
  if ($app.HasExited) {
    Say "The app did not stay up (exit code $($app.ExitCode)), so there is nothing to measure."
  } else {
    $before = @{}
    foreach ($p in Get-Tree $app.Id) { $seen[$p.Id] = $p; $before[$p.Id] = $p.TotalProcessorTime.TotalSeconds }
    Start-Sleep -Seconds $SampleSeconds
    $cpu = 0.0
    $memory = 0
    $now = Get-Tree $app.Id
    foreach ($p in $now) {
      $seen[$p.Id] = $p
      $start = if ($before.ContainsKey($p.Id)) { $before[$p.Id] } else { 0 }
      $cpu += $p.TotalProcessorTime.TotalSeconds - $start
      $memory += $p.WorkingSet64
    }
    if ($app.HasExited) { Say "The app exited during the sample (exit code $($app.ExitCode)); the figures are partial." }
    Say ("- processes: {0} (WebView2: {1})" -f $now.Count, @($now | Where-Object ProcessName -eq 'msedgewebview2').Count)
    Say ("- CPU time over {0} s: {1:N2} s" -f $SampleSeconds, $cpu)
    Say ("- working set: {0:N0} MB" -f ($memory / 1MB))
  }
} catch {
  Say "Measurement failed: $($_.Exception.Message)"
} finally {
  if ($app -and -not $app.HasExited) { foreach ($p in Get-Tree $app.Id) { $seen[$p.Id] = $p } }
  foreach ($p in $seen.Values) {
    if (-not $p.HasExited) { Stop-Process -InputObject $p -Force -ErrorAction SilentlyContinue }
  }
}
exit 0

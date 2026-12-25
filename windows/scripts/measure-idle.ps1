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

# The app and everything it started: WebView2's renderers are children of its browser process. A
# parent id can be a dead process's, reused, so a child must have started after its parent.
function Get-Tree([int]$root) {
  $all = @(Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, Name, CreationDate, CommandLine)
  $byId = @{}
  foreach ($p in $all) { $byId[[int]$p.ProcessId] = $p }
  $ids = @($root)
  for ($i = 0; $i -lt $ids.Count; $i++) {
    $parent = $byId[[int]$ids[$i]]
    if (-not $parent) { continue }
    $ids += @($all | Where-Object { $_.ParentProcessId -eq $ids[$i] -and $ids -notcontains $_.ProcessId -and $_.CreationDate -ge $parent.CreationDate } |
      ForEach-Object { [int]$_.ProcessId })
  }
  @(Get-Process -Id $ids -ErrorAction SilentlyContinue | Where-Object { $_.Id -eq $root -or $_.ProcessName -eq 'msedgewebview2' } | ForEach-Object {
    # Chromium names what each of its processes is for on its command line
    $kind = if ($_.Id -eq $root) { 'app' }
      elseif ($byId[[int]$_.Id].CommandLine -match '--type=([a-z-]+)') { $Matches[1] }
      else { 'browser' }
    Add-Member -InputObject $_ -NotePropertyName Kind -NotePropertyValue $kind -Force -PassThru
  })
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
    $shares = @{}
    $now = Get-Tree $app.Id
    foreach ($p in $now) {
      $seen[$p.Id] = $p
      $start = if ($before.ContainsKey($p.Id)) { $before[$p.Id] } else { 0 }
      $used = $p.TotalProcessorTime.TotalSeconds - $start
      $cpu += $used
      $memory += $p.WorkingSet64
      if (-not $shares.ContainsKey($p.Kind)) { $shares[$p.Kind] = @(0, 0.0, 0) }
      $shares[$p.Kind][0] += 1
      $shares[$p.Kind][1] += $used
      $shares[$p.Kind][2] += $p.WorkingSet64
    }
    if ($app.HasExited) { Say "The app exited during the sample (exit code $($app.ExitCode)); the figures are partial." }
    Say ("- processes: {0} (WebView2: {1})" -f $now.Count, @($now | Where-Object ProcessName -eq 'msedgewebview2').Count)
    Say ("- CPU time over {0} s: {1:N2} s" -f $SampleSeconds, $cpu)
    Say ("- working set: {0:N0} MB" -f ($memory / 1MB))
    foreach ($kind in ($shares.Keys | Sort-Object)) {
      Say ("  - {0} x{1}: {2:N2} s, {3:N0} MB" -f $kind, $shares[$kind][0], $shares[$kind][1], ($shares[$kind][2] / 1MB))
    }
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

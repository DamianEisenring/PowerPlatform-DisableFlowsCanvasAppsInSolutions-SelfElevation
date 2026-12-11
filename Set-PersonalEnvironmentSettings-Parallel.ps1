#Requires -Version 5.1
<#
.SYNOPSIS
Audit or disable solution-by-default for cloud flows and canvas apps in a single
Power Platform environment group. Windows PowerShell 5.1, PAC CLI.
.DESCRIPTION
Default is read-only. -Apply updates settings with max 3 concurrent jobs by default.
CSV is checkpointed after EVERY completed environment, so -ResumeFrom can restart.
-ResumeFrom skips only settings with a verified successful prior result.
No self-elevation or other role changes are performed.
#>
[CmdletBinding()]
param(
                    #Personal Environment Group ID
 [string]$GroupId = '4e2d0435-7883-40de-8ed1-ea766dbffc19',
 [switch]$Apply,
 [ValidateRange(1,5)][int]$ThrottleLimit = 3,
 [ValidateRange(1,100)][int]$MaxEnvironments = 100,
 [string]$ResumeFrom,
 [string]$ReportPath = (Join-Path (Get-Location) ('PersonalEnvironmentSettings-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.csv'))
)
Set-StrictMode -Version Latest

$ErrorActionPreference = 'Stop'

if (-not (Get-Command pac -ErrorAction SilentlyContinue)) 
{ 
    throw 'PAC CLI nicht gefunden.' 
}

if ($GroupId -notmatch '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') 
{ 
    throw 'Ungueltige GroupId.' 
}

if ($ResumeFrom -and -not (Test-Path -LiteralPath $ResumeFrom -PathType Leaf)) 
{ 
    throw 'Resume-CSV nicht gefunden.' 
}

if ($ResumeFrom -and [IO.Path]::GetFullPath($ResumeFrom) -eq [IO.Path]::GetFullPath($ReportPath)) 
{ 
    throw 'ResumeFrom und ReportPath muessen verschieden sein.' 
}

Write-Host 'Lese Umgebungen und Gruppenmitgliedschaft...' -ForegroundColor Cyan
$raw = @(& pac environment-management list-environments-for-user --json 2>&1)
if ($LASTEXITCODE -ne 0) 
{ 
    throw "PAC-Abfrage fehlgeschlagen: $($raw -join ' | ')" 
}

$text = ($raw | ForEach-Object { [string]$_ }) -join "`n"
$start = $text.IndexOf('{')

if ($start -lt 0) 
{ 
    throw 'PAC lieferte kein JSON.' 
}

$data = $text.Substring($start) | ConvertFrom-Json

if ($null -eq $data -or $null -eq $data.value) 
{ 
    throw 'PAC JSON enthaelt kein value-Array.' 
}

$members = @($data.value | Where-Object {
 $p = $_.PSObject.Properties['environmentGroupId']
 $null -ne $p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value) -and
 ([string]$p.Value).Equals($GroupId,[StringComparison]::OrdinalIgnoreCase)
})

$targets = @($members | Where-Object {
 $t = $_.PSObject.Properties['type']; $s = $_.PSObject.Properties['state']
 $u = $_.PSObject.Properties['url']; $n = $_.PSObject.Properties['displayName']
 $i = $_.PSObject.Properties['id']
 ($null -ne $t -and $t.Value -eq 'Developer') -and
 ($null -ne $s -and $s.Value -eq 'Enabled') -and
 ($null -ne $u -and [string]$u.Value -match '^https://[a-zA-Z0-9.-]+\.dynamics\.com/?$') -and
 ($null -ne $i -and -not [string]::IsNullOrWhiteSpace([string]$i.Value)) -and
 ($null -ne $n -and [string]$n.Value -notmatch '(?i)(^|[\s_\-\(])(development|dev|test|testing|production|prod)([\s_\-\)]|$)')
})

if ($targets.Count -eq 0 -or $targets.Count -gt $MaxEnvironments) 
{ 
    throw "Zielanzahl $($targets.Count) ausserhalb 1..$MaxEnvironments." 
}

if (@($targets | Select-Object -ExpandProperty id -Unique).Count -ne $targets.Count) 
{ 
    throw 'Doppelte EnvironmentIds.' 
}

Write-Host "Gruppe: $GroupId | Mitglieder: $($members.Count) | Developer-Ziele: $($targets.Count) | Ausgeschlossen: $($members.Count - $targets.Count)" -ForegroundColor Cyan

$settings = @('enableflowsinsolutionbydefault','enablecanvasappsinsolutionsbydefault')
$completed = @{}

if ($ResumeFrom) {
 foreach ($row in @(Import-Csv -LiteralPath $ResumeFrom -Delimiter ';')) {
  if ($row.GroupId -ne $GroupId) 
  { 
    continue 
  }
  
  if ($row.Setting -notin $settings) 
  { 
    continue 
  }
  
  if ($row.Status -notin @('Deaktiviert und verifiziert','Bereits deaktiviert')) 
  { 
    continue 
  }
  
  if ($row.After -ne 'False') 
  { 
    continue 
  }
  $completed[(([string]$row.EnvironmentId).ToLowerInvariant() + '|' + $row.Setting)] = $true
 }
}

$tasks = [System.Collections.Generic.List[object]]::new()

foreach ($env in $targets) {
 foreach ($setting in $settings) {
  $key = ([string]$env.id).ToLowerInvariant() + '|' + $setting
  if (-not $completed.ContainsKey($key)) {
   $tasks.Add([pscustomobject]@{ GroupId=$GroupId; 
                                 EnvironmentId=$env.id; 
                                 EnvironmentName=$env.displayName; 
                                 Url=([string]$env.url).TrimEnd('/'); 
                                 Setting=$setting })
  }
 }
}

Write-Host "Ausstehende Einstellungen: $($tasks.Count) / $($targets.Count * 2)" -ForegroundColor Cyan

if ($Apply -and $tasks.Count -gt 0) {
 Write-Warning "Bis zu $($tasks.Count) Einstellungen werden deaktiviert. Keine Self-Elevation."
 
 $confirmation = Read-Host 'Zur Freigabe die vollstaendige Gruppen-ID eingeben'
 
 if ($confirmation -cne $GroupId) 
 { 
    throw 'Bestaetigung fehlgeschlagen.' 
 }
}

$worker = {
 param($Task,$DoApply)
 $ErrorActionPreference = 'Continue'
 $watch = [Diagnostics.Stopwatch]::StartNew()
 $before = ''; $after = ''; $status = 'FEHLER'; $detail = ''
 
 function Read-Value([string]$Url,[string]$Setting) {
  $output = @(& pac env list-settings --environment $Url --filter $Setting 2>&1)
  $exit = $LASTEXITCODE
  $msg = ($output | ForEach-Object { [string]$_ }) -join "`n"
  
  if ($exit -ne 0) 
  { 
    throw "PAC list-settings ExitCode=$exit`: $msg" 
  }
  $pattern = '(?m)^\s*' + [regex]::Escape($Setting) + '\s+(Ja|Nein|Yes|No|True|False)\s*$'
  $m = [regex]::Matches($msg,$pattern,[Text.RegularExpressions.RegexOptions]::IgnoreCase)
  
  if ($m.Count -ne 1) 
  { 
    throw "Einstellung fehlt oder nicht eindeutig: $Setting. $msg" 
  }
  
  return ($m[0].Groups[1].Value -match '^(Ja|Yes|True)$')
 }
 
 try {
  $current = Read-Value $Task.Url $Task.Setting
  $before = [string]$current
 
  if (-not $current) 
  { 
    $status = 'Bereits deaktiviert'; 
    $after = 'False' 
  }elseif (-not $DoApply) 
  { 
    $status = 'Wuerde deaktiviert'; 
    $after = 'False (geplant)' 
  }else {
   $output = @(& pac env update-settings --environment $Task.Url --name $Task.Setting --value false 2>&1)
   $exit = $LASTEXITCODE
   $msg = ($output | ForEach-Object { [string]$_ }) -join ' | '
   
   if ($exit -ne 0 -or $msg -notmatch '(?i)updated successfully') 
   { 
    throw "Update nicht bestaetigt: $msg" 
   }
   
   if (Read-Value $Task.Url $Task.Setting) 
   { 
    throw 'Nachkontrolle: Wert ist weiterhin aktiviert.' 
   }
   
   $status = 'Deaktiviert und verifiziert'; $after = 'False'
  }
 } catch { $detail = $_.Exception.Message }
 $watch.Stop()
 [pscustomobject]@{ GroupId=$Task.GroupId; EnvironmentId=$Task.EnvironmentId; EnvironmentName=$Task.EnvironmentName;
  Url=$Task.Url; Setting=$Task.Setting; Before=$before; After=$after; Status=$status;
  Seconds=[math]::Round($watch.Elapsed.TotalSeconds,1); Error=$detail }
}

# Pre-create report. Each completed result is appended immediately.
$columns = 'GroupId;EnvironmentId;EnvironmentName;Url;Setting;Before;After;Status;Seconds;Error'
[IO.File]::WriteAllText([IO.Path]::GetFullPath($ReportPath), $columns + [Environment]::NewLine, [Text.UTF8Encoding]::new($true))
$jobs = [System.Collections.Generic.List[object]]::new()
$jobTask = @{}
$index = 0; $finished = 0

try {
 while ($index -lt $tasks.Count -or $jobs.Count -gt 0) {
  while ($index -lt $tasks.Count -and $jobs.Count -lt $ThrottleLimit) {
   $task = $tasks[$index]; $index++
   $job = Start-Job -ScriptBlock $worker -ArgumentList @($task,[bool]$Apply)
   $jobs.Add($job)
   $jobTask[$job.Id] = $task
  }

  if ($jobs.Count -eq 0) 
  { 
    break 
  }
  
  $done = @($jobs | Where-Object { $_.State -in @('Completed','Failed','Stopped') })
  
  if ($done.Count -eq 0) 
  { 
    Start-Sleep -Milliseconds 500; continue 
  }
  
  foreach ($job in $done) {
   $task = $jobTask[$job.Id]
   $received = @(Receive-Job -Job $job -ErrorAction SilentlyContinue)
   
   if ($received.Count -eq 1 -and $null -ne $received[0].PSObject.Properties['Status']) { $row = $received[0] }
   else { 
   $row = [pscustomobject]@{ GroupId=$GroupId; 
                             EnvironmentId=$task.EnvironmentId; 
                             EnvironmentName=$task.EnvironmentName;
                             Url=$task.Url; 
                             Setting=$task.Setting; 
                             Before=''; 
                             After=''; 
                             Status='FEHLER'; 
                             Seconds=0; 
                             Error='Job ohne gueltiges Ergebnis.' } 
    }
   
   # Append one row after each task; survives normal script interruption.
   $csvLines = @($row | ConvertTo-Csv -Delimiter ';' -NoTypeInformation)
   [IO.File]::AppendAllText([IO.Path]::GetFullPath($ReportPath), $csvLines[1] + [Environment]::NewLine, [Text.UTF8Encoding]::new($true))
   $finished++
   
   Write-Host "[$finished/$($tasks.Count)] $($row.EnvironmentName) | $($row.Setting) | $($row.Status) | $($row.Seconds)s"
   Remove-Job -Job $job -Force
   [void]$jobs.Remove($job)
   $jobTask.Remove($job.Id)
  }
 }
} finally {
 foreach ($job in @($jobs)) { Stop-Job -Job $job -ErrorAction SilentlyContinue; Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
 Write-Host "Report (fortlaufend gespeichert): $ReportPath" -ForegroundColor Cyan
}

#Requires -Version 5.1
<#
Parallel PAC self-elevation for a single Power Platform environment group.
Default: dry run. -Apply: role changes. -Resume: skip successes from previous report.
Requires PAC CLI, signed-in PAC profile and Power Platform admin permissions.
#>
[CmdletBinding()]
param(
                        #Personal Environment Group ID
    [string]$GroupId = '4e2d0435-7883-40de-8ed1-ea766dbffc19', 
    [switch]$Apply,
    [ValidateRange(1,5)][int]$ThrottleLimit = 3,
    [ValidateRange(1,100)][int]$MaxEnvironments = 100,
    [string]$ResumeFrom,
    [string]$ReportPath = (Join-Path (Get-Location) ('PersonalEnvironmentAdmin-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.csv'))
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Get-Command pac -ErrorAction SilentlyContinue)) 
{ 
    throw 'PAC CLI nicht gefunden.' 
}

if ($GroupId -notmatch '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') 
{ 
    throw 'Ungueltige Gruppen-ID.'
}

if ($ResumeFrom -and -not (Test-Path -LiteralPath $ResumeFrom)) 
{ 
    throw 'Resume-CSV nicht gefunden.' 
}

if ($ResumeFrom -and ([IO.Path]::GetFullPath($ResumeFrom) -eq [IO.Path]::GetFullPath($ReportPath))) 
{ 
    throw 'ResumeFrom und ReportPath muessen unterschiedlich sein.' 
}

Write-Host 'Lese Umgebungen...' -ForegroundColor Cyan

$raw = @(& pac environment-management list-environments-for-user --json 2>&1)

if ($LASTEXITCODE -ne 0) 
{ 
    throw "PAC-Abfrage fehlgeschlagen: $($raw -join ' | ')" 
}

$text = ($raw | ForEach-Object { [string]$_ }) -join "`n"
$start = $text.IndexOf('{')

if ($start -lt 0) { throw 'PAC hat kein JSON geliefert.' }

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
    throw "Zielanzahl $($targets.Count) ausserhalb des Limits 1..$MaxEnvironments." 
}

if (@($targets | Select-Object -ExpandProperty id -Unique).Count -ne $targets.Count) 
{ 
    throw 'Doppelte IDs.' 
}

Write-Host "Gruppenmitglieder: $($members.Count); freigegebene Developer-Umgebungen: $($targets.Count)" -ForegroundColor Cyan

$completed = @{}

if ($ResumeFrom) {
    foreach ($row in @(Import-Csv -LiteralPath $ResumeFrom -Delimiter ';')) {
        if ($row.GroupId -eq $GroupId -and $row.Status -eq 'Erfolgreich') 
        { 
            $completed[$row.EnvironmentId.ToLowerInvariant()] = $true 
        }
    }
}

$pending = @($targets | Where-Object { -not $completed.ContainsKey(([string]$_.id).ToLowerInvariant()) })

Write-Host "Ausstehend: $($pending.Count); uebersprungen durch Resume: $($targets.Count - $pending.Count)"

if ($Apply) {
    Write-Warning "Bis zu $($pending.Count) Umgebungen erhalten Systemadministratorrechte; Rechte bleiben bestehen."
    $confirmation = Read-Host 'Zum Freigeben die vollstaendige Gruppen-ID eingeben'
    if ($confirmation -cne $GroupId) { throw 'Bestaetigung fehlgeschlagen.' }
}

$results = [System.Collections.Generic.List[object]]::new()
$jobs = [System.Collections.Generic.List[object]]::new()

$worker = {
    param($Id,$Name,$Url,$GroupId)
    $ErrorActionPreference = 'Continue'
    $attempt = 0
    $status = 'FEHLER'; $detail = ''
    $watch = [Diagnostics.Stopwatch]::StartNew()
    
    while ($attempt -lt 3) {
        $attempt++
        try {
            $out = @(& pac admin self-elevate --environment $Url 2>&1)
            $exit = $LASTEXITCODE
            $msg = ($out | ForEach-Object { [string]$_ }) -join ' | '
            
            if ($exit -eq 0 -and $msg -match '(?i)successfully elevated') {
                $status = 'Erfolgreich'; $detail = $msg; break
            }
            
            if ($exit -eq 0 -and $msg -match '(?i)already|bereits') {
                $status = 'Unklar - bereits berechtigt gemeldet'; $detail = $msg; break
            }
            
            $detail = "ExitCode=$exit; $msg"
            
            if ($msg -notmatch '(?i)(429|throttl|timeout|timed out|temporar|503|502|504|connection reset)') 
            { 
                break 
            }
            
            if ($attempt -lt 3) 
            { 
                Start-Sleep -Seconds (3 * $attempt) 
            }
        } catch { $detail = $_.Exception.Message; break }
    }
    $watch.Stop()
    [pscustomobject]@{ GroupId=$GroupId; EnvironmentId=$Id; EnvironmentName=$Name; Url=$Url;
        Status=$status; Attempts=$attempt; Seconds=[math]::Round($watch.Elapsed.TotalSeconds,1); Details=$detail }
}
try {
    if (-not $Apply) {
        foreach ($e in $pending) {
            $results.Add([pscustomobject]@{ GroupId=$GroupId; EnvironmentId=$e.id; EnvironmentName=$e.displayName;
                Url=$e.url; Status='Wuerde Self-Elevation versuchen'; Attempts=0; Seconds=0; Details='' })
            Write-Host "PRUEFMODUS: $($e.displayName)"
        }
    } else {
        $index = 0; $finished = 0
        
        while ($index -lt $pending.Count -or $jobs.Count -gt 0) {
            while ($index -lt $pending.Count -and $jobs.Count -lt $ThrottleLimit) {
                $e = $pending[$index]; $index++
                $job = Start-Job -ScriptBlock $worker -ArgumentList @($e.id,$e.displayName,([string]$e.url).TrimEnd('/'),$GroupId)
                $jobs.Add($job)
            }
            
            if ($jobs.Count -eq 0) { break }
            
            $done = @($jobs | Where-Object { $_.State -in @('Completed','Failed','Stopped') })
            
            if ($done.Count -eq 0) 
            { 
                Start-Sleep -Milliseconds 500; continue 
            }

            foreach ($job in $done) {
                $output = @(Receive-Job -Job $job -ErrorAction SilentlyContinue)
                if ($output.Count -eq 1 -and $null -ne $output[0].PSObject.Properties['Status']) {
                    $row = $output[0]
                } else {
                    $row = [pscustomobject]@{ GroupId=$GroupId; EnvironmentId=''; EnvironmentName=$job.Name;
                        Url=''; Status='FEHLER'; Attempts=0; Seconds=0; Details='Job lieferte kein gueltiges Ergebnis.' }
                }
                
                $results.Add($row)
                $finished++
                
                Write-Host "[$finished/$($pending.Count)] $($row.EnvironmentName) | $($row.Status) | $($row.Seconds)s"
                
                Remove-Job -Job $job -Force
                [void]$jobs.Remove($job)
            }
        }
    }
} finally {
    foreach ($job in @($jobs)) { Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue }
    $results | Export-Csv -LiteralPath $ReportPath -Delimiter ';' -NoTypeInformation -Encoding UTF8
    Write-Host "Report: $ReportPath" -ForegroundColor Cyan
}

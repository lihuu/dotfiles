Write-Host "--- MEMORY POOL INFO ---"
systeminfo | Select-String "Virtual Memory"

Write-Host "`n--- TOP 20 PROCESSES ---"
Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 20 Name, @{Name='MB';Expression={[math]::round($_.WorkingSet64 / 1MB, 2)}} | Out-String | Write-Host

Write-Host "`n--- SVCHOST DETAIL ---"
$svchosts = Get-Process svchost | Sort-Object WorkingSet64 -Descending | Select-Object -First 5
foreach ($s in $svchosts) {
    $pid = $s.Id
    $mem = [math]::round($s.WorkingSet64 / 1MB, 2)
    Write-Host "PID $pid uses $mem MB"
    tasklist /svc /fi "PID eq $pid"
    Write-Host "---"
}

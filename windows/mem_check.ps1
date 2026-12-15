Write-Host "--- Memory Summary ---"
$os = Get-CimInstance Win32_OperatingSystem
$total = [math]::round($os.TotalVisibleMemorySize / 1MB, 2)
$free = [math]::round($os.FreePhysicalMemory / 1MB, 2)
$used = [math]::round($total - $free, 2)
$percent = [math]::round(($used / $total) * 100, 2)

Write-Host "Total Memory: $total GB"
Write-Host "Used Memory: $used GB"
Write-Host "Free Memory: $free GB"
Write-Host "Memory Usage: $percent %"

Write-Host "`n--- Top 10 Processes by Memory ---"
Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 10 Name, @{Name='Mem(MB)';Expression={[math]::round($_.WorkingSet64 / 1MB, 2)}} | Format-Table -AutoSize

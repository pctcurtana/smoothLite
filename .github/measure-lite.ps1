# Compare the downloaded release artifacts on a single disposable Windows x64 runner.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$cores = [Environment]::ProcessorCount
$warmup = 10
$seconds = 30
$env:SMOOTH_TEST = '1'
$env:SMOOTH_SCREEN = '0'
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class SmoothWindow {
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    public static bool Present(int id) {
        uint pid;
        var hwnd = FindWindow("SmoothShell", "Smooth");
        return hwnd != IntPtr.Zero && GetWindowThreadProcessId(hwnd, out pid) != 0 && pid == id;
    }
}
'@
function Read-LiteBuild([string]$folder, [string]$pin) {
    $exe = Get-Item "$folder/smooth.exe"
    $hash = (Get-FileHash $exe.FullName -Algorithm SHA256).Hash
    $listed = ((Get-Content "$folder/SHA256SUMS.txt" -Raw).Trim() -split '\s+')[0]
    if ($hash -ne $listed -or ($pin -and $hash -ne $pin)) { throw "Digest mismatch for $folder" }
    Write-Host "$folder SHA256=$hash size=$($exe.Length)"
    return $exe
}
function Measure-LiteIdle($exe, [string]$label, [bool]$features, [int]$iteration) {
    $env:SMOOTH_HOME = Join-Path $env:RUNNER_TEMP ("lite-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $env:SMOOTH_HOME | Out-Null
    $on = $features.ToString().ToLowerInvariant()
    @"
[general]
welcomed = true
[bar]
order = ["apps", "pill", "status"]
[status]
date = "dmy"
two_lines = true
seconds = false
restart_button = true
shutdown_button = true
[look]
liquid = $on
liquid_pointer = true
[feeds]
clipboard = false
"@ | Set-Content (Join-Path $env:SMOOTH_HOME 'lite-config.toml') -Encoding utf8NoBOM
    $proc = Start-Process -FilePath $exe.FullName -ArgumentList '--try' -PassThru
    try {
        Start-Sleep -Seconds $warmup
        $proc.Refresh()
        if ($proc.HasExited -or ![SmoothWindow]::Present($proc.Id)) { throw "Taskbar did not initialize ($label)" }
        $startCPU = $proc.TotalProcessorTime.TotalSeconds
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $ws = @()
        $private = @()
        for ($i = 0; $i -lt $seconds; $i++) {
            Start-Sleep -Milliseconds 1000
            $proc.Refresh()
            if ($proc.HasExited) { throw "Process exited ($label)" }
            $ws += $proc.WorkingSet64 / 1MB
            $private += $proc.PrivateMemorySize64 / 1MB
        }
        $delta = $proc.TotalProcessorTime.TotalSeconds - $startCPU
        $elapsed = $clock.Elapsed.TotalSeconds
        if (![SmoothWindow]::Present($proc.Id)) { throw 'Taskbar disappeared' }
        # Outside the CPU measurement window. Missing GPU counters are not zero.
        $gpu = $null
        try {
            $engines = @(Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -Filter "Name LIKE 'pid_$($proc.Id)_%'" -ErrorAction Stop | Where-Object { $_.Name.StartsWith("pid_$($proc.Id)_") })
            if ($engines.Count) { $gpu = ($engines | Measure-Object UtilizationPercentage -Maximum).Maximum }
        } catch { Write-Host 'GPU counters unavailable' }
        $row = [pscustomobject]@{
            Mode = $label
            Round = $iteration
            Bytes = $exe.Length
            GPUpeakEngineSample = $gpu
            WorkingMiB = [math]::Round(($ws | Measure-Object -Average).Average, 3)
            PrivateMiB = [math]::Round(($private | Measure-Object -Average).Average, 3)
            CPUpercent = [math]::Round(100 * $delta / $elapsed / $cores, 4)
            ElapsedSec = [math]::Round($elapsed, 3)
            CpuSec = [math]::Round($delta, 6)
        }
        Write-Host ('RESULT ' + ($row | ConvertTo-Json -Compress))
        return $row
    } finally {
        if (!$proc.HasExited) {
            $quit = Start-Process -FilePath $exe.FullName -ArgumentList '--quit' -PassThru
            if (!$proc.WaitForExit(5000)) { $proc.Kill() }
            $quit.Dispose()
        }
        $proc.Dispose()
    }
}
$latest = Read-LiteBuild 'candidate' $env:PIN_CURRENT
$old = if (Test-Path 'previous/smooth.exe') { Read-LiteBuild 'previous' $env:PIN_PREVIOUS }
Write-Host "Machine: $env:ImageOS $env:ImageVersion, logical processors=$cores, CPU=$env:PROCESSOR_IDENTIFIER"
$transparency = Get-ItemPropertyValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name EnableTransparency -ErrorAction SilentlyContinue
Write-Host "EnableTransparency=$transparency (unset means enabled)"
if ($null -ne $transparency -and $transparency -eq 0) {
    # Disposable runner only. SmoothLite respects this OS preference.
    Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name EnableTransparency -Value 1
}
Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "GPU: $($_.Name)" }
$rows = @()
# Rotate the order to balance the cost of a cold first run.
foreach ($round in 1..3) {
    foreach ($pos in 0..2) {
        switch (($round - 1 + $pos) % 3) {
            0 { if ($old) { $rows += Measure-LiteIdle $old 'Previous' $true $round } }
            1 { $rows += Measure-LiteIdle $latest 'Current-off' $false $round }
            2 { $rows += Measure-LiteIdle $latest 'Current-on' $true $round }
        }
    }
}
$rows | Export-Csv 'idle.csv' -NoTypeInformation
$summary = @(
    '## SmoothLite x64 idle comparison'
    "$env:ImageOS / $cores logical CPUs. One monitor, trial mode, 10 s warm-up, 30 samples per run. Medians of three runs. CPU is per machine."
    "Current run $env:CURRENT_RUN. Previous run $env:PREVIOUS_RUN. Date and power buttons enabled in all runs. Liquid Glass enabled in Previous and Current-on."
    ''
    '| Profile | EXE bytes | Working set MiB | Private committed MiB | CPU % |'
    '|---|---:|---:|---:|---:|'
)
$medians = @{}
foreach ($group in ($rows | Group-Object Mode)) {
    $mid = foreach ($metric in 'Bytes','WorkingMiB','PrivateMiB','CPUpercent') {
        ($group.Group.$metric | Sort-Object)[1]
    }
    $medians[$group.Name] = $mid
    $summary += "| $($group.Name) | $($mid -join ' | ') |"
}
if ($old) {
    $before = $medians['Previous']
    $after = $medians['Current-on']
    $sizeDelta = $latest.Length - $old.Length
    $summary += @(
        ''
        'Current-on minus Previous'
        "- File size: $sizeDelta bytes ($([math]::Round(100 * $sizeDelta / $old.Length, 3))%)"
        "- Working set: $([math]::Round($after[1] - $before[1], 3)) MiB"
        "- Private committed: $([math]::Round($after[2] - $before[2], 3)) MiB"
        "- CPU: $([math]::Round($after[3] - $before[3], 4)) percentage points"
    )
}
$summary | Tee-Object -FilePath $env:GITHUB_STEP_SUMMARY -Append

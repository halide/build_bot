$ErrorActionPreference = "Continue"

$hostName = $env:COMPUTERNAME
$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$outFile = Join-Path (Get-Location) "worker-diag-$hostName-$timestamp.txt"

$sb = [System.Text.StringBuilder]::new()

function Add-Line([string]$Text = "") {
    [void]$sb.AppendLine($Text)
}

function Add-Section([string]$Title, [scriptblock]$Block) {
    Add-Line ""
    Add-Line ("=" * 72)
    Add-Line $Title
    Add-Line ("=" * 72)
    try {
        $result = & $Block 2>&1 | Out-String -Width 220
        if ($result -and $result.Trim()) {
            Add-Line $result.TrimEnd()
        } else {
            Add-Line "(no output)"
        }
    } catch {
        Add-Line "ERROR: $($_.Exception.Message)"
    }
}

Add-Line "Halide Buildbot Worker Diagnostic Report"
Add-Line "Generated: $(Get-Date -Format 'o')"

Add-Section "1. Identity, OS, Board & BIOS" {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    [PSCustomObject]@{
        ComputerName           = $env:COMPUTERNAME
        HALIDE_BB_WORKER_NAME  = $env:HALIDE_BB_WORKER_NAME
        NUMBER_OF_PROCESSORS   = $env:NUMBER_OF_PROCESSORS
        PROCESSOR_IDENTIFIER   = $env:PROCESSOR_IDENTIFIER
        CurrentUser            = $identity.Name
        IsAdministrator        = $isAdmin
        SessionId              = (Get-Process -Id $PID).SessionId
        PowerShellVersion      = $PSVersionTable.PSVersion.ToString()
    } | Format-List

    Get-CimInstance Win32_ComputerSystem |
        Select-Object Manufacturer, Model, SystemType, NumberOfProcessors, NumberOfLogicalProcessors,
            @{Name = "TotalPhysicalMemoryGB"; Expression = { [math]::Round($_.TotalPhysicalMemory / 1GB, 2) } },
            HypervisorPresent |
        Format-List

    Get-CimInstance Win32_BaseBoard | Select-Object Manufacturer, Product, Version | Format-List
    Get-CimInstance Win32_BIOS | Select-Object Manufacturer, SMBIOSBIOSVersion, ReleaseDate | Format-List

    Get-CimInstance Win32_OperatingSystem |
        Select-Object Caption, Version, BuildNumber, OSArchitecture, LastBootUpTime,
            @{Name = "TotalVisibleMemGB"; Expression = { [math]::Round($_.TotalVisibleMemorySize / 1MB, 2) } },
            @{Name = "FreePhysicalMemGB"; Expression = { [math]::Round($_.FreePhysicalMemory / 1MB, 2) } } |
        Format-List
}

Add-Section "2. CPU Hardware & Cache" {
    Get-CimInstance Win32_Processor |
        Select-Object DeviceID, Name, Manufacturer, SocketDesignation,
            NumberOfCores, NumberOfEnabledCore, NumberOfLogicalProcessors,
            MaxClockSpeed, CurrentClockSpeed, ExtClock,
            L2CacheSize, L3CacheSize, VirtualizationFirmwareEnabled, ProcessorId |
        Format-List
}

Add-Section "3. Live CPU Clock, Utilization & Thermal Snapshot" {
    $counters = @(
        "\Processor Information(_Total)\% Processor Performance",
        "\Processor Information(_Total)\% Processor Utility",
        "\Processor Information(_Total)\Processor Frequency",
        "\Processor Information(_Total)\% Processor Time"
    )
    Get-Counter -Counter $counters -SampleInterval 1 -MaxSamples 3 -ErrorAction SilentlyContinue |
        ForEach-Object {
            $ts = $_.Timestamp.ToString("HH:mm:ss")
            $vals = $_.CounterSamples | ForEach-Object { "$($_.Path.Split('\')[-1])=$([math]::Round($_.CookedValue, 1))" }
            "$ts  $($vals -join ' | ')"
        }

    Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq "_Total" } |
        Select-Object Name, PercentProcessorPerformance, PercentProcessorUtility, ProcessorFrequency, PercentProcessorTime |
        Format-List

    try {
        Get-CimInstance MSAcpi_ThermalZoneTemperature -Namespace root/wmi -ErrorAction Stop |
            Select-Object InstanceName,
                @{Name = "TempC"; Expression = { [math]::Round(($_.CurrentTemperature / 10.0) - 273.15, 1) } } |
            Format-Table -AutoSize
    } catch {
        "ACPI ThermalZone unavailable: $($_.Exception.Message)"
    }
}

Add-Section "4. Power Plan & Processor Power Management" {
    powercfg /getactivescheme
    ""
    powercfg /query SCHEME_CURRENT SUB_PROCESSOR
    ""
    powercfg /a
}

Add-Section "5. Memory Topology, Speed & Pagefile" {
    Get-CimInstance Win32_PhysicalMemoryArray |
        Select-Object Tag, MemoryDevices,
            @{Name = "MaxCapacityGB"; Expression = { [math]::Round($_.MaxCapacity / 1MB, 1) } } |
        Format-Table -AutoSize

    Get-CimInstance Win32_PhysicalMemory |
        Select-Object BankLabel, DeviceLocator, Manufacturer, PartNumber,
            @{Name = "CapacityGB"; Expression = { [math]::Round($_.Capacity / 1GB, 2) } },
            Speed, ConfiguredClockSpeed, ConfiguredVoltage, DataWidth, TotalWidth, SMBIOSMemoryType |
        Format-Table -AutoSize

    Get-CimInstance Win32_PageFileUsage |
        Select-Object Name, AllocatedBaseSize, CurrentUsage, PeakUsage |
        Format-Table -AutoSize
}

Add-Section "6. Storage, Volumes & Buildbot Paths" {
    Get-PhysicalDisk |
        Select-Object FriendlyName, MediaType, BusType, HealthStatus, OperationalStatus, FirmwareVersion,
            @{Name = "SizeGB"; Expression = { [math]::Round($_.Size / 1GB, 1) } } |
        Format-Table -AutoSize

    Get-Volume |
        Where-Object { $_.DriveLetter -or $_.DriveType -eq "Fixed" } |
        Select-Object DriveLetter, FileSystemLabel, FileSystem, DriveType,
            @{Name = "SizeGB"; Expression = { [math]::Round($_.Size / 1GB, 1) } },
            @{Name = "FreeGB"; Expression = { [math]::Round($_.SizeRemaining / 1GB, 1) } } |
        Format-Table -AutoSize

    foreach ($p in @("C:\build_bot", "$env:LOCALAPPDATA\vcpkg")) {
        if (Test-Path $p) {
            $item = Get-Item $p -Force
            [PSCustomObject]@{
                Path       = $p
                Attributes = $item.Attributes
                LinkType   = $item.LinkType
                Target     = ($item.Target -join ", ")
            } | Format-List
        } else {
            "$p : (not found)"
        }
    }
}

Add-Section "7. GPU, PCIe Link & CUDA" {
    Get-CimInstance Win32_VideoController |
        Select-Object Name, DriverVersion, VideoProcessor, Status |
        Format-List

    $nvidiaSmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $nvidiaSmi -and (Test-Path "C:\Windows\System32\nvidia-smi.exe")) {
        $nvidiaSmi = "C:\Windows\System32\nvidia-smi.exe"
    }
    if ($nvidiaSmi) {
        & $nvidiaSmi --query-gpu=index,name,driver_version,vbios_version,compute_cap,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max,temperature.gpu,power.draw,power.limit,clocks.current.sm,clocks.current.memory,clocks.max.sm,memory.total,memory.used,pstate --format=csv
        ""
        & $nvidiaSmi -q -d PERFORMANCE
    } else {
        "nvidia-smi not found"
    }

    $cudaDir = "C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA"
    if (Test-Path $cudaDir) {
        "Installed CUDA Toolkits:"
        Get-ChildItem $cudaDir | Select-Object Name | Format-Table -AutoSize
    }
}

Add-Section "8. Windows Defender, VBS/Core Isolation & Active Processes" {
    try {
        Get-CimInstance Win32_DeviceGuard -Namespace root\Microsoft\Windows\DeviceGuard -ErrorAction Stop |
            Select-Object VirtualizationBasedSecurityStatus, SecurityServicesConfigured, SecurityServicesRunning |
            Format-List
    } catch {
        "Win32_DeviceGuard unavailable: $($_.Exception.Message)"
    }

    try {
        Get-MpComputerStatus -ErrorAction Stop |
            Select-Object AntivirusEnabled, RealTimeProtectionEnabled, BehaviorMonitorEnabled, IoavProtectionEnabled, AntispywareEnabled |
            Format-List
    } catch {
        "Get-MpComputerStatus unavailable: $($_.Exception.Message)"
    }

    try {
        Get-MpPreference -ErrorAction Stop |
            Select-Object DisableRealtimeMonitoring, ExclusionPath, ExclusionProcess, ExclusionExtension |
            Format-List
    } catch {
        "Get-MpPreference unavailable: $($_.Exception.Message)"
    }

    "Relevant Services:"
    Get-Service |
        Where-Object { $_.Name -match "WinDefend|SysMain|wuauserv|buildbot|actions|halide|docker" -or $_.DisplayName -match "Buildbot|Halide|GitHub" } |
        Select-Object Name, DisplayName, Status, StartType |
        Format-Table -AutoSize

    "Scheduled Tasks (buildbot/halide/runner):"
    Get-ScheduledTask -ErrorAction SilentlyContinue |
        Where-Object { $_.TaskName -match "buildbot|halide|runner" -or $_.TaskPath -match "halide" } |
        Select-Object TaskPath, TaskName, State |
        Format-Table -AutoSize

    "Active Interactive Sessions (quser):"
    quser 2>&1

    "Top 20 Processes by CPU(s):"
    Get-Process |
        Sort-Object CPU -Descending |
        Select-Object -First 20 ProcessName, Id, SessionId,
            @{Name = "CPU_s"; Expression = { if ($null -ne $_.CPU) { [math]::Round($_.CPU, 1) } else { 0 } } },
            @{Name = "MemMB"; Expression = { [math]::Round($_.WorkingSet64 / 1MB, 1) } } |
        Format-Table -AutoSize

    "Top 15 Processes by Memory:"
    Get-Process |
        Sort-Object WorkingSet64 -Descending |
        Select-Object -First 15 ProcessName, Id, SessionId,
            @{Name = "MemMB"; Expression = { [math]::Round($_.WorkingSet64 / 1MB, 1) } },
            @{Name = "CPU_s"; Expression = { if ($null -ne $_.CPU) { [math]::Round($_.CPU, 1) } else { 0 } } } |
        Format-Table -AutoSize
}

Set-Content -Path $outFile -Value $sb.ToString() -Encoding UTF8
Write-Host "Wrote diagnostic report to: $outFile"

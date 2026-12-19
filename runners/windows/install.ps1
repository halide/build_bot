<#
.SYNOPSIS
    Minimal setup script for a fresh Windows 11/Server NVIDIA GPU runner
    (e.g. win-worker-3 -> win-gpu-3, win-worker-4 -> win-gpu-4).

.DESCRIPTION
    Installs ONLY the minimal runtime dependencies required to download
    pre-built Halide_GPUTests bundles and run ctest:
      - Microsoft Visual C++ 2022 Redistributable (x64)
      - Minimal CMake (for ctest)
      - uv (to run the lightweight Python supervisor)
      - Official GitHub Actions runner (with SHA-256 verification)

    No compilers, Visual Studio, LLVM, vcpkg, Python test stack, or Halide
    source checkout are installed.

    Configures a logon Scheduled Task running in an INTERACTIVE user session
    (never Windows Session 0) so D3D12, Vulkan, and OpenCL GPU adapters
    enumerate reliably.
#>

[CmdletBinding()]
param(
    [string]$RunnerName = $env:COMPUTERNAME,
    [string]$RunnerDir = "C:\actions-runner",
    [string]$SecretsDir = "C:\halide-runner-secrets",
    [string]$RunnerUser = "$env:COMPUTERNAME\$env:USERNAME",
    [string]$RunnerVersion = "2.339.1",
    [string]$RunnerSha256 = "f9db00513c1fd98332b2a58c3a4ddc9598074e90f729f465c71a3057048ec54d",
    [string]$MinDriverVersion = "576.02",
    [switch]$SkipScheduledTask
)

$ErrorActionPreference = "Stop"

function Fail([string]$Message)
{
    Write-Error $Message
    exit 1
}

function Test-IsAdministrator
{
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]$identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Compare-DriverVersion([string]$Actual, [string]$Minimum)
{
    $actualParts = $Actual.Trim().Split(".") | ForEach-Object { [int]$_ }
    $minParts = $Minimum.Trim().Split(".") | ForEach-Object { [int]$_ }
    $maxLen = [Math]::Max($actualParts.Length, $minParts.Length)
    for ($i = 0; $i -lt $maxLen; $i++)
    {
        $a = if ($i -lt $actualParts.Length) { $actualParts[$i] } else { 0 }
        $b = if ($i -lt $minParts.Length) { $minParts[$i] } else { 0 }
        if ($a -lt $b) { return -1 }
        if ($a -gt $b) { return 1 }
    }
    return 0
}

Set-Location $PSScriptRoot
$runnersDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$isAdmin = Test-IsAdministrator

##
# 1. Check required host tools and NVIDIA driver version
##

if (-not (Get-Command winget -ErrorAction SilentlyContinue))
{
    Fail "winget is not installed: install App Installer from Microsoft Store or GitHub first."
}

$nvidiaSmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
if (-not $nvidiaSmi)
{
    Fail "nvidia-smi not found: install the NVIDIA R575+ driver (>= $MinDriverVersion) and reboot first."
}

Write-Host "Checking NVIDIA GPU driver version via nvidia-smi (minimum $MinDriverVersion)..."
$driverOutput = & $nvidiaSmi.Source --query-gpu=driver_version --format=csv,noheader
if ($LASTEXITCODE -ne 0 -or -not $driverOutput)
{
    Fail "nvidia-smi failed (exit $LASTEXITCODE): verify the NVIDIA GPU is healthy before provisioning."
}
$driverVersion = ($driverOutput | Select-Object -First 1).Trim()
if ((Compare-DriverVersion -Actual $driverVersion -Minimum $MinDriverVersion) -lt 0)
{
    Fail "NVIDIA driver $driverVersion is below required minimum $MinDriverVersion (R575+ for CUDA 12.9+)."
}
Write-Host "Detected healthy NVIDIA GPU with driver $driverVersion."

##
# 2. Disable Windows Error Reporting crash dialogs
##

$hkcuWer = "HKCU:\Software\Microsoft\Windows\Windows Error Reporting"
if (-not (Test-Path $hkcuWer))
{
    New-Item -Path $hkcuWer -Force | Out-Null
}
Set-ItemProperty -Path $hkcuWer -Name "DontShowUI" -Value 1 -Type DWord
Write-Host "Disabled Windows Error Reporting crash dialogs (Current User)."

if ($isAdmin)
{
    $hklmWer = "HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting"
    if (-not (Test-Path $hklmWer))
    {
        New-Item -Path $hklmWer -Force | Out-Null
    }
    Set-ItemProperty -Path $hklmWer -Name "DontShowUI" -Value 1 -Type DWord
    Write-Host "Disabled Windows Error Reporting crash dialogs (Local Machine)."
}

##
# 3. Install minimal winget dependencies (VC++ 2022 Redistributable x64 + CMake for ctest)
##

Write-Host "Installing minimal runtime dependencies via winget..."
& winget import (Join-Path $PSScriptRoot "winget-packages.json") `
    --accept-package-agreements --accept-source-agreements
if ($LASTEXITCODE -ne 0)
{
    Fail "winget import failed with exit code $LASTEXITCODE"
}

##
# 4. Install uv
##

if (-not (Get-Command uv -ErrorAction SilentlyContinue))
{
    Write-Host "Installing uv..."
    if ($isAdmin)
    {
        $uvInstallDir = "C:\Program Files\uv"
        $env:UV_INSTALL_DIR = $uvInstallDir
        & powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://astral.sh/uv/install.ps1 | iex"
        if ($LASTEXITCODE -ne 0)
        {
            Fail "uv installation failed with exit code $LASTEXITCODE"
        }
        $currentMachinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
        if (-not ($currentMachinePath.Split(";") -contains $uvInstallDir))
        {
            [Environment]::SetEnvironmentVariable("Path", "$currentMachinePath;$uvInstallDir", "Machine")
        }
    }
    else
    {
        & powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://astral.sh/uv/install.ps1 | iex"
        if ($LASTEXITCODE -ne 0)
        {
            Fail "uv installation failed with exit code $LASTEXITCODE"
        }
    }
}

# Refresh PATH in the current shell so newly installed uv and cmake/ctest are visible.
$machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$env:Path = "$machinePath;$userPath"

if (-not (Get-Command uv -ErrorAction SilentlyContinue))
{
    $localUvBin = Join-Path $env:USERPROFILE ".local\bin"
    if (Test-Path (Join-Path $localUvBin "uv.exe"))
    {
        $env:Path = "$localUvBin;$env:Path"
    }
    else
    {
        Fail "uv was installed but could not be located on PATH; restart PowerShell and re-run."
    }
}

##
# 5. Download and verify official actions/runner Windows x64 archive
##

$archiveName = "actions-runner-win-x64-$RunnerVersion.zip"
$archiveUrl = "https://github.com/actions/runner/releases/download/v$RunnerVersion/$archiveName"
$tempZip = Join-Path $env:TEMP $archiveName

Write-Host "Downloading GitHub Actions runner v$RunnerVersion..."
Invoke-WebRequest -Uri $archiveUrl -OutFile $tempZip -UseBasicParsing

Write-Host "Verifying SHA-256 checksum for $archiveName..."
$actualHash = (Get-FileHash -Path $tempZip -Algorithm SHA256).Hash.ToLowerInvariant()
$expectedHash = $RunnerSha256.ToLowerInvariant()
if ($actualHash -ne $expectedHash)
{
    Remove-Item -Force -ErrorAction SilentlyContinue $tempZip
    Fail "SHA-256 mismatch for $archiveName! Expected $expectedHash, got $actualHash."
}
Write-Host "SHA-256 verified: $actualHash"

if (-not (Test-Path $RunnerDir))
{
    New-Item -ItemType Directory -Path $RunnerDir -Force | Out-Null
}

Write-Host "Extracting actions/runner into $RunnerDir..."
Expand-Archive -Path $tempZip -DestinationPath $RunnerDir -Force
Remove-Item -Force $tempZip

if (-not (Test-Path (Join-Path $RunnerDir "run.cmd")))
{
    Fail "Expected $RunnerDir\run.cmd after extraction, but it was not found."
}

if ($isAdmin)
{
    Write-Host "Granting $RunnerUser modify access on $RunnerDir..."
    & icacls $RunnerDir /grant "${RunnerUser}:(OI)(CI)M" | Out-Null
    if ($LASTEXITCODE -ne 0)
    {
        Write-Warning "icacls exited with $LASTEXITCODE; manually verify $RunnerUser can write to $RunnerDir."
    }
}

##
# 6. Prepare host-only secrets directory and sync Python supervisor environment
##

if (-not (Test-Path $SecretsDir))
{
    New-Item -ItemType Directory -Path $SecretsDir -Force | Out-Null
}

if ($isAdmin)
{
    Write-Host "Restricting ACLs on $SecretsDir to Administrators, SYSTEM, and $RunnerUser..."
    & icacls $SecretsDir /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "${RunnerUser}:(OI)(CI)RX" | Out-Null
    if ($LASTEXITCODE -ne 0)
    {
        Write-Warning "icacls exited with $LASTEXITCODE; manually verify ACLs on $SecretsDir."
    }
}
else
{
    Write-Warning "Not running elevated; manually restrict ACLs on $SecretsDir so only Administrators and $RunnerUser can read it."
}

Write-Host "Syncing lightweight Python supervisor environment in $runnersDir..."
& uv sync --directory $runnersDir --frozen --no-dev
if ($LASTEXITCODE -ne 0)
{
    Fail "uv sync failed with exit code $LASTEXITCODE"
}

##
# 7. Register interactive logon Scheduled Task (NEVER Windows Session 0!)
##

$supervisorLauncher = (Resolve-Path (Join-Path $PSScriptRoot "run-supervisor.ps1")).Path
$keyPath = Join-Path $SecretsDir "github_app_private_key.pem"

if (-not $SkipScheduledTask)
{
    $taskName = "HalideGPURunnerSupervisor"
    $taskArgs = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$supervisorLauncher`"",
        "-RunnerName", "`"$RunnerName`"",
        "-RunnerDir", "`"$RunnerDir`"",
        "-PrivateKeyFile", "`"$keyPath`""
    ) -join " "

    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $taskArgs
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $RunnerUser
    # CRITICAL: LogonType Interactive runs inside the desktop session (Session 1+)
    # rather than Windows Session 0, which is required for D3D12/Vulkan/OpenCL GPUs.
    $principal = New-ScheduledTaskPrincipal -UserId $RunnerUser -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew

    Write-Host "Registering interactive logon Scheduled Task '$taskName' for user $RunnerUser..."
    Register-ScheduledTask `
        -TaskName $taskName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description "Halide ephemeral self-hosted GitHub Actions GPU runner supervisor (interactive session)" `
        -Force | Out-Null
}

##
# Done!
##

Write-Host ""
Write-Host "Windows GPU runner setup complete!"
Write-Host "Next steps:"
Write-Host "  1. Ensure the runner runs under a dedicated unprivileged local user (NOT in Administrators)"
Write-Host "     with interactive auto-logon enabled (e.g. via Sysinternals Autologon) so Session 1+ starts on boot."
Write-Host "  2. Place the halide-ci GitHub App PEM key at: $keyPath"
Write-Host "     and confirm ACLs allow read access ONLY to Administrators and $RunnerUser."
Write-Host "  3. Verify the supervisor manually inside the interactive session:"
Write-Host "       & `"$supervisorLauncher`" -RunnerName `"$RunnerName`" -RunnerDir `"$RunnerDir`" -PrivateKeyFile `"$keyPath`" -Once"
Write-Host "  4. Reboot (or run Start-ScheduledTask -TaskName HalideGPURunnerSupervisor) to start persistent operation."

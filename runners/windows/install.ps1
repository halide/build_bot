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
    [string]$StateDir = "C:\ProgramData\halide-gpu-runner",
    [string]$RunnerUser = "$env:COMPUTERNAME\$env:USERNAME",
    [string]$Org = "halide",
    [string]$PrivateKeySource = "",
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

if ($isAdmin)
{
    try
    {
        $null = ([System.Security.Principal.NTAccount]$RunnerUser).Translate([System.Security.Principal.SecurityIdentifier])
    }
    catch
    {
        Fail "RunnerUser '$RunnerUser' does not exist or could not be resolved. Create the local user first before running install.ps1."
    }
}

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

# Refresh PATH and ensure CMake/ctest is on the Machine PATH (CMake's MSI does
# not always add itself to PATH during silent winget installs).
$machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$env:Path = "$machinePath;$userPath"

if (-not (Get-Command ctest -ErrorAction SilentlyContinue))
{
    $cmakeBinDir = "C:\Program Files\CMake\bin"
    if (Test-Path (Join-Path $cmakeBinDir "ctest.exe"))
    {
        if ($isAdmin)
        {
            $currentMachinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
            if (-not ($currentMachinePath.Split(";") -contains $cmakeBinDir))
            {
                [Environment]::SetEnvironmentVariable("Path", "$currentMachinePath;$cmakeBinDir", "Machine")
                Write-Host "Added $cmakeBinDir to Machine PATH."
            }
        }
        $env:Path = "$cmakeBinDir;$env:Path"
    }
}

if (-not (Get-Command ctest -ErrorAction SilentlyContinue))
{
    Fail "ctest was not found on PATH after winget import; verify Kitware.CMake installed cleanly."
}
$ctestVersion = (& ctest --version | Select-Object -First 1)
Write-Host "Detected $ctestVersion."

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
# 6. Prepare host-only secrets directory, install PEM key if available, and
#    sync Python supervisor environment into machine-shared StateDir
##

$keyPath = Join-Path $SecretsDir "github_app_private_key.pem"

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

function Set-PrivateKeyAcl([string]$Path)
{
    if ($isAdmin -and (Test-Path -LiteralPath $Path -PathType Leaf))
    {
        & icacls $Path /inheritance:r /grant:r "Administrators:F" "SYSTEM:F" "${RunnerUser}:R" | Out-Null
        if ($LASTEXITCODE -ne 0)
        {
            Write-Warning "icacls exited with $LASTEXITCODE on $Path; manually verify its ACLs."
        }
    }
}

if ($PrivateKeySource)
{
    if (-not (Test-Path -LiteralPath $PrivateKeySource -PathType Leaf))
    {
        Fail "PrivateKeySource file not found: $PrivateKeySource"
    }
    Copy-Item -LiteralPath $PrivateKeySource -Destination $keyPath -Force
    Set-PrivateKeyAcl -Path $keyPath
    Write-Host "Installed private key from $PrivateKeySource to $keyPath."
    Write-Host "You may now delete the source key file at $PrivateKeySource."
}
else
{
    # Chrome Remote Desktop drops transferred files onto the Desktop, and
    # GitHub downloads App private keys as halide-ci.YYYY-MM-DD.private-key.pem
    # (or with a duplicate suffix such as " (1)" if multiple are created on the
    # same date).
    $desktopDirs = @(
        [Environment]::GetFolderPath("Desktop"),
        (Join-Path $env:USERPROFILE "Desktop")
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique

    $keyPattern = '^halide-ci\.\d{4}-\d{2}-\d{2}[^\\/]*\.private-key[^\\/]*\.pem$'
    $desktopKeys = @(
        @(
            foreach ($dir in $desktopDirs)
            {
                Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match $keyPattern }
            }
        ) | Sort-Object FullName -Unique | Sort-Object LastWriteTimeUtc -Descending
    )

    if (Test-Path -LiteralPath $keyPath -PathType Leaf)
    {
        Set-PrivateKeyAcl -Path $keyPath
        Write-Host "Existing private key found at $keyPath."
        if ($desktopKeys.Count -gt 0)
        {
            Write-Warning ("Leaving $($desktopKeys.Count) matching key file(s) on Desktop untouched because $keyPath already exists. " +
                "Pass -PrivateKeySource `"$($desktopKeys[0].FullName)`" to replace it.")
        }
    }
    elseif ($desktopKeys.Count -gt 0)
    {
        $selectedKey = $desktopKeys[0]
        if ($desktopKeys.Count -gt 1)
        {
            $otherNames = ($desktopKeys | Select-Object -Skip 1 | ForEach-Object { $_.Name }) -join ", "
            Write-Warning "Found multiple halide-ci private keys on Desktop; installing newest ($($selectedKey.Name)). Remaining file(s) left on Desktop: $otherNames"
        }
        # Copy rather than Move so NTFS ACLs from Desktop are never carried into SecretsDir.
        Copy-Item -LiteralPath $selectedKey.FullName -Destination $keyPath -Force
        if (-not (Test-Path -LiteralPath $keyPath -PathType Leaf) -or (Get-Item -LiteralPath $keyPath).Length -eq 0)
        {
            Fail "Failed to copy private key from $($selectedKey.FullName) to $keyPath."
        }
        Set-PrivateKeyAcl -Path $keyPath
        Remove-Item -LiteralPath $selectedKey.FullName -Force
        Write-Host "Installed private key from Desktop ($($selectedKey.Name)) to $keyPath and removed Desktop copy."
    }
}

# Sync the uv-managed Python and virtualenv into a machine-shared StateDir so
# unprivileged RunnerUser can execute the supervisor without accessing the
# installing Administrator's user profile.
$uvPythonDir = Join-Path $StateDir "uv-python"
$uvVenvDir = Join-Path $StateDir "venv"
$uvCacheDir = Join-Path $env:TEMP "halide-gpu-runner-uv-cache"

if (-not (Test-Path $StateDir))
{
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
}

Write-Host "Syncing lightweight Python supervisor environment into $uvVenvDir..."
$prevUvPythonInstallDir = $env:UV_PYTHON_INSTALL_DIR
$prevUvProjectEnv = $env:UV_PROJECT_ENVIRONMENT
$prevUvCacheDir = $env:UV_CACHE_DIR
try
{
    $env:UV_PYTHON_INSTALL_DIR = $uvPythonDir
    $env:UV_PROJECT_ENVIRONMENT = $uvVenvDir
    $env:UV_CACHE_DIR = $uvCacheDir
    & uv sync --directory $runnersDir --frozen --no-dev --managed-python
    if ($LASTEXITCODE -ne 0)
    {
        Fail "uv sync failed with exit code $LASTEXITCODE"
    }
}
finally
{
    $env:UV_PYTHON_INSTALL_DIR = $prevUvPythonInstallDir
    $env:UV_PROJECT_ENVIRONMENT = $prevUvProjectEnv
    $env:UV_CACHE_DIR = $prevUvCacheDir
}

if ($isAdmin)
{
    Write-Host "Granting $RunnerUser read/execute access on $StateDir and $runnersDir..."
    & icacls $StateDir /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "${RunnerUser}:(OI)(CI)RX" | Out-Null
    if ($LASTEXITCODE -ne 0)
    {
        Write-Warning "icacls exited with $LASTEXITCODE; manually verify $RunnerUser can read/execute $StateDir."
    }
    & icacls $runnersDir /grant "${RunnerUser}:(OI)(CI)RX" | Out-Null
    if ($LASTEXITCODE -ne 0)
    {
        Write-Warning "icacls exited with $LASTEXITCODE; manually verify $RunnerUser can read $runnersDir."
    }
}

##
# 7. Register interactive logon Scheduled Task (NEVER Windows Session 0!)
##

$supervisorLauncher = (Resolve-Path (Join-Path $PSScriptRoot "run-supervisor.ps1")).Path

if (-not $SkipScheduledTask)
{
    $taskName = "HalideGPURunnerSupervisor"
    $taskArgsList = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$supervisorLauncher`"",
        "-RunnerName", "`"$RunnerName`"",
        "-RunnerDir", "`"$RunnerDir`"",
        "-PrivateKeyFile", "`"$keyPath`"",
        "-StateDir", "`"$StateDir`""
    )
    if ($Org)
    {
        $taskArgsList += @("-Org", "`"$Org`"")
    }
    else
    {
        $taskArgsList += "-RepoScoped"
    }
    $taskArgs = $taskArgsList -join " "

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

$orgHint = if ($Org) { " -Org `"$Org`"" } else { " -RepoScoped" }
Write-Host ""
Write-Host "Windows GPU runner setup complete!"
Write-Host "Next steps:"
Write-Host "  1. Ensure the runner runs under a dedicated unprivileged local user (NOT in Administrators)"
Write-Host "     with interactive auto-logon enabled (e.g. via Sysinternals Autologon) so Session 1+ starts on boot."
if (Test-Path -LiteralPath $keyPath -PathType Leaf)
{
    Write-Host "  2. Private key is installed at: $keyPath"
}
else
{
    Write-Host "  2. Place halide-ci.YYYY-MM-DD.private-key.pem on the Desktop and re-run install.ps1,"
    Write-Host "     or copy it directly to: $keyPath"
    Write-Host "     and confirm ACLs allow read access ONLY to Administrators, SYSTEM, and $RunnerUser."
}
Write-Host "  3. Verify the supervisor manually inside the interactive session:"
Write-Host "       & `"$supervisorLauncher`" -RunnerName `"$RunnerName`" -RunnerDir `"$RunnerDir`" -PrivateKeyFile `"$keyPath`" -StateDir `"$StateDir`"$orgHint -Once"
Write-Host "  4. Reboot (or run Start-ScheduledTask -TaskName HalideGPURunnerSupervisor) to start persistent operation."

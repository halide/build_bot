<#
.SYNOPSIS
    Minimal setup script for a fresh Windows 11/Server NVIDIA GPU runner
    (e.g. win-worker-3, win-worker-4).

.DESCRIPTION
    Provisions a fresh Windows host end-to-end with ONLY the minimal runtime
    dependencies required to download pre-built Halide_GPUTests bundles and
    run ctest:
      - Disables AC sleep, hibernation, monitor timeout, and WER crash dialogs;
        enables Windows long paths, Graphics Tools (D3D12 debug layer), and
        OpenSSH Server (PowerShell default shell)
      - Creates the unprivileged local runner user (default: halide-runner) if
        absent and configures encrypted interactive auto-logon via Sysinternals
        Autologon64.exe
      - Installs Microsoft Visual C++ 2022 Redistributable (x64) and minimal
        CMake (for ctest) via winget
      - Installs uv and syncs the lightweight Python supervisor into a
        machine-shared directory (C:\ProgramData\halide-gpu-runner)
      - Installs the official GitHub Actions runner (with SHA-256 verification)
      - Auto-installs halide-ci.YYYY-MM-DD*.private-key*.pem from the Desktop
        with restricted ACLs
      - Registers an interactive logon Scheduled Task (never Windows Session 0)
        so D3D12, Vulkan, and OpenCL GPU adapters enumerate reliably

    No compilers, Visual Studio, LLVM, vcpkg, Python test stack, or Halide
    source checkout are installed.
#>

[CmdletBinding()]
param(
    [string]$RunnerName = $env:COMPUTERNAME.ToLowerInvariant(),
    [string]$RunnerDir = "C:\actions-runner",
    [string]$SecretsDir = "C:\halide-runner-secrets",
    [string]$StateDir = "C:\ProgramData\halide-gpu-runner",
    [string]$RunnerUser = "$env:COMPUTERNAME\halide-runner",
    [string]$Org = "halide",
    [string]$PrivateKeySource = "",
    [string]$RunnerVersion = "2.339.1",
    [string]$RunnerSha256 = "f9db00513c1fd98332b2a58c3a4ddc9598074e90f729f465c71a3057048ec54d",
    [string]$CudaRuntimeVersion = "12.9.1",
    [string]$CudaCudartArchive = "cuda_cudart/windows-x86_64/cuda_cudart-windows-x86_64-12.9.79-archive.zip",
    [string]$CudaCudartSha256 = "179e9c43b0735ffe67207b3da556eb5a0c50f3047961882b7657d3b822d34ef8",
    [string]$CudaCublasArchive = "libcublas/windows-x86_64/libcublas-windows-x86_64-12.9.1.4-archive.zip",
    [string]$CudaCublasSha256 = "d534d98b0b453a98914dbf3adf47d7e84b55037abf02f87466439e1dcef581ed",
    [string]$MinDriverVersion = "576.02",
    [switch]$SkipOpenSSH,
    [switch]$SkipDefenderExclusion,
    [switch]$SkipDisableSmartAppControl,
    [switch]$SkipAutoLogon,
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

function New-RandomRunnerPassword([int]$Length = 32)
{
    # Use shell-safe characters covering all four Windows password complexity classes.
    $upper = "ABCDEFGHJKLMNPQRSTUVWXYZ"
    $lower = "abcdefghijkmnopqrstuvwxyz"
    $digits = "23456789"
    $symbols = "-_"
    $all = $upper + $lower + $digits + $symbols

    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try
    {
        function Get-RandomInt([int]$MaxExclusive)
        {
            $bytes = New-Object byte[] 4
            $maxU = [uint32]$MaxExclusive
            $limit = [uint32]([uint32]::MaxValue - ([uint32]::MaxValue % $maxU))
            do
            {
                $rng.GetBytes($bytes)
                $val = [BitConverter]::ToUInt32($bytes, 0)
            } while ($val -ge $limit)
            return [int]($val % $maxU)
        }

        $chars = New-Object System.Collections.Generic.List[char]
        $chars.Add($upper[(Get-RandomInt $upper.Length)])
        $chars.Add($lower[(Get-RandomInt $lower.Length)])
        $chars.Add($digits[(Get-RandomInt $digits.Length)])
        $chars.Add($symbols[(Get-RandomInt $symbols.Length)])
        while ($chars.Count -lt $Length)
        {
            $chars.Add($all[(Get-RandomInt $all.Length)])
        }

        # Fisher-Yates shuffle
        for ($i = $chars.Count - 1; $i -gt 0; $i--)
        {
            $j = Get-RandomInt ($i + 1)
            $tmp = $chars[$i]
            $chars[$i] = $chars[$j]
            $chars[$j] = $tmp
        }
        return -join $chars
    }
    finally
    {
        $rng.Dispose()
    }
}

function ConvertFrom-SecureStringToPlainText([Security.SecureString]$Secure)
{
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try
    {
        return [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    }
    finally
    {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

Set-Location $PSScriptRoot
$runnersDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$isAdmin = Test-IsAdministrator

if (-not $isAdmin)
{
    Fail "install.ps1 must be run from an elevated (Administrator) PowerShell window."
}

if ($RunnerUser -notmatch "\\")
{
    $RunnerUser = "$env:COMPUTERNAME\$RunnerUser"
}
$userParts = $RunnerUser -split "\\", 2
$runnerUserDomain = $userParts[0]
$runnerUserName = $userParts[1]
$isLocalRunnerUser = ($runnerUserDomain -eq "." -or $runnerUserDomain -ieq $env:COMPUTERNAME)
if ($isLocalRunnerUser)
{
    $RunnerUser = "$env:COMPUTERNAME\$runnerUserName"
    $runnerUserDomain = $env:COMPUTERNAME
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
# 2. Configure unprivileged runner account, interactive auto-logon, power
#    management, and Windows Error Reporting
##

$generatedRunnerPassword = $null

if ($isAdmin)
{
    if ($isLocalRunnerUser)
    {
        $existingUser = Get-LocalUser -Name $runnerUserName -ErrorAction SilentlyContinue
        if (-not $existingUser)
        {
            Write-Host "Creating unprivileged local user '$RunnerUser'..."
            $generatedRunnerPassword = New-RandomRunnerPassword
            $securePassword = ConvertTo-SecureString -String $generatedRunnerPassword -AsPlainText -Force
            New-LocalUser `
                -Name $runnerUserName `
                -Password $securePassword `
                -FullName "Halide GPU Runner" `
                -Description "Halide self-hosted GPU runner account" `
                -PasswordNeverExpires `
                -UserMayNotChangePassword | Out-Null
            Write-Host "Created local user '$RunnerUser'."
        }
        else
        {
            Write-Host "Local user '$RunnerUser' already exists."
        }

        try
        {
            Add-LocalGroupMember -Group "Users" -Member $runnerUserName -ErrorAction Stop
        }
        catch
        {
            if ($_.FullyQualifiedErrorId -notmatch "MemberExists" -and $_.Exception.Message -notmatch "already a member")
            {
                throw
            }
        }

        if (-not $SkipScheduledTask)
        {
            try
            {
                $adminMembers = Get-LocalGroupMember -Group "Administrators" -ErrorAction Stop
                if ($adminMembers | Where-Object { $_.Name -ieq $RunnerUser })
                {
                    Write-Warning "RunnerUser '$RunnerUser' is a member of Administrators; a dedicated unprivileged account (such as halide-runner) is strongly recommended."
                }
            }
            catch
            {
                # Get-LocalGroupMember can fail on Windows PowerShell 5.1 when unrelated unresolved SIDs exist in Administrators.
            }
        }
    }

    try
    {
        $null = ([System.Security.Principal.NTAccount]$RunnerUser).Translate([System.Security.Principal.SecurityIdentifier])
    }
    catch
    {
        Fail "RunnerUser '$RunnerUser' does not exist or could not be resolved."
    }

    if ($isLocalRunnerUser -and -not $SkipScheduledTask -and -not $SkipAutoLogon)
    {
        $winlogonKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"
        $winlogonProps = Get-ItemProperty -Path $winlogonKey -ErrorAction SilentlyContinue
        $autoLogonMatches = (
            $winlogonProps -and
            "$($winlogonProps.AutoAdminLogon)" -eq "1" -and
            "$($winlogonProps.DefaultUserName)" -ieq $runnerUserName
        )

        if ($null -eq $generatedRunnerPassword -and $autoLogonMatches)
        {
            Write-Host "Interactive auto-logon is already configured for '$RunnerUser'."
        }
        else
        {
            $autoLogonPassword = $generatedRunnerPassword
            if ($null -eq $autoLogonPassword)
            {
                $promptSecure = Read-Host -AsSecureString "Enter password for existing local user '$RunnerUser' to configure Sysinternals Autologon"
                $autoLogonPassword = ConvertFrom-SecureStringToPlainText -Secure $promptSecure
            }

            $autoLogonTempDir = Join-Path $env:TEMP ("halide-autologon-" + [Guid]::NewGuid().ToString("N"))
            $autoLogonZip = Join-Path $autoLogonTempDir "AutoLogon.zip"
            try
            {
                New-Item -ItemType Directory -Path $autoLogonTempDir -Force | Out-Null
                Write-Host "Downloading Sysinternals Autologon to configure encrypted interactive auto-logon..."
                Invoke-WebRequest -Uri "https://download.sysinternals.com/files/AutoLogon.zip" -OutFile $autoLogonZip -UseBasicParsing
                Expand-Archive -Path $autoLogonZip -DestinationPath $autoLogonTempDir -Force

                $autoLogonExe = Join-Path $autoLogonTempDir "Autologon64.exe"
                if (-not (Test-Path -LiteralPath $autoLogonExe -PathType Leaf))
                {
                    Fail "Expected Autologon64.exe inside AutoLogon.zip, but it was not found."
                }

                $sig = Get-AuthenticodeSignature -FilePath $autoLogonExe
                if ($sig.Status -ne "Valid" -or $sig.SignerCertificate.Subject -notmatch "CN=Microsoft Corporation")
                {
                    Fail "Authenticode signature check failed for Autologon64.exe (status=$($sig.Status), subject=$($sig.SignerCertificate.Subject))."
                }

                $eulaKey = "HKCU:\Software\Sysinternals\Autologon"
                if (-not (Test-Path $eulaKey))
                {
                    New-Item -Path $eulaKey -Force | Out-Null
                }
                Set-ItemProperty -Path $eulaKey -Name "EulaAccepted" -Value 1 -Type DWord

                $escapedPassword = '"' + ($autoLogonPassword -replace '"', '\"') + '"'
                $proc = Start-Process -FilePath $autoLogonExe `
                    -ArgumentList @($runnerUserName, $runnerUserDomain, $escapedPassword) `
                    -Wait -PassThru -NoNewWindow
                if ($proc.ExitCode -ne 0)
                {
                    Fail "Autologon64.exe failed with exit code $($proc.ExitCode)."
                }

                $updatedWinlogon = Get-ItemProperty -Path $winlogonKey -ErrorAction SilentlyContinue
                if (-not ($updatedWinlogon -and "$($updatedWinlogon.AutoAdminLogon)" -eq "1" -and "$($updatedWinlogon.DefaultUserName)" -ieq $runnerUserName))
                {
                    Fail "Autologon64.exe exited 0, but AutoAdminLogon was not enabled for '$runnerUserName' in $winlogonKey."
                }
                Write-Host "Configured LSA-encrypted interactive auto-logon for '$RunnerUser'."
            }
            finally
            {
                $autoLogonPassword = $null
                $generatedRunnerPassword = $null
                Remove-Item -LiteralPath $autoLogonTempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Write-Host "Disabling AC sleep, hibernation, and display sleep via powercfg..."
    foreach ($powerSetting in @("standby-timeout-ac", "hibernate-timeout-ac", "monitor-timeout-ac"))
    {
        & powercfg /change $powerSetting 0
        if ($LASTEXITCODE -ne 0)
        {
            Write-Warning "powercfg /change $powerSetting 0 exited with $LASTEXITCODE; verify power settings manually."
        }
    }

    Write-Host "Configuring Windows Time (w32time) for automatic NTP sync on boot..."
    try
    {
        Set-Service -Name w32time -StartupType Automatic -ErrorAction Stop
        if ((Get-Service -Name w32time -ErrorAction Stop).Status -ne "Running")
        {
            Start-Service -Name w32time -ErrorAction Stop
        }
        & w32tm /config /manualpeerlist:"time.google.com,0x8 time.cloudflare.com,0x8 time.windows.com,0x8" /syncfromflags:manual /reliable:YES /update | Out-Null
        if ($LASTEXITCODE -ne 0)
        {
            Write-Warning "w32tm /config exited with $LASTEXITCODE; verify NTP settings manually."
        }
        else
        {
            & w32tm /resync /force | Out-Null
            if ($LASTEXITCODE -ne 0)
            {
                Write-Warning "w32tm /resync exited with $LASTEXITCODE; clock will sync once NTP is reachable."
            }
        }
    }
    catch
    {
        Write-Warning "Failed to configure Windows Time (w32time): $($_.Exception.Message)"
    }
}
else
{
    Write-Warning "Not running elevated; skipping local user creation, auto-logon, and powercfg configuration."
}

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

    $fsKey = "HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem"
    if (Test-Path $fsKey)
    {
        Set-ItemProperty -Path $fsKey -Name "LongPathsEnabled" -Value 1 -Type DWord
        Write-Host "Enabled Windows long paths (LongPathsEnabled = 1)."
    }

    $oobePolicyKey = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\OOBE"
    if (-not (Test-Path $oobePolicyKey))
    {
        New-Item -Path $oobePolicyKey -Force | Out-Null
    }
    Set-ItemProperty -Path $oobePolicyKey -Name "DisablePrivacyExperience" -Value 1 -Type DWord
    Write-Host "Disabled first-logon privacy prompt (DisablePrivacyExperience = 1)."

    # D3D12 Target::Debug tests (e.g. correctness_gpu_object_lifetime_*) call
    # D3D12GetDebugInterface, which requires d3d12SDKLayers.dll from the
    # Windows Graphics Tools optional capability.
    $d3d12DebugDll = Join-Path $env:SystemRoot "System32\d3d12SDKLayers.dll"
    if (Test-Path -LiteralPath $d3d12DebugDll -PathType Leaf)
    {
        Write-Host "Windows Graphics Tools (d3d12SDKLayers.dll) is already installed."
    }
    else
    {
        Write-Host "Installing Windows Graphics Tools (D3D12 debug layer)..."
        $gfxCap = Get-WindowsCapability -Online -Name "Tools.Graphics.DirectX*" | Select-Object -First 1
        if (-not $gfxCap)
        {
            Write-Warning "Tools.Graphics.DirectX Windows capability was not found; D3D12 debug tests may fail."
        }
        elseif ($gfxCap.State -ne "Installed")
        {
            Write-Host "Installing Windows capability $($gfxCap.Name)..."
            Add-WindowsCapability -Online -Name $gfxCap.Name | Out-Null
            Write-Host "Installed Windows Graphics Tools ($($gfxCap.Name))."
        }
    }

    if (-not $SkipOpenSSH)
    {
        $sshdService = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if (-not $sshdService)
        {
            Write-Host "Installing OpenSSH Server..."
            $sshCap = Get-WindowsCapability -Online -Name "OpenSSH.Server*" | Select-Object -First 1
            if (-not $sshCap)
            {
                Write-Warning "OpenSSH.Server Windows capability was not found; skipping OpenSSH setup."
            }
            elseif ($sshCap.State -ne "Installed")
            {
                Write-Host "Installing Windows capability $($sshCap.Name)..."
                try
                {
                    Add-WindowsCapability -Online -Name $sshCap.Name -ErrorAction Stop | Out-Null
                }
                catch
                {
                    Write-Warning ("Failed to install $($sshCap.Name): $($_.Exception.Message). " +
                        "Continuing without OpenSSH (run Windows Update or install Microsoft.OpenSSH.Beta via winget).")
                }
            }
            $sshdService = Get-Service -Name sshd -ErrorAction SilentlyContinue
        }

        if ($sshdService)
        {
            $openSshKey = "HKLM:\SOFTWARE\OpenSSH"
            if (-not (Test-Path $openSshKey))
            {
                New-Item -Path $openSshKey -Force | Out-Null
            }
            Set-ItemProperty -Path $openSshKey -Name "DefaultShell" `
                -Value "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -Type String

            if ($sshdService.StartType -ne "Automatic")
            {
                Set-Service -Name sshd -StartupType Automatic
            }
            if ($sshdService.Status -ne "Running")
            {
                Start-Service -Name sshd
            }

            $publicProfiles = @(
                Get-NetConnectionProfile -ErrorAction SilentlyContinue |
                    Where-Object { $_.NetworkCategory -eq "Public" }
            )
            foreach ($netProfile in $publicProfiles)
            {
                try
                {
                    Write-Host "Setting network profile '$($netProfile.Name)' ($($netProfile.InterfaceAlias)) from Public to Private..."
                    Set-NetConnectionProfile -InterfaceIndex $netProfile.InterfaceIndex -NetworkCategory Private -ErrorAction Stop
                }
                catch
                {
                    Write-Warning "Failed to switch '$($netProfile.InterfaceAlias)' to Private: $($_.Exception.Message)"
                }
            }

            $sshRule = Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -ErrorAction SilentlyContinue
            if (-not $sshRule)
            {
                New-NetFirewallRule `
                    -Name "OpenSSH-Server-In-TCP" `
                    -DisplayName "OpenSSH Server (sshd)" `
                    -Enabled True `
                    -Direction Inbound `
                    -Protocol TCP `
                    -Action Allow `
                    -Profile Private, Domain `
                    -LocalPort 22 | Out-Null
            }
            elseif ($sshRule.Enabled -ne "True")
            {
                Enable-NetFirewallRule -Name "OpenSSH-Server-In-TCP" | Out-Null
            }
            Write-Host "OpenSSH Server is enabled (sshd running, port 22 open on Private/Domain, default shell PowerShell)."
        }
    }
}

##
# 3. Install minimal winget dependencies (VC++ 2022 Redistributable x64 + CMake for ctest)
##

Write-Host "Installing minimal runtime dependencies via winget..."
& winget import (Join-Path $PSScriptRoot "winget-packages.json") `
    --no-upgrade --accept-package-agreements --accept-source-agreements
# -1978335189 (0x8A15002B) = APPINSTALLER_CLI_ERROR_UPDATE_NOT_APPLICABLE (already installed)
if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne -1978335189)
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

$runnerVersionMarker = Join-Path $RunnerDir ".halide-runner-version"
$installedRunnerVersion = if (Test-Path -LiteralPath $runnerVersionMarker -PathType Leaf) {
    (Get-Content -LiteralPath $runnerVersionMarker -Raw).Trim()
} else { "" }

if ((Test-Path -LiteralPath (Join-Path $RunnerDir "run.cmd") -PathType Leaf) -and $installedRunnerVersion -eq $RunnerVersion)
{
    Write-Host "GitHub Actions runner v$RunnerVersion is already installed in $RunnerDir."
}
else
{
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

    Set-Content -LiteralPath $runnerVersionMarker -Value $RunnerVersion -NoNewline
}

if ($isAdmin)
{
    Write-Host "Granting $RunnerUser modify access on $RunnerDir..."
    & icacls $RunnerDir /grant "${RunnerUser}:(OI)(CI)M" /T /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0)
    {
        Write-Warning "icacls exited with $LASTEXITCODE; manually verify $RunnerUser can write to $RunnerDir."
    }

    if (-not $SkipDefenderExclusion -and (Get-Command Add-MpPreference -ErrorAction SilentlyContinue))
    {
        try
        {
            Write-Host "Adding Windows Defender exclusion for $RunnerDir..."
            Add-MpPreference -ExclusionPath $RunnerDir -ErrorAction Stop
            $normalizedRunnerDir = $RunnerDir.TrimEnd("\")
            $exclusions = @((Get-MpPreference -ErrorAction SilentlyContinue).ExclusionPath | ForEach-Object { "$_".TrimEnd("\") })
            if ($exclusions -notcontains $normalizedRunnerDir)
            {
                Write-Warning "Windows Defender exclusion for $RunnerDir was not recorded (Tamper Protection may be blocking it); verify in Windows Security."
            }
        }
        catch
        {
            Write-Warning "Failed to add Windows Defender exclusion for ${RunnerDir}: $($_.Exception.Message)"
        }
    }

    $ciPolicyPath = "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy"
    $sacState = Get-ItemPropertyValue -Path $ciPolicyPath -Name "VerifiedAndReputablePolicyState" -ErrorAction SilentlyContinue
    if ($sacState -eq 1 -or $sacState -eq 2)
    {
        $sacMode = if ($sacState -eq 1) { "Enforcing (1)" } else { "Evaluation Mode (2)" }
        if ($SkipDisableSmartAppControl)
        {
            Write-Warning ("Windows Smart App Control is enabled ($sacMode) and -SkipDisableSmartAppControl was set. " +
                "Smart App Control ignores Defender exclusions and adds ~2-3s per unsigned test executable.")
        }
        else
        {
            try
            {
                Write-Host "Disabling Windows Smart App Control (was $sacMode)..."
                Set-ItemProperty -Path $ciPolicyPath -Name "VerifiedAndReputablePolicyState" -Value 0 -Type DWord -ErrorAction Stop
                Write-Host "Set VerifiedAndReputablePolicyState = 0 (reboot required to deactivate Smart App Control)."
            }
            catch
            {
                Write-Warning ("Failed to disable Windows Smart App Control ($sacMode): $($_.Exception.Message). " +
                    "Disable it manually in Windows Security -> App & browser control -> Smart App Control settings -> Off.")
            }
        }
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

# Install pinned CUDA 12.9.1 runtime DLLs (cudart + cuBLAS only) into StateDir so
# CUDA AOT test bundles do not need to transfer 600+ MB of cuBLAS DLLs on every job.
$cudaRuntimeRoot = Join-Path $StateDir "cuda-12.9"
$cudaRuntimeBinDir = Join-Path $cudaRuntimeRoot "bin"
$cudaVersionMarker = Join-Path $cudaRuntimeRoot ".halide-cuda-runtime-version"
$requiredCudaDlls = @("cudart64_12.dll", "cublas64_12.dll", "cublasLt64_12.dll")
$installedCudaVersion = if (Test-Path -LiteralPath $cudaVersionMarker -PathType Leaf) {
    (Get-Content -LiteralPath $cudaVersionMarker -Raw).Trim()
} else { "" }
$cudaDllsPresent = @($requiredCudaDlls | Where-Object { -not (Test-Path -LiteralPath (Join-Path $cudaRuntimeBinDir $_) -PathType Leaf) }).Count -eq 0

if ($installedCudaVersion -eq $CudaRuntimeVersion -and $cudaDllsPresent)
{
    Write-Host "Pinned CUDA $CudaRuntimeVersion runtime DLLs are already installed in $cudaRuntimeBinDir."
}
else
{
    $cudaBaseUrl = "https://developer.download.nvidia.com/compute/cuda/redist"
    $cudaTempDir = Join-Path $env:TEMP ("halide-cuda-rt-" + [Guid]::NewGuid().ToString("N"))
    $prevProgress = $ProgressPreference
    try
    {
        $ProgressPreference = "SilentlyContinue"
        New-Item -ItemType Directory -Path $cudaTempDir -Force | Out-Null
        New-Item -ItemType Directory -Path $cudaRuntimeBinDir -Force | Out-Null

        $cudaPackages = @(
            @{ Name = "cudart"; RelPath = $CudaCudartArchive; Sha256 = $CudaCudartSha256; Dlls = @("cudart64_12.dll") },
            @{ Name = "cublas"; RelPath = $CudaCublasArchive; Sha256 = $CudaCublasSha256; Dlls = @("cublas64_12.dll", "cublasLt64_12.dll") }
        )
        foreach ($pkg in $cudaPackages)
        {
            $zipPath = Join-Path $cudaTempDir "$($pkg.Name).zip"
            $extractDir = Join-Path $cudaTempDir $pkg.Name
            Write-Host "Downloading CUDA $CudaRuntimeVersion $($pkg.Name) runtime archive..."
            Invoke-WebRequest -Uri "$cudaBaseUrl/$($pkg.RelPath)" -OutFile $zipPath -UseBasicParsing
            $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $expectedHash = $pkg.Sha256.ToLowerInvariant()
            if ($actualHash -ne $expectedHash)
            {
                Fail "SHA-256 mismatch for $($pkg.RelPath)! Expected $expectedHash, got $actualHash."
            }
            Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force
            foreach ($dllName in $pkg.Dlls)
            {
                $found = Get-ChildItem -Path $extractDir -Recurse -File -Filter $dllName | Select-Object -First 1
                if (-not $found)
                {
                    Fail "Expected $dllName inside $($pkg.RelPath), but it was not found."
                }
                Copy-Item -LiteralPath $found.FullName -Destination (Join-Path $cudaRuntimeBinDir $dllName) -Force
            }
            Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        Set-Content -LiteralPath $cudaVersionMarker -Value $CudaRuntimeVersion -NoNewline
        Write-Host "Installed CUDA $CudaRuntimeVersion runtime DLLs into $cudaRuntimeBinDir."
    }
    finally
    {
        $ProgressPreference = $prevProgress
        Remove-Item -LiteralPath $cudaTempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($isAdmin)
{
    $currentMachinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $pathEntries = @($currentMachinePath.Split(";") | Where-Object { $_ })
    if ($pathEntries -notcontains $cudaRuntimeBinDir)
    {
        [Environment]::SetEnvironmentVariable("Path", "$currentMachinePath;$cudaRuntimeBinDir", "Machine")
        Write-Host "Added $cudaRuntimeBinDir to Machine PATH."
    }
}

if ($isAdmin)
{
    & icacls $StateDir /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "${RunnerUser}:(OI)(CI)RX" | Out-Null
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
    # Use --link-mode copy so venv files are never NTFS-hardlinked to the
    # installing Administrator's private %TEMP% cache directory.
    & uv sync --directory $runnersDir --frozen --no-dev --managed-python --link-mode copy --compile-bytecode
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
    Remove-Item -LiteralPath $uvCacheDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($isAdmin)
{
    Write-Host "Granting $RunnerUser read/execute access recursively on $StateDir and $runnersDir..."
    & icacls $StateDir /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "${RunnerUser}:(OI)(CI)RX" | Out-Null
    if ($LASTEXITCODE -ne 0)
    {
        Write-Warning "icacls exited with $LASTEXITCODE; manually verify $RunnerUser can read/execute $StateDir."
    }
    foreach ($child in @(Get-ChildItem -LiteralPath $StateDir -Force -ErrorAction SilentlyContinue))
    {
        & icacls $child.FullName /reset /T /C /Q | Out-Null
        if ($LASTEXITCODE -ne 0)
        {
            Write-Warning "icacls /reset exited with $LASTEXITCODE on $($child.FullName); manually verify ACLs."
        }
    }
    & icacls $runnersDir /grant "${RunnerUser}:(OI)(CI)RX" /T /C /Q | Out-Null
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
Write-Host "Summary / next steps:"
if (Test-Path -LiteralPath $keyPath -PathType Leaf)
{
    Write-Host "  1. Private key is installed at: $keyPath"
}
else
{
    Write-Host "  1. Place halide-ci.YYYY-MM-DD.private-key.pem on the Desktop and re-run install.ps1,"
    Write-Host "     or copy it directly to: $keyPath"
    Write-Host "     and confirm ACLs allow read access ONLY to Administrators, SYSTEM, and $RunnerUser."
}
if ($SkipScheduledTask)
{
    Write-Host "  2. Smoke-test the supervisor manually inside an interactive session:"
    Write-Host "       & `"$supervisorLauncher`" -RunnerName `"$RunnerName`" -RunnerDir `"$RunnerDir`" -PrivateKeyFile `"$keyPath`" -StateDir `"$StateDir`"$orgHint -Once"
}
else
{
    Write-Host "  2. Reboot to auto-log into '$RunnerUser' (Session 1+) and start HalideGPURunnerSupervisor automatically."
    Write-Host "     (To smoke-test manually inside '$RunnerUser''s interactive session first:)"
    Write-Host "       & `"$supervisorLauncher`" -RunnerName `"$RunnerName`" -RunnerDir `"$RunnerDir`" -PrivateKeyFile `"$keyPath`" -StateDir `"$StateDir`"$orgHint -Once"
}

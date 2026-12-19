<#
.SYNOPSIS
    Thin launcher invoking the shared Halide GPU runner supervisor in windows-native mode.

.DESCRIPTION
    Must execute inside an INTERACTIVE Windows user session (Session 1+), NOT
    Windows Session 0 (services / S4U tasks), so WDDM D3D12, Vulkan, and OpenCL
    GPU adapters enumerate properly.
#>

[CmdletBinding()]
param(
    [string]$RunnerName = $env:HALIDE_RUNNER_NAME,
    [string]$RunnerDir = $(if ($env:HALIDE_RUNNER_DIR) { $env:HALIDE_RUNNER_DIR } else { "C:\actions-runner" }),
    [string]$PrivateKeyFile = $(if ($env:HALIDE_RUNNER_PRIVATE_KEY_FILE) { $env:HALIDE_RUNNER_PRIVATE_KEY_FILE } else { "C:\halide-runner-secrets\github_app_private_key.pem" }),
    [string]$TempDir = $(if ($env:HALIDE_RUNNER_TEMP_DIR) { $env:HALIDE_RUNNER_TEMP_DIR } else { "" }),
    [string]$Repo = $(if ($env:HALIDE_RUNNER_REPO) { $env:HALIDE_RUNNER_REPO } else { "halide/Halide" }),
    [string]$Org = $(if ($env:HALIDE_RUNNER_ORG) { $env:HALIDE_RUNNER_ORG } else { "" }),
    [string]$Labels = $(if ($env:HALIDE_RUNNER_LABELS) { $env:HALIDE_RUNNER_LABELS } else { "self-hosted,windows,x64,gpu,nvidia,d3d12,vulkan" }),
    [string]$MinDriverVersion = $(if ($env:HALIDE_RUNNER_MIN_DRIVER_VERSION) { $env:HALIDE_RUNNER_MIN_DRIVER_VERSION } else { "576.02" }),
    [switch]$Once,
    [switch]$AllowSession0
)

$ErrorActionPreference = "Stop"

function Fail([string]$Message)
{
    Write-Error $Message
    exit 1
}

$sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
if ($sessionId -eq 0 -and -not $AllowSession0)
{
    Fail "Refusing to start in Windows Session 0 (SessionId=0). D3D12/Vulkan/OpenCL GPU enumeration requires an interactive logon session (Session 1+). See runners/README.md."
}

if (-not $RunnerName)
{
    Fail "RunnerName (or HALIDE_RUNNER_NAME) is required (e.g. win-gpu-3)."
}

if (-not (Test-Path $PrivateKeyFile -PathType Leaf))
{
    Fail "GitHub App private key file not found: $PrivateKeyFile"
}

$runCmd = Join-Path $RunnerDir "run.cmd"
if (-not (Test-Path $runCmd -PathType Leaf))
{
    Fail "actions/runner run.cmd not found at $runCmd; run runners\windows\install.ps1 first."
}

$uvCmd = Get-Command uv -ErrorAction SilentlyContinue
if (-not $uvCmd)
{
    $localUv = Join-Path $env:USERPROFILE ".local\bin\uv.exe"
    if (Test-Path $localUv)
    {
        $uvExe = $localUv
    }
    else
    {
        Fail "uv is not installed or not on PATH."
    }
}
else
{
    $uvExe = $uvCmd.Source
}

$runnersDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if (-not $TempDir)
{
    $TempDir = Join-Path $RunnerDir "_temp"
}

$env:PYTHONUNBUFFERED = "1"

$supervisorArgs = @(
    "run",
    "--directory", $runnersDir,
    "--frozen",
    "--no-dev",
    "python", "-m", "supervisor",
    "--mode", "windows-native",
    "--name", $RunnerName,
    "--private-key", $PrivateKeyFile,
    "--repo", $Repo,
    "--labels", $Labels,
    "--runner-dir", $RunnerDir,
    "--temp-dir", $TempDir,
    "--min-driver-version", $MinDriverVersion
)

if ($Org)
{
    $supervisorArgs += @("--org", $Org)
}

if ($Once)
{
    $supervisorArgs += "--once"
}

Write-Host "Starting Halide GPU runner supervisor ($RunnerName) in Session $sessionId..."
& $uvExe @supervisorArgs
exit $LASTEXITCODE

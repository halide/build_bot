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
    [string]$RunnerName = $(if ($env:HALIDE_RUNNER_NAME) { $env:HALIDE_RUNNER_NAME } else { $env:COMPUTERNAME.ToLowerInvariant() }),
    [string]$RunnerDir = $(if ($env:HALIDE_RUNNER_DIR) { $env:HALIDE_RUNNER_DIR } else { "C:\actions-runner" }),
    [string]$PrivateKeyFile = $(if ($env:HALIDE_RUNNER_PRIVATE_KEY_FILE) { $env:HALIDE_RUNNER_PRIVATE_KEY_FILE } else { "C:\halide-runner-secrets\github_app_private_key.pem" }),
    [string]$StateDir = $(if ($env:HALIDE_RUNNER_STATE_DIR) { $env:HALIDE_RUNNER_STATE_DIR } else { "C:\ProgramData\halide-gpu-runner" }),
    [string]$TempDir = $(if ($env:HALIDE_RUNNER_TEMP_DIR) { $env:HALIDE_RUNNER_TEMP_DIR } else { "" }),
    [string]$Repo = $(if ($env:HALIDE_RUNNER_REPO) { $env:HALIDE_RUNNER_REPO } else { "halide/Halide" }),
    [string]$Org = $(if ($null -ne $env:HALIDE_RUNNER_ORG) { $env:HALIDE_RUNNER_ORG } else { "halide" }),
    [switch]$RepoScoped,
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
    Fail "RunnerName (or HALIDE_RUNNER_NAME) is required (e.g. win-worker-3)."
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

$runnersDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if (-not $TempDir)
{
    $TempDir = Join-Path $RunnerDir "_temp"
}

# Ensure pre-installed CUDA runtime DLLs (installed by install.ps1) are visible on PATH
# even before a full Windows reboot refreshes the interactive session's Machine PATH.
$cudaRuntimeBinDir = Join-Path $StateDir "cuda-12.9\bin"
if (Test-Path -LiteralPath $cudaRuntimeBinDir -PathType Container)
{
    $currentEntries = @($env:Path.Split(";") | Where-Object { $_ })
    if ($currentEntries -notcontains $cudaRuntimeBinDir)
    {
        $env:Path = "$cudaRuntimeBinDir;$env:Path"
    }
}

$moduleArgs = @(
    "-B",
    "-u",
    "-m", "supervisor",
    "--mode", "windows-native",
    "--name", $RunnerName,
    "--private-key", $PrivateKeyFile,
    "--repo", $Repo,
    "--labels", $Labels,
    "--runner-dir", $RunnerDir,
    "--temp-dir", $TempDir,
    "--min-driver-version", $MinDriverVersion
)

if ($Org -and -not $RepoScoped)
{
    $moduleArgs += @("--org", $Org)
}

if ($Once)
{
    $moduleArgs += "--once"
}

# Prefer the read-only machine-shared virtualenv populated by install.ps1 so
# unprivileged RunnerUser executes directly without invoking uv sync or leaking
# UV_* environment variables into actions/runner child processes.
$sharedVenvPython = Join-Path $StateDir "venv\Scripts\python.exe"
if (Test-Path -LiteralPath $sharedVenvPython -PathType Leaf)
{
    Write-Host "Starting Halide GPU runner supervisor ($RunnerName) in Session $sessionId..."
    Push-Location $runnersDir
    try
    {
        & $sharedVenvPython @moduleArgs
        exit $LASTEXITCODE
    }
    finally
    {
        Pop-Location
    }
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
        Fail "Neither shared venv ($sharedVenvPython) nor uv was found; run runners\windows\install.ps1 first."
    }
}
else
{
    $uvExe = $uvCmd.Source
}

$uvArgs = @(
    "run",
    "--directory", $runnersDir,
    "--frozen",
    "--no-dev",
    "python"
) + $moduleArgs

Write-Host "Starting Halide GPU runner supervisor ($RunnerName) in Session $sessionId..."
& $uvExe @uvArgs
exit $LASTEXITCODE

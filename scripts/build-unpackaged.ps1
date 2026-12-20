[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet("x64", "arm64")][string]$Arch,
    [string]$Configuration = "Release",
    [string]$OutputDir = "build",
    [switch]$RequireWinUiRuntimeProbe,
    # Skip NuGet restore for iterative local QA. Clean and release builds always restore.
    [switch]$NoRestore,
    # Also build the per-user MSI next to the payload folder (x64 only).
    [switch]$Msi,
    # WiX CAB compression level forwarded to build-msi.ps1. Releases keep "high".
    [ValidateSet("none", "low", "medium", "high", "mszip")][string]$MsiCompressionLevel = "high"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "runtime-probe.ps1")

function Resolve-MSBuild {
    $command = Get-Command msbuild.exe -ErrorAction SilentlyContinue
    if ($null -ne $command) {
        return $command.Source
    }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
        $installationPath = & $vswhere `
            -latest `
            -products "*" `
            -requires Microsoft.Component.MSBuild `
            -property installationPath
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($installationPath)) {
            $candidate = Join-Path $installationPath "MSBuild\Current\Bin\MSBuild.exe"
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                return $candidate
            }
        }
    }

    throw "Visual Studio MSBuild was not found. Install Visual Studio 2026 Build Tools with the Windows App SDK workload."
}

function Set-RepositoryMSBuildSdkPath([string]$SourceRoot) {
    $dotnet = Get-Command dotnet.exe -ErrorAction SilentlyContinue
    if ($null -eq $dotnet) {
        throw "dotnet.exe was not found. Install the SDK selected by global.json."
    }

    $globalJsonPath = Join-Path $SourceRoot "global.json"
    $requiredSdkVersion = (Get-Content -LiteralPath $globalJsonPath -Raw | ConvertFrom-Json).sdk.version
    Push-Location $SourceRoot
    try {
        $sdkOutput = @(& $dotnet.Source --version)
        if ($sdkOutput.Count -eq 0 -or [string]::IsNullOrWhiteSpace($sdkOutput[0])) {
            throw "Unable to resolve the repository .NET SDK."
        }
        $selectedSdkVersion = $sdkOutput[0].Trim()
    }
    finally {
        Pop-Location
    }

    if ([version]$selectedSdkVersion -lt [version]$requiredSdkVersion) {
        throw "Selected .NET SDK $selectedSdkVersion is older than required SDK $requiredSdkVersion."
    }

    $sdkPath = Join-Path (Split-Path $dotnet.Source -Parent) "sdk\$selectedSdkVersion\Sdks"
    if (-not (Test-Path -LiteralPath $sdkPath -PathType Container)) {
        throw "Selected .NET SDK path was not found: $sdkPath"
    }

    # Always replace a caller-supplied value. MSBuildSDKsPath otherwise bypasses
    # global.json and can silently select an older, vulnerable runtime pack.
    $env:MSBuildSDKsPath = $sdkPath
    Write-Host "Using repository .NET SDK $selectedSdkVersion."
}

function Assert-PatchedRuntimePack([string]$PublishDirectory) {
    $minimumRuntimeVersion = [version]"10.0.14"
    $depsPath = Join-Path $PublishDirectory "LabTetherAgent.deps.json"
    if (-not (Test-Path -LiteralPath $depsPath -PathType Leaf)) {
        throw "Published payload is missing runtime metadata: $depsPath"
    }

    $deps = Get-Content -LiteralPath $depsPath -Raw | ConvertFrom-Json
    $runtimePrefix = "runtimepack.Microsoft.NETCore.App.Runtime."
    $runtimeVersions = @(
        $deps.libraries.PSObject.Properties.Name |
            Where-Object { $_.StartsWith($runtimePrefix, [StringComparison]::OrdinalIgnoreCase) } |
            ForEach-Object { [version](($_ -split '/', 2)[1]) }
    )
    if ($runtimeVersions.Count -eq 0) {
        throw "Published payload does not identify its .NET runtime pack."
    }
    if (@($runtimeVersions | Where-Object { $_ -lt $minimumRuntimeVersion }).Count -ne 0) {
        throw "Published payload contains a .NET runtime older than $minimumRuntimeVersion."
    }
}

function Resolve-MakePriFromAssets([string]$ProjectPath) {
    $assetsPath = Join-Path (Split-Path -Parent $ProjectPath) "obj\project.assets.json"
    if (-not (Test-Path -LiteralPath $assetsPath -PathType Leaf)) {
        return $null
    }
    $assets = Get-Content -LiteralPath $assetsPath -Raw | ConvertFrom-Json
    $pkgEntry = $assets.libraries.PSObject.Properties |
        Where-Object { $_.Name -like "Microsoft.Windows.SDK.BuildTools/*" } |
        Select-Object -First 1
    if ($null -eq $pkgEntry -or [string]::IsNullOrWhiteSpace($pkgEntry.Value.path)) {
        return $null
    }
    $hostArch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    foreach ($folder in $assets.packageFolders.PSObject.Properties.Name) {
        $binRoot = Join-Path (Join-Path $folder $pkgEntry.Value.path) "bin"
        if (-not (Test-Path -LiteralPath $binRoot -PathType Container)) {
            continue
        }
        $candidates = @(Get-ChildItem -LiteralPath $binRoot -Filter makepri.exe -File -Recurse |
            Where-Object { $_.Directory.Name -eq $hostArch })
        if ($candidates.Count -eq 1) {
            return $candidates[0].FullName
        }
    }
    return $null
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$rid = if ($Arch -eq "arm64") { "win-arm64" } else { "win-x64" }
if ($Msi -and $Arch -ne "x64") {
    throw "The MSI installer is built for x64 only."
}
$projectPath = Join-Path $repoRoot "src\LabTetherAgent\LabTetherAgent.csproj"
$agentBinary = Join-Path $repoRoot "src\LabTetherAgent\Assets\labtether-agent.exe"
$agentVersion = Join-Path $repoRoot "src\LabTetherAgent\Assets\AGENT_VERSION"

if (-not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
    throw "Project file not found: $projectPath"
}
if (-not (Test-Path -LiteralPath $agentBinary -PathType Leaf) -or
    -not (Test-Path -LiteralPath $agentVersion -PathType Leaf)) {
    throw "Bundled agent core is missing. Run scripts/build-bundled-agent.sh first."
}

Set-RepositoryMSBuildSdkPath $repoRoot

$requestedOutputRoot = if ([IO.Path]::IsPathRooted($OutputDir)) {
    $OutputDir
}
else {
    Join-Path (Get-Location) $OutputDir
}
$outputRoot = [IO.Path]::GetFullPath($requestedOutputRoot)
$publishDir = [IO.Path]::GetFullPath((Join-Path $outputRoot $rid))
$publishParent = [IO.Path]::GetFullPath((Split-Path $publishDir -Parent))
if (-not $publishParent.Equals($outputRoot, [StringComparison]::OrdinalIgnoreCase) -or
    (Split-Path $publishDir -Leaf) -ne $rid) {
    throw "Refusing to clean publish path outside the expected output root: $publishDir"
}
if (Test-Path -LiteralPath $publishDir) {
    $publishItem = Get-Item -LiteralPath $publishDir -Force
    if (($publishItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to clean a publish path that is a reparse point: $publishDir"
    }
    Remove-Item -LiteralPath $publishDir -Recurse -Force
}
if (Test-Path -LiteralPath $publishDir) {
    throw "Unable to clean stale publish output: $publishDir"
}
[IO.Directory]::CreateDirectory($publishDir) | Out-Null
$cleanPublishSentinel = Join-Path $publishDir ".labtether-clean-publish"
[IO.File]::WriteAllText($cleanPublishSentinel, "clean")
if (-not (Test-Path -LiteralPath $cleanPublishSentinel -PathType Leaf)) {
    throw "Unable to verify the clean publish directory: $publishDir"
}
Remove-Item -LiteralPath $cleanPublishSentinel -Force

$msbuild = Resolve-MSBuild
Write-Host "Building unpackaged release payload for $rid ($Configuration)..."
# The WinUI/MSIX tooling also generates the application PRI used by an
# unpackaged WinUI process. Disabling it produces a publish folder that builds
# successfully but crashes in Microsoft.UI.Xaml at startup.
$msbuildArgs = @($projectPath)
if (-not $NoRestore) {
    $msbuildArgs += "-restore"
}
$msbuildArgs += @(
    "-t:Publish",
    "-p:Configuration=$Configuration",
    "-p:RuntimeIdentifier=$rid",
    "-p:RuntimeIdentifiers=$rid",
    "-p:Platform=$Arch",
    "-p:SelfContained=true",
    "-p:WindowsPackageType=None",
    "-p:EnableMsixTooling=true",
    "-p:GenerateAppxPackageOnBuild=false",
    "-p:RequireBundledAgent=true",
    "-p:PublishTrimmed=false",
    "-p:PublishReadyToRun=false",
    "-p:PublishDir=$publishDir\",
    "-nologo",
    "-verbosity:minimal"
)
& $msbuild @msbuildArgs
if ($LASTEXITCODE -ne 0) {
    throw "Publish failed with exit code $LASTEXITCODE"
}

$publishedApp = Join-Path $publishDir "LabTetherAgent.exe"
$publishedChild = Join-Path $publishDir "Assets\labtether-agent.exe"
$publishedVersion = Join-Path $publishDir "AGENT_VERSION"
$publishedApplicationPri = Join-Path $publishDir "LabTetherAgent.pri"
$publishedWinUiRuntime = Join-Path $publishDir "Microsoft.UI.Xaml.dll"
$publishedWinUiControlsRuntime = Join-Path $publishDir "Microsoft.UI.Xaml.Controls.dll"
$publishedWinUiResources = Join-Path $publishDir "Microsoft.UI.pri"
$publishedWinUiControlsResources = Join-Path $publishDir "Microsoft.UI.Xaml.Controls.pri"
foreach ($requiredPath in @(
    $publishedApp,
    $publishedChild,
    $publishedVersion,
    $publishedApplicationPri,
    $publishedWinUiRuntime,
    $publishedWinUiControlsRuntime,
    $publishedWinUiResources,
    $publishedWinUiControlsResources
)) {
    if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
        throw "Published payload is missing required file: $requiredPath"
    }
}
Assert-PatchedRuntimePack $publishDir

# Resolve the same pinned SDK tool used by the completed restore/publish.
# Read project.assets.json first to skip a second full MSBuild evaluation.
$makePri = Resolve-MakePriFromAssets $projectPath
if ([string]::IsNullOrWhiteSpace($makePri)) {
    $makePriOutput = @(& $msbuild $projectPath `
        -getProperty:MakePriExeFullPath `
        "-p:Configuration=$Configuration" `
        "-p:RuntimeIdentifier=$rid" `
        "-p:RuntimeIdentifiers=$rid" `
        "-p:Platform=$Arch" `
        -p:WindowsPackageType=None `
        -nologo -verbosity:quiet)
    if ($LASTEXITCODE -ne 0 -or $makePriOutput.Count -ne 1) {
        throw "Unable to resolve makepri.exe from the restored Windows SDK package."
    }
    $makePri = $makePriOutput[0].Trim()
}
if ((Split-Path -Leaf $makePri) -ne "makepri.exe" -or
    -not (Test-Path -LiteralPath $makePri -PathType Leaf)) {
    throw "The restored Windows SDK resolved an invalid makepri.exe path: $makePri"
}
Write-Host "Using Windows SDK resource tool $makePri."

$priDumpPath = Join-Path ([IO.Path]::GetTempPath()) "labtether-pri-$([Guid]::NewGuid().ToString('N')).xml"
try {
    & $makePri dump /if $publishedApplicationPri /of $priDumpPath /o | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $priDumpPath -PathType Leaf)) {
        throw "Unable to inspect the published application PRI."
    }

    [xml]$priDump = Get-Content -LiteralPath $priDumpPath -Raw
    $primaryMap = $priDump.SelectSingleNode("//ResourceMap[@primary='true']")
    if ($null -eq $primaryMap -or $primaryMap.name -ne "Application") {
        $actualName = if ($null -eq $primaryMap) { "<missing>" } else { $primaryMap.name }
        throw "Published application PRI has primary map '$actualName'; unpackaged WinUI requires 'Application'."
    }
    if ($null -ne $priDump.SelectSingleNode("//ResourceMap[@name='LabTetherAgent']")) {
        throw "Published application PRI contains the package-style 'LabTetherAgent' resource map."
    }
}
finally {
    Remove-Item -LiteralPath $priDumpPath -Force -ErrorAction SilentlyContinue
}

$sourceVersion = (Get-Content -LiteralPath $agentVersion -Raw).Trim()
$expectedVersion = (Get-Content -LiteralPath $publishedVersion -Raw).Trim()
if ($expectedVersion -ne $sourceVersion) {
    throw "Published child version '$expectedVersion' does not match source version '$sourceVersion'."
}
if ((Get-FileHash -LiteralPath $publishedChild -Algorithm SHA256).Hash -ne
    (Get-FileHash -LiteralPath $agentBinary -Algorithm SHA256).Hash) {
    throw "Published child agent does not match the source payload."
}

if ($RequireWinUiRuntimeProbe) {
    Invoke-RuntimeProbe -FilePath $publishedApp -WorkingDirectory $publishDir -Description "Published application WinUI runtime probe"
}
else {
    Write-Host "WinUI runtime probe skipped. Re-run with -RequireWinUiRuntimeProbe in an interactive desktop session to validate GUI startup."
}

$helpOutput = @(& $publishedChild help)
if ($LASTEXITCODE -ne 0 -or $helpOutput.Count -eq 0 -or
    $helpOutput[0].Trim() -ne "labtether-agent $expectedVersion") {
    throw "Published child agent failed its version smoke test."
}

Write-Host "Build complete: $publishDir"
Write-Host "Output format: unpackaged self-contained folder (the local release lane signs and ZIPs this payload)."

if ($Msi) {
    $msiPath = Join-Path $outputRoot "labtether-agent-$rid.msi"
    if (Test-Path -LiteralPath $msiPath -PathType Leaf) {
        Remove-Item -LiteralPath $msiPath -Force
    }
    & (Join-Path $PSScriptRoot "build-msi.ps1") -PayloadDir $publishDir -OutputPath $msiPath -MsiCompressionLevel $MsiCompressionLevel
}

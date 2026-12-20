[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^v[0-9]+\.[0-9]+\.[0-9]+$')][string]$Tag,
    [Parameter(Mandatory)][string]$AgentRepo,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [ValidateSet("Optimal", "Fastest", "NoCompression")][string]$ZipCompressionLevel = "Optimal"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression.FileSystem
. (Join-Path $PSScriptRoot "windows-release-policy.ps1")
. (Join-Path $PSScriptRoot "..\msi-tools.ps1")
. (Join-Path $PSScriptRoot "..\runtime-probe.ps1")

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$AgentRepo = (Resolve-Path $AgentRepo).Path
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$UnsignedArchiveName = "labtether-agent-win-x64-unsigned.zip"
$AuthoredPayloads = @(
    "LabTetherAgent.exe",
    "LabTetherAgent.dll",
    "Assets\labtether-agent.exe"
)

function Invoke-Git([string]$Repository, [string[]]$Arguments) {
    $Output = @(& git -C $Repository @Arguments)
    if ($LASTEXITCODE -ne 0) {
        throw "git command failed for a release source checkout"
    }
    return ($Output -join "`n").Trim()
}

function Assert-CleanTaggedSource([string]$Repository, [string]$ReleaseTag) {
    $Status = Invoke-Git $Repository @("status", "--porcelain=v1", "--untracked-files=all")
    if (-not [string]::IsNullOrWhiteSpace($Status)) {
        throw "Release source checkout is not clean"
    }
    $Head = Invoke-Git $Repository @("rev-parse", "HEAD")
    $TaggedCommit = Invoke-Git $Repository @("rev-list", "-n", "1", $ReleaseTag)
    if ($Head -ne $TaggedCommit) {
        throw "Release source checkout is not at the requested tag"
    }
    return $Head
}

function Test-PathWithin([string]$Candidate, [string]$Parent) {
    $CandidateFull = [IO.Path]::GetFullPath($Candidate).TrimEnd('\') + '\'
    $ParentFull = [IO.Path]::GetFullPath($Parent).TrimEnd('\') + '\'
    return $CandidateFull.StartsWith($ParentFull, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-ExternalPath([string]$Path) {
    if ((Test-PathWithin $Path $RepoRoot) -or (Test-PathWithin $Path $AgentRepo)) {
        throw "Release staging must be outside both source repositories"
    }
}

function Protect-PrivateDirectory([string]$Path) {
    [IO.Directory]::CreateDirectory($Path) | Out-Null
    $Item = Get-Item -LiteralPath $Path -Force
    if (($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Private release directory must not be a reparse point"
    }
    $Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $Path /inheritance:r /grant:r "*$Sid`:(OI)(CI)F" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to apply a current-user-only ACL to release staging"
    }
}

function Resolve-MSBuild {
    $Command = Get-Command msbuild.exe -ErrorAction SilentlyContinue
    if ($null -ne $Command) {
        return $Command.Source
    }
    $VsWhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path -LiteralPath $VsWhere -PathType Leaf)) {
        throw "Visual Studio MSBuild is unavailable"
    }
    $InstallationPath = & $VsWhere -latest -products "*" -requires Microsoft.Component.MSBuild -property installationPath
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($InstallationPath)) {
        throw "Visual Studio MSBuild is unavailable"
    }
    $Candidate = Join-Path $InstallationPath "MSBuild\Current\Bin\MSBuild.exe"
    if (-not (Test-Path -LiteralPath $Candidate -PathType Leaf)) {
        throw "Visual Studio MSBuild is unavailable"
    }
    return $Candidate
}

function Set-RepositoryMSBuildSdkPath([string]$SourceRoot) {
    $DotNet = Get-Command dotnet.exe -ErrorAction SilentlyContinue
    if ($null -eq $DotNet) {
        throw "dotnet.exe was not found. Install the SDK selected by global.json."
    }

    $GlobalJsonPath = Join-Path $SourceRoot "global.json"
    $RequiredSdkVersion = (Get-Content -LiteralPath $GlobalJsonPath -Raw | ConvertFrom-Json).sdk.version
    Push-Location $SourceRoot
    try {
        $SdkOutput = @(& $DotNet.Source --version)
        if ($SdkOutput.Count -eq 0 -or [string]::IsNullOrWhiteSpace($SdkOutput[0])) {
            throw "Unable to resolve the repository .NET SDK"
        }
        $SelectedSdkVersion = $SdkOutput[0].Trim()
    }
    finally {
        Pop-Location
    }

    if ([version]$SelectedSdkVersion -lt [version]$RequiredSdkVersion) {
        throw "Selected .NET SDK $SelectedSdkVersion is older than required SDK $RequiredSdkVersion"
    }

    $SdkPath = Join-Path (Split-Path $DotNet.Source -Parent) "sdk\$SelectedSdkVersion\Sdks"
    if (-not (Test-Path -LiteralPath $SdkPath -PathType Container)) {
        throw "Selected .NET SDK path was not found: $SdkPath"
    }

    # Never trust a caller-supplied value. It bypasses global.json and can make
    # Visual Studio MSBuild publish with an older, vulnerable runtime pack.
    $env:MSBuildSDKsPath = $SdkPath
    Write-Host "Using repository .NET SDK $SelectedSdkVersion."
}

function Assert-PatchedRuntimePack([string]$PublishDirectory) {
    $MinimumRuntimeVersion = [version]"10.0.14"
    $DepsPath = Join-Path $PublishDirectory "LabTetherAgent.deps.json"
    if (-not (Test-Path -LiteralPath $DepsPath -PathType Leaf)) {
        throw "Published payload is missing runtime metadata"
    }

    $Deps = Get-Content -LiteralPath $DepsPath -Raw | ConvertFrom-Json
    $RuntimePrefix = "runtimepack.Microsoft.NETCore.App.Runtime."
    $RuntimeVersions = @(
        $Deps.libraries.PSObject.Properties.Name |
            Where-Object { $_.StartsWith($RuntimePrefix, [StringComparison]::OrdinalIgnoreCase) } |
            ForEach-Object { [version](($_ -split '/', 2)[1]) }
    )
    if ($RuntimeVersions.Count -eq 0) {
        throw "Published payload does not identify its .NET runtime pack"
    }
    if (@($RuntimeVersions | Where-Object { $_ -lt $MinimumRuntimeVersion }).Count -ne 0) {
        throw "Published payload contains a .NET runtime older than $MinimumRuntimeVersion"
    }
}

function Assert-ExitCode([string]$Step) {
    if ($LASTEXITCODE -ne 0) {
        throw "$Step failed with exit code $LASTEXITCODE"
    }
}

function Resolve-WindowsVersions([string]$ReleaseTag) {
    $Version = $ReleaseTag.Substring(1)
    $NumericVersion = ($Version -split '[+-]', 2)[0]
    $Parts = @($NumericVersion -split '\.')
    $BinaryParts = @(0, 0, 0, 0)
    for ($Index = 0; $Index -lt $Parts.Count; $Index++) {
        $Value = [int]$Parts[$Index]
        if ($Value -gt 65534) {
            throw "Release version component exceeds the Windows limit"
        }
        $BinaryParts[$Index] = $Value
    }
    return [ordered]@{
        Product = $Version
        Binary = ($BinaryParts -join ".")
    }
}

$WrapperCommit = Assert-CleanTaggedSource $RepoRoot $Tag
$AgentCommit = Assert-CleanTaggedSource $AgentRepo $Tag
Assert-TrackedSourcePolicy $RepoRoot
Assert-TrackedSourcePolicy $AgentRepo
$Versions = Resolve-WindowsVersions $Tag
Assert-ExternalPath $OutputDirectory
$GoBuilderVersion = @(& go version)
Assert-ExitCode "Read Go builder version"
if ($GoBuilderVersion.Count -ne 1 -or $GoBuilderVersion[0] -notmatch '^go version go1\.27\.3 ') {
    throw "Local Go release builder must be go1.27.3"
}

if (Test-Path -LiteralPath $OutputDirectory) {
    $OutputItem = Get-Item -LiteralPath $OutputDirectory -Force
    if (($OutputItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Output directory must not be a reparse point"
    }
    if (@(Get-ChildItem -LiteralPath $OutputDirectory -Force).Count -ne 0) {
        throw "Output directory must be empty"
    }
}
Protect-PrivateDirectory $OutputDirectory

$WorkRoot = Join-Path ([IO.Path]::GetTempPath()) "labtether-win-prepare-$([Guid]::NewGuid().ToString('N'))"
Assert-ExternalPath $WorkRoot
Protect-PrivateDirectory $WorkRoot

$Sha256 = $null
try {
    $Sha256 = [Security.Cryptography.SHA256]::Create()
    $WrapperArchive = Join-Path $WorkRoot "wrapper-source.zip"
    $AgentArchive = Join-Path $WorkRoot "agent-source.zip"
    $WrapperSource = Join-Path $WorkRoot "wrapper-source"
    $AgentSource = Join-Path $WorkRoot "agent-source"
    $PublishRoot = Join-Path $WorkRoot "publish\win-x64"
    [IO.Directory]::CreateDirectory($WrapperSource) | Out-Null
    [IO.Directory]::CreateDirectory($AgentSource) | Out-Null
    [IO.Directory]::CreateDirectory($PublishRoot) | Out-Null

    # Assert-TrackedSourcePolicy has already proven CLAUDE.md is the canonical
    # link to AGENTS.md. Keep that link out of the source archives: a zip stores
    # it as a symlink entry, which the archive safety check correctly rejects.
    & git -C $RepoRoot archive --format=zip -0 "--output=$WrapperArchive" $Tag -- . ':(exclude)CLAUDE.md'
    Assert-ExitCode "Archive wrapper source"
    & git -C $AgentRepo archive --format=zip -0 "--output=$AgentArchive" $Tag -- . ':(exclude)CLAUDE.md'
    Assert-ExitCode "Archive agent source"
    $ExpectedWrapperFiles = @(Invoke-GitNulList $RepoRoot "ls-files -z" | Where-Object { $_ -cne "CLAUDE.md" })
    $ExpectedAgentFiles = @(Invoke-GitNulList $AgentRepo "ls-files -z" | Where-Object { $_ -cne "CLAUDE.md" })
    $WrapperArchiveHash = Get-MsiFileSha256 $WrapperArchive $Sha256
    $AgentArchiveHash = Get-MsiFileSha256 $AgentArchive $Sha256
    Assert-SafeZipArchive $WrapperArchive $WrapperSource $ExpectedWrapperFiles
    Assert-SafeZipArchive $AgentArchive $AgentSource $ExpectedAgentFiles
    [IO.Compression.ZipFile]::ExtractToDirectory($WrapperArchive, $WrapperSource)
    [IO.Compression.ZipFile]::ExtractToDirectory($AgentArchive, $AgentSource)
    if ((Get-MsiFileSha256 $WrapperArchive $Sha256) -cne $WrapperArchiveHash -or
        (Get-MsiFileSha256 $AgentArchive $Sha256) -cne $AgentArchiveHash) {
        throw "A release source archive changed between validation and extraction"
    }
    Assert-ExpandedZipMatchesArchive $WrapperArchive $WrapperSource
    Assert-ExpandedZipMatchesArchive $AgentArchive $AgentSource

    $AssetDirectory = Join-Path $WrapperSource "src\LabTetherAgent\Assets"
    [IO.Directory]::CreateDirectory($AssetDirectory) | Out-Null
    $ChildPath = Join-Path $AssetDirectory "labtether-agent.exe"
    $GoProcess = $null
    $GoBuildVerified = $false
    try {
        $GoExecutable = (Get-Command go.exe -ErrorAction Stop).Source
        $GoStartInfo = [Diagnostics.ProcessStartInfo]::new()
        $GoStartInfo.FileName = $GoExecutable
        $GoStartInfo.Arguments = "build -trimpath `"-ldflags=-s -w -X main.version=$Tag`" -o `"$ChildPath`" .\cmd\labtether-agent"
        $GoStartInfo.WorkingDirectory = $AgentSource
        $GoStartInfo.UseShellExecute = $false
        $GoStartInfo.EnvironmentVariables["CGO_ENABLED"] = "0"
        $GoStartInfo.EnvironmentVariables["GOOS"] = "windows"
        $GoStartInfo.EnvironmentVariables["GOARCH"] = "amd64"
        $GoStartInfo.EnvironmentVariables["GOWORK"] = "off"
        $GoProcess = [Diagnostics.Process]::new()
        $GoProcess.StartInfo = $GoStartInfo
        if (-not $GoProcess.Start()) {
            throw "Build bundled agent core could not be started"
        }

        Set-RepositoryMSBuildSdkPath $WrapperSource
        $MsBuild = Resolve-MSBuild
        $TestProject = Join-Path $WrapperSource "tests\LabTetherAgent.Tests\LabTetherAgent.Tests.csproj"
        & $MsBuild $TestProject -t:Restore -p:Platform=x64 -p:Configuration=Release -p:RuntimeIdentifiers=win-x64 -p:EnableMsixTooling=false -p:WindowsPackageType=None -p:GenerateAppxPackageOnBuild=false -nologo -verbosity:minimal
        Assert-ExitCode "Restore release test packages"

        $GoProcess.WaitForExit()
        $GoExitCode = $null
        try { $GoExitCode = $GoProcess.ExitCode } catch { $GoExitCode = $null }
        if ($null -eq $GoExitCode) {
            throw "Build bundled agent core did not report an exit code; treating it as failed"
        }
        if ($GoExitCode -ne 0) {
            throw "Build bundled agent core failed with exit code $GoExitCode"
        }
        $GoBuildVerified = $true
    }
    finally {
        if ($null -ne $GoProcess) {
            if (-not $GoBuildVerified) {
                try {
                    if (-not $GoProcess.HasExited -and -not $GoProcess.WaitForExit(120000)) {
                        Stop-Process -Id $GoProcess.Id -Force -ErrorAction SilentlyContinue
                        $GoProcess.WaitForExit()
                    }
                }
                catch { }
            }
            $GoProcess.Dispose()
        }
    }
    Set-Content -LiteralPath (Join-Path $AssetDirectory "AGENT_VERSION") -Value $Tag -Encoding ASCII

    & $MsBuild $TestProject -t:Build -p:Platform=x64 -p:Configuration=Release -p:RuntimeIdentifiers=win-x64 -p:EnableMsixTooling=false -p:WindowsPackageType=None -p:GenerateAppxPackageOnBuild=false -p:RequireBundledAgent=true -nologo -verbosity:minimal
    Assert-ExitCode "Build release tests"
    & dotnet test --no-build --no-restore $TestProject -p:Platform=x64 -c Release
    Assert-ExitCode "Run release tests"
    $Audit = @(& dotnet list $TestProject package --vulnerable --include-transitive 2>&1)
    Assert-ExitCode "Audit release packages"
    if (($Audit -join "`n") -match "has the following vulnerable packages") {
        throw "Release package audit reported vulnerable packages"
    }

    $Project = Join-Path $WrapperSource "src\LabTetherAgent\LabTetherAgent.csproj"
    & $MsBuild $Project -t:Publish -p:Configuration=Release -p:RuntimeIdentifier=win-x64 -p:RuntimeIdentifiers=win-x64 -p:Platform=x64 -p:SelfContained=true -p:WindowsPackageType=None -p:EnableMsixTooling=true -p:GenerateAppxPackageOnBuild=false -p:RequireBundledAgent=true -p:PublishTrimmed=false -p:PublishReadyToRun=false "-p:Version=$($Versions.Product)" "-p:AssemblyVersion=$($Versions.Binary)" "-p:FileVersion=$($Versions.Binary)" "-p:InformationalVersion=$($Versions.Product)" -p:IncludeSourceRevisionInInformationalVersion=false "-p:AppxPackageVersion=$($Versions.Binary)" "-p:PublishDir=$PublishRoot\" -nologo -verbosity:minimal
    Assert-ExitCode "Publish unsigned Windows payload"
    Assert-PatchedRuntimePack $PublishRoot

    foreach ($RelativePath in $AuthoredPayloads) {
        $Payload = Join-Path $PublishRoot $RelativePath
        if (-not (Test-Path -LiteralPath $Payload -PathType Leaf)) {
            throw "Published payload is missing a required LabTether-authored file"
        }
        if ((Get-AuthenticodeSignature -LiteralPath $Payload).Status -ne [Management.Automation.SignatureStatus]::NotSigned) {
            throw "Unsigned preparation unexpectedly produced a signed LabTether-authored file"
        }
    }
    foreach ($WrapperRelative in @("LabTetherAgent.exe", "LabTetherAgent.dll")) {
        $VersionInfo = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $PublishRoot $WrapperRelative))
        if ($VersionInfo.FileVersion -ne $Versions.Binary -or $VersionInfo.ProductVersion -ne $Versions.Product) {
            throw "Published wrapper '$WrapperRelative' version mismatch"
        }
    }
    if ([Reflection.AssemblyName]::GetAssemblyName((Join-Path $PublishRoot "LabTetherAgent.dll")).Version.ToString() -ne $Versions.Binary) {
        throw "Published wrapper assembly version mismatch"
    }
    $MakePri = Get-ChildItem -Path "${env:ProgramFiles(x86)}\Windows Kits\10\bin" -Filter makepri.exe -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match '\\x64\\makepri\.exe$' } | Sort-Object FullName -Descending | Select-Object -First 1
    if ($null -eq $MakePri) {
        throw "makepri.exe was not found for x64; cannot validate the unpackaged application PRI"
    }
    $PriDumpPath = Join-Path $WorkRoot "published-pri.xml"
    & $MakePri.FullName dump /if (Join-Path $PublishRoot "LabTetherAgent.pri") /of $PriDumpPath /o | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $PriDumpPath -PathType Leaf)) {
        throw "Unable to inspect the published application PRI"
    }
    [xml]$PriDump = Get-Content -LiteralPath $PriDumpPath -Raw
    $PrimaryMap = $PriDump.SelectSingleNode("//ResourceMap[@primary='true']")
    if ($null -eq $PrimaryMap -or $PrimaryMap.name -ne "Application" -or $null -ne $PriDump.SelectSingleNode("//ResourceMap[@name='LabTetherAgent']")) {
        throw "Published application PRI must use primary ResourceMap 'Application' without 'LabTetherAgent'"
    }
    $PublishedVersion = (Get-Content -LiteralPath (Join-Path $PublishRoot "AGENT_VERSION") -Raw).Trim()
    if ($PublishedVersion -ne $Tag) {
        throw "Published child version does not match the release tag"
    }
    $PublishedChild = Join-Path $PublishRoot "Assets\labtether-agent.exe"
    $Help = @(& $PublishedChild help)
    if ($LASTEXITCODE -ne 0 -or $Help.Count -eq 0 -or $Help[0].Trim() -ne "labtether-agent $Tag") {
        throw "Published child failed its version smoke test"
    }
    Invoke-RuntimeProbe -FilePath (Join-Path $PublishRoot "LabTetherAgent.exe") -WorkingDirectory $PublishRoot -Description "Published wrapper runtime probe"

    $PublishPrefix = [IO.Path]::GetFullPath($PublishRoot).TrimEnd('\') + '\'
    $PublishedFileRecords = @()
    foreach ($PublishedFile in @(Get-ChildItem -LiteralPath $PublishRoot -File -Recurse -Force | Sort-Object FullName)) {
        if (-not $PublishedFile.FullName.StartsWith($PublishPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Published file escaped the release payload root"
        }
        $PublishedFileRecords += [pscustomobject][ordered]@{
            path = $PublishedFile.FullName.Substring($PublishPrefix.Length).Replace('\', '/')
            size = $PublishedFile.Length
            sha256 = Get-MsiFileSha256 $PublishedFile.FullName $Sha256
        }
    }
    $NormalizedAuthoredPayloads = @($AuthoredPayloads | ForEach-Object { $_.Replace('\', '/') })
    $PayloadRecords = @($PublishedFileRecords | Where-Object {
        $NormalizedAuthoredPayloads -contains $_.path
    })
    if ($PayloadRecords.Count -ne 3) {
        throw "Published file manifest is missing a LabTether-authored payload"
    }
    $PublishedBytes = [long](@($PublishedFileRecords | Measure-Object -Property size -Sum).Sum)
    if ($PublishedFileRecords.Count -le 0 -or $PublishedFileRecords.Count -gt 2048 -or
        $PublishedBytes -le 0 -or $PublishedBytes -gt 536870912 -or
        @($PublishedFileRecords | Where-Object { [long]$_.size -gt 268435456 }).Count -ne 0) {
        throw "Published payload exceeds the release file-count or uncompressed-byte limits"
    }
    $Provenance = [ordered]@{
        schema_version = 1
        payload = "labtether-agent-win-x64-unsigned"
        tag = $Tag
        wrapper_commit = $WrapperCommit
        agent_commit = $AgentCommit
        authored_payloads = $PayloadRecords
        published_files = $PublishedFileRecords
        published_file_count = $PublishedFileRecords.Count
        published_bytes = $PublishedBytes
        prepared_at = [DateTimeOffset]::UtcNow.ToString("o")
    }
    $ProvenancePath = Join-Path $PublishRoot "release-provenance.json"
    $Provenance | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ProvenancePath -Encoding UTF8

    $TemporaryArchive = Join-Path $WorkRoot $UnsignedArchiveName
    $ArchiveCompression = [IO.Compression.CompressionLevel]$ZipCompressionLevel
    function Add-ReleaseArchiveFile([IO.Compression.ZipArchive]$Archive, [string]$EntryName, [string]$SourcePath) {
        $Entry = $Archive.CreateEntry($EntryName, $ArchiveCompression)
        $EntryStream = $Entry.Open()
        $SourceStream = [IO.File]::Open($SourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $SourceStream.CopyTo($EntryStream)
        }
        finally {
            $SourceStream.Dispose()
            $EntryStream.Dispose()
        }
    }
    $ArchiveStream = [IO.File]::Open($TemporaryArchive, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $Archive = [IO.Compression.ZipArchive]::new($ArchiveStream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($PublishedRecord in $PublishedFileRecords) {
                $SourcePath = Join-Path $PublishRoot ($PublishedRecord.path.Replace('/', '\'))
                Add-ReleaseArchiveFile $Archive ([string]$PublishedRecord.path) $SourcePath
            }
            Add-ReleaseArchiveFile $Archive "release-provenance.json" $ProvenancePath
        }
        finally {
            $Archive.Dispose()
        }
    }
    finally {
        $ArchiveStream.Dispose()
    }
    $UnsignedVerifyRoot = Join-Path $WorkRoot "unsigned-verification"
    [IO.Directory]::CreateDirectory($UnsignedVerifyRoot) | Out-Null
    $ExpectedUnsignedFiles = @($PublishedFileRecords | ForEach-Object { $_.path }) + @("release-provenance.json")
    $UnsignedArchiveHash = Get-MsiFileSha256 $TemporaryArchive $Sha256
    Assert-SafeZipArchive $TemporaryArchive $UnsignedVerifyRoot $ExpectedUnsignedFiles
    [IO.Compression.ZipFile]::ExtractToDirectory($TemporaryArchive, $UnsignedVerifyRoot)
    if ((Get-MsiFileSha256 $TemporaryArchive $Sha256) -cne $UnsignedArchiveHash) {
        throw "Unsigned release archive changed between validation and re-extraction"
    }
    $ProvenanceSize = (Get-Item -LiteralPath $ProvenancePath).Length
    $ProvenanceHash = Get-MsiFileSha256 $ProvenancePath $Sha256
    $VerifyPrefix = [IO.Path]::GetFullPath($UnsignedVerifyRoot).TrimEnd('\') + '\'
    $VerifiedItems = @(Get-ChildItem -LiteralPath $UnsignedVerifyRoot -Recurse -Force)
    if (@($VerifiedItems | Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 }).Count -ne 0) {
        throw "Re-extracted unsigned payload contains a reparse point"
    }
    $VerifiedFiles = @($VerifiedItems | Where-Object { -not $_.PSIsContainer })
    if ($VerifiedFiles.Count -ne $ExpectedUnsignedFiles.Count) {
        throw "Re-extracted unsigned payload contains an unexpected file count"
    }
    $ExpectedRecords = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($PublishedRecord in $PublishedFileRecords) {
        $ExpectedRecords.Add([string]$PublishedRecord.path, @{ Size = [long]$PublishedRecord.size; Hash = [string]$PublishedRecord.sha256 })
    }
    $ExpectedRecords.Add("release-provenance.json", @{ Size = [long]$ProvenanceSize; Hash = $ProvenanceHash })
    foreach ($VerifiedFile in $VerifiedFiles) {
        if (-not $VerifiedFile.FullName.StartsWith($VerifyPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Re-extracted unsigned payload escaped its verification root"
        }
        $RelativePath = $VerifiedFile.FullName.Substring($VerifyPrefix.Length).Replace('\', '/')
        if (-not $ExpectedRecords.ContainsKey($RelativePath)) {
            throw "Re-extracted unsigned payload contains an unexpected file"
        }
        $Expected = $ExpectedRecords[$RelativePath]
        if ($VerifiedFile.Length -ne $Expected.Size -or
            (Get-MsiFileSha256 $VerifiedFile.FullName $Sha256) -cne $Expected.Hash) {
            throw "Re-extracted unsigned payload differs from its source provenance"
        }
    }
    foreach ($RelativePath in $AuthoredPayloads) {
        if ((Get-AuthenticodeSignature -LiteralPath (Join-Path $UnsignedVerifyRoot $RelativePath)).Status -ne [Management.Automation.SignatureStatus]::NotSigned) {
            throw "Re-extracted unsigned archive unexpectedly contains a signed authored payload"
        }
    }
    $FinalArchive = Join-Path $OutputDirectory $UnsignedArchiveName
    if (@(Get-ChildItem -LiteralPath $OutputDirectory -Force).Count -ne 0) {
        throw "Output directory changed before unsigned archive placement"
    }
    [IO.File]::Move($TemporaryArchive, $FinalArchive)
    if (@(Get-ChildItem -LiteralPath $OutputDirectory -File -Force).Count -ne 1) {
        throw "Unsigned preparation output contains unexpected files"
    }
    $FinalArchiveHash = if ([string]::Equals(
        [IO.Path]::GetPathRoot($TemporaryArchive),
        [IO.Path]::GetPathRoot($FinalArchive),
        [StringComparison]::OrdinalIgnoreCase
    )) {
        $UnsignedArchiveHash
    }
    else {
        $MovedHash = Get-MsiFileSha256 $FinalArchive $Sha256
        if ($MovedHash -cne $UnsignedArchiveHash) {
            throw "Unsigned release archive changed during placement in output directory"
        }
        $MovedHash
    }
    "Unsigned Windows release preparation passed. Transfer only the unsigned archive to the Mac signing lane."
    "archive_sha256=$FinalArchiveHash"
}
finally {
    if ($null -ne $Sha256) {
        $Sha256.Dispose()
    }
    if (Test-Path -LiteralPath $WorkRoot) {
        Assert-ExternalPath $WorkRoot
        Remove-Item -LiteralPath $WorkRoot -Recurse -Force
    }
}

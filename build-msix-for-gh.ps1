<#
.SYNOPSIS
Builds a signed x64 + arm64 .msixbundle of Trayulator, an auto-updating .appinstaller feed, and drafts a GitHub release.

.DESCRIPTION
Each architecture is built with cargo, staged as a package layout (the exe, Assets and the feed as
Update.appinstaller) and packed with `winapp package --no-sign`. The two packages are combined into one
.msixbundle with MakeAppx and signed with the maintainer's `sign-msix` profile function. The release
is the bundle plus Trayulator.appinstaller, attached to a draft GitHub release tagged from the version in
Package.appxmanifest (which must match Cargo.toml: 1.2.3 in Cargo.toml is 1.2.3.0 in the manifest).

Users install from the stable link
  https://github.com/<owner>/<repo>/releases/latest/download/Trayulator.appinstaller
Windows installs the matching architecture and then keeps the app updated from the newest stable release.
Trayulator is a plain Win32 exe, so there is no Windows App Runtime framework package to ship.

.EXAMPLE
.\build-msix-for-gh.ps1                              # build, bundle, sign, draft the release
.\build-msix-for-gh.ps1 -SkipRelease                 # build, bundle and sign only
.\build-msix-for-gh.ps1 -SkipRelease -NoSign -OutputRoot $env:TEMP\tr   # check the build without signing
.\build-msix-for-gh.ps1 -VerifyPublished             # after publishing the draft
#>
[CmdletBinding()]
param(
    [ValidateSet('Release', 'Debug')]
    [string]$Configuration = 'Release',

    # Root of the repository to build. Defaults to the folder this script lives in.
    [string]$RepoRoot,

    # Release notes for the GitHub release. When omitted, GitHub generates notes
    # from the commits/PRs since the previous release.
    [string]$Notes,

    # Mark the GitHub release as a pre-release. Pre-releases are not served by latest/download.
    [switch]$Prerelease,

    # Build and sign only; skip tagging and the GitHub release.
    [switch]$SkipRelease,

    # Allow releasing with uncommitted changes (they would be in the build but not in the tag).
    [switch]$AllowDirty,

    # Leave the bundle unsigned (requires -SkipRelease). For checking the build, feed and bundle
    # where the sign-msix profile function isn't available; the result can't be installed.
    [switch]$NoSign,

    # Where the builds and release files go. Defaults to <repo>\AppPackages\GitHub.
    [string]$OutputRoot,

    # Build nothing: after the draft is published, check that the stable latest/download link
    # serves this version's feed and that every address in it downloads.
    [switch]$VerifyPublished
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# The repo root holds both the crate and the package manifest.
function Test-RepoRoot {
    param(
        [Parameter(Mandatory)]
        [string]$Root
    )

    (Test-Path -LiteralPath (Join-Path $Root 'Cargo.toml')) -and
        (Test-Path -LiteralPath (Join-Path $Root 'Package.appxmanifest'))
}

# $PSScriptRoot is not reliable in every host (e.g. ISE/VS Code run-selection or
# dot-sourcing report the caller's folder), so resolve the root explicitly: an
# explicit -RepoRoot wins, then the script's own folder, then the git repo of the
# current directory.
if (-not $RepoRoot) {
    $candidates = @(
        $(if ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path }),
        $PSScriptRoot,
        $(& git rev-parse --show-toplevel 2>$null),
        (Get-Location).ProviderPath
    ) | Where-Object { $_ }

    $RepoRoot = $candidates |
        Where-Object { Test-RepoRoot -Root $_ } |
        Select-Object -First 1

    if (-not $RepoRoot) {
        throw "Could not locate the repository (a folder with Cargo.toml and Package.appxmanifest; tried: $($candidates -join ', ')). Pass -RepoRoot or run from inside the repo."
    }
}

if (-not (Test-Path -LiteralPath $RepoRoot)) {
    throw "Repository root not found: $RepoRoot"
}

$repoRoot = (Resolve-Path -LiteralPath $RepoRoot).ProviderPath

$appName = 'Trayulator'
$exeName = 'trayulator.exe'
$manifestPath = Join-Path $repoRoot 'Package.appxmanifest'
$assetsPath = Join-Path $repoRoot 'Assets'
$targetRoot = Join-Path $repoRoot 'target'
$outputRoot = if ($OutputRoot) {
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot)
} else {
    Join-Path $repoRoot 'AppPackages\GitHub'
}

# cargo's profile name, and the folder under target\<triple> it builds into.
$cargoProfile = if ($Configuration -eq 'Release') { 'release' } else { 'dev' }
$profileDir = if ($Configuration -eq 'Release') { 'release' } else { 'debug' }

# Signing is done by the maintainer's local 'sign-msix' profile function, so the
# signing configuration stays out of the repo.
$signCommand = 'sign-msix'

$builds = @(
    @{
        Name = 'x64'
        Target = 'x86_64-pc-windows-msvc'
        LayoutDir = (Join-Path $targetRoot 'msix\x64')
    },
    @{
        Name = 'arm64'
        Target = 'aarch64-pc-windows-msvc'
        LayoutDir = (Join-Path $targetRoot 'msix\arm64')
    }
)

function Get-ReleaseTag {
    param(
        [Parameter(Mandatory)]
        [string]$Version
    )

    # 0.1.0.0 -> v0.1.0 (matches existing tags); keep a non-zero fourth part.
    $parts = $Version.Split('.')
    if ($parts.Count -eq 4 -and $parts[3] -eq '0') {
        $parts = $parts[0..2]
    }
    return 'v' + ($parts -join '.')
}

function Get-GitHubRepository {
    $url = & git -C $repoRoot remote get-url origin 2>$null
    if ($LASTEXITCODE -ne 0 -or "$url" -notmatch 'github\.com[:/](?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(\.git)?/?$') {
        throw "Could not work out the GitHub owner/repository from the 'origin' remote ($url)."
    }
    return $Matches['repo']
}

function Read-ZipEntryText {
    param(
        [Parameter(Mandatory)]
        [System.IO.Compression.ZipArchive]$Archive,

        [Parameter(Mandatory)]
        [string]$Name
    )

    $entry = $Archive.GetEntry($Name)
    if (-not $entry) {
        throw "Missing package entry: $Name."
    }
    $reader = [System.IO.StreamReader]::new($entry.Open())
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

# The App Installer feed. Linking users to .../releases/latest/download/<App>.appinstaller makes
# Windows install the right architecture from the bundle and keep the app updated from the
# newest stable release. Only the changed blocks are downloaded on update.
function New-AppInstallerFile {
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Repository,
        [Parameter(Mandatory)] [string]$BundleName
    )

    $namespace = 'http://schemas.microsoft.com/appx/appinstaller/2021'
    $baseUri = "https://github.com/$Repository/releases"
    $assetBase = "$baseUri/download/$([uri]::EscapeDataString($tag))"

    $document = New-Object System.Xml.XmlDocument
    [void]$document.AppendChild($document.CreateXmlDeclaration('1.0', 'utf-8', $null))
    $installer = $document.CreateElement('AppInstaller', $namespace)
    $installer.SetAttribute('Version', $version)
    $installer.SetAttribute('Uri', "$baseUri/latest/download/$feedName")
    [void]$document.AppendChild($installer)

    $bundle = $document.CreateElement('MainBundle', $namespace)
    $bundle.SetAttribute('Name', $identityName)
    $bundle.SetAttribute('Publisher', $identityPublisher)
    $bundle.SetAttribute('Version', $version)
    $bundle.SetAttribute('Uri', "$assetBase/$([uri]::EscapeDataString($BundleName))")
    [void]$installer.AppendChild($bundle)

    # Check on launch (silently, never blocking) and in the background roughly every eight hours.
    $settings = $document.CreateElement('UpdateSettings', $namespace)
    $onLaunch = $document.CreateElement('OnLaunch', $namespace)
    $onLaunch.SetAttribute('HoursBetweenUpdateChecks', '0')
    $onLaunch.SetAttribute('ShowPrompt', 'false')
    $onLaunch.SetAttribute('UpdateBlocksActivation', 'false')
    [void]$settings.AppendChild($onLaunch)
    [void]$settings.AppendChild($document.CreateElement('AutomaticBackgroundTask', $namespace))
    [void]$installer.AppendChild($settings)

    $document.Save($Path)
}

# Writes the manifest used for one architecture's package: the repo manifest plus the architecture
# and a uap13:AutoUpdate reference to the Update.appinstaller packaged beside the exe, so even a
# bundle installed by double-clicking keeps updating. The repo's own manifest is never touched, so
# dev builds (run.ps1) carry no update source.
function Write-ReleaseManifest {
    param(
        [Parameter(Mandatory)] [string]$Destination,
        [Parameter(Mandatory)] [string]$Architecture
    )

    $namespace = 'http://schemas.microsoft.com/appx/manifest/uap/windows10/13'
    $document = New-Object System.Xml.XmlDocument
    $document.PreserveWhitespace = $true
    $document.Load($manifestPath)
    $root = $document.DocumentElement

    $root.GetElementsByTagName('Identity')[0].SetAttribute('ProcessorArchitecture', $Architecture)

    $properties = $root.GetElementsByTagName('Properties')[0]
    $root.SetAttribute('xmlns:uap13', $namespace)
    $root.SetAttribute('IgnorableNamespaces', "$($root.GetAttribute('IgnorableNamespaces')) uap13".Trim())
    $autoUpdate = $document.CreateElement('uap13', 'AutoUpdate', $namespace)
    $appInstaller = $document.CreateElement('uap13', 'AppInstaller', $namespace)
    $appInstaller.SetAttribute('File', 'Update.appinstaller')
    [void]$autoUpdate.AppendChild($appInstaller)
    [void]$properties.AppendChild($autoUpdate)
    $document.Save($Destination)
}

function Find-MakeAppx {
    $found = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\makeappx.exe" -ErrorAction SilentlyContinue |
        Sort-Object { [version]($_.Directory.Parent.Name) } -Descending |
        Select-Object -First 1
    if (-not $found) {
        throw 'MakeAppx (Windows SDK) was not found.'
    }
    return $found.FullName
}

# Proves the release does what the user experience depends on, before anything is uploaded:
# one bundle carrying both architectures (Windows installs the matching one), each package
# embedding the same feed and a block map (updates download only the changed blocks), and the
# feed naming the bundle.
function Test-ReleaseBundle {
    param(
        [Parameter(Mandatory)] [string]$BundlePath,
        [Parameter(Mandatory)] [string]$FeedPath
    )

    [xml]$feed = Get-Content -LiteralPath $FeedPath -Raw
    $main = $feed.AppInstaller.MainBundle
    if (-not $main -or $feed.AppInstaller.MainPackage) {
        throw 'The feed must describe a MainBundle.'
    }
    if ($main.Version -cne $feed.AppInstaller.Version) {
        throw 'The feed and bundle versions must match.'
    }
    if ([uri]::UnescapeDataString(([uri]$main.Uri).Segments[-1]) -cne [System.IO.Path]::GetFileName($BundlePath)) {
        throw 'The feed URI must name the published bundle.'
    }
    $feedText = [System.IO.File]::ReadAllText($FeedPath)

    $zip = [System.IO.Compression.ZipFile]::OpenRead($BundlePath)
    try {
        [xml]$bundleManifest = Read-ZipEntryText -Archive $zip -Name 'AppxMetadata/AppxBundleManifest.xml'
        foreach ($attribute in 'Name', 'Publisher', 'Version') {
            if ($bundleManifest.Bundle.Identity.GetAttribute($attribute) -cne $main.GetAttribute($attribute)) {
                throw "Bundle identity does not match the feed ($attribute)."
            }
        }

        $architectures = @()
        $applicationPackages = @($bundleManifest.Bundle.Packages.Package | Where-Object Type -eq 'application')
        foreach ($entry in $applicationPackages) {
            $architecture = $entry.Architecture
            if ($architecture -notin 'x64', 'arm64' -or $architecture -in $architectures) {
                throw "Unexpected or duplicate application architecture: $architecture."
            }
            $architectures += $architecture

            $inner = $zip.GetEntry($entry.FileName)
            if (-not $inner) {
                throw "Missing bundled package: $($entry.FileName)."
            }
            $stream = New-Object System.IO.MemoryStream
            try {
                $source = $inner.Open()
                try { $source.CopyTo($stream) } finally { $source.Dispose() }
                $stream.Position = 0
                $package = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Read, $true)
                try {
                    [xml]$manifest = Read-ZipEntryText -Archive $package -Name 'AppxManifest.xml'
                    foreach ($attribute in 'Name', 'Publisher', 'Version') {
                        if ($manifest.Package.Identity.GetAttribute($attribute) -cne $main.GetAttribute($attribute)) {
                            throw "$architecture package identity does not match the feed ($attribute)."
                        }
                    }
                    if ($manifest.Package.Identity.ProcessorArchitecture -cne $architecture) {
                        throw "$architecture package declares architecture $($manifest.Package.Identity.ProcessorArchitecture)."
                    }
                    if ((Read-ZipEntryText -Archive $package -Name 'Update.appinstaller') -cne $feedText) {
                        throw "The Update.appinstaller embedded in the $architecture package differs from the published feed."
                    }
                    $namespaces = New-Object System.Xml.XmlNamespaceManager($manifest.NameTable)
                    $namespaces.AddNamespace('p', 'http://schemas.microsoft.com/appx/manifest/foundation/windows10')
                    $namespaces.AddNamespace('uap13', 'http://schemas.microsoft.com/appx/manifest/uap/windows10/13')
                    $reference = $manifest.SelectSingleNode('/p:Package/p:Properties/uap13:AutoUpdate/uap13:AppInstaller', $namespaces)
                    if (-not $reference -or $reference.GetAttribute('File') -cne 'Update.appinstaller') {
                        throw "The $architecture manifest must reference the embedded Update.appinstaller."
                    }
                    if (-not $package.GetEntry('AppxBlockMap.xml')) {
                        throw "The $architecture package has no block map, so updates could not be differential."
                    }
                    # No framework package is shipped, so the app must not depend on one.
                    if ($manifest.SelectNodes('/p:Package/p:Dependencies/p:PackageDependency', $namespaces).Count -gt 0) {
                        throw "The $architecture package declares a PackageDependency, which the feed does not provide."
                    }
                }
                finally { $package.Dispose() }
            }
            finally { $stream.Dispose() }
        }
        foreach ($required in 'x64', 'arm64') {
            if ($required -notin $architectures) {
                throw "The bundle is missing the $required application package."
            }
        }
    }
    finally {
        $zip.Dispose()
    }

    Write-Host "  Verified bundle ($($architectures -join ', ')), embedded feed and block maps."
}

# Publishing the draft is manual, so check the live release afterwards: the stable link must serve
# this version's feed (not an older release, a pre-release or an unpublished draft), and every
# address in that feed must download. A tag changed while publishing shows up here as a failure.
function Test-PublishedRelease {
    $feedUri = "https://github.com/$repository/releases/latest/download/$feedName"
    $download = Join-Path ([System.IO.Path]::GetTempPath()) "$([guid]::NewGuid()).appinstaller"
    $feed = New-Object System.Xml.XmlDocument
    try {
        try {
            Invoke-WebRequest -Uri $feedUri -OutFile $download -UseBasicParsing
        }
        catch {
            throw "The stable link $feedUri does not download ($($_.Exception.Message)). Is the release published, and not as a pre-release?"
        }
        $feed.Load($download)
    }
    finally {
        Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue
    }

    $served = $feed.AppInstaller.Version
    if ($served -cne $version) {
        throw "The latest release serves version $served, not $version. Publish the $tag draft as the latest release (not a pre-release)."
    }

    $uris = @($feed.AppInstaller.Uri, $feed.AppInstaller.MainBundle.Uri) | Where-Object { $_ }
    $failed = @()
    foreach ($uri in $uris) {
        try {
            $response = Invoke-WebRequest -Uri $uri -Method Head -UseBasicParsing
            Write-Host "  $($response.StatusCode) $uri"
        }
        catch {
            Write-Host "  FAILED $uri ($($_.Exception.Message))" -ForegroundColor Red
            $failed += $uri
        }
    }
    if ($failed) {
        throw "$($failed.Count) address(es) in the published feed do not download. Releases are immutable, so fix it with a new release under a higher version."
    }
    Write-Host "Verified the published release: $feedUri serves $version and every address in it downloads."
}

function Assert-ReleaseReady {
    param(
        [Parameter(Mandatory)]
        [string]$Tag
    )

    foreach ($tool in 'git', 'gh') {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool is required but was not found on PATH."
        }
    }

    & gh auth status *> $null
    if ($LASTEXITCODE -ne 0) {
        throw 'gh is not authenticated. Run "gh auth login" first.'
    }

    $branch = (& git -C $repoRoot rev-parse --abbrev-ref HEAD).Trim()
    if ($LASTEXITCODE -ne 0 -or $branch -eq 'HEAD') {
        throw 'Could not determine the current branch (detached HEAD?).'
    }

    if (-not $AllowDirty) {
        $status = & git -C $repoRoot status --porcelain
        if ($status) {
            throw "Working tree has uncommitted changes; commit/stash them or pass -AllowDirty.`n$($status -join "`n")"
        }
    }

    & git -C $repoRoot fetch origin --quiet
    if ($LASTEXITCODE -ne 0) {
        throw 'git fetch origin failed.'
    }

    $upstream = & git -C $repoRoot rev-parse --abbrev-ref '@{u}' 2>$null
    if ($LASTEXITCODE -ne 0) {
        throw "Branch '$branch' has no upstream. Push it first (git push -u origin $branch)."
    }
    $ahead = [int](& git -C $repoRoot rev-list --count '@{u}..HEAD')
    if ($ahead -gt 0) {
        throw "Branch '$branch' is $ahead commit(s) ahead of $upstream. Push before releasing."
    }

    & git -C $repoRoot rev-parse -q --verify "refs/tags/$Tag" *> $null
    if ($LASTEXITCODE -eq 0) {
        throw "Tag $Tag already exists locally. Bump the version in Cargo.toml and Package.appxmanifest."
    }
    $remoteTag = & git -C $repoRoot ls-remote --tags origin "refs/tags/$Tag"
    if ($remoteTag) {
        throw "Tag $Tag already exists on origin. Bump the version in Cargo.toml and Package.appxmanifest."
    }

    # Drafts have no tag on origin yet, so also check for an existing (draft) release.
    Push-Location -LiteralPath $repoRoot
    try {
        # Filter in PowerShell rather than --jq: Windows PowerShell 5.1 strips embedded quotes from native args.
        $releasesJson = & gh release list --limit 100 --json tagName
        if ($LASTEXITCODE -ne 0) {
            throw 'gh release list failed.'
        }
    }
    finally {
        Pop-Location
    }
    $existingRelease = ($releasesJson | Out-String | ConvertFrom-Json) | Where-Object { $_.tagName -eq $Tag }
    if ($existingRelease) {
        throw "A release for $Tag already exists on GitHub (possibly a draft). Delete it or bump the version."
    }

    return $branch
}

# Builds one architecture and packs it into an unsigned .msix (the bundle is signed once, later).
function Invoke-GitHubMsixBuild {
    param(
        [Parameter(Mandatory)]
        [hashtable]$Build,

        [Parameter(Mandatory)]
        [string]$OutputFile
    )

    Write-Host "Building GitHub MSIX for $($Build.Name)..."
    & cargo build --manifest-path (Join-Path $repoRoot 'Cargo.toml') --profile $cargoProfile --target $Build.Target --locked
    if ($LASTEXITCODE -ne 0) {
        throw "cargo build failed for $($Build.Name)."
    }

    # winapp packs the whole folder it's given, so stage just the exe, Assets and the feed.
    if (Test-Path -LiteralPath $Build.LayoutDir) {
        Remove-Item -LiteralPath $Build.LayoutDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Build.LayoutDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $targetRoot "$($Build.Target)\$profileDir\$exeName") -Destination $Build.LayoutDir
    Copy-Item -LiteralPath $assetsPath -Destination $Build.LayoutDir -Recurse
    # Every package embeds a byte-identical copy of the feed (see Test-ReleaseBundle).
    Copy-Item -LiteralPath $script:feedPath -Destination (Join-Path $Build.LayoutDir 'Update.appinstaller')

    # The per-architecture manifest lives beside the layout, not in it, so it isn't packed as a file.
    $releaseManifest = Join-Path (Split-Path -Parent $Build.LayoutDir) "$($Build.Name).appxmanifest"
    Write-ReleaseManifest -Destination $releaseManifest -Architecture $Build.Name

    & winapp package $Build.LayoutDir --manifest $releaseManifest --output $OutputFile --no-sign
    if ($LASTEXITCODE -ne 0) {
        throw "winapp package failed for $($Build.Name)."
    }
}

function Invoke-MsixSigning {
    param(
        [Parameter(Mandatory)]
        [System.IO.FileInfo[]]$Files
    )

    & $signCommand -Path $Files.FullName

    # Don't rely on the signing command's error reporting: confirm every package is signed.
    foreach ($file in $Files) {
        $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
        if ($signature.Status -ne 'Valid') {
            throw "$($file.Name) is not validly signed (status: $($signature.Status))."
        }
        Write-Host "  Verified signature on $($file.Name): $($signature.SignerCertificate.Subject)"
    }
}

$scriptFailed = $false
try {
    foreach ($requiredFile in $manifestPath, $assetsPath) {
        if (-not (Test-Path -LiteralPath $requiredFile)) {
            throw "Required file not found: $requiredFile"
        }
    }

    $manifestContent = [System.IO.File]::ReadAllText($manifestPath)
    $versionMatch = [regex]::Match($manifestContent, '(?s)<Identity\b[^>]*?\bVersion="([^"]+)"')
    if (-not $versionMatch.Success) {
        throw "Could not find Version attribute on <Identity> in $manifestPath."
    }
    $version = $versionMatch.Groups[1].Value
    $tag = Get-ReleaseTag -Version $version
    $versionedOutputDir = Join-Path $outputRoot "$version-gh"
    $identity = ([xml]$manifestContent).Package.Identity
    $identityName = $identity.Name
    $identityPublisher = $identity.Publisher
    $feedName = "$appName.appinstaller"
    $bundleName = "${appName}_$($tag.Substring(1)).msixbundle"
    $repository = Get-GitHubRepository

    if ($VerifyPublished) {
        Write-Host "Checking the published release of $appName $version ($repository)..."
        Test-PublishedRelease
        return
    }

    if ($NoSign -and -not $SkipRelease) {
        throw '-NoSign builds an unsigned bundle, which cannot be released. Add -SkipRelease.'
    }

    foreach ($tool in 'cargo', 'rustup', 'winapp') {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool is required but was not found on PATH."
        }
    }

    # A fresh toolchain only has the host target.
    $installedTargets = @(& rustup target list --installed)
    foreach ($build in $builds) {
        if ($installedTargets -notcontains $build.Target) {
            throw "Rust target $($build.Target) is not installed. Run: rustup target add $($build.Target)"
        }
    }

    if (-not $NoSign -and -not (Get-Command $signCommand -ErrorAction SilentlyContinue)) {
        throw "'$signCommand' was not found. It is defined in the maintainer's PowerShell profile; run this script from a pwsh session that loaded it, or pass -SkipRelease -NoSign to check the build only."
    }

    # build.rs stamps the crate version into the exe, so it must agree with the package version.
    $metadataJson = & cargo metadata --manifest-path (Join-Path $repoRoot 'Cargo.toml') --no-deps --format-version 1
    if ($LASTEXITCODE -ne 0) {
        throw 'cargo metadata failed.'
    }
    $crateVersion = ($metadataJson | Out-String | ConvertFrom-Json).packages[0].version
    if ($version -ne "$crateVersion.0") {
        throw "Package.appxmanifest has version $version but Cargo.toml has $crateVersion. Set the manifest to $crateVersion.0 (or bump both)."
    }

    Write-Host "Project: $appName ($repoRoot), version $version"

    # Check git/gh state before the (slow) build so problems surface immediately.
    if (-not $SkipRelease) {
        $branch = Assert-ReleaseReady -Tag $tag
        Write-Host "Releasing $tag from branch '$branch'."
    }

    if (Test-Path -LiteralPath $versionedOutputDir) {
        Get-ChildItem -LiteralPath $versionedOutputDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in '.msix', '.msixbundle', '.appinstaller' } |
            Remove-Item -Force
    }
    else {
        New-Item -ItemType Directory -Path $versionedOutputDir -Force | Out-Null
    }

    # The feed is written first because every package embeds a copy of it.
    $feedPath = Join-Path $versionedOutputDir $feedName
    New-AppInstallerFile -Path $feedPath -Repository $repository -BundleName $bundleName
    Write-Host "Created App Installer feed $feedName for $repository."

    # Per-architecture packages go to a staging folder; only the bundle is released.
    $stagingDir = Join-Path $outputRoot 'bundle-staging'
    if (Test-Path -LiteralPath $stagingDir) {
        Remove-Item -LiteralPath $stagingDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null
    foreach ($build in $builds) {
        Invoke-GitHubMsixBuild -Build $build -OutputFile (Join-Path $stagingDir "${appName}_${version}_$($build.Name).msix")
    }
    $staged = @(Get-ChildItem -LiteralPath $stagingDir -Filter '*.msix' -File)
    if ($staged.Count -ne $builds.Count) {
        throw "Expected $($builds.Count) packages under $stagingDir, found: $(($staged | ForEach-Object Name) -join ', ')."
    }

    # One bundle holds both architectures: Windows installs the matching one, and updates are
    # applied per package block, so a small change downloads only the changed blocks.
    $bundlePath = Join-Path $versionedOutputDir $bundleName
    & (Find-MakeAppx) bundle /d $stagingDir /p $bundlePath /bv $version /o | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw 'makeappx bundle failed.'
    }

    if ($NoSign) {
        Write-Host 'Leaving the bundle unsigned (-NoSign): it is for checking the build only and cannot be installed.'
    }
    else {
        Invoke-MsixSigning -Files @(Get-Item -LiteralPath $bundlePath)
    }

    $assets = @(Get-Item -LiteralPath $bundlePath, $feedPath)

    Write-Host 'Verifying the release...'
    Test-ReleaseBundle -BundlePath $bundlePath -FeedPath $feedPath
    Write-Host "Release files are under $versionedOutputDir"

    if (-not $SkipRelease) {
        $commit = (& git -C $repoRoot rev-parse HEAD).Trim()

        # Local-only tag; GitHub creates the remote tag at $commit when the draft is published.
        Write-Host "Creating local tag $tag at HEAD of '$branch' ($commit)..."
        & git -C $repoRoot tag $tag $commit
        if ($LASTEXITCODE -ne 0) {
            throw "git tag $tag failed."
        }

        # Always a draft: review and publish it manually on GitHub.
        $ghArguments = @('release', 'create', $tag) + $assets.FullName + @('--title', $tag, '--target', $commit, '--draft')
        $notesFile = $null
        if ($Notes) {
            # Pass notes via a file so quotes/newlines survive Windows PowerShell 5.1 native arg passing.
            $notesFile = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllText($notesFile, $Notes, [System.Text.UTF8Encoding]::new($false))
            $ghArguments += @('--notes-file', $notesFile)
        }
        else {
            $ghArguments += '--generate-notes'
        }
        if ($Prerelease) {
            $ghArguments += '--prerelease'
        }
        Write-Host "Creating draft GitHub release $tag..."
        Push-Location -LiteralPath $repoRoot
        try {
            & gh @ghArguments
            if ($LASTEXITCODE -ne 0) {
                throw "gh release create failed. Remove the local tag before retrying: git tag -d $tag"
            }
        }
        finally {
            Pop-Location
            if ($notesFile) {
                Remove-Item -LiteralPath $notesFile -Force -ErrorAction SilentlyContinue
            }
        }

        Write-Host "Done. Draft release $tag is saved; publishing it on GitHub will create the tag at $commit."
        Write-Host "Publish it as the latest release without changing the tag (the feed's addresses use $tag), then run: .\build-msix-for-gh.ps1 -VerifyPublished"
    }
    else {
        Write-Host 'Done.'
    }
}
catch {
    $scriptFailed = $true
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
}

if ($scriptFailed -and $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected) {
    Write-Host ''
    Read-Host 'Build failed. Press Enter to close this window'
}

if ($scriptFailed) {
    exit 1
}

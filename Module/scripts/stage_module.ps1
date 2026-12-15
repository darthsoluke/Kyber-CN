param()

$ErrorActionPreference = 'Stop'

$moduleRoot = Split-Path -Parent $PSScriptRoot
$repoRoot = Split-Path -Parent $moduleRoot
$stageDir = Join-Path $repoRoot 'artifacts\module'
$releaseModuleDir = Join-Path $repoRoot 'Launcher\build\windows\x64\runner\Release\module'

$kyberDll = Join-Path $moduleRoot 'bazel-bin\Kyber.dll'
$vivoxDll = Join-Path $moduleRoot 'ThirdParty\vivox\SDK\Libraries\Release\x64\vivoxsdk.dll'
$caRoot = Join-Path $repoRoot 'Launcher\assets\ca\ca_root.pem'
$versionHeader = Join-Path $moduleRoot 'Public\Base\Version.h'

function Require-File {
  param([string] $Path)

  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw "Required file not found: $Path"
  }
}

function Read-VersionValue {
  param(
    [string] $HeaderPath,
    [string] $MacroName
  )

  $line = Select-String -Path $HeaderPath -Pattern "^\#define\s+$MacroName\s+" | Select-Object -First 1
  if ($null -eq $line) {
    throw "Unable to find version macro $MacroName in $HeaderPath"
  }

  return ($line.Line -replace "^\#define\s+$MacroName\s+", '').Trim().Trim('"')
}

Require-File $kyberDll
Require-File $vivoxDll
Require-File $caRoot
Require-File $versionHeader

New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

Copy-Item -LiteralPath $kyberDll -Destination (Join-Path $stageDir 'Kyber.dll') -Force
Copy-Item -LiteralPath $vivoxDll -Destination (Join-Path $stageDir 'vivoxsdk.dll') -Force
Copy-Item -LiteralPath $caRoot -Destination (Join-Path $stageDir 'ca_root.pem') -Force

$major = Read-VersionValue -HeaderPath $versionHeader -MacroName 'KYBER_VERSION_MAJOR'
$minor = Read-VersionValue -HeaderPath $versionHeader -MacroName 'KYBER_VERSION_MINOR'
$patch = Read-VersionValue -HeaderPath $versionHeader -MacroName 'KYBER_VERSION_PATCH'
$suffix = Read-VersionValue -HeaderPath $versionHeader -MacroName 'KYBER_SUFFIX'
$version = "$major.$minor.$patch$suffix"
Set-Content -LiteralPath (Join-Path $stageDir 'VERSION') -Value $version -NoNewline

$aggregationPath = Join-Path $stageDir 'VanillaBundleAggregation.kb'
# This file indexes the December 2026 BFII layout. A stale index exits during default_Settings.
$expectedHash = 'F8BC5BE22972C0D2AB7A5E6C28798A1542BE69CFDA3D101719CC5F54655D298B'
if (!(Test-Path -LiteralPath $aggregationPath) -or (Get-FileHash -LiteralPath $aggregationPath).Hash -ne $expectedHash) {
  $archivePath = Join-Path $repoRoot '.toolchains\kyber-depends-20261209.zip'
  if (!(Test-Path -LiteralPath $archivePath)) {
    New-Item -ItemType Directory -Force -Path (Split-Path $archivePath) | Out-Null
    Invoke-WebRequest -UseBasicParsing -Uri 'https://s3.kyber.gg/artifacts/kyber-depends.zip' -OutFile $archivePath
  }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $archive = [IO.Compression.ZipFile]::OpenRead($archivePath)
  try {
    $entry = $archive.GetEntry('VanillaBundleAggregation.kb')
    if (!$entry) { throw 'Missing BFII bundle index in kyber-depends.zip' }
    $stream = $entry.Open()
    try { $hash = (Get-FileHash -InputStream $stream).Hash } finally { $stream.Dispose() }
    if ($hash -ne $expectedHash) { throw 'Incompatible BFII bundle index. Check the KYBER game build.' }
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $aggregationPath, $true)
  } finally { $archive.Dispose() }
}

if (Test-Path -LiteralPath $releaseModuleDir -PathType Container) {
  New-Item -ItemType Directory -Path $releaseModuleDir -Force | Out-Null
  foreach ($name in @(
    'Kyber.dll',
    'vivoxsdk.dll',
    'ca_root.pem',
    'VERSION',
    'VanillaBundleAggregation.kb'
  )) {
    Copy-Item -LiteralPath (Join-Path $stageDir $name) -Destination (Join-Path $releaseModuleDir $name) -Force
  }
}

Write-Host "Staged bundled module to $stageDir"

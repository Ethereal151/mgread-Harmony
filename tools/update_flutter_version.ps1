[CmdletBinding()]
param(
    [ValidateSet('small', 'large')]
    [string]$ChangeType = 'small',

    [string]$PubspecPath = (Join-Path $PSScriptRoot '..\pubspec.yaml'),

    [ValidatePattern('^0\.\d+\.\d+(?:\+\d+)?$')]
    [string]$TargetVersion
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$resolvedPubspecPath = [System.IO.Path]::GetFullPath(
    (Resolve-Path -LiteralPath $PubspecPath).Path
)
$content = [System.IO.File]::ReadAllText($resolvedPubspecPath)
$pattern = '(?m)^version:\s*(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)(?:\+(?<build>\d+))?\r?$'
$matches = [System.Text.RegularExpressions.Regex]::Matches($content, $pattern)

if ($matches.Count -ne 1) {
    throw "Expected exactly one Flutter version in '$resolvedPubspecPath', found $($matches.Count)."
}

$match = $matches[0]
$major = [int]$match.Groups['major'].Value
$minor = [int]$match.Groups['minor'].Value
$patch = [int]$match.Groups['patch'].Value

if ($major -ne 0) {
    throw "Flutter application version must use the 0.x.y format; found $major.$minor.$patch."
}

$oldVersion = "$major.$minor.$patch"
if ($TargetVersion) {
    $newVersion = $TargetVersion
} else {
    if ($ChangeType -eq 'small') {
        $patch++
    } else {
        $minor++
        $patch = 0
    }

    $newVersion = "$major.$minor.$patch"
    if ($match.Groups['build'].Success) {
        $build = [int]$match.Groups['build'].Value + 1
        $newVersion += "+$build"
    }
}

$newLine = "version: $newVersion"
$ohosManifestPath = Join-Path (Split-Path -Parent $resolvedPubspecPath) 'ohos/AppScope/app.json5'
$ohosManifest = $null
$toolchainPath = Join-Path (Split-Path -Parent $resolvedPubspecPath) 'toolchain.lock'
$toolchainContent = $null
if (Test-Path -LiteralPath $toolchainPath -PathType Leaf) {
    $toolchainContent = [System.IO.File]::ReadAllText($toolchainPath)
    $applicationVersionPattern = '(?ms)(^\[application\][^\S\r\n]*\r?\n(?:(?!^\[).)*?^version\s*=\s*")[^"]+(")'
    if ([regex]::Matches($toolchainContent, $applicationVersionPattern).Count -ne 1) {
        throw "Expected one application version in '$toolchainPath'."
    }
    $toolchainContent = [regex]::Replace(
        $toolchainContent, $applicationVersionPattern,
        ('${1}' + $newVersion + '${2}')
    )
}
if (Test-Path -LiteralPath $ohosManifestPath -PathType Leaf) {
    $versionParts = $newVersion.Split('+')
    $ohosManifest = [System.IO.File]::ReadAllText($ohosManifestPath)
    $namePattern = '"versionName"\s*:\s*"[^"]+"'
    $codePattern = '"versionCode"\s*:\s*\d+'
    if ([regex]::Matches($ohosManifest, $namePattern).Count -ne 1 -or
        [regex]::Matches($ohosManifest, $codePattern).Count -ne 1) {
        throw "Expected one OHOS version name and code in '$ohosManifestPath'."
    }
    $ohosManifest = [regex]::Replace($ohosManifest, $namePattern, '"versionName": "' + $versionParts[0] + '"')
    if ($versionParts.Count -eq 2) {
        $ohosManifest = [regex]::Replace($ohosManifest, $codePattern, '"versionCode": ' + $versionParts[1])
    }
}
$updatedContent = $content.Substring(0, $match.Index) +
    $newLine +
    $content.Substring($match.Index + $match.Length)

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
[System.IO.File]::WriteAllText($resolvedPubspecPath, $updatedContent, $utf8NoBom)
if ($null -ne $toolchainContent) {
    [System.IO.File]::WriteAllText($toolchainPath, $toolchainContent, $utf8NoBom)
}
if ($null -ne $ohosManifest) {
    [System.IO.File]::WriteAllText($ohosManifestPath, $ohosManifest, $utf8NoBom)
}

Write-Output "Flutter version: $oldVersion$($match.Groups['build'].Value | ForEach-Object { if ($_ -ne '') { "+$_" } }) -> $newVersion"

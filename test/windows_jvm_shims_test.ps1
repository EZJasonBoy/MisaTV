# Regression for the Windows release ZIP verifier (#95).
param([string]$Root = (Join-Path $PSScriptRoot '..'))

$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path -LiteralPath $Root).Path
Add-Type -AssemblyName System.IO.Compression.FileSystem
$work = Join-Path $Root "build/jvm-zip-test-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $work -Force | Out-Null
$work = (Resolve-Path -LiteralPath $work).Path
$stale = Join-Path $work 'stale.jar'
[System.IO.File]::WriteAllText($stale, 'old shim bytes')
$verify = Join-Path $Root 'tool/verify_windows_jvm_shims.ps1'

function New-TestZip([string]$Variant) {
    $zip = Join-Path $work "$Variant.zip"
    $archive = [System.IO.Compression.ZipFile]::Open($zip, 'Create')
    try {
        foreach ($name in @('spider-host.jar', 'stubs.jar', 'prefs-shim.jar', 'shell-shim.jar')) {
            foreach ($directory in @('runtime/shims', 'data/flutter_assets/assets/jvm')) {
                $file = Join-Path $Root "assets/jvm/$name"
                if ($name -eq 'prefs-shim.jar') {
                    if ($Variant -eq 'missing' -and $directory -eq 'runtime/shims') { continue }
                    if ($Variant -eq 'both-stale' -or
                        ($Variant -eq 'runtime-stale' -and $directory -eq 'runtime/shims') -or
                        ($Variant -eq 'asset-stale' -and $directory -eq 'data/flutter_assets/assets/jvm')) {
                        $file = $stale
                    }
                }
                [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file, "$directory/$name") | Out-Null
                if ($Variant -eq 'duplicate' -and $name -eq 'prefs-shim.jar' -and $directory -eq 'runtime/shims') {
                    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file, "$directory/$name") | Out-Null
                }
            }
        }
    } finally {
        $archive.Dispose()
    }
    return $zip
}

function Assert-Rejected([string]$Variant, [string]$ExpectedError) {
    $zip = New-TestZip $Variant
    try {
        & $verify -Zip $zip -Root $Root
    } catch {
        if ($_.Exception.Message -like "*$ExpectedError*") {
            Write-Host "[+] Rejected $Variant ZIP"
            return
        }
        throw
    }
    throw "Verifier accepted $Variant ZIP"
}

try {
    & $verify -Zip (New-TestZip 'current') -Root $Root
    Assert-Rejected 'both-stale' 'Stale JVM shim in ZIP'
    Assert-Rejected 'runtime-stale' 'Stale JVM shim in ZIP'
    Assert-Rejected 'asset-stale' 'Stale JVM shim in ZIP'
    Assert-Rejected 'missing' 'Expected exactly one ZIP entry'
    Assert-Rejected 'duplicate' 'Expected exactly one ZIP entry'
} finally {
    $buildRoot = (Resolve-Path -LiteralPath (Join-Path $Root 'build')).Path
    if ([System.IO.Path]::GetDirectoryName($work) -eq $buildRoot -and (Split-Path $work -Leaf) -like 'jvm-zip-test-*') {
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}

<#
.SYNOPSIS
    Rebuild the four desktop JVM compatibility JARs before packaging Windows.
.DESCRIPTION
    Some stubs are distributed only as class files. Use the existing stubs.jar
    as the base and overwrite the classes with available Java sources. The
    other three JARs are built from their complete, respective source sets.
#>
param(
    [Parameter(Mandatory = $true)] [string]$Root,
    [Parameter(Mandatory = $true)] [string]$JdkHome
)

$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path -LiteralPath $Root).Path
$assets = Join-Path $Root 'assets/jvm'
$runtime = Join-Path $Root 'runtime'
$sources = Join-Path $assets 'src'
$javac = Join-Path $JdkHome 'bin/javac.exe'
$version = & $javac -version
if ($LASTEXITCODE -ne 0 -or $version -notmatch '^javac 17\.') {
    throw "JVM shims require JDK 17 (found: $version)"
}

$baseStubs = Join-Path $assets 'stubs.jar'
$stubClasspath = @($baseStubs, (Join-Path $runtime 'libs/*')) -join ';'
$hostDependencies = @(
    (Join-Path $runtime 'd2j/asm-9.5.jar'),
    (Join-Path $runtime 'd2j/asm-tree-9.5.jar'),
    (Join-Path $runtime 'unidbg/jna-5.10.0.jar')
)
foreach ($dependency in @($baseStubs) + $hostDependencies) {
    if (-not (Test-Path -LiteralPath $dependency -PathType Leaf)) {
        throw "Missing JVM build dependency: $dependency"
    }
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$work = Join-Path $Root "build/jvm-shims-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $work -Force | Out-Null
$work = (Resolve-Path -LiteralPath $work).Path

function Compile-Java([string]$Destination, [string]$Classpath, [string[]]$JavaSources) {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    & $javac --release 17 -encoding UTF-8 -classpath $Classpath -d $Destination @JavaSources
    if ($LASTEXITCODE -ne 0) { throw "javac failed: $Destination" }
}

function Write-Jar([string]$Destination, [string]$ClassDirectory) {
    # Fixed entry order and timestamps keep repeated builds with the same
    # compiler and compression implementation byte-for-byte reproducible.
    $manifest = Join-Path $ClassDirectory 'META-INF/MANIFEST.MF'
    if (-not (Test-Path -LiteralPath $manifest)) {
        New-Item -ItemType Directory -Path (Split-Path $manifest) -Force | Out-Null
        [System.IO.File]::WriteAllText($manifest, "Manifest-Version: 1.0`r`n`r`n")
    }
    $archive = [System.IO.Compression.ZipFile]::Open($Destination, 'Create')
    try {
        $files = Get-ChildItem -LiteralPath $ClassDirectory -File -Recurse | Sort-Object @{ Expression = { $_.FullName -ne $manifest } }, FullName
        foreach ($file in $files) {
            $name = [System.IO.Path]::GetRelativePath($ClassDirectory, $file.FullName).Replace('\', '/')
            $entry = $archive.CreateEntry($name, 'Optimal')
            $entry.LastWriteTime = [DateTimeOffset]::new(2000, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
            $inputStream = [System.IO.File]::OpenRead($file.FullName)
            $outputStream = $entry.Open()
            try {
                $inputStream.CopyTo($outputStream)
            } finally {
                $outputStream.Dispose()
                $inputStream.Dispose()
            }
        }
    } finally {
        $archive.Dispose()
    }
}

try {
    $stubs = Join-Path $work 'stubs'
    [System.IO.Compression.ZipFile]::ExtractToDirectory($baseStubs, $stubs)
    $stubSources = @(Get-ChildItem -LiteralPath (Join-Path $sources 'stubs') -Filter '*.java' -File -Recurse | Sort-Object FullName | Select-Object -ExpandProperty FullName)
    Compile-Java $stubs $stubClasspath $stubSources

    $prefs = Join-Path $work 'prefs-shim'
    Compile-Java $prefs $stubs @((Join-Path $sources 'prefs-shim/android/content/SharedPreferences.java'))

    $shell = Join-Path $work 'shell-shim'
    # MyCrypto.java is for aowu-shim.jar, whose classpath is separate.
    Compile-Java $shell $stubs @((Join-Path $sources 'shell-shim/com/github/catvod/spider/DexNative.java'))

    $hostClasses = Join-Path $work 'spider-host'
    $hostClasspath = (@($prefs, $stubs, (Join-Path $runtime 'libs/*')) + $hostDependencies) -join ';'
    $hostSources = @(Get-ChildItem -LiteralPath $sources -File -Filter '*.java' | Sort-Object FullName | Select-Object -ExpandProperty FullName)
    Compile-Java $hostClasses $hostClasspath $hostSources

    # Prepare all four archives before replacing any of the on-disk assets.
    $names = @('spider-host', 'stubs', 'prefs-shim', 'shell-shim')
    foreach ($name in $names) {
        Write-Jar (Join-Path $work "$name.jar") (Join-Path $work $name)
    }
    foreach ($name in $names) {
        $jar = Join-Path $work "$name.jar"
        $asset = Join-Path $assets "$name.jar"
        Copy-Item -LiteralPath $jar -Destination $asset -Force
        Write-Host "[+] $name.jar $((Get-FileHash -LiteralPath $asset -Algorithm SHA256).Hash)"
    }
} finally {
    $buildRoot = (Resolve-Path -LiteralPath (Join-Path $Root 'build')).Path
    if ([System.IO.Path]::GetDirectoryName($work) -eq $buildRoot -and (Split-Path $work -Leaf) -like 'jvm-shims-*') {
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}

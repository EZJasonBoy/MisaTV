<# Verify the Windows ZIP contains both copies of each freshly built shim. #>
param(
    [Parameter(Mandatory = $true)] [string]$Zip,
    [string]$Root = (Join-Path $PSScriptRoot '..')
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Zip).Path)
try {
    foreach ($name in @('spider-host.jar', 'stubs.jar', 'prefs-shim.jar', 'shell-shim.jar')) {
        $expected = (Get-FileHash -LiteralPath (Join-Path $Root "assets/jvm/$name") -Algorithm SHA256).Hash
        foreach ($path in @("runtime/shims/$name", "data/flutter_assets/assets/jvm/$name")) {
            $entries = @($archive.Entries | Where-Object { $_.FullName -ceq $path })
            if ($entries.Count -ne 1) {
                throw "Expected exactly one ZIP entry for $path; found $($entries.Count)"
            }
            $stream = $entries[0].Open()
            try {
                $actual = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash
            } finally {
                $stream.Dispose()
            }
            if ($actual -ne $expected) {
                throw "Stale JVM shim in ZIP: $path (expected $expected, got $actual)"
            }
        }
        Write-Host "[+] Verified both ZIP copies of $name ($expected)"
    }
} finally {
    $archive.Dispose()
}

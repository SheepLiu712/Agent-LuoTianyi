param(
    [Parameter(Mandatory)][string]$Apk,
    [Parameter(Mandatory)][string]$ExpectedUrl
)
$ErrorActionPreference = 'Stop'

# Match an entire Hermes string, not a URL prefix or text in another APK resource.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$hermes = Join-Path $PSScriptRoot '../node_modules/react-native/sdks/hermesc/win64-bin/hermesc.exe'
$bundle = Join-Path ([IO.Path]::GetTempPath()) ("agentluo-" + [guid]::NewGuid().ToString('N') + '.hbc')
$archive = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Apk).Path)
try {
    $entry = $archive.GetEntry('assets/index.android.bundle')
    if (-not $entry) { throw 'Missing assets/index.android.bundle in release APK.' }
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $bundle)
    $pattern = '^s[0-9]+\[ASCII, [0-9]+\.\.[0-9]+\]: ' + [regex]::Escape($ExpectedUrl) + '$'
    $found = & $hermes -dump-bytecode $bundle | Select-String -CaseSensitive -Pattern $pattern
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect the Hermes bundle in release APK.' }
    if (-not $found) { throw "APK is missing the production server address: $ExpectedUrl" }
    Write-Host "Verified APK server address: $ExpectedUrl"
} finally {
    $archive.Dispose()
    if (Test-Path -LiteralPath $bundle) { Remove-Item -LiteralPath $bundle -Force }
}

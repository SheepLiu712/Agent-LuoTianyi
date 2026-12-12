param(
    [ValidateSet('run', 'check', 'build')][string]$Action = 'run',
    [string]$Godot = $env:GODOT_BIN,
    [string]$Python = 'python',
    [string]$Version,
    [switch]$Single
)
$ErrorActionPreference = 'Stop'
$project = Join-Path $PSScriptRoot 'client-godot'
$scripts = Join-Path $project 'scripts'
if ($Action -eq 'check') {
    & (Join-Path $scripts 'check.ps1') -Godot $Godot -Python $Python -Group all
    exit $LASTEXITCODE
}
if ($Action -eq 'build') {
    if (-not $Version) {
        $Version = (Get-Content -LiteralPath (Join-Path $project 'release.json') -Raw -Encoding UTF8 | ConvertFrom-Json).version
    }
    if ($Single) {
        & (Join-Path $scripts 'build_single.ps1') -Build -Version $Version -Godot $Godot -OutputDirectory (Join-Path $project 'artifacts')
    } else {
        & (Join-Path $scripts 'build.ps1') -Version $Version -Godot $Godot
    }
    return
}
. (Join-Path $scripts 'common.ps1')
$engine = Resolve-Godot $Godot
if (-not (Test-Path -LiteralPath (Join-Path $project '.godot/imported'))) {
    Invoke-GodotImport $engine (Join-Path $project 'artifacts/logs')
}
& $engine --path $project

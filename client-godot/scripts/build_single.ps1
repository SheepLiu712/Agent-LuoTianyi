param(
    [string]$Version,
    [string]$Godot,
    [string]$BuildDirectory,
    [string]$OutputDirectory,
    [switch]$Build,
    [switch]$SkipRunCheck,
    [switch]$ImportOnly
)

. (Join-Path $PSScriptRoot 'common.ps1')

function Assert-Version([string]$value) {
    $valid = $value -cmatch '^(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})(\.(0|[1-9][0-9]{0,4}))?$'
    if (-not $valid) { throw '版本号须为三段或四段数字，每段 0..65535，不带前导零。' }
    if (@($value.Split('.') | Where-Object { [int]$_ -gt 65535 }).Count -gt 0) {
        throw '版本号每段必须在 0..65535 之间。'
    }
}

function Find-BuildDirectory([string]$version) {
    $name = Get-ReleaseName $version
    $candidates = @(Get-ChildItem -LiteralPath $ReleaseDirectory -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq "$name" -or $_.Name -like "$name-*" } |
        Sort-Object LastWriteTime -Descending)
    if ($candidates.Count -eq 0) {
        throw "找不到 dist/$name，请先运行 build.ps1 或传入 -BuildDirectory。"
    }
    return $candidates[0].FullName
}

function Get-VersionFields([string]$version) {
    if ($version.Split('.').Count -eq 3) {
        return @{ assembly = $version; file = "$version.0"; product = $version }
    }
    return @{ assembly = $version; file = $version; product = $version }
}

function Write-LauncherSource([string]$target, [string]$version, [string]$launcherVersion) {
    $template = Join-Path $PSScriptRoot 'single-launcher/Launcher.cs'
    if (-not (Test-Path -LiteralPath $template -PathType Leaf)) { throw "缺少启动器模板：$template" }
    $fields = Get-VersionFields $version
    $text = [IO.File]::ReadAllText($template)
    $text = $text.Replace('__ASSEMBLY_VERSION__', $fields.assembly)
    $text = $text.Replace('__FILE_VERSION__', $fields.file)
    $text = $text.Replace('__PRODUCT_VERSION__', $fields.product)
    $text = $text.Replace('__LAUNCHER_VERSION__', $launcherVersion)
    [IO.File]::WriteAllText($target, $text, (New-Object Text.UTF8Encoding($false)))
}

function Get-BuildRoot([bool]$Build, [string]$Godot, [string]$Version, [string]$BuildDirectory, [string]$OutputDirectory) {
    if ($Build) {
        $buildArgs = @{ Version = $Version; OutputDirectory = $OutputDirectory; PassThru = $true }
        if ($Godot) { $buildArgs.Godot = $Godot }
        $builtDirectory = & (Join-Path $PSScriptRoot 'build.ps1') @buildArgs
        if (-not $?) { throw 'build.ps1 failed.' }
        return $builtDirectory
    }
    if ($BuildDirectory) { return [IO.Path]::GetFullPath($BuildDirectory) }
    return Find-BuildDirectory $Version
}

function Test-BuildFiles([string]$buildRoot, [string]$Version) {
    foreach ($required in @('agentluo.exe', 'agentluo.pck', 'release.json')) {
        if (-not (Test-Path -LiteralPath (Join-Path $buildRoot $required) -PathType Leaf)) {
            throw "构建目录缺少 $required：$buildRoot"
        }
    }
    $release = Get-Content -LiteralPath (Join-Path $buildRoot 'release.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$release.version -cne $Version) {
        throw "构建目录版本 $($release.version) 与 -Version $Version 不一致。"
    }
}

function Resolve-Tools {
    $icon = Join-Path $ProjectRoot 'assets/ui/app_icon.ico'
    if (-not (Test-Path -LiteralPath $icon -PathType Leaf)) { throw "缺少应用图标：$icon" }
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc -PathType Leaf)) { throw "找不到 .NET Framework csc.exe：$csc" }
    return @{ icon = $icon; csc = $csc }
}

function New-SingleExecutable([string]$buildRoot, [string]$Version, [string]$icon, [string]$csc) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $work = Join-Path (Join-Path $ProjectRoot 'tmp') "single-launcher-build-$stamp"
    $payload = Join-Path $work 'payload.zip'
    $source = Join-Path $work 'Launcher.cs'
    $single = Join-Path $work "$(Get-ReleaseName $Version).exe"
    try {
        New-Item -ItemType Directory -Force -Path $work | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory($buildRoot, $payload, [IO.Compression.CompressionLevel]::Optimal, $false)
        Write-LauncherSource $source $Version "$Version-$stamp"
        $compilerOutput = & $csc /nologo /codepage:65001 /target:winexe /win32icon:$icon /out:$single "/resource:$payload,payload.zip" `
            /r:System.Windows.Forms.dll /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll $source
        if ($LASTEXITCODE -ne 0) { throw "csc failed: $LASTEXITCODE $compilerOutput" }
        return @{ path = $single; work = $work }
    }
    catch {
        Remove-LauncherWork $work
        throw
    }
}

function Copy-SingleExecutable([string]$single, [string]$Version, [string]$OutputDirectory) {
    if (-not $OutputDirectory) { $OutputDirectory = $ReleaseDirectory }
    $outputRoot = [IO.Path]::GetFullPath($OutputDirectory)
    New-Item -ItemType Directory -Force -Path $outputRoot | Out-Null
    $destination = Join-Path $outputRoot "$(Get-ReleaseName $Version).exe"
    if (Test-Path -LiteralPath $destination) {
        $destination = Join-Path $outputRoot ("$(Get-ReleaseName $Version)-" + [Guid]::NewGuid().ToString('N').Substring(0, 8) + ".exe")
    }
    [IO.File]::Copy($single, $destination, $false)
    return $destination
}

function Write-SingleReport([string]$destination) {
    $info = (Get-Item -LiteralPath $destination).VersionInfo
    Write-Host "Single: $destination"
    Write-Host "Size: $((Get-Item -LiteralPath $destination).Length) bytes"
    Write-Host "FileVersion: $($info.FileVersion) ProductVersion: $($info.ProductVersion)"
    Write-Host "SHA256: $((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant())"
}

function Test-SingleStartup([string]$destination) {
    $logs = Join-Path $ProjectRoot 'artifacts/logs'
    $arguments = @('--launcher-wait', '--headless', '--quit-after', '8', '--', '--verify-startup')
    Invoke-GodotChecked $destination $arguments 'single-startup' -LogDirectory $logs
}

function Remove-LauncherWork([string]$work) {
    if (-not $work -or -not (Test-Path -LiteralPath $work)) { return }
    $fullWork = [IO.Path]::GetFullPath($work)
    $allowed = [IO.Path]::GetFullPath((Join-Path $ProjectRoot 'tmp'))
    if ($fullWork.StartsWith($allowed + '\', [StringComparison]::OrdinalIgnoreCase)) {
        [IO.Directory]::Delete($fullWork, $true)
    }
}

if ($ImportOnly) {
    & (Join-Path $PSScriptRoot 'build.ps1') -ImportOnly -Godot $Godot
    return
}
if (-not $Version) { throw '-Version is required unless -ImportOnly is set.' }
Assert-Version $Version
$buildRoot = Get-BuildRoot ([bool]$Build) $Godot $Version $BuildDirectory $OutputDirectory
Test-BuildFiles $buildRoot $Version
$tools = Resolve-Tools
$work = $null
try {
    $built = New-SingleExecutable $buildRoot $Version $tools.icon $tools.csc
    $work = $built.work
    $destination = Copy-SingleExecutable $built.path $Version $OutputDirectory
    Write-SingleReport $destination
    if (-not $SkipRunCheck) { Test-SingleStartup $destination }
}
finally {
    Remove-LauncherWork $work
}

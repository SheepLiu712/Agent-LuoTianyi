Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProjectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

function Resolve-Godot([string]$Path) {
    if (-not $Path) { $Path = $env:GODOT_BIN }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw 'Supply -Godot <Godot 4.7.1 executable> or set GODOT_BIN.'
    }
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    $version = (& $resolved --version 2>&1 | Out-String).Trim()
    $lock = Get-Content -LiteralPath (Join-Path $ProjectRoot 'dependencies.lock.json') -Raw | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $version -ne $lock.engine.version_output) {
        throw "Expected $($lock.engine.version_output); got: $version"
    }
    # The console binary is a separate launcher with the same engine build;
    # the lock records the GUI executable. Verify the locked sibling when the
    # console launcher is supplied, while still reporting the invoked binary.
    $hashTarget = $resolved
    if ([IO.Path]::GetFileName($resolved) -like '*_console.exe') {
        $gui = Join-Path (Split-Path -Parent $resolved) ([IO.Path]::GetFileName($resolved).Replace('_console.exe','.exe'))
        if (-not (Test-Path -LiteralPath $gui -PathType Leaf)) { throw "Godot GUI executable missing beside console launcher: $gui" }
        $hashTarget = $gui
    }
    $sha = (Get-FileHash -LiteralPath $hashTarget -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($sha -ne $lock.engine.executable_sha256.ToLowerInvariant()) {
        throw "Godot executable SHA256 differs from dependency lock: $sha"
    }
    Write-Host "Godot toolchain: version=$version sha256=$sha architecture=$($lock.engine.architecture)"
    return $resolved
}

function Restore-Environment([hashtable]$Previous) {
    foreach ($name in $Previous.Keys) {
        [Environment]::SetEnvironmentVariable($name, $Previous[$name])
    }
}

function Get-GodotFailurePattern([bool]$AllowEngineErrors) {
    if ($AllowEngineErrors) { return '(?m)(Parse Error:|^FAIL:|:\sFAIL(?:\s|$))' }
    return '(?m)(SCRIPT ERROR:|Parse Error:|^ERROR:|^USER ERROR:|^FAIL:|:\sFAIL(?:\s|$))'
}

function Invoke-GodotChecked([string]$Executable, [string[]]$Arguments, [string]$LogName, [switch]$RequirePass, [switch]$UseHostUserData, [switch]$AllowEngineErrors) {
    $logDirectory = Join-Path $ProjectRoot 'artifacts'
    New-Item -ItemType Directory -Force -Path $logDirectory | Out-Null
    # A GUI-subsystem export does not expose stdout like the editor console.
    # Wait for the actual child process and inspect Godot's own log as well.
    $engineLog = Join-Path $logDirectory "$LogName.engine.log"
    $stdoutLog = Join-Path $logDirectory "$LogName.stdout.log"
    $stderrLog = Join-Path $logDirectory "$LogName.stderr.log"
    '' | Set-Content -LiteralPath $engineLog -Encoding UTF8
    $quoted = @($Arguments + @('--log-file', $engineLog) | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' })
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $Executable
    $startInfo.Arguments = $quoted -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = 'Hidden'
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    # Never let a check inherit the developer's account/cache.  This also
    # makes every direct Godot check as reproducible as the Python runners.
    # Windows PowerShell 5.1 exposes ProcessStartInfo.EnvironmentVariables as
    # null, so the overrides go through the process environment instead; the
    # child inherits them at Start() and they are restored right after.
    $userDataRoot = $null
    $previousEnvironment = @{}
    if (-not $UseHostUserData) {
        $userDataRoot = Join-Path ([IO.Path]::GetTempPath()) ("agentluo-godot-" + [Guid]::NewGuid().ToString('N'))
        $appData = Join-Path $userDataRoot 'appdata'
        $localAppData = Join-Path $userDataRoot 'localappdata'
        New-Item -ItemType Directory -Force -Path $appData, $localAppData | Out-Null
        $previousEnvironment['APPDATA'] = [Environment]::GetEnvironmentVariable('APPDATA')
        $previousEnvironment['LOCALAPPDATA'] = [Environment]::GetEnvironmentVariable('LOCALAPPDATA')
        [Environment]::SetEnvironmentVariable('APPDATA', $appData)
        [Environment]::SetEnvironmentVariable('LOCALAPPDATA', $localAppData)
    }
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    $exitCode = -1
    try {
        $process.Start() | Out-Null
        Restore-Environment $previousEnvironment
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) {
            $process.Kill()
            throw "Godot $LogName timed out after 120 seconds."
        }
        $exitCode = $process.ExitCode
        $stdout.Result | Set-Content -LiteralPath $stdoutLog -Encoding UTF8
        $stderr.Result | Set-Content -LiteralPath $stderrLog -Encoding UTF8
    } finally {
        Restore-Environment $previousEnvironment
        $process.Dispose()
        if ($userDataRoot -and (Test-Path -LiteralPath $userDataRoot)) { Remove-Item -LiteralPath $userDataRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $text = @(($engineLog, $stdoutLog, $stderrLog) | ForEach-Object {
        if (Test-Path -LiteralPath $_) { Get-Content -LiteralPath $_ -Raw -Encoding UTF8 }
    }) -join "`n"
    $text | Set-Content -LiteralPath (Join-Path $logDirectory "$LogName.log") -Encoding UTF8
    $scriptCheck = $Arguments -contains '--script'
    $errorPattern = Get-GodotFailurePattern $AllowEngineErrors.IsPresent
    if ($exitCode -ne 0 -or $text -match $errorPattern -or (($RequirePass -or $scriptCheck) -and $text -notmatch '(?m):\sPASS(?:\s|$)')) {
        throw "Godot $LogName failed (exit $exitCode).`n$text"
    }
    Write-Host "$LogName passed"
}

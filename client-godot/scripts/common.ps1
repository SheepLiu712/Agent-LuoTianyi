Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProjectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

$ReleaseDirectory = Join-Path (Split-Path -Parent $ProjectRoot) 'dist'

function Get-ReleaseName([string]$Version) {
    return "AgentLuoChat-release-v$Version"
}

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

function Invoke-GodotLogged(
    [string]$Executable, [string[]]$Arguments, [string]$LogName, [string]$LogDirectory, [switch]$UseHostUserData
) {
    $LogDirectory = (New-Item -ItemType Directory -Force -Path $LogDirectory).FullName
    # A GUI-subsystem export does not expose stdout like the editor console.
    # Wait for the actual child process and inspect Godot's own log as well.
    $engineLog = Join-Path $LogDirectory "$LogName.engine.log"
    $stdoutLog = Join-Path $LogDirectory "$LogName.stdout.log"
    $stderrLog = Join-Path $LogDirectory "$LogName.stderr.log"
    '' | Set-Content -LiteralPath $engineLog -Encoding UTF8
    $quoted = @(@('--log-file', $engineLog) + $Arguments | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' })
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
    try {
        $process.Start() | Out-Null
        Restore-Environment $previousEnvironment
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $timedOut = -not $process.WaitForExit(120000)
        if ($timedOut) {
            $process.Kill()
            $process.WaitForExit()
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
    $text | Set-Content -LiteralPath (Join-Path $LogDirectory "$LogName.log") -Encoding UTF8
    if ($timedOut) { throw "Godot $LogName timed out after 120 seconds (exit $exitCode). Logs: $LogDirectory`n$text" }
    return @{ ExitCode = $exitCode; Text = $text }
}

function Invoke-GodotChecked(
    [string]$Executable, [string[]]$Arguments, [string]$LogName, [switch]$RequirePass,
    [switch]$UseHostUserData, [switch]$AllowEngineErrors, [string]$LogDirectory = (Join-Path $ProjectRoot 'artifacts')
) {
    $result = Invoke-GodotLogged $Executable $Arguments $LogName $LogDirectory -UseHostUserData:$UseHostUserData
    $scriptCheck = $Arguments -contains '--script'
    $errorPattern = Get-GodotFailurePattern $AllowEngineErrors.IsPresent
    $missingPass = ($RequirePass -or $scriptCheck) -and $result.Text -notmatch '(?m):\sPASS(?:\s|$)'
    $missingStartup = $Arguments -contains '--verify-startup' -and $result.Text -notmatch '(?m)^AGENTLUO_STARTUP_READY\s*$'
    if ($result.ExitCode -ne 0 -or $result.Text -match $errorPattern -or $missingPass -or $missingStartup) {
        throw "Godot $LogName failed (exit $($result.ExitCode)). Logs: $LogDirectory`n$($result.Text)"
    }
    Write-Host "$LogName passed"
}

function Get-ColdImportTargets {
    $sources = @('slider_dot.png', 'slider_dot_disabled.png', 'slider_dot_highlight.png',
        'login_check_off.svg', 'login_check_on.svg') | ForEach-Object { "assets/ui/$_" }
    $targets = @()
    foreach ($source in $sources) {
        $importFile = Join-Path $ProjectRoot "$source.import"
        if (-not (Test-Path -LiteralPath $importFile -PathType Leaf)) { return @() }
        $fileName = [regex]::Escape([IO.Path]::GetFileName($source))
        $targetPattern = '(?m)^path="(res://\.godot/imported/' + $fileName + '-[0-9a-f]{32}\.ctex)"\r?$'
        $target = [regex]::Match([IO.File]::ReadAllText($importFile), $targetPattern)
        if (-not $target.Success) { return @() }
        $targets += $target.Groups[1].Value
    }
    return $targets
}

function Test-ColdGodotImportArtifacts {
    $targets = @(Get-ColdImportTargets)
    if ($targets.Count -ne 5) { return $false }
    foreach ($target in $targets) {
        $file = Join-Path $ProjectRoot $target.Substring('res://'.Length)
        if (-not (Test-Path -LiteralPath $file -PathType Leaf) -or (Get-Item -LiteralPath $file).Length -le 0) {
            return $false
        }
    }
    return $true
}

function Test-ColdGodotImportFailure([string[]]$ErrorLines) {
    $sources = @('slider_dot.png', 'slider_dot_disabled.png', 'slider_dot_highlight.png',
        'login_check_off.svg', 'login_check_on.svg') | ForEach-Object { "assets/ui/$_" }
    $targets = @(Get-ColdImportTargets)
    if ($targets.Count -ne 5) { return $false }

    $sourcePaths = ($sources | ForEach-Object { [regex]::Escape("res://$_") }) -join '|'
    $targetPaths = ($targets | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $theme = [regex]::Escape('res://theme/app_theme.tres')
    $openError = "^ERROR: Unable to open file: (?:$targetPaths)\.$"
    $parseError = "^ERROR: ${theme}:\d+ - Parse Error: \[ext_resource\] referenced non-existent resource at: " +
        "(?:$sourcePaths)\.$"
    $loadError = "^ERROR: Failed loading resource: (?:$targetPaths|$sourcePaths|$theme)\.$"
    $themeError = "^ERROR: Error loading custom project theme '$theme'$"
    $knownErrors = "$openError|$parseError|$loadError|$themeError"
    if (-not ($ErrorLines -cmatch $openError) -or -not ($ErrorLines -cmatch $parseError) -or
        ($ErrorLines -cnotmatch $knownErrors)) { return $false }

    return Test-ColdGodotImportArtifacts
}

function Invoke-GodotImport([string]$Executable, [string]$LogDirectory) {
    $cold = -not (Test-Path -LiteralPath (Join-Path $ProjectRoot '.godot'))
    $arguments = @('--headless', '--path', $ProjectRoot, '--editor', '--import')
    $errorPattern = 'ERROR:|Parse Error:|^FAIL:|:\sFAIL(?:\s|$)'
    foreach ($stage in @('import', 'import-retry')) {
        $result = Invoke-GodotLogged $Executable $arguments $stage $LogDirectory
        $errors = @($result.Text -split '\r?\n' -match $errorPattern)
        if ($result.ExitCode -eq 0 -and $errors.Count -eq 0) {
            if ($cold -and -not (Test-ColdGodotImportArtifacts)) {
                throw "Godot $stage exited cleanly but did not produce all five textures. Logs: $LogDirectory"
            }
            Write-Host "$stage passed"
            return
        }
        if ($result.ExitCode -eq 0 -and $cold -and $stage -eq 'import' -and (Test-ColdGodotImportFailure $errors)) {
            Write-Host "Cold import created all five textures after the known theme errors. Retrying once."
            continue
        }
        throw "Godot $stage failed (exit $($result.ExitCode)). Logs: $LogDirectory`n$($result.Text)"
    }
}

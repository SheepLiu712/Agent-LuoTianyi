param(
    [string]$Godot,
    [string]$Python,
    [switch]$ImportOnly,
    [switch]$SkipImport,
    [ValidateSet('unit', 'storage', 'session', 'contract', 'scenes', 'all')][string]$Group = 'all',
    [switch]$SelfCheck,
    [string]$JUnitXml,
    [int]$Timeout = 60,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$ExtraArgs
)
. (Join-Path $PSScriptRoot 'common.ps1')

$artifactDirectory = Join-Path $ProjectRoot 'artifacts'
$logDirectory = Join-Path $artifactDirectory 'logs'
[IO.Directory]::CreateDirectory($logDirectory) | Out-Null
$timestamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ')
$logPath = Join-Path $logDirectory "check-$timestamp.log"
if (-not $JUnitXml) { $JUnitXml = Join-Path $artifactDirectory 'test-results.xml' }
$xmlPath = [IO.Path]::GetFullPath($JUnitXml)
[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($xmlPath)) | Out-Null
$py = 'python'
if ($Python) { $py = $Python }
$result = @{ ExitCode = 0 }

try {
    & {
        $resolved = Resolve-Godot $Godot
        if (-not $SkipImport -or $ImportOnly) {
            & (Join-Path $PSScriptRoot 'build.ps1') -ImportOnly -Godot $resolved
            if (-not $?) { throw 'Godot import failed; see the check log.' }
        }
        if ($ImportOnly) { return }

        Push-Location $ProjectRoot
        $previousErrorAction = $ErrorActionPreference
        try {
            # unittest writes progress to stderr. Windows PowerShell treats it as NativeCommandError.
            $ErrorActionPreference = 'Continue'
            & $py -m unittest discover -s tests -p test_gdscript_complexity.py -v 2>&1 | ForEach-Object { "$_" }
            if ($LASTEXITCODE -ne 0) { throw 'GDScript complexity self-test failed.' }
        } finally {
            $ErrorActionPreference = $previousErrorAction
            Pop-Location
        }
        & $py (Join-Path $PSScriptRoot 'check_gdscript_complexity.py') --all
        if ($LASTEXITCODE -ne 0) { throw 'GDScript complexity check failed.' }

        $previousErrorAction = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & $py --version
            $pythonSucceeded = $?
            $pythonExitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previousErrorAction
        }
        if (-not $pythonSucceeded -or $pythonExitCode -ne 0) {
            throw "Python --version failed (exit $pythonExitCode)."
        }

        $runnerArguments = @(
            (Join-Path $PSScriptRoot '..\tests\run_tests.py'), '--godot', $resolved,
            '--timeout', [string]$Timeout, '--junit-xml', $xmlPath
        )
        if ($SelfCheck) { $runnerArguments += '--self-check' }
        else { $runnerArguments += @('--group', $Group) }
        if ($ExtraArgs) { $runnerArguments += $ExtraArgs }
        try {
            $ErrorActionPreference = 'Continue'
            & $py @runnerArguments
            $result.ExitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previousErrorAction
        }
    } *>&1 | Tee-Object -FilePath $logPath
} catch {
    $_ | Out-String | Tee-Object -FilePath $logPath -Append | Out-Host
    throw
} finally {
    @("Check log: $logPath", "JUnit XML: $xmlPath") | Tee-Object -FilePath $logPath -Append | Out-Host
}
exit $result.ExitCode

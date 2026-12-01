param([string]$Godot, [Parameter(Mandatory=$true)][string]$Python)
. (Join-Path $PSScriptRoot 'common.ps1')
$engine = Resolve-Godot $Godot
& $Python (Join-Path $ProjectRoot 'tests/run_security_interop.py') --godot $engine
if ($LASTEXITCODE -ne 0) { throw 'Native interoperability failed.' }
foreach ($script in @('test_account_api.gd', 'test_account_session.gd', 'session/test_login_profiles.gd', 'test_account_view.gd', 'test_agreement_document.gd', 'test_agreement_signing.gd', 'test_registration_resume.gd')) {
    & $Python (Join-Path $ProjectRoot 'tests/run_account_tests.py') --godot $engine --script "res://tests/$script"
    if ($LASTEXITCODE -ne 0) { throw "Account check failed: $script" }
}
foreach ($script in @('test_application_window.gd', 'ui/test_login_presentation.gd')) {
    & $Python (Join-Path $ProjectRoot 'tests/run_feature_tests.py') --godot $engine --script "res://tests/$script"
    if ($LASTEXITCODE -ne 0) { throw "Application account check failed: $script" }
}

& $Python (Join-Path $ProjectRoot 'tests/test_dependency_boundaries.py')
if ($LASTEXITCODE -ne 0) { throw 'Client dependency boundaries failed.' }

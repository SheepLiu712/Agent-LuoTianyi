param([string]$Godot, [Parameter(Mandatory=$true)][string]$Python, [int]$TimeoutSeconds = 0)
. (Join-Path $PSScriptRoot 'common.ps1')
$engine = Resolve-Godot $Godot
Invoke-GodotChecked $engine @('--headless', '--path', $ProjectRoot, '--script', 'res://tests/ui/test_dynamics_reading_position.gd') 'dynamics-reading-position' -RequirePass
$groups = @{
    'run_history_tests.py' = @('test_history_sync.gd', 'test_history_media.gd', 'ui/test_image_sending.gd')
    'run_feature_tests.py' = @('application/test_extension_contracts.gd', 'application/test_account_lifecycle.gd', 'test_preferences.gd', 'ui/test_unified_settings.gd', 'ui/test_model_cards.gd', 'ui/test_settings_control_states.gd', 'ui/test_logout_confirmation.gd', 'test_application_drafts.gd', 'test_model_settings.gd', 'test_model_execution.gd', 'feature/test_model_stream.gd', 'feature/test_data_transfer_api.gd', 'feature/test_data_transfer_controller.gd', 'feature/test_user_audio.gd', 'feature/test_avatar_sync.gd', 'feature/test_data_import.gd', 'ui/test_data_export.gd')
    'run_dynamics_tests.py' = @('test_dynamics.gd', 'test_dynamics_detail.gd', 'ui/test_comment_feedback.gd')
}
foreach ($runner in $groups.Keys) {
    foreach ($test in $groups[$runner]) {
        $timeoutArgs = @()
        if ($TimeoutSeconds -gt 0 -and $runner -eq 'run_feature_tests.py') {
            $timeoutArgs = @('--timeout', "$TimeoutSeconds")
        }
        & $Python (Join-Path $ProjectRoot "tests/$runner") --godot $engine --script "res://tests/$test" @timeoutArgs
        if ($LASTEXITCODE -ne 0) { throw "$test failed." }
    }
}

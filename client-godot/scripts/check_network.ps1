param([string]$Godot, [Parameter(Mandatory=$true)][string]$Python)
. (Join-Path $PSScriptRoot 'common.ps1')
$engine = Resolve-Godot $Godot
& $Python (Join-Path $ProjectRoot 'tests/run_websocket_tests.py') --godot $engine
if ($LASTEXITCODE -ne 0) { throw 'WebSocket tests failed.' }
& $Python (Join-Path $ProjectRoot 'tests/run_websocket_tests.py') --godot $engine --script res://tests/test_chat_ready.gd
if ($LASTEXITCODE -ne 0) { throw 'Chat ready tests failed.' }
& $Python (Join-Path $ProjectRoot 'tests/run_websocket_tests.py') --godot $engine --script res://tests/websocket/test_tls_diagnostics.gd
if ($LASTEXITCODE -ne 0) { throw 'TLS diagnostics tests failed.' }
& $Python (Join-Path $ProjectRoot 'tests/run_websocket_tests.py') --godot $engine --script res://tests/websocket/test_message_receipts.gd
if ($LASTEXITCODE -ne 0) { throw 'Message receipt tests failed.' }
& $Python (Join-Path $ProjectRoot 'tests/run_websocket_tests.py') --godot $engine --script res://tests/test_live_chat.gd
if ($LASTEXITCODE -ne 0) { throw 'Live chat tests failed.' }
& $Python (Join-Path $ProjectRoot 'tests/run_websocket_tests.py') --godot $engine --script res://tests/test_voice_chat.gd
if ($LASTEXITCODE -ne 0) { throw 'Voice chat tests failed.' }
& $Python (Join-Path $ProjectRoot 'tests/run_websocket_tests.py') --godot $engine --script res://tests/avatar/test_touch_delivery.gd
if ($LASTEXITCODE -ne 0) { throw 'Avatar touch delivery tests failed.' }

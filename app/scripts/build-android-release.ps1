$ErrorActionPreference = 'Stop'

$projectRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$androidRoot = Join-Path $projectRoot 'android'
$signingRoot = Join-Path $projectRoot '.android-signing'
$keyPropertiesPath = Join-Path $signingRoot 'key.properties'

# Explicit process environment variables take precedence. key.properties is an
# ignored local convenience and its values are never printed by this script.
$localProperties = @{}
if (Test-Path -LiteralPath $keyPropertiesPath) {
    Get-Content -Encoding utf8 -LiteralPath $keyPropertiesPath | ForEach-Object {
        if ($_ -match '^\s*([^#=][^=]*)\s*=\s*(.*)$') {
            $localProperties[$matches[1].Trim()] = $matches[2].Trim()
        }
    }
}

$propertyToEnvironment = @{
    storeFile = 'MYAPP_UPLOAD_STORE_FILE'
    keyAlias = 'MYAPP_UPLOAD_KEY_ALIAS'
    storePassword = 'MYAPP_UPLOAD_STORE_PASSWORD'
    keyPassword = 'MYAPP_UPLOAD_KEY_PASSWORD'
}
foreach ($propertyName in $propertyToEnvironment.Keys) {
    $environmentName = $propertyToEnvironment[$propertyName]
    $environmentValue = [Environment]::GetEnvironmentVariable($environmentName, 'Process')
    if ([string]::IsNullOrWhiteSpace($environmentValue) -and $localProperties.ContainsKey($propertyName)) {
        [Environment]::SetEnvironmentVariable(
            $environmentName,
            $localProperties[$propertyName],
            'Process'
        )
    }
}

$requiredVariables = @(
    'MYAPP_UPLOAD_STORE_FILE',
    'MYAPP_UPLOAD_KEY_ALIAS',
    'MYAPP_UPLOAD_STORE_PASSWORD',
    'MYAPP_UPLOAD_KEY_PASSWORD'
)
$missingVariables = @(
    $requiredVariables | Where-Object {
        [string]::IsNullOrWhiteSpace(
            [Environment]::GetEnvironmentVariable($_, 'Process')
        )
    }
)
if ($missingVariables.Count -gt 0) {
    throw "Missing release signing values: $($missingVariables -join ', '). Create $keyPropertiesPath or set the variables in this PowerShell session."
}

$gradleWrapper = Join-Path $androidRoot 'gradlew.bat'
if (-not (Test-Path -LiteralPath $gradleWrapper)) {
    throw 'android/ has not been generated. Run npm run prebuild:android:clean first.'
}

$androidSdk = [Environment]::GetEnvironmentVariable('ANDROID_HOME', 'Process')
if ([string]::IsNullOrWhiteSpace($androidSdk)) {
    $androidSdk = [Environment]::GetEnvironmentVariable('ANDROID_SDK_ROOT', 'Process')
}
if ([string]::IsNullOrWhiteSpace($androidSdk)) {
    throw 'Android SDK is not configured. Set ANDROID_HOME or ANDROID_SDK_ROOT.'
}
if (-not (Test-Path -LiteralPath $androidSdk)) {
    throw "Android SDK path does not exist: $androidSdk"
}
$env:ANDROID_HOME = (Resolve-Path -LiteralPath $androidSdk).Path

$storeFile = [Environment]::GetEnvironmentVariable('MYAPP_UPLOAD_STORE_FILE', 'Process')
if (-not [System.IO.Path]::IsPathRooted($storeFile)) {
    $storeFileBase = if ($localProperties.ContainsKey('storeFile')) {
        $signingRoot
    } else {
        $projectRoot
    }
    $storeFile = Join-Path $storeFileBase $storeFile
}
$env:MYAPP_UPLOAD_STORE_FILE = (Resolve-Path -LiteralPath $storeFile -ErrorAction Stop).Path
$env:NODE_ENV = 'production'

$productionUrl = 'https://www-api.u3493359.nyat.app:11664'
if ($env:EXPO_PUBLIC_SERVER_URL -and $env:EXPO_PUBLIC_SERVER_URL -cne $productionUrl) {
    throw 'Remove the non-production EXPO_PUBLIC_SERVER_URL before building a release.'
}

# Metro shares transformed modules across worktrees. Gradle may also skip Metro entirely.
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$cacheName = 'agentluo-release-' + [guid]::NewGuid().ToString('N')
$cacheRoot = Join-Path $tempRoot $cacheName
$oldTemp, $oldTmp, $oldUrl = $env:TEMP, $env:TMP, $env:EXPO_PUBLIC_SERVER_URL
New-Item -ItemType Directory -Path $cacheRoot | Out-Null
Push-Location $androidRoot
try {
    $env:TEMP = $cacheRoot
    $env:TMP = $cacheRoot
    $env:EXPO_PUBLIC_SERVER_URL = $productionUrl
    & $gradleWrapper :app:createBundleReleaseJsAndAssets --rerun :app:assembleRelease --console=plain
    if ($LASTEXITCODE -ne 0) {
        throw "Android release build failed with exit code $LASTEXITCODE"
    }
} finally {
    $env:TEMP = $oldTemp
    $env:TMP = $oldTmp
    $env:EXPO_PUBLIC_SERVER_URL = $oldUrl
    Pop-Location
    $created = Get-Item -LiteralPath $cacheRoot
    if ($created.FullName -ne [IO.Path]::GetFullPath($cacheRoot) -or $created.Name -ne $cacheName -or $created.LinkType) {
        throw 'Unexpected release cache directory.'
    }
    Remove-Item -LiteralPath $created.FullName -Recurse -Force
}

$releaseDirectory = Join-Path $androidRoot 'app\build\outputs\apk\release'
$metadataPath = Join-Path $releaseDirectory 'output-metadata.json'
if (-not (Test-Path -LiteralPath $metadataPath)) {
    throw "Release metadata does not exist: $metadataPath"
}
$metadata = Get-Content -Encoding utf8 -LiteralPath $metadataPath | ConvertFrom-Json
$outputFile = [string]$metadata.elements[0].outputFile
$sourceApk = Join-Path $releaseDirectory $outputFile
if (-not (Test-Path -LiteralPath $sourceApk)) {
    throw "Release APK does not exist: $sourceApk"
}

& (Join-Path $PSScriptRoot 'verify-android-release.ps1') -Apk $sourceApk -ExpectedUrl $productionUrl
$packageJson = Get-Content -Encoding utf8 -LiteralPath (Join-Path $projectRoot 'package.json') | ConvertFrom-Json
$dist = Join-Path (Split-Path -Parent $projectRoot) 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null
$targetApk = Join-Path $dist "AgentLuoChat-release-v$($packageJson.version).apk"
Copy-Item -LiteralPath $sourceApk -Destination $targetApk -Force
Write-Host "Signed release APK: $targetApk"

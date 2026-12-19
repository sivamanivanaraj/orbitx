# Build script for Android .so libraries
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$JniLibs = Join-Path $RepoRoot "android\app\src\main\jniLibs"
$NDK_PATH = "$env:ANDROID_NDK_HOME"
if (-not $NDK_PATH) {
    $NDK_PATH = "$env:LOCALAPPDATA/Android/Sdk/ndk/25.2.9519653" # Example path, adjust to your NDK version
}

$API = 21
$TOOLCHAIN = "$NDK_PATH/toolchains/llvm/prebuilt/windows-x86_64/bin"

function Build-So {
    param($Arch, $GoArch, $Target, $JniDir)
    Write-Host "Building for $Arch..."
    $env:GOOS = "android"
    $env:GOARCH = $GoArch
    $env:CGO_ENABLED = 1
    $env:CC = "$TOOLCHAIN/$Target$API-clang.cmd"
    $output = Join-Path (Join-Path $JniLibs $JniDir) "libfrpwrapper.so"
    & go build -buildmode=c-shared -o $output .
    if ($LASTEXITCODE -ne 0) {
        throw "FRP build failed for $Arch (exit code $LASTEXITCODE)"
    }
}

foreach ($abi in @("arm64-v8a", "armeabi-v7a", "x86_64")) {
    New-Item -ItemType Directory -Force (Join-Path $JniLibs $abi) | Out-Null
}

Push-Location $PSScriptRoot
try {
    Build-So "arm64" "arm64" "aarch64-linux-android" "arm64-v8a"
    Build-So "arm" "arm" "armv7a-linux-androideabi" "armeabi-v7a"
    Build-So "x86_64" "amd64" "x86_64-linux-android" "x86_64"
} finally {
    Pop-Location
}

Write-Host "Build complete. .so files placed in $JniLibs"

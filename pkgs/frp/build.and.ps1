# powershell
# Set NDK Path and Toolchain
$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$JniLibs = Join-Path $RepoRoot "android\app\src\main\jniLibs"
$NDK = "C:\Users\vsiva\AppData\Local\Android\Sdk\ndk\28.2.13676358"
$TOOLCHAIN = "$NDK\toolchains\llvm\prebuilt\windows-x86_64\bin"
$API = "23"

function Build-So {
    param([string]$GoArch, [string]$Target, [string]$Abi)
    $env:CGO_ENABLED = "1"
    $env:GOOS = "android"
    $env:GOARCH = $GoArch
    $env:CC = "$TOOLCHAIN\$Target$API-clang.cmd"
    $outputDirectory = Join-Path $JniLibs $Abi
    New-Item -ItemType Directory -Force $outputDirectory | Out-Null
    & go build -buildmode=c-shared -o (Join-Path $outputDirectory "libfrpwrapper.so") .
    if ($LASTEXITCODE -ne 0) {
        throw "FRP build failed for $Abi (exit code $LASTEXITCODE)"
    }
}

Push-Location $PSScriptRoot
try {
    Build-So "arm64" "aarch64-linux-android" "arm64-v8a"
    Build-So "arm" "armv7a-linux-androideabi" "armeabi-v7a"
    Build-So "amd64" "x86_64-linux-android" "x86_64"
} finally {
    Pop-Location
}
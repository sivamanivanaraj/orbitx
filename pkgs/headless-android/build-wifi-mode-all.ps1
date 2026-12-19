param(
    [string]$OutputDir = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "build\wifi-mode-all")
)

$ErrorActionPreference = "Stop"

if (-not [IO.Path]::IsPathRooted($OutputDir)) {
    $OutputDir = Join-Path (Get-Location) $OutputDir
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

$targets = @(& go tool dist list)
if ($LASTEXITCODE -ne 0) {
    throw "Unable to list Go targets. Ensure Go is installed and available on PATH."
}

$originalEnvironment = @{}
foreach ($name in @("GOOS", "GOARCH", "GOARM", "CGO_ENABLED")) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
}

$failures = [System.Collections.Generic.List[string]]::new()
$buildCount = 0

try {
    Push-Location $PSScriptRoot
    $env:CGO_ENABLED = "0"

    foreach ($target in $targets) {
        $parts = $target -split "/"
        $goos = $parts[0]
        $goarch = $parts[1]

        # These targets are not general-purpose native command-line hosts.
        if ($goos -in @("android", "ios", "js", "wasip1")) {
            continue
        }

        $armVersions = if ($goarch -eq "arm") { @("5", "6", "7") } else { @("") }
        foreach ($goarm in $armVersions) {
            $env:GOOS = $goos
            $env:GOARCH = $goarch
            $suffix = ""
            if ($goarm) {
                $env:GOARM = $goarm
                $suffix = "-armv$goarm"
            }
            else {
                Remove-Item Env:\GOARM -ErrorAction SilentlyContinue
            }

            $extension = if ($goos -eq "windows") { ".exe" } else { "" }
            $outputFile = Join-Path $OutputDir "wifi-mode-$goos-$goarch$suffix$extension"
            Write-Host "Building $goos/$goarch$(if ($goarm) { " (GOARM=$goarm)" })"
            & go build -trimpath -ldflags "-s -w" -o $outputFile .\cmd\wifi-mode
            if ($LASTEXITCODE -ne 0) {
                $failures.Add("$goos/$goarch$suffix")
                continue
            }
            $buildCount++
        }
    }
}
finally {
    if ((Get-Location).Path -eq $PSScriptRoot) {
        Pop-Location
    }
    foreach ($name in $originalEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name], "Process")
    }
}

if ($failures.Count -gt 0) {
    throw "Built $buildCount targets, but these failed: $($failures -join ', ')"
}

Write-Host "Built $buildCount binaries in $OutputDir"

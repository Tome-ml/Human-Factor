# SPDX-License-Identifier: MIT
[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$Install,
    [switch]$Launch,
    [switch]$Development,
    [switch]$Research,
    [switch]$Local,
    [switch]$Clean,
    [switch]$Verify,
    [switch]$PakOnly,
    [switch]$Rollback,
    [switch]$Analyze,
    [switch]$Preferences,
    [switch]$Probe,
    [string]$Game,
    [string]$Repak,
    [string]$UAssetGUI,
    [string]$Mappings,
    [string]$Jmap,
    [string]$Defaults,
    [string]$Review,
    [string]$CMake,
    [string]$Python,
    [string]$SemblanceRoot = $env:SEMBLANCE_ROOT
)

$ErrorActionPreference = 'Stop'
$arguments = @()
$previous = $env:PYTHONPATH
$previousRoot = $env:SEMBLANCE_ROOT
$portable = $null
try {
    if (-not $Python) {
        $apps = Get-Command py.exe, python.exe -CommandType Application -ErrorAction SilentlyContinue
        foreach ($exe in $apps) {
            if ($exe.Source -like '*\WindowsApps\python.exe') { continue }
            $flags = @()
            if ($exe.Name -eq 'py.exe') { $flags = @('-3') }
            $check = 'import sys; sys.exit(sys.version_info < (3, 12) or sys.maxsize <= 2**32)'
            & $exe.Source @flags -I -c $check
            if ($LASTEXITCODE -eq 0) {
                $Python = $exe.Source
                $arguments += $flags
                break
            }
        }
    }
    if (-not $Python) {
        $cache = Join-Path $env:LOCALAPPDATA 'Tome.ml\HumanFactor\native-cache'
        [void][IO.Directory]::CreateDirectory($cache)
        $version = '3.13.12'
        $name = "python-$version-embed-amd64.zip"
        $archive = Join-Path $cache $name
        $hash = '76f238f606250c87c6beac75dccd35ee99070a13490555936abb6cb64ecce3d0'
        if (-not (Test-Path -LiteralPath $archive -PathType Leaf) -or
            (Get-FileHash -LiteralPath $archive).Hash -ne $hash) {
            $url = "https://www.python.org/ftp/python/$version/$name"
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $archive
            if ((Get-FileHash -LiteralPath $archive).Hash -ne $hash) {
                throw 'Invalid Python archive'
            }
        }
        $portable = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
        Expand-Archive -LiteralPath $archive -DestinationPath $portable
        $Python = Join-Path $portable 'python.exe'
    }
    $paths = @("$PSScriptRoot/tools")
    if (-not $Rollback -and -not $PakOnly -and (-not $Probe -or $Verify)) {
        if (-not $SemblanceRoot) {
            $deps = Join-Path $env:LOCALAPPDATA 'Tome.ml\HumanFactor\dependencies'
            $acquire = Join-Path $PSScriptRoot 'tools/human_factor/build/acquire.py'
            $key = & $Python @arguments -I -B $acquire --cache $deps
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            if ($key -notmatch '^[a-f0-9]{16}$') { throw 'Invalid Semblance cache key' }
            $SemblanceRoot = Join-Path $deps $key
        }
        $env:SEMBLANCE_ROOT = (Resolve-Path -LiteralPath $SemblanceRoot).ProviderPath
        $paths += Join-Path $env:SEMBLANCE_ROOT 'src'
    }
    $env:PYTHONPATH = $paths -join [IO.Path]::PathSeparator
    if ($portable) {
        $searchPaths = @('python313.zip', '.') + $paths
        [IO.File]::WriteAllLines((Join-Path $portable 'python313._pth'), [string[]]$searchPaths)
    }
    $arguments += @('-X', 'utf8', '-B', '-u', '-m', 'human_factor.build.compile')
    foreach ($key in $PSBoundParameters.Keys) {
        $value = $PSBoundParameters[$key]
        if ($key -in 'Python', 'SemblanceRoot' -or -not $value) { continue }
        $option = "--$key".ToLowerInvariant()
        if ($value -isnot [switch]) { $option += "=$value" }
        $arguments += $option
    }
    & $Python @arguments
    exit $LASTEXITCODE
} finally {
    $env:PYTHONPATH = $previous
    $env:SEMBLANCE_ROOT = $previousRoot
    if ($portable -and (Test-Path -LiteralPath $portable) -and
        (Resolve-Path -LiteralPath $portable).Path -eq $portable -and
        (Split-Path -Parent $portable) -eq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $portable -Recurse -Force
    }
}

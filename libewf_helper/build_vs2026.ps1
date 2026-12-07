# powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\build_vs2026.ps1 -Platform ARM64 -Verbose
# From the libewf release directory, -File can also point to a copy of this script elsewhere.
#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('x64', 'ARM64')]
    [string]$Platform,
    [string]$InstallDir
)

$ErrorActionPreference = 'Stop'

function Invoke-Checked([string]$Executable) {
    Write-Verbose "Running '$Executable' $args"
    & $Executable @args
    if ($LASTEXITCODE -ne 0) {
        throw "$Executable exited with code ${LASTEXITCODE}: $args"
    }
}

function Initialize-Dependency([string]$Url, [string]$Path, [string]$Commit, [string]$Tag) {
    $existing = Test-Path -LiteralPath $Path
    if (-not $existing) {
        Write-Verbose "Cloning $Url into $Path"
        if ($Tag) {
            Invoke-Checked $git clone --depth 1 --branch $Tag -- $Url $Path
        }
        else {
            Invoke-Checked $git clone -- $Url $Path
        }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $Path '.git'))) {
        throw "Dependency path is occupied by a non-Git directory: $Path. Move it aside and rerun."
    }
    $changes = Invoke-Checked $git --no-optional-locks -C $Path status --porcelain
    if ($changes) {
        throw "Dependency checkout has local changes: $Path. Move it aside and rerun."
    }

    if ($existing -and -not $Commit) {
        $origin = Invoke-Checked $git -C $Path remote get-url origin
        if ($origin -cne $Url) {
            throw "Expected origin $Url in $Path, found $origin. Move it aside and rerun."
        }
        Write-Verbose "Refreshing the upstream default branch in $Path"
        Invoke-Checked $git -C $Path fetch --no-tags origin HEAD
        # The previous script left vstools at a detached, pinned commit.
        Invoke-Checked $git -C $Path checkout --detach FETCH_HEAD
    }

    $head = Invoke-Checked $git -C $Path rev-parse HEAD
    if ($Commit -and $head -ne $Commit) {
        throw "Expected dependency commit $Commit in $Path, found $head. Move it aside and rerun."
    }
    Write-Verbose "Verified clean checkout at '$Path' ($head)"
}

function Convert-GeneratedProjectsToArm64([string]$Directory) {
    $solutionPath = Join-Path $Directory 'libewf.slnx'
    $solution = [IO.File]::ReadAllText($solutionPath)
    $arm64Solution = $solution.Replace('Name="x64"', 'Name="ARM64"')
    if ($arm64Solution -ceq $solution) {
        throw "Generated solution has no x64 platform to convert: $solutionPath"
    }

    # vstools only emits Win32 and x64. Retarget its generated 64-bit
    # configuration and linker machine; leave the original sources untouched.
    foreach ($project in Get-ChildItem -LiteralPath $Directory -Recurse -File -Filter '*.vcxproj') {
        $xml = [IO.File]::ReadAllText($project.FullName)
        if (-not $xml.Contains('<Platform>x64</Platform>')) {
            throw "Generated project has no x64 platform to convert: $($project.FullName)"
        }
        $xml = $xml.Replace('|x64', '|ARM64').
            Replace('<Platform>x64</Platform>', '<Platform>ARM64</Platform>').
            Replace('<TargetMachine>MachineX64</TargetMachine>', '<TargetMachine>MachineARM64</TargetMachine>')
        [IO.File]::WriteAllText($project.FullName, $xml)
    }
    [IO.File]::WriteAllText($solutionPath, $arm64Solution)
}

function Assert-PeMachine([string]$Path, [uint16]$ExpectedMachine) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        if ($reader.ReadUInt16() -ne 0x5A4D) {
            throw "Missing DOS header in $Path"
        }
        $reader.BaseStream.Position = 0x3C
        $reader.BaseStream.Position = $reader.ReadUInt32()
        if ($reader.ReadUInt32() -ne 0x4550) {
            throw "Missing PE signature in $Path"
        }
        $machine = $reader.ReadUInt16()
        if ($machine -ne $ExpectedMachine) {
            throw ('Unexpected PE machine 0x{0:X4} in {1}; expected 0x{2:X4}' -f $machine, $Path, $ExpectedMachine)
        }
    }
    finally {
        $reader.Dispose()
    }
}

$sourceRoot = (Get-Location).Path
$solutionPath = 'msvscpp\libewf.sln'
$legacySolution = Join-Path $sourceRoot $solutionPath

if (-not (Test-Path -LiteralPath $legacySolution -PathType Leaf)) {
    throw "Solution file does not exist: $legacySolution"
}

Write-Verbose "Checking release inputs in $sourceRoot"
foreach ($file in @($legacySolution, (Join-Path $sourceRoot 'common\types.h'), (Join-Path $sourceRoot 'include\libewf.h'))) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Missing $file. Run this script from the extracted libewf release directory or place the script there."
    }
}

$git = (Get-Command git.exe -CommandType Application -TotalCount 1).Source
$python = (Get-Command python.exe -CommandType Application -TotalCount 1).Source
# Windows PowerShell 5.1 strips embedded double quotes from native arguments.
Invoke-Checked $python -c "import sys; sys.exit(0 if sys.version_info >= (3, 12) else 'Python 3.10 or newer is required.')"

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) {
    throw 'Visual Studio Installer not found. Install VS2026 with Desktop development with C++ and a Windows SDK.'
}
$vcComponent = if ($Platform -eq 'ARM64') {
    'Microsoft.VisualStudio.Component.VC.Tools.ARM64'
} else {
    'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
}
$vsInstall = Invoke-Checked $vswhere -latest -products '*' -version '[18.0,19.0)' `
    -requires Microsoft.Component.MSBuild $vcComponent -property installationPath | Select-Object -First 1
if (-not $vsInstall) {
    throw "VS2026 MSBuild with $Platform C++ tools not found. Install $vcComponent and a Windows SDK."
}
$msbuildBin = Join-Path $vsInstall 'MSBuild\Current\Bin'
$hostPaths = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
    'MSBuild.exe', 'amd64\MSBuild.exe', 'arm64\MSBuild.exe'
} else {
    'MSBuild.exe', 'amd64\MSBuild.exe'
}
$msbuild = $hostPaths | ForEach-Object { Join-Path $msbuildBin $_ } |
    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $msbuild) {
    throw "MSBuild.exe not found in $msbuildBin"
}
Write-Verbose "Found VS2026 MSBuild at $msbuild"

$parent = Split-Path -Parent $sourceRoot
$vstools = Join-Path $parent 'vstools'
$zlib = Join-Path $parent 'zlib'
Initialize-Dependency 'https://github.com/libyal/vstools.git' $vstools
Initialize-Dependency 'https://github.com/madler/zlib.git' $zlib 'da607da739fa6047df13e66a2af6b8bec7c2a498' 'v1.3.2'

# The converter creates a fixed vs2026 directory in its current working directory.
# Move it next to msvscpp before building, so its relative source paths resolve.
$buildId = [guid]::NewGuid().ToString('N')
$stage = Join-Path $sourceRoot ".vs2026-stage-$buildId"
$build = Join-Path $sourceRoot 'vs2026'
if (Test-Path -LiteralPath $build) {
    $build = Join-Path $sourceRoot "vs2026-$buildId"
}
Write-Verbose "Generating VS2026 projects in '$stage' for '$build'"
$null = New-Item -Path $stage -ItemType Directory
$previousPythonPath = $env:PYTHONPATH
Push-Location -LiteralPath $stage
try {
    $env:PYTHONPATH = $vstools
    $converter = Join-Path $vstools 'vstools\scripts\msvscpp_convert.py'
    Invoke-Checked $python -B $converter --output-format 2026 --extend-with-x64 --no-python-dll $legacySolution
    $generated = Join-Path $stage 'vs2026'
    if ($Platform -eq 'ARM64') {
        Write-Verbose 'Retargeting generated x64 configurations to ARM64'
        Convert-GeneratedProjectsToArm64 $generated
    }
    Write-Verbose "Moving generated projects to $build"
    [System.IO.Directory]::Move($generated, $build)
}
finally {
    $env:PYTHONPATH = $previousPythonPath
    Pop-Location
    Write-Verbose "Removing staging directory $stage"
    Remove-Item -LiteralPath $stage -Recurse -Force
}

$solution = Join-Path $build 'libewf.slnx'
$output = Join-Path $build "$Platform\Release"
Write-Host "Building $solution with $msbuild"
$msbuildOptions = @('/m', '/t:libewf;ewfinfo;ewfverify',
    '/p:Configuration=Release', "/p:Platform=$Platform", '/p:PlatformToolset=v145',
    "/p:OutDir=$output/")
if ($VerbosePreference -eq 'Continue') {
    $msbuildOptions += '/verbosity:detailed'
}
Invoke-Checked $msbuild $solution @msbuildOptions

$expectedMachine = if ($Platform -eq 'ARM64') { 0xAA64 } else { 0x8664 }

foreach ($artifact in 'libewf.dll', 'libewf.lib', 'zlib.dll', 'ewfinfo.exe', 'ewfverify.exe') {
    $artifactPath = Join-Path $output $artifact
    if (-not (Test-Path -LiteralPath $artifactPath -PathType Leaf)) {
        throw "MSBuild completed but did not produce $artifact in $output."
    }
    if ($artifact -ne 'libewf.lib') {
        Assert-PeMachine $artifactPath $expectedMachine
    }
    Write-Verbose "Verified build artifact $artifact in $output"
}
Write-Host "Build output: $output"

if ($InstallDir) {
    $null = New-Item -ItemType Directory -Path $InstallDir -Force
    Copy-Item -LiteralPath (Join-Path $build $Platform) -Destination $InstallDir -Recurse -Force
    Write-Host "Staged $Platform build in $InstallDir"
}

[CmdletBinding()]
param(
    [ValidateRange(1, 128)]
    [int]$Jobs = 8,

    # "Common" is resolved per CUDA version below (CUDA 13 dropped compute capability < 7.5).
    [ValidateNotNullOrEmpty()]
    [string]$CudaArch = "Common",

    # Python interpreter that determines the wheel tag (e.g. cp312).
    # Full path to python.exe, or a version like "3.12" (resolved with the py launcher).
    [ValidateNotNullOrEmpty()]
    [string]$Python = "python.exe"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Write-Step {
    param([string]$Message)
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Assert-NativeCommand {
    param([string]$Step)
    if ($LASTEXITCODE -ne 0) {
        throw "$Step failed (exit code: $LASTEXITCODE)"
    }
}

function Require-Command {
    param(
        [string]$Name,
        [string]$Hint
    )
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Command '$Name' was not found. $Hint"
    }
}

function Require-File {
    param(
        [string]$Path,
        [string]$Hint
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Required file was not found: $Path`n$Hint"
    }
}

function Import-VisualStudioEnvironment {
    if (Get-Command "cl.exe" -ErrorAction SilentlyContinue) {
        Write-Host "Visual Studio C++ environment is already available."
        return
    }

    Write-Step "Locating Visual Studio 2022 C++ tools"
    $vsDevCmd = $null
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
        $installationPath = & $vswhere -latest -products * `
            -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
            -property installationPath
        if ($LASTEXITCODE -eq 0 -and $installationPath) {
            $candidate = Join-Path ($installationPath | Select-Object -First 1) "Common7\Tools\VsDevCmd.bat"
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $vsDevCmd = $candidate
            }
        }
    }

    if (-not $vsDevCmd) {
        $editions = @("Community", "Professional", "Enterprise", "BuildTools")
        foreach ($edition in $editions) {
            $candidate = "${env:ProgramFiles}\Microsoft Visual Studio\2022\$edition\Common7\Tools\VsDevCmd.bat"
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $vsDevCmd = $candidate
                break
            }
        }
    }

    if (-not $vsDevCmd) {
        throw "Visual Studio 2022 C++ tools were not found. Install the 'Desktop development with C++' workload."
    }

    $cmdLine = "call `"$vsDevCmd`" -no_logo -arch=x64 -host_arch=x64 >nul && set"
    $environmentLines = & $env:ComSpec /d /s /c $cmdLine
    Assert-NativeCommand "Visual Studio environment initialization"

    foreach ($line in $environmentLines) {
        $separator = $line.IndexOf('=')
        if ($separator -gt 0) {
            $name = $line.Substring(0, $separator)
            $value = $line.Substring($separator + 1)
            [Environment]::SetEnvironmentVariable($name, $value, "Process")
        }
    }

    Require-Command "cl.exe" "Visual Studio was found, but its x64 C++ environment could not be initialized."
    Write-Host "Visual Studio x64 C++ environment was loaded for this build process only."
}

$repoPath = $PSScriptRoot
$repo = $repoPath.Replace('\', '/')
$buildDir = "$repo/build"
$pythonDir = "$repo/python"
$installDir = "$pythonDir/ctranslate2"
if ($Python -match '^\d+\.\d+$') {
    Require-Command "py.exe" "Install the Python launcher, or pass -Python with the full path to python.exe."
    $Python = (& py.exe "-$Python" -c "import sys; print(sys.executable)" | Out-String).Trim()
    Assert-NativeCommand "Locating Python via the py launcher"
}
Require-Command $Python "Install a supported 64-bit Python (3.9 or newer), or pass -Python."
$pyTag = (& $Python -c "import sys; print('%d%d' % sys.version_info[:2])" | Out-String).Trim()
Assert-NativeCommand "Python version detection"
# One build venv per Python version, so wheels for several versions can coexist.
$venvDir = "$repoPath/.venv-build-cp$pyTag"
$venvPython = "$venvDir/Scripts/python.exe"

Write-Step "Checking build environment"
if (-not [Environment]::Is64BitOperatingSystem) {
    throw "A 64-bit Windows installation is required."
}

Import-VisualStudioEnvironment
Require-Command "cmake.exe" "Install CMake and add it to PATH."
Require-Command "nvcc.exe" "Install CUDA Toolkit 12.x or 13.x and add its bin directory to PATH."
Require-Command "git.exe" "Install Git and add it to PATH."

if (-not $env:CUDA_PATH) {
    throw "CUDA_PATH is not set. Install the complete CUDA Toolkit and reopen Developer PowerShell."
}

$cudaPath = $env:CUDA_PATH
$cuda = $cudaPath.Replace('\', '/')
Require-File "$cudaPath/include/cuda.h" "The CUDA development headers are missing."
Require-File "$cudaPath/lib/x64/cudart.lib" "The CUDA development libraries are missing."
# Components a custom CUDA install may leave out; fail early instead of halfway through nvcc.
$cudaComponents = [ordered]@{
    "cuRAND (Libraries > cuRAND)" = @("include/curand_kernel.h")
    "cuBLAS (Libraries > cuBLAS)" = @("include/cublas_v2.h")
}
foreach ($component in $cudaComponents.Keys) {
    foreach ($rel in $cudaComponents[$component]) {
        Require-File "$cudaPath/$rel" "CUDA component $component is not installed. Re-run the CUDA installer, choose Custom, and add it."
    }
}
Require-File "$cudaPath/include/cudnn.h" "Install cuDNN 9.x headers into CUDA_PATH/include."
Require-File "$cudaPath/lib/x64/cudnn.lib" "Install cuDNN 9.x libraries into CUDA_PATH/lib/x64."
# CUDA 13 on Windows keeps its runtime DLLs in bin\x64; CUDA 12 uses bin.
$cudaBinDirs = @("$cudaPath\bin\x64", "$cudaPath\bin") |
    Where-Object { Test-Path -LiteralPath $_ -PathType Container }
$cudnnRuntime = $cudaBinDirs | ForEach-Object { Join-Path $_ "cudnn64_9.dll" } |
    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $cudnnRuntime) {
    throw "cudnn64_9.dll was not found in CUDA_PATH/bin or CUDA_PATH/bin/x64. Install the cuDNN 9.x runtime that matches this CUDA major version."
}

foreach ($dir in $cudaBinDirs) {
    if (($env:PATH -split ';') -notcontains $dir) {
        $env:PATH = "$dir;$env:PATH"
    }
}

$cudaVersionLine = Select-String -LiteralPath "$cudaPath/include/cuda.h" -Pattern '^#define CUDA_VERSION (\d+)' |
    Select-Object -First 1
if (-not $cudaVersionLine) {
    throw "Could not read CUDA_VERSION from $cudaPath/include/cuda.h."
}
$cudaVersionNumber = [int]$cudaVersionLine.Matches[0].Groups[1].Value
$cudaMajor = [math]::Floor($cudaVersionNumber / 1000)
$cudaMinor = ($cudaVersionNumber % 1000) / 10
if ($CudaArch -eq "Common" -and $cudaMajor -ge 13) {
    # CMake's "Common" list still contains architectures that nvcc 13 rejects.
    # 7.5 Turing, 8.0 A100, 8.6 RTX 30, 8.9 RTX 40, 9.0 H100, 12.0 RTX 50 (+PTX for newer GPUs).
    $CudaArch = "7.5;8.0;8.6;8.9;9.0;12.0+PTX"
}

Write-Host "Repository : $repoPath"
Write-Host "CUDA       : $cudaPath (version $cudaMajor.$cudaMinor)"
Write-Host "cuDNN      : $cudnnRuntime"
Write-Host "Python     : $Python (cp$pyTag)"
Write-Host "Architecture: $CudaArch"
Write-Host "Parallelism : $Jobs"

$submoduleMarkers = @(
    "$repoPath/third_party/cxxopts/include/cxxopts.hpp",
    "$repoPath/third_party/thrust/thrust/version.h",
    "$repoPath/third_party/cutlass/include/cutlass/cutlass.h",
    "$repoPath/third_party/spdlog/include/spdlog/spdlog.h",
    "$repoPath/third_party/ruy/CMakeLists.txt",
    "$repoPath/third_party/ruy/third_party/cpuinfo/CMakeLists.txt"
)
if ($submoduleMarkers | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) }) {
    Write-Step "Initializing Git submodules"
    & git.exe -C $repoPath submodule update --init --recursive --jobs $Jobs
    Assert-NativeCommand "Git submodule initialization"
}
else {
    Write-Host "Git submodules are already initialized; skipping download."
}

if (-not (Test-Path -LiteralPath $venvPython -PathType Leaf)) {
    Write-Step "Creating the Python build environment"
    & $Python -m venv $venvDir
    Assert-NativeCommand "Python virtual environment creation"
}

# Windows PowerShell 5.1 turns any native stderr output into a terminating error
# when $ErrorActionPreference is "Stop" (even with 2>$null). The probe below fails
# by design on a fresh venv, and pip writes notices to stderr, so relax it here and
# rely on $LASTEXITCODE instead.
$savedErrorAction = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    & $venvPython -c "import pybind11, setuptools, wheel; assert pybind11.__version__ == '2.11.1'" 2>$null
    $buildRequirementsOk = ($LASTEXITCODE -eq 0)
    if (-not $buildRequirementsOk) {
        Write-Step "Installing Python build requirements"
        & $venvPython -m pip install -r "$pythonDir/install_requirements.txt"
    }
}
finally {
    $ErrorActionPreference = $savedErrorAction
}
if (-not $buildRequirementsOk) {
    Assert-NativeCommand "Python requirement installation"
}
else {
    Write-Host "Python build requirements are already installed; skipping installation."
}

# FindCUDA's cuda_select_nvcc_arch_flags (select_compute_arch.cmake) in older CMake
# only accepts single-digit major versions, so "12.0" fails with
# "Unknown CUDA Architecture Name". Pass architectures >= 10.0 to nvcc directly.
$cmakeArchList = @()
$nvccFlags = @("-Xfatbin=-compress-all")
foreach ($arch in ($CudaArch -split ';' | Where-Object { $_ })) {
    if ($arch -match '^(\d{2,})\.(\d)(\+PTX)?$') {
        $sm = "$($Matches[1])$($Matches[2])"
        $nvccFlags += "-gencode=arch=compute_$sm,code=sm_$sm"
        if ($Matches[3]) {
            $nvccFlags += "-gencode=arch=compute_$sm,code=compute_$sm"
        }
    }
    else {
        $cmakeArchList += $arch
    }
}
if (-not $cmakeArchList) {
    throw "-CudaArch must contain at least one architecture below 10.0 (e.g. 8.6)."
}
$cmakeArchArg = $cmakeArchList -join ';'
$nvccFlagsArg = $nvccFlags -join ';'
Write-Host "CMake arch list: $cmakeArchArg"
Write-Host "Extra NVCC flags: $nvccFlagsArg"

Write-Step "Configuring CMake (the existing cache will be reused)"
$cmakeArgs = @(
    "-S", $repo,
    "-B", $buildDir,
    "-G", "Visual Studio 17 2022",
    "-A", "x64",
    "-DCMAKE_BUILD_TYPE=Release",
    "-DBUILD_SHARED_LIBS=ON",
    "-DBUILD_CLI=OFF",
    "-DBUILD_TESTS=OFF",
    "-DWITH_CUDA=ON",
    "-DWITH_CUDNN=ON",
    "-DCUDA_DYNAMIC_LOADING=ON",
    "-DWITH_MKL=OFF",
    "-DWITH_DNNL=OFF",
    "-DWITH_OPENBLAS=OFF",
    # CPU float32 and int8 GEMM must remain available in the CUDA wheel.
    "-DWITH_RUY=ON",
    "-DOPENMP_RUNTIME=NONE",
    "-DENABLE_CPU_DISPATCH=OFF",
    "-DCUDA_ARCH_LIST=$cmakeArchArg",
    "-DCUDA_NVCC_FLAGS=$nvccFlagsArg",
    "-DCMAKE_POLICY_VERSION_MINIMUM=3.5",
    "-DCUDA_TOOLKIT_ROOT_DIR=$cuda",
    "-DCMAKE_INSTALL_PREFIX=$installDir",
    "-DCMAKE_INSTALL_BINDIR=."
)
& cmake.exe @cmakeArgs
Assert-NativeCommand "CMake configuration"

Write-Step "Building C++ and CUDA targets incrementally"
& cmake.exe --build $buildDir --config Release --parallel $Jobs
Assert-NativeCommand "C++/CUDA build"

Write-Step "Installing CTranslate2 into the Python package"
& cmake.exe --install $buildDir --config Release
Assert-NativeCommand "CMake installation"

$requiredOutputs = @(
    "$installDir/ctranslate2.dll",
    "$installDir/lib/ctranslate2.lib",
    "$installDir/include/ctranslate2/translator.h"
)
$missingOutputs = $requiredOutputs | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) }
if ($missingOutputs) {
    Write-Host ($missingOutputs -join "`n") -ForegroundColor Red
    throw "The CMake installation is incomplete; wheel packaging was stopped."
}

Write-Step "Copying the required cuDNN runtime into the Python package"
Copy-Item -LiteralPath $cudnnRuntime -Destination "$installDir/cudnn64_9.dll" -Force
Require-File "$installDir/cudnn64_9.dll" "The required cuDNN runtime could not be copied into the package."

Write-Step "Building the wheel incrementally"
$env:CTRANSLATE2_ROOT = $installDir
$env:CMAKE_BUILD_PARALLEL_LEVEL = [string]$Jobs

$distDir = "$pythonDir/dist"
if (Test-Path -LiteralPath $distDir) {
    Get-ChildItem -LiteralPath $distDir -Filter "*-cp$pyTag-*.whl" -File | Remove-Item -Force
}

Push-Location $pythonDir
try {
    & $venvPython setup.py bdist_wheel
    Assert-NativeCommand "Wheel build"
}
finally {
    Pop-Location
}

$wheel = Get-ChildItem -LiteralPath $distDir -Filter "*-cp$pyTag-*.whl" -File |
    Sort-Object LastWriteTime -Descending |
    Select-Object -First 1
if (-not $wheel) {
    throw "No wheel was generated in $distDir."
}

Write-Step "Verifying wheel contents"
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead($wheel.FullName)
try {
    $entries = @($archive.Entries | ForEach-Object { $_.FullName })
}
finally {
    $archive.Dispose()
}

$extensionEntry = $entries | Where-Object { $_ -match '^ctranslate2/_ext.*\.pyd$' } | Select-Object -First 1
$runtimeEntry = $entries | Where-Object { $_ -eq 'ctranslate2/ctranslate2.dll' } | Select-Object -First 1
$cudnnEntry = $entries | Where-Object { $_ -eq 'ctranslate2/cudnn64_9.dll' } | Select-Object -First 1
if (-not $extensionEntry) {
    throw "The wheel is incomplete: ctranslate2/_ext*.pyd is missing."
}
if (-not $runtimeEntry) {
    throw "The wheel is incomplete: ctranslate2/ctranslate2.dll is missing."
}
if (-not $cudnnEntry) {
    throw "The wheel is incomplete: cudnn64_9.dll is missing."
}

Write-Step "Checking runtime DLL dependencies"
$runtimeCheck = @"
import ctypes
import os

handles = []
for sub in (("bin", "x64"), ("bin",)):
    cuda_bin = os.path.join(os.environ["CUDA_PATH"], *sub)
    if os.path.isdir(cuda_bin):
        handles.append(os.add_dll_directory(cuda_bin))
ctypes.CDLL(r"$installDir/ctranslate2.dll")
print("ctranslate2.dll and its direct dependencies loaded successfully")
"@
# Run from a file: Windows PowerShell 5.1 strips embedded double quotes from
# native-command arguments, which breaks multi-line "python -c" code.
$runtimeCheckFile = Join-Path ([IO.Path]::GetTempPath()) "ct2_runtime_check_$PID.py"
[IO.File]::WriteAllText($runtimeCheckFile, $runtimeCheck, (New-Object Text.UTF8Encoding($false)))
try {
    & $venvPython $runtimeCheckFile
    Assert-NativeCommand "Runtime DLL dependency check"
}
finally {
    Remove-Item -LiteralPath $runtimeCheckFile -Force -ErrorAction SilentlyContinue
}

Write-Host "`nBuild completed successfully." -ForegroundColor Green
Write-Host "Wheel: $($wheel.FullName)"
Write-Host ("Size : {0:N2} MB" -f ($wheel.Length / 1MB))
Write-Host "Found: $extensionEntry"
Write-Host "Found: $runtimeEntry"
Write-Host "Found: $cudnnEntry"
Write-Host "Existing object files were preserved; unchanged sources will not be recompiled."

# This script compiles the HIP (AMD GPU) backend of mumax3 for Windows and
# packs it with the ROCm runtime it loads.

param ( # Optional arguments. Example usage: ./deploy_windows_hip.ps1 -ROCM_PATH C:\rocm
    [String]$ROCM_PATH, # The ROCm root. Default: the ROCm Python SDK of the active Python environment (rocm-sdk path --root).
    [switch]$REGENERATE, # Recompile the kernel images with this ROCm instead of using the committed ones.
    [String]$ROCM_EXTRA_LICENSES = $env:ROCM_EXTRA_LICENSES # A directory with one folder of license texts per bundled library the ROCm root may ship none for (see the license files below). Default: the environment variable of the same name.
)

$ErrorActionPreference = "Stop"

# Native tools do not stop the script on failure; check their exit code.
function Invoke-Native {
    $cmd = $args[0]
    $rest = @($args | Select-Object -Skip 1)
    & $cmd @rest
    if ($LASTEXITCODE -ne 0) { throw "$cmd failed with exit code $LASTEXITCODE" }
}

# Needs Go, MinGW-w64 gcc (for cgo) and its gendef, dlltool and objdump on PATH,
# and a ROCm root with the device code of every GPU architecture, e.g.
#   pip install --index-url https://stable.repo.amd.com/rocm/whl-next/ "rocm[libraries,devel,device-all]==<version>"
if (-not $ROCM_PATH) { $ROCM_PATH = Invoke-Native rocm-sdk path --root }
$ROCM = (Resolve-Path $ROCM_PATH).Path
$ROCM_VERSION = [Version]::Parse((Get-Content "$ROCM/.info/version").Trim())
$ROCM_VERSION_STR = "$($ROCM_VERSION.Major).$($ROCM_VERSION.Minor)"
Write-Output "Using ROCm $ROCM_VERSION_STR at $ROCM"

# Release version: the mumax3 version, the ROCm it bundles and the revision of
# the AMD port (AMD_REVISION, raised by a fix release).
$AMD_REVISION = (Get-Content "AMD_REVISION").Trim()
$VERSION = "3.12+rocm$ROCM_VERSION_STR.amd$AMD_REVISION"

# The final location of executables and libraries ready to be shipped to the user.
$builddir = "build/mumax${VERSION}_windows"
# Executables and DLLs go in bin, as in the ROCm root (see .kpack below).
$exedir = "${builddir}/bin"

# The ROCm SDK ships no MinGW import libraries; make them from the DLLs.
$implibs = "build/implib_rocm$ROCM_VERSION_STR"
New-Item -ItemType "directory" -Force $implibs | Out-Null
foreach ($lib in "amdhip64", "hipfft", "hiprand") {
    $dll = Get-ChildItem "$ROCM/bin/${lib}*.dll" | Where-Object { $_.BaseName -match "^${lib}(_\d+)?$" } | Select-Object -First 1
    if (-not $dll) { throw "No ${lib} DLL in $ROCM/bin" }
    Push-Location $implibs
        Invoke-Native gendef $dll.FullName
        Invoke-Native dlltool -d "$($dll.BaseName).def" -l "lib${lib}.dll.a"
    Pop-Location
}
$env:CGO_CFLAGS = "-I `"$ROCM/include`" -D__HIP_PLATFORM_AMD__ -w"
$env:CGO_LDFLAGS = "-L `"$((Resolve-Path $implibs).Path)`""

if ($REGENERATE) {
    # Same flags as BACKEND=hip in ../cuda/Makefile
    $HIPCC = "$ROCM/bin/hipcc.exe"
    Set-Location ../cuda
        Invoke-Native go build .\cuda2go.go
        foreach ($cudafile in Get-ChildItem -Filter "*.cu") {
            $kernelname = $cudafile.BaseName
            Invoke-Native $HIPCC -O3 -Wall -Werror -Wno-bitwise-instead-of-logical --genco -include hip/hip_runtime.h -I. `
                --offload-arch=amdgcnspirv $cudafile.Name -o "${kernelname}.co"
            Invoke-Native .\cuda2go -backend=hip $cudafile.Name
            Invoke-Native gofmt -w -s "${kernelname}_wrapper_hip.go"
        }
    Set-Location ../deploy
}

# Compile all mumax3 packages and executables. Determine the commit hash and pass it along.
$COMMIT_HASH = $null
try { $COMMIT_HASH = git rev-parse --short HEAD 2>$null } catch {}
if ($LASTEXITCODE -ne 0 -or -not $COMMIT_HASH) {
    $COMMIT_HASH = "unknown"
    Write-Host "Warning: Could not determine Git commit hash. Using 'unknown'."
}
Invoke-Native go install -tags hip -ldflags "-X main.commitHash=$COMMIT_HASH" -v "github.com/mumax/3/..."

# Where go install put the executables
$bindir = Invoke-Native go env GOBIN
if (-not $bindir) { $bindir = Join-Path (Invoke-Native go env GOPATH) "bin" }

Remove-Item -ErrorAction Ignore -Recurse ${builddir}
Remove-Item -ErrorAction Ignore "${builddir}.zip"
New-Item -ItemType "directory" ${exedir} | Out-Null
foreach ($exe in "mumax3.exe", "mumax3-convert.exe", "mumax3-server.exe") {
    Copy-Item "$bindir/$exe" -Destination ${exedir}
}
Copy-Item ../LICENSE -Destination ${builddir}

# The ROCm DLLs go next to the executables: the display driver's amdhip64 cannot
# finalize the generic kernel images. Start from what mumax3.exe imports, add
# what is loaded at run time (amd_comgr, the hiprtc builtins, rocFFT's kernel
# compiler), then follow their imports.
function Get-Imports($bin) {
    $dump = Invoke-Native objdump -p $bin
    $dump | Select-String "DLL Name: (.*)" | ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() }
}
$queue = New-Object System.Collections.Queue
$queue.Enqueue((Get-Item "${exedir}/mumax3.exe").FullName)
foreach ($pattern in "amd_comgr*.dll", "hiprtc-builtins*.dll", "rocfft_rtc_helper.exe") {
    foreach ($f in Get-ChildItem "$ROCM/bin/$pattern") {
        Copy-Item $f.FullName -Destination ${exedir}
        $queue.Enqueue((Get-Item "${exedir}/$($f.Name)").FullName)
    }
}
if (-not (Get-ChildItem "${exedir}/amd_comgr*.dll")) { throw "No amd_comgr DLL in $ROCM/bin" }
while ($queue.Count -gt 0) {
    $bin = $queue.Dequeue()
    foreach ($dll in Get-Imports $bin) {
        if ((Test-Path "$ROCM/bin/$dll") -and -not (Test-Path "${exedir}/$dll")) {
            Copy-Item "$ROCM/bin/$dll" -Destination ${exedir}
            $queue.Enqueue((Get-Item "${exedir}/$dll").FullName)
        }
    }
}

# Make sure nothing outside the archive is needed: every DLL a bundled file
# imports is bundled or part of Windows.
$missing = @()
foreach ($bin in Get-ChildItem "${exedir}/*" -Include "*.exe", "*.dll") {
    foreach ($dll in Get-Imports $bin.FullName) {
        if ((Test-Path "${exedir}/$dll") -or $dll -match "^(api|ext)-ms-" -or
            (Test-Path "$env:SystemRoot/System32/$dll")) { continue }
        $missing += "$($bin.Name) -> $dll"
    }
}
if ($missing) { throw "DLLs not found:`n$($missing -join "`n")" }

# rocFFT and rocRAND look up their device code in ../.kpack relative to the DLL
# (newer ROCm also in .kpack), so it goes beside bin as in the ROCm root.
New-Item -ItemType "directory" "${builddir}/.kpack" | Out-Null
foreach ($dir in "$ROCM/.kpack", "$ROCM/../_rocm_sdk_libraries/.kpack") {
    if (Test-Path $dir) {
        Copy-Item "$dir/fft_lib_*.kpack", "$dir/rand_lib_*.kpack" -Destination "${builddir}/.kpack"
    }
}
$archs = Get-ChildItem "${builddir}/.kpack/rand_lib_*.kpack" | ForEach-Object { $_.BaseName -replace "^rand_lib_", "" }
if (-not $archs) { throw "No rocFFT/rocRAND device code found in $ROCM" }
Write-Output "GPU architectures: $($archs -join ' ')"

# License files of the bundled ROCm components
New-Item -ItemType "directory" "${builddir}/licenses" | Out-Null
foreach ($c in "hip", "rocr", "amd_comgr", "hipfft", "rocfft", "hiprand", "rocrand", "rocprofiler-register", "rocm-core") {
    if (Test-Path "$ROCM/share/doc/$c") {
        Copy-Item -Recurse "$ROCM/share/doc/$c" -Destination "${builddir}/licenses"
    } else {
        Write-Host "Warning: no license files for $c in $ROCM/share/doc"
    }
}
if (Test-Path "$ROCM/share/doc/NOTICES.txt") {
    Copy-Item "$ROCM/share/doc/NOTICES.txt" -Destination "${builddir}/licenses"
} else {
    Write-Host "Warning: no NOTICES.txt in $ROCM/share/doc"
}
# For each folder <name> in ROCM_EXTRA_LICENSES, licenses/<name> is a copy of
# the ROCm root's share/doc/<name>, else of its lib/rocm_sysdeps/share/doc/<name>,
# when one of them exists, and of the folder from ROCM_EXTRA_LICENSES otherwise.
# A name licenses/ already holds is never overwritten.
if ($ROCM_EXTRA_LICENSES) {
    if (-not (Test-Path -LiteralPath $ROCM_EXTRA_LICENSES -PathType Container)) {
        throw "ROCM_EXTRA_LICENSES: $ROCM_EXTRA_LICENSES is not a directory"
    }
    foreach ($dir in Get-ChildItem -LiteralPath $ROCM_EXTRA_LICENSES -Directory) {
        $c = $dir.Name
        if (Test-Path -LiteralPath "${builddir}/licenses/$c") { continue }
        $src = $dir.FullName
        foreach ($sdk in "$ROCM/share/doc/$c", "$ROCM/lib/rocm_sysdeps/share/doc/$c") {
            if (Test-Path -LiteralPath $sdk -PathType Container) {
                $src = $sdk
                break
            }
        }
        Copy-Item -LiteralPath $src -Destination "${builddir}/licenses/$c" -Recurse
    }
}

# Finally, put everything in a single archive
Compress-Archive -Path ${builddir}/* -DestinationPath "${builddir}.zip"

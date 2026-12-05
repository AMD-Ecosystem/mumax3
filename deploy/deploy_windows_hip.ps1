# This script compiles the HIP (AMD GPU) backend of mumax3 for Windows and
# packs it with the ROCm runtime it loads.

param ( # Optional arguments. Example usage: ./deploy_windows_hip.ps1 -ROCM_PATH C:\rocm
    [String]$ROCM_PATH, # The ROCm root. Default: the ROCm Python SDK of the active Python environment (rocm-sdk path --root).
    [switch]$REGENERATE # Recompile the kernel images with this ROCm instead of using the committed ones.
)

# Needs Go, MinGW-w64 gcc (for cgo) and its gendef, dlltool and objdump on PATH,
# and a ROCm root with the device code of every GPU architecture, e.g.
#   pip install --index-url https://stable.repo.amd.com/rocm/whl-next/ "rocm[libraries,devel,device-all]==<version>"
if (-not $ROCM_PATH) { $ROCM_PATH = (rocm-sdk path --root) }
$ROCM = (Resolve-Path $ROCM_PATH).Path
$ROCM_VERSION = [Version]::Parse((Get-Content "$ROCM/.info/version").Trim())
$ROCM_VERSION_STR = "$($ROCM_VERSION.Major).$($ROCM_VERSION.Minor)"
Write-Output "Using ROCm $ROCM_VERSION_STR at $ROCM"

# The final location of executables and libraries ready to be shipped to the user.
$builddir = "build/mumax3.12_windows_rocm$ROCM_VERSION_STR"

# The ROCm SDK ships no MinGW import libraries; make them from the DLLs.
$implibs = "build/implib_rocm$ROCM_VERSION_STR"
New-Item -ItemType "directory" -Force $implibs | Out-Null
foreach ($lib in "amdhip64", "hipfft", "hiprand") {
    $dll = Get-ChildItem "$ROCM/bin/${lib}*.dll" | Where-Object { $_.BaseName -match "^${lib}(_\d+)?$" } | Select-Object -First 1
    Push-Location $implibs
        gendef $dll.FullName
        dlltool -d "$($dll.BaseName).def" -l "lib${lib}.dll.a"
    Pop-Location
}
$env:CGO_CFLAGS = "-I `"$ROCM/include`" -D__HIP_PLATFORM_AMD__ -w"
$env:CGO_LDFLAGS = "-L `"$((Resolve-Path $implibs).Path)`""

if ($REGENERATE) {
    # Same flags as BACKEND=hip in ../cuda/Makefile
    $HIPCC = "$ROCM/bin/hipcc.exe"
    Set-Location ../cuda
        go build .\cuda2go.go
        foreach ($cudafile in Get-ChildItem -Filter "*.cu") {
            $kernelname = $cudafile.BaseName
            & $HIPCC -O3 -Wall -Werror -Wno-bitwise-instead-of-logical --genco -include hip/hip_runtime.h -I. `
                --offload-arch=amdgcnspirv $cudafile.Name -o "${kernelname}.co"
            if ($LASTEXITCODE -ne 0) { exit 1 }
            & .\cuda2go -backend=hip $cudafile.Name
            gofmt -w -s "${kernelname}_wrapper_hip.go"
        }
    Set-Location ../deploy
}

# Compile all mumax3 packages and executables. Determine the commit hash and pass it along.
$COMMIT_HASH = git rev-parse --short HEAD 2>$null
if (-not $COMMIT_HASH) {
    $COMMIT_HASH = "unknown"
    Write-Host "Warning: Could not determine Git commit hash. Using 'unknown'."
}
go install -tags hip -ldflags "-X main.commitHash=$COMMIT_HASH" -v "github.com/mumax/3/..."
if ($LASTEXITCODE -ne 0) { exit 1 }

Remove-Item -ErrorAction Ignore -Recurse ${builddir}
Remove-Item -ErrorAction Ignore "${builddir}.zip"
New-Item -ItemType "directory" ${builddir} | Out-Null
Copy-Item ${env:GOPATH}/bin/mumax3.exe -Destination ${builddir}
Copy-Item ${env:GOPATH}/bin/mumax3-convert.exe -Destination ${builddir}
Copy-Item ${env:GOPATH}/bin/mumax3-server.exe -Destination ${builddir}
Copy-Item ../LICENSE -Destination ${builddir}

# The ROCm DLLs go next to the executables: the display driver's amdhip64 cannot
# finalize the generic kernel images. Start from what mumax3.exe imports, add
# what is loaded at run time (amd_comgr, the hiprtc builtins, rocFFT's kernel
# compiler), then follow their imports.
$queue = New-Object System.Collections.Queue
$queue.Enqueue((Get-Item "${builddir}/mumax3.exe").FullName)
foreach ($pattern in "amd_comgr*.dll", "hiprtc-builtins*.dll", "rocfft_rtc_helper.exe") {
    foreach ($f in Get-ChildItem -ErrorAction Ignore "$ROCM/bin/$pattern") {
        Copy-Item $f.FullName -Destination ${builddir}
        $queue.Enqueue((Get-Item "${builddir}/$($f.Name)").FullName)
    }
}
while ($queue.Count -gt 0) {
    $bin = $queue.Dequeue()
    foreach ($dll in (objdump -p $bin | Select-String "DLL Name: (.*)" | ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() })) {
        if ((Test-Path "$ROCM/bin/$dll") -and -not (Test-Path "${builddir}/$dll")) {
            Copy-Item "$ROCM/bin/$dll" -Destination ${builddir}
            $queue.Enqueue((Get-Item "${builddir}/$dll").FullName)
        }
    }
}

# rocFFT and rocRAND look up their device code in .kpack next to the DLL.
New-Item -ItemType "directory" "${builddir}/.kpack" | Out-Null
foreach ($dir in "$ROCM/.kpack", "$ROCM/../_rocm_sdk_libraries/.kpack") {
    Copy-Item -ErrorAction Ignore "$dir/fft_lib_*.kpack", "$dir/rand_lib_*.kpack" -Destination "${builddir}/.kpack"
}

# License files of the bundled ROCm components
New-Item -ItemType "directory" "${builddir}/licenses" | Out-Null
foreach ($c in "hip", "rocr", "amd_comgr", "hipfft", "rocfft", "hiprand", "rocrand", "rocprofiler-register", "rocm-core") {
    if (Test-Path "$ROCM/share/doc/$c") {
        Copy-Item -Recurse "$ROCM/share/doc/$c" -Destination "${builddir}/licenses"
    } else {
        Write-Host "Warning: no license files for $c in $ROCM/share/doc"
    }
}
Copy-Item -ErrorAction Ignore "$ROCM/share/doc/NOTICES.txt" -Destination "${builddir}/licenses"

# Finally, put everything in a single archive
Compress-Archive -Path ${builddir}/* -DestinationPath "${builddir}.zip"

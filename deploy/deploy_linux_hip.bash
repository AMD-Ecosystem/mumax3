#!/bin/bash

# Builds the Linux release archive of the HIP (AMD GPU) backend.
# Optional argument: the ROCm root. Default: the ROCm Python SDK of the active
# Python environment (rocm-sdk path --root), else /opt/rocm.
# Example usage: ./deploy_linux_hip.bash /opt/rocm
#                REGENERATE=1 ./deploy_linux_hip.bash
#                ROCM_EXTRA_LICENSES=/path/to/licenses ./deploy_linux_hip.bash
#
# The archive bundles the ROCm user-space runtime mumax3 loads, so it needs only
# the amdgpu kernel driver on the target machine. Device code of rocFFT and
# rocRAND is bundled for every GPU architecture present in the ROCm root; with
# the ROCm Python SDK, install all of them with
#   pip install --index-url https://stable.repo.amd.com/rocm/whl-next/ "rocm[libraries,devel,device-all]==<version>"
#
# ROCM_EXTRA_LICENSES optionally names a directory with one folder of license
# texts per bundled library the ROCm root may ship none for. For each folder
# <name> in it, licenses/<name> in the archive is a copy of the ROCm root's
# share/doc/<name>, else of its lib/rocm_sysdeps/share/doc/<name>, when one of
# them exists, and of the folder from ROCM_EXTRA_LICENSES otherwise. A name
# licenses/ already holds is never overwritten.
set -e

ROCM=${1:-${ROCM_PATH:-$(rocm-sdk path --root 2>/dev/null || echo /opt/rocm)}}
ROCM=$(realpath "$ROCM")
HIPCC=$ROCM/bin/hipcc
ROCMVERSION=$(cut -d. -f1,2 "$ROCM/.info/version")
echo "[INFO] ROCm root: $ROCM (ROCm $ROCMVERSION)"

# Release version: the mumax3 version, the ROCm it bundles and the revision of
# the AMD port (AMD_REVISION, raised by a fix release).
VERSION=3.12+rocm${ROCMVERSION}.amd$(cat AMD_REVISION)

# The final location of the mumax3 executables and libs
MUMAX3UNAME=mumax${VERSION}_linux
BUILDDIR=./build/${MUMAX3UNAME}
rm -rf $BUILDDIR
mkdir -p $BUILDDIR

# The path for shared libraries (relative to the build directory)
RPATH=lib
mkdir -p $BUILDDIR/$RPATH

export CGO_CFLAGS="-I${ROCM}/include -D__HIP_PLATFORM_AMD__"
export CGO_LDFLAGS="-L${ROCM}/lib -Wl,-rpath -Wl,\$ORIGIN/$RPATH"

# The committed kernel images are used as they are (README.md names the ROCm
# that built them). REGENERATE=1 rebuilds them with this ROCm instead.
if [ -n "$REGENERATE" ]; then
    (cd ../cuda && rm -f *_wrapper_hip.go && make wrappers BACKEND=hip HIPCC=$HIPCC) || exit 1
fi

COMMIT_HASH=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
go install -tags hip -ldflags "-X main.commitHash=$COMMIT_HASH" github.com/mumax/3/... || exit 1

BINDIR=$(go env GOBIN)
[ -n "$BINDIR" ] || BINDIR=$(go env GOPATH)/bin
cp $BINDIR/mumax3 $BUILDDIR
cp $BINDIR/mumax3-convert $BUILDDIR
cp $BINDIR/mumax3-server $BUILDDIR
cp ../LICENSE $BUILDDIR

# Copy every ROCm library the executable or rocFFT's kernel compiler loads,
# keeping its place below $ROCM/lib: the libraries find each other (and
# lib/rocm_sysdeps/lib) through their own $ORIGIN-relative RUNPATH.
bundle() {
    local f=${1#$ROCM/lib/}
    mkdir -p $BUILDDIR/$RPATH/$(dirname $f)
    cp -L $1 $BUILDDIR/$RPATH/$f
}
HELPER=$(cd $ROCM/lib && ls rocfft/*/rocfft_rtc_helper)
bundle $ROCM/lib/$HELPER
for lib in $( (LD_LIBRARY_PATH=$ROCM/lib ldd $BINDIR/mumax3; ldd $ROCM/lib/$HELPER) | awk '{print $3}' | grep "^$ROCM/lib/" | sort -u ); do
    bundle $lib
done

# rocFFT and rocRAND look up their device code in ../.kpack relative to the
# library (newer ROCm also in .kpack), so it goes beside lib/ as in the ROCm root.
mkdir -p $BUILDDIR/.kpack
for dir in $ROCM/.kpack $ROCM/../_rocm_sdk_libraries/.kpack; do
    [ -d $dir ] && cp $dir/fft_lib_*.kpack $dir/rand_lib_*.kpack $BUILDDIR/.kpack/ 2>/dev/null || true
done
ARCHS=$(ls $BUILDDIR/.kpack | sed -n 's/^rand_lib_\(.*\)\.kpack$/\1/p' | tr '\n' ' ')
[ -n "$ARCHS" ] || { echo "[ERROR] no rocFFT/rocRAND device code found in $ROCM"; exit 1; }
echo "[INFO] GPU architectures: $ARCHS"

# Make sure nothing outside the archive is needed
if LD_LIBRARY_PATH= ldd $BUILDDIR/mumax3 $BUILDDIR/$RPATH/$HELPER | grep "not found"; then
    exit 1
fi

# License files of the bundled ROCm components
mkdir -p $BUILDDIR/licenses
for c in hip rocr amd_comgr hipfft rocfft hiprand rocrand rocprofiler-register rocm-core; do
    cp -r $ROCM/share/doc/$c $BUILDDIR/licenses/
done
cp $ROCM/share/doc/NOTICES.txt $BUILDDIR/licenses/
if [ -n "$ROCM_EXTRA_LICENSES" ]; then
    [ -d "$ROCM_EXTRA_LICENSES" ] || { echo "[ERROR] ROCM_EXTRA_LICENSES: $ROCM_EXTRA_LICENSES is not a directory"; exit 1; }
    for dir in "$ROCM_EXTRA_LICENSES"/*/; do
        c=$(basename "$dir")
        [ -d "$dir" ] && [ ! -e $BUILDDIR/licenses/$c ] || continue
        for sdk in $ROCM/share/doc/$c $ROCM/lib/rocm_sysdeps/share/doc/$c; do
            if [ -d $sdk ]; then
                dir=$sdk
                break
            fi
        done
        cp -R "$dir" $BUILDDIR/licenses/$c
    done
fi

(cd build && tar -czf ${MUMAX3UNAME}.tar.gz ${MUMAX3UNAME})

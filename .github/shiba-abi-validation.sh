#!/usr/bin/env bash
set -euo pipefail
REPO="$GITHUB_WORKSPACE"
WORK="$RUNNER_TEMP/shiba-abi"
mkdir -p "$WORK"/{bin,artifacts,channel,pkgs}
test "$(uname -m)" = "$EXPECTED_MACHINE"
uname -a | tee "$WORK/artifacts/architecture.txt"
export MAMBA_ROOT_PREFIX="$WORK/mamba"
export MAMBA_USE_SHARDED_REPODATA=false
export CONDA_PKGS_DIRS="$WORK/pkgs"
export CONDA_ENVS_PATH="$WORK/envs"
export CONDA_CHANNEL_PRIORITY=strict
export CONDA_SOLVER=libmamba
export CONDA_ALWAYS_YES=true
export CPU_COUNT=2
export CARGO_HOME="$WORK/cargo"
export PYTHONNOUSERSITE=1
export OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1
curl -fsSL --retry 3 "https://micro.mamba.pm/api/micromamba/$TARGET_SUBDIR/latest" | tar -xj -C "$WORK" bin/micromamba
"$WORK/bin/micromamba" create -y -p "$WORK/tools" --override-channels --strict-channel-priority -c conda-forge python=3.12 conda-build conda-index conda-libmamba-solver git 2>&1 | tee "$WORK/artifacts/bootstrap.log"
export PATH="$WORK/tools/bin:$PATH"
conda --version
conda-build --version
mkdir -p "$WORK/channel/$TARGET_SUBDIR" "$WORK/channel/noarch"
conda index "$WORK/channel"
if [[ "$TARGET_SUBDIR" == linux-* ]]; then
    cat > "$WORK/variants.yaml" <<'YAML'
c_compiler:
  - gcc
cxx_compiler:
  - gxx
c_compiler_version:
  - '14'
cxx_compiler_version:
  - '14'
c_stdlib:
  - sysroot
c_stdlib_version:
  - '2.17'
rust_compiler:
  - rust
channel_sources:
  - conda-forge,bioconda
channel_targets:
  - local main
YAML
else
    SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
    export CONDA_BUILD_SYSROOT="$SDK_PATH"
    if [[ "$TARGET_SUBDIR" == osx-arm64 ]]; then DEPLOYMENT=11.0; else DEPLOYMENT=10.13; fi
    cat > "$WORK/variants.yaml" <<YAML
c_compiler:
  - clang
cxx_compiler:
  - clangxx
c_compiler_version:
  - '21'
cxx_compiler_version:
  - '21'
c_stdlib:
  - macosx_deployment_target
c_stdlib_version:
  - '$DEPLOYMENT'
CONDA_BUILD_SYSROOT:
  - '$SDK_PATH'
MACOSX_DEPLOYMENT_TARGET:
  - '$DEPLOYMENT'
rust_compiler:
  - rust
channel_sources:
  - conda-forge,bioconda
channel_targets:
  - local main
YAML
fi
cp "$WORK/variants.yaml" "$WORK/artifacts/"
for package in tosa stringtie shiba; do
    conda-build "$REPO/recipes/$package" -m "$WORK/variants.yaml" --override-channels -c "file://$WORK/channel" -c conda-forge -c bioconda --no-anaconda-upload --croot "$WORK/build/$package" --output-folder "$WORK/channel" 2>&1 | tee "$WORK/artifacts/$package-build.log"
    # The output archives stay in the local channel; remove only this job's temporary build workspace.
    rm -rf "$WORK/build/$package"
done
find "$WORK/channel" -name '*.conda' -print
conda create -y -p "$WORK/installed" --override-channels -c "file://$WORK/channel" -c conda-forge -c bioconda 'shiba=1.0.0=*_2' 'tosa=1.0.0=*_2' 'stringtie=3.0.3=*_1' 2>&1 | tee "$WORK/artifacts/install.log"
conda list -p "$WORK/installed" --json > "$WORK/artifacts/installed-packages.json"
export PATH="$WORK/installed/bin:$PATH"
export SHIBA_INSTALLED_ROOT="$WORK/installed/share/shiba-1.0.0-2"
export R_LIBS_USER="$WORK/empty-r-libs"
mkdir -p "$R_LIBS_USER"
export TMPDIR="$WORK/test-tmp"
mkdir -p "$TMPDIR" "$WORK/source" "$WORK/test-harness"
curl -fsSL --retry 3 https://github.com/Sika-Zheng-Lab/Shiba/archive/refs/tags/v1.0.0.tar.gz -o "$WORK/source/shiba.tar.gz"
python - "$WORK" <<'PY'
import hashlib,pathlib,sys,tarfile
p=pathlib.Path(sys.argv[1])
a=p/'source/shiba.tar.gz'
assert hashlib.sha256(a.read_bytes()).hexdigest()=='098b5c6a63501f8020b8fe266fb0d76a1e0601dea1dfd3cf466226cb567479ec'
with tarfile.open(a) as f: f.extractall(p/'source',filter='data')
s=p/'source/Shiba-1.0.0/test'
for n in ('make_sc_tosa_fixture.py','test_sc_tosa_integration.py','release_smoke.py'):
    x=(s/n).read_text().replace('ROOT = Path(__file__).resolve().parent.parent','ROOT = Path(os.environ["SHIBA_INSTALLED_ROOT"]).resolve()').replace('ROOT = Path(__file__).resolve().parents[1]','ROOT = Path(os.environ["SHIBA_INSTALLED_ROOT"]).resolve()').replace('sys.path.insert(0, str(ROOT / "test"))','sys.path.insert(0, str(Path(__file__).resolve().parent))')
    (p/'test-harness'/n).write_text(x)
PY
tosa --version
stringtie --version
samtools --version
# On every platform, exercise the installed package with the original project's test cases.
# Keep the default multiprocessing semantics (do not force fork on macOS).
python "$WORK/test-harness/test_sc_tosa_integration.py" -v 2>&1 | tee "$WORK/artifacts/count-tests.log"
set +e
python "$WORK/test-harness/release_smoke.py" "$WORK/smoke" 2>&1 | tee "$WORK/artifacts/workflows.log"
SMOKE_STATUS=${PIPESTATUS[0]}
set -e
if [[ -f "$WORK/smoke/validation.json" ]]; then cp "$WORK/smoke/validation.json" "$WORK/artifacts/"; fi
if compgen -G "$WORK/smoke/*.log" > /dev/null; then cp "$WORK/smoke/"*.log "$WORK/artifacts/"; fi
exit "$SMOKE_STATUS"

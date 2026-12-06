#!/usr/bin/env bash
# Pre-upload Linux x64 CUDA 13 artifact verification for PolyStrata releases.
#
# Checks:
#   1. strata-poly and strata-vision exist and are executable x86-64 ELF binaries.
#   2. cuobjdump --list-elf confirms all 5 required CUDA SM targets (75, 80, 86, 89, 120).
#   3. readelf -V confirms max GLIBC <= 2.34 and max GLIBCXX <= 3.4.30 (Ubuntu 22.04 / GCC 12).
#   4. readelf -d confirms DT_NEEDED stays within the expected OS + CUDA 13 allowlist, and ldd
#      confirms no unexpected unresolved libraries (runtime-supplied CUDA 13 / driver libs allowed).
#   5. BUILD.json matches terminal/setup.py's get_poly_prebuilt() contract (source, version,
#      archs=[75,80,86,89,120], cuda, src, vision, vision_src, platform, commit, polystrata).
#   6. Optional RUN_SMOKE=1 runs `strata-poly --help` (exit 0 or 2) and `strata-vision --version`
#      (exit 0) using LD_LIBRARY_PATH (e.g. inside the CUDA 13 build container).
#   7. Optional archive path verifies exact tar member list and writes <archive>.sha256.
#
# Usage:
#   bash verify-linux-artifact.sh <stage-dir> [archive-path]

set -euo pipefail

STAGE_DIR="${1:?Usage: verify-linux-artifact.sh <stage-dir> [archive-path]}"
ARCHIVE_PATH="${2:-}"
MAX_GLIBC="${MAX_GLIBC:-2.34}"
MAX_GLIBCXX="${MAX_GLIBCXX:-3.4.30}"
RUN_SMOKE="${RUN_SMOKE:-0}"
EXPECTED_SRC="${EXPECTED_SRC:-}"
EXPECTED_VISION_SRC="${EXPECTED_VISION_SRC:-}"
EXPECTED_TAG="${EXPECTED_TAG:-}"
CUOBJDUMP="${CUOBJDUMP:-$(command -v cuobjdump || true)}"

REQUIRED_ARCHS=(sm_75 sm_80 sm_86 sm_89 sm_120)
REQUIRED_BINS=(strata-poly strata-vision)
ALLOWED_NEEDED_RE='^(libcublas\.so\.13|libcublasLt\.so\.13|libcudart\.so\.13|libcuda\.so\.1|libstdc\+\+\.so\.6|libm\.so\.6|libgcc_s\.so\.1|libc\.so\.6|libpthread\.so\.0|libdl\.so\.2|librt\.so\.1|ld-linux-x86-64\.so\.2)$'
RUNTIME_CUDA_LIBS_RE='lib(cuda\.so\.1|cudart\.so\.13|cublas\.so\.13|cublasLt\.so\.13)'

if [[ -z "${CUOBJDUMP}" || ! -x "${CUOBJDUMP}" ]]; then
  printf 'FAIL: cuobjdump not found (add CUDA bin to PATH or set CUOBJDUMP)\n' >&2
  exit 1
fi

version_le() {
  local actual="$1"
  local limit="$2"
  [[ "$(printf '%s\n%s\n' "${actual}" "${limit}" | sort -V | tail -n 1)" == "${limit}" ]]
}

check_binary() {
  local bin_path="$1"
  if [[ ! -x "${bin_path}" ]]; then
    printf 'FAIL: missing or non-executable binary: %s\n' "${bin_path}" >&2
    exit 1
  fi
  if ! readelf -h "${bin_path}" >/dev/null 2>&1; then
    printf 'FAIL: not a valid ELF binary: %s\n' "${bin_path}" >&2
    exit 1
  fi

  local elf_list
  elf_list="$("${CUOBJDUMP}" --list-elf "${bin_path}")"
  local arch
  for arch in "${REQUIRED_ARCHS[@]}"; do
    if ! grep -q "${arch}" <<< "${elf_list}"; then
      printf 'FAIL: %s missing CUDA architecture %s in cuobjdump --list-elf\n' "${bin_path}" "${arch}" >&2
      exit 1
    fi
  done

  local max_glibc="0.0"
  local ver
  while IFS= read -r ver; do
    [[ -z "${ver}" ]] && continue
    if ! version_le "${ver}" "${MAX_GLIBC}"; then
      printf 'FAIL: %s requires GLIBC_%s > %s\n' "${bin_path}" "${ver}" "${MAX_GLIBC}" >&2
      exit 1
    fi
    if ! version_le "${ver}" "${max_glibc}"; then
      max_glibc="${ver}"
    fi
  done < <(readelf -V "${bin_path}" | grep -oE 'GLIBC_[0-9]+\.[0-9]+(\.[0-9]+)?' | sed 's/^GLIBC_//' | sort -u)

  local max_glibcxx="0.0"
  while IFS= read -r ver; do
    [[ -z "${ver}" ]] && continue
    if ! version_le "${ver}" "${MAX_GLIBCXX}"; then
      printf 'FAIL: %s requires GLIBCXX_%s > %s\n' "${bin_path}" "${ver}" "${MAX_GLIBCXX}" >&2
      exit 1
    fi
    if ! version_le "${ver}" "${max_glibcxx}"; then
      max_glibcxx="${ver}"
    fi
  done < <(readelf -V "${bin_path}" | grep -oE 'GLIBCXX_[0-9]+\.[0-9]+(\.[0-9]+)?' | sed 's/^GLIBCXX_//' | sort -u)

  local needed
  while IFS= read -r needed; do
    [[ -z "${needed}" ]] && continue
    if [[ ! "${needed}" =~ ${ALLOWED_NEEDED_RE} ]]; then
      printf 'FAIL: %s imports unexpected shared library: %s\n' "${bin_path}" "${needed}" >&2
      exit 1
    fi
  done < <(readelf -d "${bin_path}" | sed -n 's/.*(NEEDED).*Shared library: \[\(.*\)\]/\1/p')

  local missing_libs
  missing_libs="$(ldd "${bin_path}" | grep 'not found' | grep -Ev "${RUNTIME_CUDA_LIBS_RE}" || true)"
  if [[ -n "${missing_libs}" ]]; then
    printf 'FAIL: %s has unresolved shared library dependencies:\n%s\n' "${bin_path}" "${missing_libs}" >&2
    exit 1
  fi

  printf 'PASS: %s (archs=%s, max_glibc=%s, max_glibcxx=%s)\n' \
    "${bin_path}" "${REQUIRED_ARCHS[*]}" "${max_glibc}" "${max_glibcxx}"
}

for bin_name in "${REQUIRED_BINS[@]}"; do
  check_binary "${STAGE_DIR}/${bin_name}"
done

if [[ "${RUN_SMOKE}" == "1" ]]; then
  set +e
  "${STAGE_DIR}/strata-poly" --help >/dev/null 2>&1
  poly_rc=$?
  set -e
  if [[ "${poly_rc}" -ne 0 && "${poly_rc}" -ne 2 ]]; then
    printf 'FAIL: strata-poly --help exited with unexpected status %s\n' "${poly_rc}" >&2
    exit 1
  fi
  "${STAGE_DIR}/strata-vision" --version >/dev/null
  printf 'PASS: runtime smoke checks (strata-poly --help rc=%s, strata-vision --version rc=0)\n' "${poly_rc}"
fi

BUILD_JSON="${STAGE_DIR}/BUILD.json"
if [[ ! -f "${BUILD_JSON}" ]]; then
  printf 'FAIL: missing provenance metadata file %s\n' "${BUILD_JSON}" >&2
  exit 1
fi

python3 - "${BUILD_JSON}" "${EXPECTED_SRC}" "${EXPECTED_VISION_SRC}" "${EXPECTED_TAG}" <<'PY'
import json
import re
import sys
from pathlib import Path

doc = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
expected_src, expected_vsrc, expected_tag = sys.argv[2:5]
hex16 = re.compile(r"^[0-9a-f]{16}$")

errors = []
if doc.get("source") != "release":
    errors.append(f"source must be 'release', got {doc.get('source')!r}")
if not isinstance(doc.get("version"), str) or not doc["version"].strip():
    errors.append("missing/empty version")
archs = doc.get("archs")
required_archs = {75, 80, 86, 89, 120}
if not isinstance(archs, list) or not all(isinstance(a, int) and not isinstance(a, bool) for a in archs):
    errors.append(f"archs must be a list of ints, got {archs!r}")
elif not required_archs.issubset(set(archs)):
    errors.append(f"archs missing {sorted(required_archs - set(archs))}")
cuda = doc.get("cuda")
if not isinstance(cuda, str) or not cuda.startswith("13."):
    errors.append(f"cuda must be a '13.x' string, got {cuda!r}")
if doc.get("vision") != "gpu":
    errors.append(f"vision must be 'gpu', got {doc.get('vision')!r}")
if doc.get("platform") != "linux-x64":
    errors.append(f"platform must be 'linux-x64', got {doc.get('platform')!r}")
for field in ("src", "vision_src"):
    val = doc.get(field)
    if not isinstance(val, str) or not hex16.fullmatch(val):
        errors.append(f"{field} must be a 16-hex source_hash, got {val!r}")
if not isinstance(doc.get("commit"), str) or len(doc["commit"]) < 7:
    errors.append(f"commit must be a git SHA, got {doc.get('commit')!r}")
if not isinstance(doc.get("polystrata"), str) or not doc["polystrata"].strip():
    errors.append("missing/empty polystrata release tag")
if expected_src and doc.get("src") != expected_src:
    errors.append(f"src mismatch: {doc.get('src')!r} != {expected_src!r}")
if expected_vsrc and doc.get("vision_src") != expected_vsrc:
    errors.append(f"vision_src mismatch: {doc.get('vision_src')!r} != {expected_vsrc!r}")
if expected_tag and doc.get("polystrata") != expected_tag:
    errors.append(f"polystrata tag mismatch: {doc.get('polystrata')!r} != {expected_tag!r}")

if errors:
    raise SystemExit("FAIL: BUILD.json invalid:\n  - " + "\n  - ".join(errors))
print(
    f"PASS: BUILD.json valid (polystrata={doc['polystrata']}, version={doc['version']}, "
    f"archs={doc['archs']}, src={doc['src']}, vision_src={doc['vision_src']})"
)
PY

if [[ -n "${ARCHIVE_PATH}" ]]; then
  if [[ ! -f "${ARCHIVE_PATH}" ]]; then
    printf 'FAIL: archive not found: %s\n' "${ARCHIVE_PATH}" >&2
    exit 1
  fi
  members="$(tar -tzf "${ARCHIVE_PATH}" | sed 's|^\./||' | sort)"
  expected_members="$(printf 'BUILD.json\nstrata-poly\nstrata-vision')"
  if [[ "${members}" != "${expected_members}" ]]; then
    printf 'FAIL: archive members mismatch.\nExpected:\n%s\nActual:\n%s\n' "${expected_members}" "${members}" >&2
    exit 1
  fi
  archive_dir="$(dirname -- "${ARCHIVE_PATH}")"
  archive_name="$(basename -- "${ARCHIVE_PATH}")"
  (cd -- "${archive_dir}" && sha256sum "${archive_name}") > "${ARCHIVE_PATH}.sha256"
  cat "${ARCHIVE_PATH}.sha256"
fi

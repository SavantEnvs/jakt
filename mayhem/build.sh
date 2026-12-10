#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# Jakt is self-hosted: stage0 is the checked-in generated C++ in bootstrap/stage0/, and stage1 is
# selfhost/*.jakt transpiled by stage0 and compiled by CMake. Two independent build trees, both under
# the gitignored build/ directory:
#
#   build/normal  upstream's own build with its NORMAL flags (stage0 + stage1), installed into
#                 build/normal-install. Its stage1 is the functional-test oracle (mayhem/test.sh), and
#                 its stage0 bootstraps the sanitized tree below.
#   build/fuzz    ONLY stage1 (JAKT_BOOTSTRAP_COMPILER = the normal stage0), compiled with
#                 $SANITIZER_FLAGS $DEBUG_FLAGS, installed into build/fuzz-install. This is the fuzzed
#                 `jakt` binary; every Mayhemfile runs build/fuzz-install/bin/jakt, which finds its
#                 runtime (prelude.jakt, jaktlib/) at ../include/runtime.
#
# No -DCMAKE_C(XX)_COMPILER: CMake takes $CC/$CXX. CMake re-runs are idempotent.
# CMAKE_DISABLE_FIND_PACKAGE_Clang: the base ships a partial clang-19 CMake config (no LLVMConfig), and
# libclang is only used by the optional `import extern` header processor, which stays at `none`.

# SerenityOS AK, pre-fetched at a pinned commit by mayhem/Dockerfile (upstream would git-clone it at an
# unpinned origin/master during configure). SERENITY_SOURCE_DIR is upstream's own override for it.
SERENITY_DIR="$(ls -d /opt/toolchains/deps/serenity-*/src | head -1)"
test -f "$SERENITY_DIR/AK/CMakeLists.txt"

# 1) Normal build (oracle + bootstrap compiler).
cmake -S . -B build/normal -GNinja \
  -DCMAKE_DISABLE_FIND_PACKAGE_Clang=ON \
  -DSERENITY_SOURCE_DIR="$SERENITY_DIR" -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS" \
  -DCMAKE_EXE_LINKER_FLAGS="$COVERAGE_FLAGS" \
  -DCMAKE_INSTALL_PREFIX="$SRC/build/normal-install"
ninja -C build/normal -j"$MAYHEM_JOBS" install

# 2) Sanitized stage1 (the fuzz target). lsan_off.o is linked into the executable.
mkdir -p build/fuzz
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o build/fuzz/lsan_off.o
cmake -S . -B build/fuzz -GNinja \
  -DCMAKE_DISABLE_FIND_PACKAGE_Clang=ON \
  -DSERENITY_SOURCE_DIR="$SERENITY_DIR" -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
  -DJAKT_BOOTSTRAP_COMPILER="$SRC/build/normal/bin/jakt_stage0" \
  -DCMAKE_C_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -O1" \
  -DCMAKE_CXX_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -O1" \
  -DCMAKE_EXE_LINKER_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS $SRC/build/fuzz/lsan_off.o" \
  -DCMAKE_INSTALL_PREFIX="$SRC/build/fuzz-install"
ninja -C build/fuzz -j"$MAYHEM_JOBS" install

test -x build/fuzz-install/bin/jakt
test -x build/normal-install/bin/jakt

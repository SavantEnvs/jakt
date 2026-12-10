#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Upstream's own test suite, exactly as its CI runs it (`jakttest -C clang++`, .github/workflows/ci.yml):
# every tests/ and samples/ file with a `/// Expect:` header (expected stdout, expected stderr, or an
# expected compile error) plus selfhost/main.jakt (the compiler compiling itself). jakttest transpiles
# each with the NORMAL (non-sanitized) build/normal `jakt`, compiles the C++ with clang++ against the
# runtime archives in build/normal/lib, runs the binary and compares its output with the header.
# build.sh built jakttest and the compiler (JAKT_BUILD_TESTING is on by default); this only runs them.
# Files whose header says `- skip` are counted as skipped by jakttest itself.
#
# Excluded (passed to jakttest as an explicit file list without it):
#   tests/typechecker/polymorphism_override_cpp_method.jakt: uses `import extern "<header>.h"` on a C++
#   class, which needs jakt's libclang `import extern` processor (CPP_AUTO_IMPORT_PROCESSOR=clang). The
#   base image's clang-19 CMake config is partial (no LLVMConfig), so build.sh configures with
#   CMAKE_DISABLE_FIND_PACKAGE_Clang=ON and the processor is `none`; the test then fails with
#   "Runtime error: Not implemented" in every build of this image, patched or not.
#
# On top of that, a fixed known-answer check of the formatter (jakttest does not run `jakt -f`) and of
# check-only mode (`jakt -c`).
JAKT="$SRC/build/normal-install/bin/jakt"
JAKTTEST="$SRC/build/normal/bin/jakttest"
for b in "$JAKT" "$JAKTTEST"; do
  [ -x "$b" ] || { echo "missing $b (build.sh did not run?)" >&2; emit_ctrf "jakttest" 0 1; exit 1; }
done
command -v clang++ >/dev/null || { echo "missing clang++" >&2; emit_ctrf "jakttest" 0 1; exit 1; }

EXCLUDE='tests/typechecker/polymorphism_override_cpp_method.jakt'
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mapfile -t files < <(find samples tests -name '*.jakt' -type f | LC_ALL=C sort | grep -vxF "$EXCLUDE")
files+=(selfhost/main.jakt)

jt_out="$("$JAKTTEST" -b build/normal -C clang++ -j "$MAYHEM_JOBS" --temp-dir "$tmp/jakttest" "${files[@]}" 2>&1)"
jt_rc=$?
# Progress lines are redrawn with CR and colored; the summary is "N passed / N failed / N skipped".
jt_out="$(printf '%s\n' "$jt_out" | tr '\r' '\n' | sed 's/\x1b\[[0-9;]*[A-Za-z]//g')"
printf '%s\n' "$jt_out" | grep -v '^\[ *[0-9]*/[0-9]*/[0-9]* \] Testing ' | grep -v '^\[ SKIP \]'
summary_n() { printf '%s\n' "$jt_out" | sed -nE "s/^([0-9]+) $1\$/\\1/p" | tail -1; }
passed="$(summary_n passed)"; failed="$(summary_n failed)"; skipped="$(summary_n skipped)"
if [ -z "$passed" ] || [ -z "$failed" ] || [ -z "$skipped" ]; then
  echo "FAIL: jakttest printed no summary (rc=$jt_rc)"; passed=0; failed=1; skipped=0
elif [ "$jt_rc" -ne 0 ] && [ "$failed" -eq 0 ]; then
  echo "FAIL: jakttest exited $jt_rc with 0 failures"; failed=1
fi
# Every listed file must be accounted for, so a runner that silently runs nothing cannot pass.
if [ $((passed + failed + skipped)) -ne "${#files[@]}" ]; then
  echo "FAIL: jakttest counted $((passed + failed + skipped)) tests for ${#files[@]} files"; failed=$((failed + 1))
fi

# Known answer: the formatter normalizes indentation and spacing.
printf 'fn main() {\nlet x   =  [1,2,3]\n        println("{}", x[1])\n}\n' > "$tmp/fmt.jakt"
want=$'fn main() {\n    let x = [1, 2, 3]\n    println("{}", x[1])\n}'
got="$(cd "$tmp" && "$JAKT" -f "$tmp/fmt.jakt" 2>&1)"
if [ "$got" = "$want" ]; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: formatter: got <<$got>>"; fi

# Known answer: a well-typed program checks clean, and the same program with a type error is rejected.
printf 'fn main() {\n    let x: i64 = 5\n    println("{}", x)\n}\n' > "$tmp/ok.jakt"
printf 'fn main() {\n    let x: i64 = "five"\n    println("{}", x)\n}\n' > "$tmp/bad.jakt"
ok_out="$(cd "$tmp" && "$JAKT" -c "$tmp/ok.jakt" 2>&1)"; ok_rc=$?
bad_out="$(cd "$tmp" && "$JAKT" -c "$tmp/bad.jakt" 2>&1)"; bad_rc=$?
if [ "$ok_rc" -eq 0 ] && [ -z "$ok_out" ] && [ "$bad_rc" -ne 0 ] && grep -q 'Type mismatch' <<<"$bad_out"; then
  passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL: typecheck known-answer (ok rc=$ok_rc, bad rc=$bad_rc): $bad_out"; fi

echo "jakt suite: passed=$passed failed=$failed skipped=$skipped"
emit_ctrf "jakttest" "$passed" "$failed" "$skipped"

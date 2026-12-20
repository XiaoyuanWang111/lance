#!/usr/bin/env bash
# LT1c: lance top-k late materialization, branch against main, on a 2-vCPU runner.
# Usage: job.sh <bench|tests|lint|libtest>. Logs go to $OUT; the job never fails
# on a failed step (each step's exit code is in $OUT/status.txt), so the cache
# step and the results step always run.
set -uo pipefail

TASK="${1:?task}"
WB="$GITHUB_WORKSPACE/wb/ci_lance"
: "${OUT:?}"
BASE=07677997210ae17ebda3d4c4e523ddc0e5ab2ed7
HEAD_SHA="$(cat "$WB/HEAD_SHA")"
LANCE="$HOME/lance"
DATA="$HOME/lt1-data"
BIN="$HOME/lt1-bin"
export CARGO_TARGET_DIR="$HOME/lt1-target"
export CARGO_TERM_COLOR=never CARGO_TERM_PROGRESS_WHEN=never
export CARGO_BUILD_JOBS="$(nproc)" CARGO_INCREMENTAL=0
# No debuginfo for workspace members (the `ci` profile already drops it for
# dependencies) and none for the measurement profile.
export CARGO_PROFILE_CI_DEBUG=false CARGO_PROFILE_RELEASE_NO_LTO_DEBUG=false
CT="cargo test --profile ci --locked -p lance"
T0=$SECONDS

log() { echo "== $(date -u +%FT%TZ) [$((($SECONDS - T0) / 60)) min] $*" | tee -a "$OUT/steps.log"; }

# run <name> <command...>: output to $OUT/<name>.log, exit code to status.txt.
run() {
  local name=$1
  shift
  log "start $name: $*"
  echo "## $name" >>"$OUT/summary.txt"
  local t=$SECONDS
  "$@" >"$OUT/$name.log" 2>&1
  local rc=$?
  log "end $name rc=$rc $(((SECONDS - t) / 60)) min"
  echo "$name rc=$rc min=$(((SECONDS - t) / 60))" >>"$OUT/status.txt"
  grep -E '^test result:|^error(\[|:)|panicked at|^failures:$' "$OUT/$name.log" | head -40 >>"$OUT/summary.txt" || true
  return $rc
}

setup() {
  log "runner: $(nproc) vCPU, $(free -g | awk '/Mem:/{print $2}') GiB"
  df -h / /mnt 2>/dev/null | tee -a "$OUT/steps.log"
  sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/hostedtoolcache /opt/ghc \
    /usr/local/.ghcup /usr/share/swift /usr/local/share/powershell /usr/local/share/chromium \
    /usr/lib/jvm /opt/microsoft /opt/google /opt/az /usr/local/julia* 2>/dev/null || true
  sudo docker system prune -af >/dev/null 2>&1 || true
  local swapdir=/
  if [ "$(df -BG --output=avail /mnt 2>/dev/null | tail -1 | tr -dc 0-9)" -gt 30 ] 2>/dev/null; then
    swapdir=/mnt
  fi
  local gb=16
  [ "$TASK" = libtest ] && gb=24
  sudo swapoff -a || true
  sudo rm -f /swapfile /mnt/swapfile
  sudo fallocate -l "${gb}G" "$swapdir/swapfile.lt1" && sudo chmod 600 "$swapdir/swapfile.lt1" &&
    sudo mkswap "$swapdir/swapfile.lt1" >/dev/null && sudo swapon "$swapdir/swapfile.lt1"
  swapon --show | tee -a "$OUT/steps.log"
  df -h / /mnt 2>/dev/null | tee -a "$OUT/steps.log"
  sudo apt-get -qq update >/dev/null 2>&1
  sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y protobuf-compiler >/dev/null 2>&1
  log "protoc: $(protoc --version 2>&1)"

  git clone -q --filter=blob:none --no-checkout https://github.com/lance-format/lance.git "$LANCE"
  cd "$LANCE" || exit 1
  git fetch -q "$WB/lt1.bundle" "perf/scanner-topk-late-materialize:branch"
  git checkout -q branch
  log "lance branch head $(git rev-parse HEAD) (expected $HEAD_SHA), base $(git rev-parse HEAD~1)"
  [ "$(git rev-parse HEAD)" = "$HEAD_SHA" ] && [ "$(git rev-parse HEAD~1)" = "$BASE" ] || {
    log "unexpected heads"
    exit 0
  }
  rustup toolchain install 1.98.1 --profile minimal -c rustfmt -c clippy -c rust-analyzer >/dev/null 2>&1
  log "toolchain: $(rustc --version) / $(cargo --version)"
  log "restored target: $(du -sh "$CARGO_TARGET_DIR" 2>/dev/null || echo none)"
}

tests() {
  cp "$WB/lt1_adhoc.rs" rust/lance/tests/lt1_adhoc.rs
  local itests=(--test integration_tests --test scan_deleted_rows --test scan_repeated_fragments
    --test scan_row_offset --test lt1_adhoc)
  run build_tests_branch $CT "${itests[@]}" --no-run
  run branch_scan_ordering $CT --test integration_tests -- scan_ordering::
  run branch_integration_all $CT --test integration_tests
  run branch_other_itests $CT --test scan_deleted_rows --test scan_repeated_fragments --test scan_row_offset
  run branch_adhoc $CT --test lt1_adhoc -- --nocapture --test-threads 1

  # main with the new test only
  git checkout -q "$BASE" && git checkout -q branch -- rust/lance/tests/scan_ordering/mod.rs
  run build_tests_main $CT --test integration_tests --test lt1_adhoc --no-run
  run main_new_test $CT --test integration_tests -- scan_ordering::test_top_k_
  run main_scan_ordering $CT --test integration_tests -- scan_ordering::
  run main_adhoc $CT --test lt1_adhoc -- --nocapture --test-threads 1
  # Any test that failed on the branch, run on main for comparison.
  local failed
  failed=$(sed -n '/^failures:$/,/^test result:/p' "$OUT/branch_integration_all.log" |
    grep -E '^    [a-z_0-9:]+$' | sort -u | head -20)
  for t in $failed; do
    run "main_rerun_${t//:/_}" $CT --test integration_tests -- --exact "$t"
  done
  git checkout -q -f branch
}

lint() {
  run fmt cargo fmt --all -- --check
  run clippy_lance cargo clippy --profile ci --locked -p lance --tests --benches -- -D warnings
  # The AGENTS.md command, with the profile and --locked of lance's CI.
  run clippy_all timeout 80m cargo clippy --profile ci --locked --all --tests --benches -- -D warnings
}

libtest() {
  if run build_lib_tests timeout 180m $CT --lib --no-run; then
    run lib_dataset_scanner $CT --lib -- dataset::tests::dataset_scanner
    run lib_scanner_modules $CT --lib -- dataset::scanner::
    run lib_all timeout 60m $CT --lib
  fi
}

bench() {
  local ex=rust/lance/examples/lt1_topk_bench.rs
  local build=(cargo build --locked --profile release-no-lto -p lance --example lt1_topk_bench)
  mkdir -p "$BIN" "$DATA"
  git checkout -q "$BASE" && cp "$WB/lt1_topk_bench.rs" "$ex"
  run build_bench_main "${build[@]}" &&
    cp "$CARGO_TARGET_DIR/release-no-lto/examples/lt1_topk_bench" "$BIN/main"
  git checkout -q branch && cp "$WB/lt1_topk_bench.rs" "$ex"
  run build_bench_branch "${build[@]}" &&
    cp "$CARGO_TARGET_DIR/release-no-lto/examples/lt1_topk_bench" "$BIN/branch"
  [ -x "$BIN/main" ] && [ -x "$BIN/branch" ] || return 0
  rm -rf "$CARGO_TARGET_DIR/release-no-lto/examples"
  df -h / | tee -a "$OUT/steps.log"
  run bench_create "$BIN/branch" create "$DATA"
  du -sh "$DATA"/* | tee -a "$OUT/steps.log"
  run plans_main "$BIN/main" plans "$DATA"
  run plans_branch "$BIN/branch" plans "$DATA"
  run warm_main "$BIN/main" warm "$DATA" 7
  run warm_branch "$BIN/branch" warm "$DATA" 7
  log "cold runs"
  local name k rep b
  for name in plain stable; do
    for k in 10 1000 10000 30000 100000 300000 1000000; do
      for rep in 1 2 3; do
        for b in main branch; do
          sync
          echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
          echo "$b $("$BIN/$b" once "$DATA" "$name" "$k" 2>&1 | tail -1)" >>"$OUT/cold.log"
        done
      done
      for b in main branch; do
        sync
        echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
        { echo "#### $b"; "$BIN/$b" once "$DATA" "$name" "$k" analyze 2>&1; } >>"$OUT/cold_analyze.log"
      done
    done
    log "cold runs done for $name"
  done
  echo "cold rc=0 min=" >>"$OUT/status.txt"
  # A second warm pass in the other order, to see drift.
  run warm_branch_2 "$BIN/branch" warm "$DATA" 7
  run warm_main_2 "$BIN/main" warm "$DATA" 7
}

# The eight io::exec::fts::partition_scope_tests that failed in the branch's
# whole lib run (run 2-1), on main, twice, on the same kind of runner.
libmain() {
  git checkout -q "$BASE"
  run build_lib_tests_main timeout 100m $CT --lib --no-run || return 0
  run main_fts_scope_1 $CT --lib -- io::exec::fts::partition_scope_tests
  run main_fts_scope_2 $CT --lib -- io::exec::fts::partition_scope_tests
  git checkout -q -f branch
}

# pylance built from the branch as lance's CI does (maturin, ci profile), then
# the Python test files that use order_by; on any failure, the failed tests
# again on a main build.
pytests() {
  export PATH="$HOME/.local/bin:$PATH"
  command -v uv >/dev/null || pipx install -q uv >/dev/null 2>&1 ||
    python3 -m pip install -q --user --break-system-packages uv >/dev/null 2>&1
  log "uv: $(uv --version 2>&1)"
  cd python || return 0
  local py=.venv-lt1/bin/python wheels="$HOME/lt1-wheels"
  uv venv -q --python 3.12 .venv-lt1 && uv pip install -q --python $py maturin
  local files=(python/tests/test_order_by.py python/tests/test_blob.py python/tests/test_column_names.py
    python/tests/test_scalar_index.py python/tests/test_dataset.py)
  [ "$TASK" = pyfull ] && files=(python/tests)
  run build_wheel_branch timeout 75m .venv-lt1/bin/maturin build --profile ci --compatibility linux -i $py --out "$wheels/branch" || return 0
  uv pip install -q --python $py "$(ls "$wheels"/branch/pylance-*.whl)[tests]" >"$OUT/pip_branch.log" 2>&1
  if ! run pytest_branch timeout 50m $py -m pytest -q -rf -n 2 "${files[@]}"; then
    git checkout -q "$BASE"
    run build_wheel_main timeout 40m .venv-lt1/bin/maturin build --profile ci --compatibility linux -i $py --out "$wheels/main" || return 0
    uv pip install -q --python $py --reinstall-package pylance "$(ls "$wheels"/main/pylance-*.whl)" >"$OUT/pip_main.log" 2>&1
    run pytest_main_lf timeout 30m $py -m pytest -q -rf -n 2 --lf "${files[@]}"
    git checkout -q -f branch
  fi
  cd ..
}

# The branch's plans at the given k only (run 5: the take threshold).
benchplans() {
  local ex=rust/lance/examples/lt1_topk_bench.rs
  mkdir -p "$BIN" "$DATA"
  cp "$WB/lt1_topk_bench.rs" "$ex"
  run build_bench_branch cargo build --locked --profile release-no-lto -p lance --example lt1_topk_bench || return 0
  cp "$CARGO_TARGET_DIR/release-no-lto/examples/lt1_topk_bench" "$BIN/branch"
  run bench_create "$BIN/branch" create "$DATA"
  run plans_branch_k10000_k30000 "$BIN/branch" plans "$DATA" 10000 30000
}

trim_target() {
  # Keep dependency artifacts for the cache; drop executables and incremental data.
  rm -rf "$CARGO_TARGET_DIR"/*/incremental "$CARGO_TARGET_DIR"/*/examples
  find "$CARGO_TARGET_DIR"/*/deps -maxdepth 1 -type f -executable ! -name '*.so' -delete 2>/dev/null
  du -sh "$CARGO_TARGET_DIR" 2>/dev/null | tee -a "$OUT/steps.log"
}

if [ "$TASK" = smoke ]; then
  log "runner: $(nproc) vCPU, $(free -g | awk '/Mem:/{print $2}') GiB, repo $GITHUB_REPOSITORY"
  df -h / /mnt 2>/dev/null | tee -a "$OUT/steps.log"
  echo "smoke rc=0" >>"$OUT/status.txt"
  exit 0
fi
setup
case "$TASK" in
  tests) tests ;;
  lint) lint ;;
  libtest) libtest ;;
  bench) bench ;;
  libmain) libmain ;;
  pytest | pyfull) pytests ;;
  benchplans) benchplans ;;
  fmt) run fmt cargo fmt --all -- --check ;;
  *) log "unknown task $TASK" ;;
esac
free -g | tee -a "$OUT/steps.log"
trim_target
log "done"
exit 0

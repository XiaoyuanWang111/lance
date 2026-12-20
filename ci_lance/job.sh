#!/usr/bin/env bash
# FB1: phrase queries on FTS indexes without positions, branch against its base.
# Usage: job.sh <task>. Logs go to $OUT; the job never fails on a failed step (each
# step's exit code is in $OUT/status.txt), so the cache and results steps always run.
set -uo pipefail

TASK="${1:?task}"
WB="$GITHUB_WORKSPACE/wb/ci_lance"
: "${OUT:?}"
BASE=ae8f0e3e16d8290dd7b3b78b21d100e67fb7d368
HEAD_SHA="$(cat "$WB/HEAD_SHA")"
LANCE="$HOME/lance"
DATA="$HOME/fb1-data"
WHEELS="$HOME/fb1-wheels"
export CARGO_TARGET_DIR="$HOME/fb1-target"
export CARGO_TERM_COLOR=never CARGO_TERM_PROGRESS_WHEN=never
export CARGO_BUILD_JOBS="$(nproc)" CARGO_INCREMENTAL=0
# No debuginfo for workspace members either (the `ci` profile drops it for dependencies).
export CARGO_PROFILE_CI_DEBUG=false
CT="cargo test --profile ci --locked"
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
  grep -E '^test result:|^error(\[|:)|panicked at|^failures:$|^FAILED|^ERROR| passed| failed' "$OUT/$name.log" |
    head -40 >>"$OUT/summary.txt" || true
  return $rc
}

setup() {
  log "runner: $(nproc) vCPU, $(free -g | awk '/Mem:/{print $2}') GiB"
  sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/hostedtoolcache /opt/ghc \
    /usr/local/.ghcup /usr/share/swift /usr/local/share/powershell /usr/local/share/chromium \
    /usr/lib/jvm /opt/microsoft /opt/google /opt/az /usr/local/julia* 2>/dev/null || true
  sudo docker system prune -af >/dev/null 2>&1 || true
  local swapdir=/
  if [ "$(df -BG --output=avail /mnt 2>/dev/null | tail -1 | tr -dc 0-9)" -gt 30 ] 2>/dev/null; then
    swapdir=/mnt
  fi
  local gb=16
  case "$TASK" in libtest | mut) gb=24 ;; esac
  sudo swapoff -a || true
  sudo rm -f /swapfile /mnt/swapfile
  sudo fallocate -l "${gb}G" "$swapdir/swapfile.fb1" && sudo chmod 600 "$swapdir/swapfile.fb1" &&
    sudo mkswap "$swapdir/swapfile.fb1" >/dev/null && sudo swapon "$swapdir/swapfile.fb1"
  swapon --show | tee -a "$OUT/steps.log"
  df -h / /mnt 2>/dev/null | tee -a "$OUT/steps.log"
  sudo apt-get -qq update >/dev/null 2>&1
  sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y protobuf-compiler >/dev/null 2>&1
  log "protoc: $(protoc --version 2>&1)"

  git clone -q --filter=blob:none --no-checkout https://github.com/lance-format/lance.git "$LANCE"
  cd "$LANCE" || exit 1
  git fetch -q "$WB/fb1.bundle" "fb1/phrase-fallback:branch"
  git checkout -q branch
  log "lance branch head $(git rev-parse HEAD) (expected $HEAD_SHA), merge base $(git merge-base HEAD "$BASE"), $(git rev-list --count "$BASE"..HEAD) commits"
  [ "$(git rev-parse HEAD)" = "$HEAD_SHA" ] && [ "$(git merge-base HEAD "$BASE")" = "$BASE" ] || {
    log "unexpected heads"
    exit 0
  }
  rustup toolchain install "$(sed -n 's/^channel = "\(.*\)"/\1/p' rust-toolchain.toml)" \
    --profile minimal -c rustfmt -c clippy >/dev/null 2>&1
  log "toolchain: $(rustc --version) / $(cargo --version)"
  log "restored target: $(du -sh "$CARGO_TARGET_DIR" 2>/dev/null || echo none)"
}

# Formatting and spelling: check, then write what the formatters change as a patch.
fmt() {
  run cargo_fmt_check cargo fmt --all -- --check
  curl -sSfL --retry 5 --retry-all-errors --retry-delay 10 -o /tmp/typos.tar.gz \
    https://github.com/crate-ci/typos/releases/download/v1.26.0/typos-v1.26.0-x86_64-unknown-linux-musl.tar.gz &&
    tar -xzf /tmp/typos.tar.gz -C /tmp ./typos
  run typos /tmp/typos
  python3 -m pip install -q --user --break-system-packages ruff==0.11.2 >/dev/null 2>&1
  export PATH="$HOME/.local/bin:$PATH"
  (cd python && run ruff_format_check ruff format --check --diff python)
  (cd python && run ruff_check ruff check python)
  cargo fmt --all
  (cd python && ruff format python && ruff check --fix python) >/dev/null 2>&1
  git diff >"$OUT/format.patch"
  git diff --stat | tee -a "$OUT/steps.log"
  git checkout -q -- .
}

clippy() {
  run clippy cargo clippy --profile ci --locked -p lance-index -p lance --tests --benches -- -D warnings
}

idx() {
  run build_index_tests $CT -p lance-index --lib --no-run || return 0
  run index_phrase_tests $CT -p lance-index --lib -- same_position_union phrase
  run index_lib timeout 90m $CT -p lance-index --lib
}

libtest() {
  run build_lib_tests timeout 180m $CT -p lance --lib --no-run || return 0
  run lib_fallback_top_k $CT -p lance --lib -- phrase_without_positions positions_top_k
  run lib_dataset_index $CT -p lance --lib -- dataset::tests::dataset_index
  run lib_pagination_fts $CT -p lance --lib -- dataset::scanner::pagination_fts
  run lib_fts_plan_state $CT -p lance --lib -- dataset::tests::dataset_fts
  run lib_exec_fts $CT -p lance --lib -- io::exec::fts
  run lib_scanner $CT -p lance --lib -- dataset::scanner::
  run lib_all timeout 75m $CT -p lance --lib
}

# mutate <name>: apply one mutation to the branch's fallback; prints the diff stat.
mutate() {
  local text=rust/lance/src/io/exec/fts/phrase_text.rs exec=rust/lance/src/io/exec/fts/phrase.rs
  case "$1" in
    # The stopping rule treats a full candidate prefix as exhausted: one search early.
    m1) perl -0pi -e 's/(let exhausted = candidates\s*\.rows\s*\.len\(\)\s*)<(\s*searched;)/$1<=$2/' "$text" ;;
    # Confirmation tokenizes with default parameters instead of the index's.
    m2) perl -0pi -e 's/tokenizer: tokenizer\.clone\(\),/tokenizer: lance_index::scalar::inverted::InvertedIndexParams::default().build()?,/' "$exec" ;;
    # Candidates are confirmed in row order instead of score order with a limit.
    m3) perl -0pi -e 's/(let mut candidates = self\s*\.candidates\(Some\(searched\)\)\s*\.await\?;)/$1\n            candidates.rows.sort_by_key(|document| document.row_id);/' "$text" ;;
    # The warning is dropped.
    m4) perl -0pi -e 's/log::warn!\(\s*"FTS index on column .\{column\}. has no positions: the phrase query.*?\);//s' "$exec" ;;
  esac
  git diff --stat
  git diff
}

# Each Rust mutation must fail the fallback's top-k test, which passes unmutated.
mut() {
  local test=dataset::tests::dataset_fts_phrase_without_positions::test_fts_phrase_without_positions_top_k
  run build_lib_tests timeout 180m $CT -p lance --lib --no-run || return 0
  run mut_base $CT -p lance --lib -- "$test"
  local m
  for m in m1 m2 m3; do
    run "mutate_$m" mutate "$m"
    run "mut_${m}_build" $CT -p lance --lib --no-run &&
      run "mut_${m}_test" $CT -p lance --lib -- "$test"
    git checkout -q -- .
  done
}

python_env() {
  export PATH="$HOME/.local/bin:$PATH"
  command -v uv >/dev/null || pipx install -q uv >/dev/null 2>&1 ||
    python3 -m pip install -q --user --break-system-packages uv >/dev/null 2>&1
  log "uv: $(uv --version 2>&1)"
}

# pylance built from the branch as lance's CI does (maturin, ci profile): the new tests,
# then test_scalar_index.py, then `ty`; then mutation m4 (the warning) against its test.
pytests() {
  python_env
  cd python || return 0
  local py=.venv-fb1/bin/python
  uv venv -q --python 3.12 .venv-fb1 && uv pip install -q --python $py maturin
  run build_wheel_branch timeout 90m .venv-fb1/bin/maturin build --profile ci --compatibility linux -i $py --out "$WHEELS/ci-branch" || return 0
  uv pip install -q --python $py "$(ls "$WHEELS"/ci-branch/pylance-*.whl)[tests]" >"$OUT/pip_branch.log" 2>&1
  run pytest_fallback timeout 30m $py -m pytest -q -rf -n 2 python/tests/test_scalar_index.py -k "phrase_without_positions or phrase_query or code_analyzer"
  run pytest_scalar_index timeout 60m $py -m pytest -q -rf -n 2 python/tests/test_scalar_index.py
  # `ty` on the touched files, on the branch and on the base (the runner lacks some optional
  # packages lance's CI installs, so compare the two counts rather than expect zero).
  if uv pip install -q --python $py ty==1.4.0 >/dev/null 2>&1; then
    local tyfiles=(python/tests/test_scalar_index.py python/lance/dataset.py)
    run ty_branch .venv-fb1/bin/ty check --python .venv-fb1 "${tyfiles[@]}"
    git checkout -q "$BASE" -- "${tyfiles[@]}"
    run ty_base .venv-fb1/bin/ty check --python .venv-fb1 "${tyfiles[@]}"
    git checkout -q HEAD -- "${tyfiles[@]}"
  fi
  cd ..
  run mutate_m4 mutate m4
  cd python || return 0
  rm -rf "$WHEELS/ci-m4"
  if run build_wheel_m4 timeout 60m .venv-fb1/bin/maturin build --profile ci --compatibility linux -i $py --out "$WHEELS/ci-m4"; then
    uv pip install -q --python $py --reinstall-package pylance "$(ls "$WHEELS"/ci-m4/pylance-*.whl)" >"$OUT/pip_m4.log" 2>&1
    run pytest_m4 $py -m pytest -q -rf python/tests/test_scalar_index.py -k "warns_once"
  fi
  cd ..
  git checkout -q -- .
  rm -rf "$WHEELS/ci-m4" "$WHEELS/ci-branch"
}

# Lance's "Python Linux 3.11 x86_64" job on the branch: the wheel built as pytests does, on
# Python 3.11 with the [tests,ray] extras and CPU torch, then the whole suite with lance's
# arguments (`make test PYTEST_WORKERS=auto`); Rust log lines are dropped from the log.
py311_suite() {
  "$1" -m pytest -vvv -s --durations=30 -n auto --dist loadgroup python/tests 2>&1 |
    grep -vE '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z (WARN|INFO|DEBUG|TRACE) '
  return "${PIPESTATUS[0]}"
}

py311() {
  python_env
  cd python || return 0
  local py=.venv-311/bin/python
  uv venv -q --python 3.11 .venv-311 && uv pip install -q --python $py maturin
  run build_wheel_311 timeout 90m .venv-311/bin/maturin build --profile ci --compatibility linux -i $py --out "$WHEELS/ci-311" || return 0
  uv pip install -q --python $py "$(ls "$WHEELS"/ci-311/pylance-*.whl)[tests,ray]" >"$OUT/pip_311.log" 2>&1
  uv pip install -q --python $py torch --index-url https://download.pytorch.org/whl/cpu >>"$OUT/pip_311.log" 2>&1
  uv pip freeze --python $py >"$OUT/freeze_311.txt" 2>&1
  export -f py311_suite
  CI=true run py311_suite timeout 120m bash -c 'py311_suite "$0"' "$py"
  cd ..
  rm -rf "$WHEELS/ci-311"
}

# Release wheels of the base and the branch; the corpora; datasets with and without
# positions; exactness, latency, bytes read and re-checks; plans of the positional
# indexes on both builds; the sloppy-phrase reproducer on the base.
bench() {
  python_env
  local scripts="$WB/fb1" v
  mkdir -p "$DATA" "$WHEELS"
  for v in f1 br; do
    uv venv -q --python 3.12 "$HOME/venv-$v" && uv pip install -q --python "$HOME/venv-$v/bin/python" maturin pyarrow
  done
  local wiki_src=train-00000-of-00041.parquet fw_src=000_00000.parquet
  if [ ! -f "$DATA/wiki100k.parquet" ]; then
    run download_wiki curl -sSfL --retry 5 --retry-all-errors --retry-delay 10 -o "$HOME/$wiki_src" \
      "https://huggingface.co/datasets/wikimedia/wikipedia/resolve/main/20231101.en/$wiki_src"
    run make_wiki "$HOME/venv-f1/bin/python" -I "$scripts/make_wiki100k.py" "$HOME/$wiki_src" "$DATA/wiki100k.parquet"
    rm -f "$HOME/$wiki_src"
  fi
  if [ ! -f "$DATA/fineweb100k.parquet" ]; then
    run download_fineweb curl -sSfL --retry 5 --retry-all-errors --retry-delay 10 -o "$HOME/$fw_src" \
      "https://huggingface.co/datasets/HuggingFaceFW/fineweb/resolve/main/sample/10BT/$fw_src"
    run make_fineweb "$HOME/venv-f1/bin/python" -I "$scripts/make_fineweb100k.py" "$HOME/$fw_src" "$DATA/fineweb100k.parquet"
    rm -f "$HOME/$fw_src"
  fi
  ls -la "$DATA" | tee -a "$OUT/steps.log"

  cd python || return 0
  if [ ! -f "$WHEELS/f1.ok" ]; then
    git checkout -q "$BASE"
    rm -rf "$WHEELS/f1"
    run build_wheel_f1 timeout 120m "$HOME/venv-f1/bin/maturin" build --release --compatibility linux \
      -i "$HOME/venv-f1/bin/python" --out "$WHEELS/f1" && touch "$WHEELS/f1.ok"
    git checkout -q -f branch
  fi
  uv pip install -q --python "$HOME/venv-f1/bin/python" "$(ls "$WHEELS"/f1/pylance-*.whl)" >"$OUT/pip_f1.log" 2>&1
  run slop_check_f1 "$HOME/venv-f1/bin/python" -I "$scripts/slop_check.py"
  run build_wheel_branch timeout 120m "$HOME/venv-br/bin/maturin" build --release --compatibility linux \
    -i "$HOME/venv-br/bin/python" --out "$WHEELS/br" || return 0
  uv pip install -q --python "$HOME/venv-br/bin/python" "$(ls "$WHEELS"/br/pylance-*.whl)" >"$OUT/pip_br.log" 2>&1
  rm -rf "$WHEELS/br"
  cd ..
  local pyb="$HOME/venv-br/bin/python" pyf="$HOME/venv-f1/bin/python" ds="$HOME/fb1-ds"
  rm -rf "$ds" && mkdir -p "$ds"
  local corpus pos
  for corpus in wiki fineweb; do
    for pos in 1 0; do
      run "index_${corpus}_pos$pos" $pyb -I "$scripts/build_fts_ds.py" "$DATA/${corpus}100k.parquet" "$ds/${corpus}_pos$pos" $pos
    done
  done
  # Stop words kept, so "of the" is a real phrase rather than an empty query.
  for pos in 1 0; do
    run "index_wikisw_pos$pos" $pyb -I "$scripts/build_fts_ds.py" "$DATA/wiki100k.parquet" "$ds/wikisw_pos$pos" $pos \
      '{"remove_stop_words": false}'
  done
  df -h / | tee -a "$OUT/steps.log"
  local phrases=("machine learning algorithm" "artificial intelligence research" "prime minister"
    "new york city" "university of california" "united states" "of the" "new city:1")
  export FB1_DROP_CACHES=1
  for corpus in wiki fineweb wikisw; do
    run "measure_$corpus" $pyb -I "$scripts/measure_fb1.py" "$ds/${corpus}_pos1" "$ds/${corpus}_pos0" "$corpus" 7 5 "${phrases[@]}"
    grep '^{' "$OUT/measure_$corpus.log" >>"$OUT/measure.jsonl"
  done
  # Positional indexes on the base build and the branch build: plans and latency.
  for corpus in wiki fineweb; do
    run "plans_${corpus}_f1" $pyf -I "$scripts/plans_fb1.py" "$ds/${corpus}_pos1" "${phrases[@]}"
    run "plans_${corpus}_br" $pyb -I "$scripts/plans_fb1.py" "$ds/${corpus}_pos1" "${phrases[@]}"
    diff "$OUT/plans_${corpus}_f1.log" "$OUT/plans_${corpus}_br.log" >"$OUT/plans_${corpus}.diff"
    echo "plans_${corpus}_diff rc=$?" >>"$OUT/status.txt"
    for v in f1 br; do
      run "positional_${corpus}_$v" "$HOME/venv-$v/bin/python" -I "$scripts/measure_fb1.py" - "$ds/${corpus}_pos1" \
        "${corpus}-positional-$v" 7 5 "${phrases[@]}"
    done
    for v in f1 br; do
      run "positional_${corpus}_${v}_2" "$HOME/venv-$v/bin/python" -I "$scripts/measure_fb1.py" - "$ds/${corpus}_pos1" \
        "${corpus}-positional-$v-2" 7 5 "${phrases[@]}"
    done
  done
  du -sh "$ds"/* | tee -a "$OUT/steps.log"
  rm -rf "$ds"
  # The cache keeps the corpora and the base wheel, not the release target.
  rm -rf "$CARGO_TARGET_DIR"
}

trim_target() {
  # Keep dependency artifacts for the cache; drop executables and incremental data.
  rm -rf "$CARGO_TARGET_DIR"/*/incremental "$CARGO_TARGET_DIR"/*/examples "$CARGO_TARGET_DIR"/wheels
  find "$CARGO_TARGET_DIR"/*/deps -maxdepth 1 -type f -executable ! -name '*.so' -delete 2>/dev/null
  du -sh "$CARGO_TARGET_DIR" 2>/dev/null | tee -a "$OUT/steps.log"
}

setup
case "$TASK" in
  fmt) fmt ;;
  clippy) clippy ;;
  idx) idx ;;
  libtest) libtest ;;
  mut) mut ;;
  pytest) pytests ;;
  bench) bench ;;
  py311) py311 ;;
  *) log "unknown task $TASK" ;;
esac
free -g | tee -a "$OUT/steps.log"
trim_target
log "done"
exit 0

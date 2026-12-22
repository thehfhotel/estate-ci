#!/usr/bin/env bash
# Test of the container /tmp sweep (hf_tmp_sweep) in hooks/job-completed.sh. It builds
# its own scratch tree, points the sweep at it through HF_CI_TMP_ROOT and checks: old
# files go, fresh ones stay; a directory goes only when NOTHING inside it is fresh (and
# is then kept whole); dot-entries; symlinks are never followed; sockets/FIFOs protect
# their directory; the kill switch, the dry run and the age knob (incl. bad values);
# odd file names; the whole hook still exits 0 and does its normal work. Needs GNU
# find/touch/stat (Linux). Run it ONLY inside a throwaway container, without the
# Docker socket and with the repo mounted read-only:
#   docker run --rm --network none -v "$PWD":/src:ro -w /src <image with bash + GNU findutils> bash runner/ops/test-tmp-sweep.sh
# It refuses to run anywhere else. The real /tmp is never swept: every call sets
# HF_CI_TMP_ROOT to a directory made with mktemp, and HOME is a temp dir too.
# Exits non-zero when a check fails.
set -u

[ -e /.dockerenv ] || { echo "test-tmp-sweep: refusing to run outside a container (/.dockerenv missing)" >&2; exit 2; }
[ ! -e /var/run/docker.sock ] || { echo "test-tmp-sweep: refusing to run with the Docker socket mounted (the hook would start sibling containers)" >&2; exit 2; }

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
HOOKS=$HERE/../hooks
T=$(mktemp -d /tmp/tmpsweeptest.XXXXXX) || exit 2
case "$T" in /tmp/tmpsweeptest.*) ;; *) echo "test-tmp-sweep: unexpected temp dir $T" >&2; exit 2;; esac
export HOME=$T/script-home
mkdir -p "$HOME"
trap 'rm -rf "$T"' EXIT

fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
check() { # description, test command...
  local d=$1; shift
  if "$@"; then ok "$d"; else bad "$d"; fi
}
gone()   { [ ! -e "$1" ] && [ ! -L "$1" ]; }   # not even a dangling link
exists() { [ -e "$1" ] || [ -L "$1" ]; }

# shellcheck source=../hooks/job-completed.sh
source "$HOOKS/job-completed.sh"
export HF_CI_RUNNER_CONTAINER=1

# A fresh swept root R and an outside directory OUT (never to be touched).
fresh_root() {
  R=$T/$1/root; OUT=$T/$1/outside
  mkdir -p "$R" "$OUT"
  export HF_CI_TMP_ROOT=$R
}
# Backdate a whole tree (links themselves, not their targets) to N ago, children before parents.
backdate() { # path, "3 days ago"
  find -P "$1" -depth -exec touch -h -d "$2" {} +
}
unset HF_CI_TMP_SWEEP HF_CI_TMP_MAX_AGE_MIN HF_CI_TMP_SWEEP_BUDGET_S PRUNE_DRY_RUN

echo "== files and directories"
fresh_root basic
echo x > "$R/old-file";   backdate "$R/old-file" "3 days ago"
echo x > "$R/fresh-file"
mkdir -p "$R/old-dir-old-kids/sub/deeper"; echo x > "$R/old-dir-old-kids/a"; echo x > "$R/old-dir-old-kids/sub/deeper/b"
backdate "$R/old-dir-old-kids" "3 days ago"
mkdir -p "$R/old-dir-fresh-kid"; echo x > "$R/old-dir-fresh-kid/new"; backdate "$R/old-dir-fresh-kid" "3 days ago"; touch "$R/old-dir-fresh-kid/new"
mkdir -p "$R/old-dir-fresh-deep/l1/l2"; echo x > "$R/old-dir-fresh-deep/old-sibling"; echo x > "$R/old-dir-fresh-deep/l1/l2/new"
backdate "$R/old-dir-fresh-deep" "3 days ago"; touch "$R/old-dir-fresh-deep/l1/l2/new"
mkdir -p "$R/fresh-dir-old-kids"; echo x > "$R/fresh-dir-old-kids/a"; backdate "$R/fresh-dir-old-kids/a" "3 days ago"
mkdir -p "$R/old-empty-dir"; backdate "$R/old-empty-dir" "3 days ago"
hf_tmp_sweep > "$T/out"; rc=$?
check "exit 0" test "$rc" -eq 0
check "old file removed" gone "$R/old-file"
check "fresh file kept" exists "$R/fresh-file"
check "old dir with only old children removed (whole tree)" gone "$R/old-dir-old-kids"
check "old dir with a fresh child kept" exists "$R/old-dir-fresh-kid/new"
check "old dir with a fresh grandchild kept" exists "$R/old-dir-fresh-deep/l1/l2/new"
check "...and kept whole: its old sibling file is not trimmed" exists "$R/old-dir-fresh-deep/old-sibling"
check "fresh dir (own mtime fresh) with old children kept" exists "$R/fresh-dir-old-kids/a"
check "old empty dir removed" gone "$R/old-empty-dir"
check "the swept root itself is never removed" test -d "$R"
check "summary line says how many (3 removed)" grep -q "removed 3 top-level entries" "$T/out"

echo "== dot-entries and odd names"
fresh_root dots
echo x > "$R/.old-hidden";  backdate "$R/.old-hidden" "3 days ago"
echo x > "$R/.fresh-hidden"
mkdir -p "$R/.old-hidden-dir/x"; echo x > "$R/.old-hidden-dir/x/y"; backdate "$R/.old-hidden-dir" "3 days ago"
echo x > "$R/..double-dot"; backdate "$R/..double-dot" "3 days ago"
echo x > "$R/with space"; backdate "$R/with space" "3 days ago"
echo x > "$R/-rf"; backdate "$R/-rf" "3 days ago"
echo x > "$R/$(printf 'new\nline')"; backdate "$R/$(printf 'new\nline')" "3 days ago"
echo x > "$R/survivor"
hf_tmp_sweep >/dev/null
check "old dot-file removed" gone "$R/.old-hidden"
check "old dot-dir removed" gone "$R/.old-hidden-dir"
check "fresh dot-file kept" exists "$R/.fresh-hidden"
check "name starting with two dots removed" gone "$R/..double-dot"
check "name with a space removed" gone "$R/with space"
check "name starting with a dash removed" gone "$R/-rf"
check "name with a newline removed" gone "$R/$(printf 'new\nline')"
check "unrelated fresh file kept" exists "$R/survivor"

echo "== symlinks are never followed"
fresh_root links
mkdir -p "$OUT/target-dir"; echo x > "$OUT/target-dir/f"; backdate "$OUT" "3 days ago"
mkdir -p "$OUT/fresh-target"; echo x > "$OUT/fresh-target/f"
ln -s "$OUT/target-dir" "$R/link-to-old-outside";   backdate "$R/link-to-old-outside" "3 days ago"
ln -s "$OUT/fresh-target" "$R/link-to-fresh-outside"; backdate "$R/link-to-fresh-outside" "3 days ago"
ln -s "$OUT/fresh-target" "$R/fresh-link"
ln -s "$T/does-not-exist" "$R/old-dangling"; backdate "$R/old-dangling" "3 days ago"
mkdir -p "$R/old-dir-with-links"; ln -s "$OUT/fresh-target" "$R/old-dir-with-links/inner-link"; ln -s "$OUT" "$R/old-dir-with-links/inner-link-up"
backdate "$R/old-dir-with-links" "3 days ago"
hf_tmp_sweep >/dev/null
check "old link to an outside dir: link removed" gone "$R/link-to-old-outside"
check "old link to a fresh outside dir: link removed" gone "$R/link-to-fresh-outside"
check "old dangling link removed" gone "$R/old-dangling"
check "fresh link kept (judged by its own mtime)" exists "$R/fresh-link"
check "old dir holding links removed" gone "$R/old-dir-with-links"
check "outside old file untouched" exists "$OUT/target-dir/f"
check "outside fresh file untouched" exists "$OUT/fresh-target/f"
check "outside dir itself untouched" test -d "$OUT"

echo "== sockets and FIFOs"
fresh_root fifos
mkfifo "$R/old-fifo"; backdate "$R/old-fifo" "3 days ago"
mkdir -p "$R/old-dir-with-fifo"; mkfifo "$R/old-dir-with-fifo/p"; echo x > "$R/old-dir-with-fifo/f"; backdate "$R/old-dir-with-fifo" "3 days ago"
echo x > "$R/old-plain"; backdate "$R/old-plain" "3 days ago"
hf_tmp_sweep >/dev/null
check "old top-level FIFO kept" exists "$R/old-fifo"
check "old dir holding a FIFO kept whole" exists "$R/old-dir-with-fifo/f"
check "(control) old plain file in the same root removed" gone "$R/old-plain"
if command -v python3 >/dev/null 2>&1; then
  fresh_root sockets
  mkdir -p "$R/old-dir-with-socket"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$R/old-dir-with-socket/s"
  backdate "$R/old-dir-with-socket" "3 days ago"
  hf_tmp_sweep >/dev/null
  check "old dir holding a unix socket kept" exists "$R/old-dir-with-socket/s"
else
  echo "skip unix socket case: python3 not installed (the FIFO cases cover the same find test)"
fi

echo "== kill switch"
fresh_root kill
echo x > "$R/old-file"; backdate "$R/old-file" "3 days ago"; mkdir -p "$R/old-dir"; backdate "$R/old-dir" "3 days ago"
HF_CI_TMP_SWEEP=0 hf_tmp_sweep > "$T/out"; rc=$?
check "HF_CI_TMP_SWEEP=0: exit 0" test "$rc" -eq 0
check "HF_CI_TMP_SWEEP=0: old file kept" exists "$R/old-file"
check "HF_CI_TMP_SWEEP=0: old dir kept" exists "$R/old-dir"
check "HF_CI_TMP_SWEEP=0: no output" test ! -s "$T/out"
HF_CI_TMP_SWEEP=1 hf_tmp_sweep >/dev/null
check "HF_CI_TMP_SWEEP=1: swept" gone "$R/old-file"

echo "== dry run"
fresh_root dry
echo x > "$R/old-file"; backdate "$R/old-file" "3 days ago"; echo x > "$R/fresh-file"
mkdir -p "$R/old-dir"; echo x > "$R/old-dir/a"; backdate "$R/old-dir" "3 days ago"
PRUNE_DRY_RUN=1 hf_tmp_sweep > "$T/out"; rc=$?
check "PRUNE_DRY_RUN=1: exit 0" test "$rc" -eq 0
check "PRUNE_DRY_RUN=1: old file kept" exists "$R/old-file"
check "PRUNE_DRY_RUN=1: old dir kept" exists "$R/old-dir/a"
check "PRUNE_DRY_RUN=1: lists the old file" grep -qF "would remove $R/old-file" "$T/out"
check "PRUNE_DRY_RUN=1: lists the old dir" grep -qF "would remove $R/old-dir" "$T/out"
check "PRUNE_DRY_RUN=1: does not list the fresh file" bash -c '! grep -qF "fresh-file" "$1"' _ "$T/out"
check "PRUNE_DRY_RUN=1: summary says dry run, 2 entries" grep -q "(dry run): 2 top-level entries" "$T/out"
PRUNE_DRY_RUN=0 hf_tmp_sweep >/dev/null
check "PRUNE_DRY_RUN=0: swept" gone "$R/old-file"

echo "== age knob"
fresh_root age
echo x > "$R/two-hours"; backdate "$R/two-hours" "2 hours ago"
echo x > "$R/half-hour"; backdate "$R/half-hour" "30 minutes ago"
echo x > "$R/three-days"; backdate "$R/three-days" "3 days ago"
HF_CI_TMP_MAX_AGE_MIN=60 hf_tmp_sweep >/dev/null
check "MAX_AGE_MIN=60: 2 h old removed" gone "$R/two-hours"
check "MAX_AGE_MIN=60: 30 min old kept" exists "$R/half-hour"
check "MAX_AGE_MIN=60: 3 d old removed" gone "$R/three-days"
for bad_value in abc 0 00 -5 "" "1 2" 99999999999; do
  fresh_root age-bad
  echo x > "$R/two-hours"; backdate "$R/two-hours" "2 hours ago"
  echo x > "$R/fresh"
  echo x > "$R/three-days"; backdate "$R/three-days" "3 days ago"
  HF_CI_TMP_MAX_AGE_MIN="$bad_value" hf_tmp_sweep >/dev/null
  check "MAX_AGE_MIN='$bad_value': falls back to 24 h (2 h old and fresh kept, 3 d old removed)" \
    bash -c '[ -e "$1/two-hours" ] && [ -e "$1/fresh" ] && [ ! -e "$1/three-days" ]' _ "$R"
done
fresh_root age-default
echo x > "$R/twenty-three-hours"; backdate "$R/twenty-three-hours" "23 hours ago"
echo x > "$R/twenty-five-hours"; backdate "$R/twenty-five-hours" "25 hours ago"
hf_tmp_sweep >/dev/null
check "default threshold: 23 h kept" exists "$R/twenty-three-hours"
check "default threshold: 25 h removed" gone "$R/twenty-five-hours"

echo "== refusals leave everything alone"
fresh_root refuse
echo x > "$R/old-file"; backdate "$R/old-file" "3 days ago"
( unset HF_CI_RUNNER_CONTAINER; hf_tmp_sweep >/dev/null )
check "marker unset: nothing removed" exists "$R/old-file"
HF_CI_RUNNER_CONTAINER=0 hf_tmp_sweep >/dev/null
check "marker 0: nothing removed" exists "$R/old-file"
ln -s "$R" "$T/refuse/root-link"
HF_CI_TMP_ROOT="$T/refuse/root-link" hf_tmp_sweep >/dev/null; rc=$?
check "root that is a symlink: exit 0, nothing removed" test "$rc" -eq 0 -a -e "$R/old-file"
(cd "$T/refuse" && HF_CI_TMP_ROOT=root hf_tmp_sweep >/dev/null); rc=$?
check "relative root: exit 0, nothing removed" test "$rc" -eq 0 -a -e "$R/old-file"
HF_CI_TMP_ROOT="$T/refuse/missing" hf_tmp_sweep >/dev/null; rc=$?
check "missing root: exit 0" test "$rc" -eq 0

echo "== the whole hook (bash -e, as the runner calls it)"
fresh_root hook
echo x > "$R/old-file"; backdate "$R/old-file" "3 days ago"; echo x > "$R/fresh-file"
mkdir -p "$T/hook/home/.ssh"; echo key > "$T/hook/home/.ssh/x"
env -i PATH="$PATH" HOME="$T/hook/home" HF_CI_RUNNER_CONTAINER=1 HF_CI_TMP_ROOT="$R" bash -e "$HOOKS/job-completed.sh" > "$T/out" 2> "$T/err"; rc=$?
check "hook: exit 0" test "$rc" -eq 0
check "hook: old file swept" gone "$R/old-file"
check "hook: fresh file kept" exists "$R/fresh-file"
check "hook: still sweeps the (fake) credentials" test ! -e "$T/hook/home/.ssh/x"
check "hook: logs the sweep" grep -q "tmp sweep: removed 1 top-level entries" "$T/out"
echo x > "$R/old-file"; backdate "$R/old-file" "3 days ago"
env -i PATH="$PATH" HOME="$T/hook/home" HF_CI_RUNNER_CONTAINER=1 HF_CI_TMP_ROOT="$R" HF_CI_TMP_SWEEP=0 bash -e "$HOOKS/job-completed.sh" > "$T/out" 2> "$T/err"; rc=$?
check "hook with the kill switch: exit 0, old file kept" test "$rc" -eq 0 -a -e "$R/old-file"

echo "FAIL=$fail"
exit "$fail"

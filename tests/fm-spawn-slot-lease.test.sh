#!/usr/bin/env bash
# fm-spawn.sh on shell-pane backends other than Herdr: a fresh task copy is
# leased durably, and no interactive `treehouse get` runs in the pane.
#
# The interactive form runs a Treehouse subshell that auto-returns the slot
# when it exits. Teardown's process reap killed that subshell and then the
# `git read-tree -u` its return started, which left the copy's files at the
# default branch while its index and HEAD kept the task commit. These cases pin
# the lease on the Rex backend, where that was seen, and the abort path that
# must hand a clean lease back once the endpoint is gone.
#
# Canned/stateful fakes only - never a real Rex server or a real pool.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/rex-fake-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/rex-fake-fixture.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-slot-lease)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

# make_rex_lease_case <name> [harness]: a home, a project, a slot, a fake rex,
# and a fake treehouse that logs every call. Its interactive form records the
# call and does nothing else, so a spawn that still used it never reaches the
# slot.
make_rex_lease_case() {
  local name=$1 harness=${2:-codex} dir fb
  dir="$TMP_ROOT/$name"
  fb="$dir/fakebin"
  mkdir -p "$fb" "$dir/user-home"
  make_rex_fake "$dir"
  fm_test_spawn_home "$dir/fmhome" "$harness"
  fm_git_init_commit "$dir/project"
  git clone -q "$dir/project" "$dir/slot"
  fm_test_spawn_brief "$dir/fmhome" "$name" "Exercise the shell-pane slot lease for $name."
  : > "$dir/fake/treehouse-log"
  cat > "$fb/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_REX_FAKE_DIR
printf '%s\n' "$*" >> "$D/treehouse-log"
case "$*" in
  'get --lease '*) printf '%s\n' "$FM_FAKE_SLOT" ;;
  'return --force '*) : > "$D/returned" ;;
esac
exit 0
SH
  cat > "$fb/polytoken" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"print models"*) printf 'zai/glm-5.3-flash\nzai/glm-5.3-flash(low)\n' ;;
esac
exit 0
SH
  chmod +x "$fb/treehouse" "$fb/polytoken"
  fm_test_fake_sleep_noop "$fb"
  printf '%s\n' "$dir"
}

run_rex_lease_spawn() {  # <case-dir> <id> [extra spawn args...]
  local dir=$1 id=$2
  shift 2
  env -u TERM_PROGRAM -u REX_SESSION -u REX_BLOCK -u REX_SERVER \
    PATH="$dir/fakebin:$dir/bin:$PATH" FM_HOME="$dir/fmhome" FM_REX_FAKE_DIR="$dir/fake" \
    REX_BIN_DIR="$dir/bin" FM_BACKEND_REX_BUNDLE_BIN="$dir/no-bundle/rex" \
    FM_FAKE_SLOT="$dir/slot" HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 \
    "$SPAWN" "$id" "$dir/project" --backend rex --mode no-mistakes --yolo off "$@" 2>&1
}

test_rex_spawn_leases_and_runs_no_subshell() {
  local id=rex-lease dir out status
  dir=$(make_rex_lease_case "$id")
  out=$(run_rex_lease_spawn "$dir" "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed"$'\n'"$out"
  assert_grep "get --lease --lease-holder $id" "$dir/fake/treehouse-log" \
    "the task copy was not leased under the task id"
  ! grep -qx 'get' "$dir/fake/treehouse-log" \
    || fail "spawn ran the interactive treehouse get"
  ! grep -q 'treehouse get' "$dir/fake/sent" \
    || fail "spawn typed a treehouse subshell into the pane: $(cat "$dir/fake/sent")"
  assert_grep "cd -- " "$dir/fake/sent" "the pane was not moved into the leased copy"
  assert_grep "worktree=$dir/slot" "$dir/fmhome/state/$id.meta" "meta did not record the leased copy"
  pass "a fresh rex spawn leases its copy and runs no treehouse subshell in the pane"
}

test_rex_abort_keeps_a_lease_while_the_block_is_open() {
  local id=rex-lease-dirty dir out status
  dir=$(make_rex_lease_case "$id")
  echo dirty >> "$dir/slot/README.md"
  out=$(run_rex_lease_spawn "$dir" "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched into a dirty leased copy"$'\n'"$out"
  [ ! -e "$dir/fmhome/state/$id.meta" ] || fail "refused spawn published task metadata"
  assert_contains "$out" "stays leased to $id" "an abort did not name the lease it keeps"
  assert_contains "$out" "treehouse return --force $dir/slot" "an abort did not name the command that releases it"
  [ ! -e "$dir/fake/returned" ] || fail "an abort with its block still open returned the slot"
  pass "a rex abort with its block still open keeps the lease and names it"
}

# A polytoken spawn that fails before its launch (here: no operator polytoken
# config to mirror) closes the block it opened. Rex then reports the block
# missing, so the clean copy goes back to the pool.
test_rex_abort_returns_a_clean_lease_once_the_block_is_gone() {
  local id=rex-lease-gone dir out status
  dir=$(make_rex_lease_case "$id" polytoken)
  out=$(run_rex_lease_spawn "$dir" "$id" --model zai/glm-5.3-flash --effort low)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded without a polytoken config"$'\n'"$out"
  [ ! -e "$dir/fmhome/state/$id.meta" ] || fail "the failed spawn kept its task record"$'\n'"$out"
  assert_grep 'block close' "$dir/fake/log" "the abort did not close its block"$'\n'"$out"
  [ -e "$dir/fake/returned" ] || fail "the abort kept a clean lease although its block is gone"$'\n'"$out"
  pass "a rex abort whose block is gone returns a clean lease"
}

test_rex_spawn_leases_and_runs_no_subshell
test_rex_abort_keeps_a_lease_while_the_block_is_open
test_rex_abort_returns_a_clean_lease_once_the_block_is_gone

echo "# all fm-spawn-slot-lease tests passed"

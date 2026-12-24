#!/usr/bin/env bash
# Every change to the memory store must keep what the model did not see: files it
# was not given, edits made while the worker runs, and work of a newer worker.
# All files live in a temporary HOME. Run: bash agentops/scripts/tests/dream-commit-test.sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
# Name the template: without one, macOS mktemp ignores TMPDIR.
top=$(mktemp -d "${TMPDIR:-/tmp}/dream-commit-test.XXXXXX")
top=$(cd "$top" && pwd -P)
step=setup status=0
trap 'status=$?; [ "$status" = 0 ] || { echo "FAIL: $step" >&2; cat "$HOME/.claude/agentops/dream.log" >&2 2>/dev/null; }; rm -rf "${top:?}"' EXIT
export CLAUDE_PLUGIN_ROOT="$root" AGENTOPS_DREAM_PROMOTE=apply AGENTOPS_DREAM_MIN_INTERVAL=0 AGENTOPS_DREAM_MAX_PER_DAY=99
unset AGENTOPS_DREAM_MAX_BYTES AGENTOPS_DREAM_DISABLE
real_mv=$(command -v mv)

# The model records what it was sent and answers with $HOME/response. $HOME/bin/mv
# runs $HOME/on-mv first, once, when the worker is about to rename onto $HOME/on-mv-to.
start() {
  step=$1
  HOME=$(mktemp -d "$top/case.XXXXXX") || exit 1
  export HOME TMPDIR="$HOME"
  mem="$HOME/${2:-memory}"
  mkdir -p "$mem" "$HOME/bin" "$HOME/project"
  . "$root/scripts/dream-lib.sh"
  state=$(state_dir_for "$mem")
  mkdir -p "$state"
  printf '%s\n' '#!/usr/bin/env bash' 'grep "^<<<ENTRY" >"$HOME/sent"' 'cat "$HOME/response"' >"$HOME/model"
  cat >"$HOME/bin/mv" <<MV
#!/usr/bin/env bash
if [ -f "\$HOME/on-mv" ] && [ "\${!#}" = "\$(cat "\$HOME/on-mv-to")" ]; then
  $real_mv "\$HOME/on-mv" "\$HOME/on-mv.used"
  WORKER=\$PPID
  . "\$HOME/on-mv.used"
fi
exec $real_mv "\$@"
MV
  chmod +x "$HOME/model" "$HOME/bin/mv"
  export AGENTOPS_DREAM_CLAUDE_BIN="$HOME/model" AGENTOPS_DREAM_MEMORY_DIR="$mem"
}
entry() { printf -- '---\nname: %s\ndescription: about %s\ntype: project\n---\nfixture %s\n%s\n' "$1" "$1" "$1" "${2:-}" >"$mem/$1.md"; }
before_mv_to() { printf '%s' "$1" >"$HOME/on-mv-to"; cat >"$HOME/on-mv"; }
# run OPS [ID...] -- one worker run with these ids as the delta.
run() {
  local lock delta
  printf '{"ops":[%s]}' "$1" >"$HOME/response"
  shift
  lock=$(lock_acquire "$mem")
  delta=$(mktemp "$state/delta.XXXXXX")
  for id in "$@"; do echo "$id"; done >"$delta"
  PATH="$HOME/bin:$PATH" AGENTOPS_RT_MEMDIR="$mem" AGENTOPS_RT_STATE_DIR="$state" AGENTOPS_RT_CWD="$HOME/project" \
    AGENTOPS_RT_CLAUDE_BIN="$HOME/model" AGENTOPS_RT_LOCKDIR="$lock" AGENTOPS_RT_DELTA="$delta" \
    bash "$root/scripts/dream-worker.sh"
}
# The Stop hook, with the detached worker run in the foreground.
hook() {
  rm -f "$HOME/sent"
  printf '%s\n' '#!/bin/sh' '"$@"' 'echo done >"$HOME/hook-done"' >"$HOME/bin/nohup"
  chmod +x "$HOME/bin/nohup"
  rm -f "$HOME/hook-done"; mkfifo "$HOME/hook-done"
  exec 3<>"$HOME/hook-done"
  printf '{"cwd":"%s"}' "$HOME/project" | PATH="$HOME/bin:$PATH" bash "$root/scripts/dream.sh"
  if [ "${1:-}" = idle ]; then ! ls "$state"/lock >/dev/null 2>&1 || return 1; else read -r -t 20 _ <&3; fi
  exec 3>&-
}
pending() { fingerprint "$mem" >"$HOME/now"; fingerprint_delta "$HOME/now" "$state/fingerprint" | tr '\n' ' '; }
listed() { sed -n 's/^- \[\[\(.*\)\]\] (.*/\1/p' "$mem/MEMORY.md" | tr '\n' ' '; }
has() { grep -qxF -- "$2" "$mem/$1.md"; }
ops_split() { printf '{"op":"update","target_ids":["%s"],"new_name":"%s","new_body":"spun off","confidence":1}' "$1" "$2"; }
ops_rename() { printf '{"op":"update","target_ids":["%s"],"new_name":"%s","new_body":"renamed text","delete_source":true,"confidence":1}' "$1" "$2"; }
ops_write() { printf '{"op":"update","target_ids":["%s"],"new_body":"rewritten %s","confidence":1}' "$1" "$1"; }
ops_delete() { printf '{"op":"delete","target_ids":["%s"],"confidence":1}' "$1"; }
ops_merge() { printf '{"op":"merge","target_ids":["%s","%s"],"new_name":"%s","new_body":"merged text","confidence":1}' "$1" "$2" "$1"; }
pass() { echo "PASS: $step"; }

start 'commit_file refuses a changed, foreign or unowned destination'
echo new >"$HOME/new"; echo text >"$mem/x.md"; mkdir "$mem/dir.md"
LOCKDIR=$(lock_acquire "$mem"); workspace_open "$LOCKDIR"
v=$(version_of "$mem/x.md")
! commit_file "$mem/x.md" - "$HOME/new" || exit 1
! commit_file "$mem/x.md" stale "$HOME/new" || exit 1
! commit_file "$mem/x.md" stale || exit 1
! commit_file "$mem/x.md" "" || exit 1
! commit_file "$mem/dir.md" - "$HOME/new" || exit 1
! commit_file "$mem/gone.md" "$v" "$HOME/new" || exit 1
has x text; [ ! -e "$mem/gone.md" ]
chmod 640 "$mem/x.md"
commit_file "$mem/x.md" "$v" "$HOME/new"; has x new
case "$(ls -l "$mem/x.md")" in -rw-r-----*) ;; *) exit 1 ;; esac
commit_file "$mem/y.md" - "$HOME/new"; has y new
v=$(version_of "$mem/x.md")
lock_release "$LOCKDIR"
! commit_file "$mem/x.md" "$v" || exit 1
! commit_file "$mem/z.md" - "$HOME/new" || exit 1
has x new; [ ! -e "$mem/z.md" ]
[ -z "$(find "$mem" -name '.dwtmp*')" ]
workspace_remove "$WORK"; unset LOCKDIR; WORK=""
pass

start 'a new name never replaces the index or an entry the model did not see'
entry a; entry unseen; printf 'my own index\n' >"$mem/MEMORY.md"
run "$(ops_split a MEMORY),$(ops_split a memory),$(ops_split a unseen),$(ops_split a Unseen),$(ops_split a fresh)" a
has MEMORY 'my own index'; has unseen 'fixture unseen'; has a 'fixture a'; has fresh 'spun off'
run "$(ops_rename a MEMORY)" a
has MEMORY 'my own index'; has a 'fixture a'
pass

start 'a rename that changes only letter case keeps the entry'
entry topic
run "$(ops_rename topic Topic)" topic
if [ -e "$mem/TOPIC.md" ]; then has topic 'renamed text'; else has Topic 'renamed text'; [ ! -e "$mem/topic.md" ]; fi
pass

start 'an index stored as memory.md is not an entry'
entry a; echo mine >"$mem/memory.md"
if [ -e "$mem/MEMORY.md" ]; then
  run "$(ops_write a)" a
  [ "$(listed)" = 'a ' ]; grep -qx mine "$mem/memory.md"; ! grep -q 'id=memory' "$HOME/sent" || exit 1
fi
pass

start 'an edit between operations survives and stays pending'
entry a; entry b; entry c
before_mv_to "$mem/a.md" <<<'echo "user edit" >>"$HOME/memory/b.md"'
run "$(ops_write a),$(ops_write b),$(ops_write c)" a b c
has a 'rewritten a'; has b 'user edit'; has b 'fixture b'; has c 'rewritten c'
[ "$(pending)" = 'b ' ]
pass

start 'an edit during a merge keeps the edited entry'
entry a; entry b
before_mv_to "$mem/a.md" <<<'echo "user edit" >>"$HOME/memory/b.md"'
run "$(ops_merge a b)" a b
has a 'merged text'; has b 'user edit'; [ "$(pending)" = 'b ' ]
pass

start 'an edit during a rename keeps the source and takes the copy back'
entry a
printf '%s\n' '#!/usr/bin/env bash' '/bin/ln "$@" || exit' 'echo "user edit" >>"$HOME/memory/a.md"' >"$HOME/bin/ln"
chmod +x "$HOME/bin/ln"
run "$(ops_rename a other)" a
has a 'user edit'; [ ! -e "$mem/other.md" ]; [ "$(pending)" = 'a ' ]
pass

start 'an edit after the last operation is not recorded as processed'
entry a; entry b
before_mv_to "$state/fingerprint" <<<'echo "user edit" >>"$HOME/memory/a.md"; echo "user edit" >>"$HOME/memory/b.md"'
run "$(ops_write a)" a b
has a 'user edit'; [ "$(pending)" = 'a b ' ]
pass

start 'a worker whose lock was reclaimed changes nothing more'
entry a; entry b
printf 'a\tearlier\n' >"$state/fingerprint"
listing_version "$mem" >"$state/listed"
before_mv_to "$mem/a.md" <<'HOOK'
. "$CLAUDE_PLUGIN_ROOT/scripts/dream-lib.sh"
state=$(state_dir_for "$HOME/memory")
touch -t 200001010000 "$state"/lock/lease.* "$state/lock"
lock_acquire "$HOME/memory" >"$HOME/new-owner"
HOOK
run "$(ops_write a),$(ops_write b),$(ops_delete b)" a b
[ -d "$(cat "$HOME/new-owner")" ]
has b 'fixture b'; [ ! -e "$mem/MEMORY.md" ]; [ ! -e "$HOME/project/AGENTS.md" ]
[ "$(cut -f2 "$state/fingerprint")" = earlier ]
pass

start 'a working lock is not stale'
entry a; entry b
before_mv_to "$mem/b.md" <<'HOOK'
. "$CLAUDE_PLUGIN_ROOT/scripts/dream-lib.sh"
if lock_acquire "$HOME/memory" >/dev/null; then touch "$HOME/stolen"; fi
HOOK
printf '#!/usr/bin/env bash\ntouch -t 200001010000 "%s"/lock/lease.* "%s/lock"\ncat "$HOME/response"\n' "$state" "$state" >"$HOME/model"
run "$(ops_write a),$(ops_write b)" a b
[ ! -e "$HOME/stolen" ]; has b 'rewritten b'
pass

start 'a killed worker loses nothing and the next hook repairs the index'
entry a; entry b; entry c
run '' a b c
[ "$(listed)" = 'a b c ' ]
entry a changed
before_mv_to "$mem/a.md" <<<'kill -9 "$WORKER"'
run "$(ops_merge a b)" a b 2>/dev/null || true
has a changed || has a 'merged text'; has b 'fixture b'
rm "$mem/c.md"; touch -t 200001010000 "$state"/lock/lease.* "$state/lock"
export AGENTOPS_DREAM_MAX_PER_DAY=0
hook
[ "$(listed)" = 'a b ' ]; [ ! -e "$HOME/sent" ]
[ -z "$(find "$mem" -name '.dwtmp*')" ]
export AGENTOPS_DREAM_MAX_PER_DAY=99
pass

start 'deleting an entry that was never sent refreshes the index without the model'
entry a; entry b
AGENTOPS_DREAM_MAX_BYTES=145 run '' a b
[ "$(listed)" = 'a b ' ]; [ "$(pending)" = 'b ' ]
rm "$mem/b.md"
hook
[ "$(listed)" = 'a ' ]; [ ! -e "$HOME/sent" ]
! grep -q '\[\[b\]\]' "$HOME/project/AGENTS.md" || exit 1
hook idle
pass

start 'a failing mirror does not send the same entries again'
entry a
printf '%s\n' '<!-- agentops:dreaming:end -->' >"$HOME/project/AGENTS.md"
run "$(ops_write a)" a
[ -z "$(pending)" ]
rm "$HOME/project/AGENTS.md"
hook
[ ! -e "$HOME/sent" ]; grep -q '\[\[a\]\]' "$HOME/project/AGENTS.md"
hook idle
pass

start 'a linked AGENTS.md stays a link, and one that leads elsewhere is not touched'
entry a; echo rules >"$HOME/project/CLAUDE.md"; ln -s CLAUDE.md "$HOME/project/AGENTS.md"
run '' a
[ -L "$HOME/project/AGENTS.md" ]; grep -qx rules "$HOME/project/CLAUDE.md"; grep -q '\[\[a\]\]' "$HOME/project/CLAUDE.md"
echo outside >"$HOME/outside.md"; ln -sf ../outside.md "$HOME/project/AGENTS.md"
run '' a
[ -L "$HOME/project/AGENTS.md" ]; [ "$(cat "$HOME/outside.md")" = outside ]
hook idle
pass

start 'only links to removed entries change'
entry a 'see [[b]] and [[planned-note]]'; entry b; entry c 'see [[b]] [[planned-note]]'; entry d
run '' a b c d
entry b again
run "$(ops_merge a b),$(ops_delete d)" b d
has c 'see [[a]] [[planned-note]]'; [ ! -e "$mem/b.md" ]; [ ! -e "$mem/d.md" ]
[ -z "$(pending)" ]
pass

start 'names that awk reads as equal numbers are different entries'
entry 1.1; entry 1.10
run "$(ops_delete 1.10)" 1.10 1.1
has 1.1 'fixture 1.1'; [ ! -e "$mem/1.10.md" ]
pass

start 'a path with spaces, underscores, quotes and Japanese' 'my "dir" $x_y/メモ'
entry a 'see [[b]]'; entry b
run "$(ops_delete b)" a b
has a 'see '; [ "$(listed)" = 'a ' ]
[ "$(sanitize_cwd '/Users/x/Application Support/my_app.v1/メモ')" = '-Users-x-Application-Support-my-app-v1---' ]
[ "$(sanitize_cwd '/U/ghq/github.com/x')" = '-U-ghq-github-com-x' ]
pass
echo 'RESULT: all tests passed'

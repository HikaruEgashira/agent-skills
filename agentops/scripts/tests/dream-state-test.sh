#!/usr/bin/env bash
# Run with bash. All state, entries and model responses live in a temporary HOME.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
box=$(mktemp -d "${TMPDIR:-/tmp}/dream-state-test.XXXXXX")
trap 'rm -rf "$box"' EXIT
export HOME="$box" TMPDIR="$box" CLAUDE_PLUGIN_ROOT="$root"
. "$root/scripts/dream-lib.sh"
mem="$box/memory"
state=$(state_dir_for "$mem")
mkdir -p "$mem" "$state"
export AGENTOPS_RT_MEMDIR="$mem" AGENTOPS_RT_STATE_DIR="$state" AGENTOPS_RT_CWD="$box"
export AGENTOPS_RT_CLAUDE_BIN="$box/model" AGENTOPS_DREAM_MIRROR_AGENTS=1 AGENTOPS_DREAM_PROMOTE=apply
cat >"$box/model" <<'EOF'
#!/usr/bin/env bash
grep '^<<<ENTRY' >"$HOME/sent"
if [ -f "$HOME/change" ]; then echo 'later edit' >>"$HOME/memory/a.md"; fi
cat "$HOME/response"
EOF
chmod +x "$box/model"
entry() { printf -- '---\nname: %s\ndescription: fixture %s\ntype: project\n---\nfixture %s\n' "$1" "$1" "$1" >"$mem/$1.md"; }
run() {
  export AGENTOPS_RT_LOCKDIR AGENTOPS_RT_DELTA
  AGENTOPS_RT_LOCKDIR=$(lock_acquire "$mem")
  AGENTOPS_RT_DELTA=$(mktemp "$state/delta.XXXXXX")
  printf '%s' "$1" >"$box/response"
  shift
  for id in "$@"; do echo "$id"; done >"$AGENTOPS_RT_DELTA"
  bash "$root/scripts/dream-worker.sh"
  test ! -d "$AGENTOPS_RT_LOCKDIR"
}
old=$(lock_acquire "$mem")
if lock_acquire "$mem"; then exit 1; fi
touch -t 200001010000 "$old" "$state/lock"
new=$(lock_acquire "$mem")
lock_release "$old"
test -d "$new"
lock_release "$new"
echo 'PASS: stale owner cannot release replacement'

entry a; entry b; entry c
run '{"ops":[{"op":"merge","target_ids":["a","b"],"new_name":"c","new_body":"unrelated","confidence":1},{"op":"delete","target_ids":["b","a"],"confidence":1},{"op":"merge","target_ids":["a","a"],"new_name":"a","new_body":"duplicate","confidence":1}]}' a
for id in a b c; do grep -qx "fixture $id" "$mem/$id.md"; done
echo 'PASS: malformed destructive operations preserve all targets'

export AGENTOPS_DREAM_MAX_BYTES=145
run '{"ops":[{"op":"delete","target_ids":["b"],"confidence":1}]}' a b
test "$(wc -l <"$box/sent" | tr -d ' ')" = 1
test -f "$mem/b.md"
! grep -q '^b' "$state/fingerprint" || exit 1
fingerprint "$mem" >"$box/current"
fingerprint_delta "$box/current" "$state/fingerprint" | grep -qx b
unset AGENTOPS_DREAM_MAX_BYTES
touch "$box/change"
run '{"ops":[{"op":"delete","target_ids":["a"],"confidence":1}]}' a
grep -qx 'later edit' "$mem/a.md"
rm "$box/change"
echo 'PASS: unseen and concurrently changed versions remain pending'

run '{"ops":[{"op":"merge","target_ids":["a","b"],"new_name":"a","new_body":"combined contents","confidence":1}]}' a b c
grep -qx 'combined contents' "$mem/a.md"
test ! -f "$mem/b.md"
grep -Fq '[[a]]' "$box/AGENTS.md"
rm "$mem/a.md" "$box/sent"
run '{}'
grep -Fq '[[c]]' "$mem/MEMORY.md"
! grep -Fq '[[a]]' "$box/AGENTS.md" || exit 1
rm "$mem/c.md"
# Substitute only the detach boundary, so the real hook runs synchronously in this fixture.
export AGENTOPS_DREAM_MEMORY_DIR="$mem"
mkdir -p "$box/bin"
export PATH="$box/bin:$PATH"
# The hook is asynchronous. Wait for the worker's log line via a pipe.
mkfifo "$box/done"
printf '%s\n' '#!/bin/sh' '"$@"' 'echo done >"$HOME/done"' >"$box/bin/nohup"
chmod +x "$box/bin/nohup"
exec 3<>"$box/done"
printf '{"cwd":"%s"}' "$box" | bash "$root/scripts/dream.sh"
read -r -t 10 result <&3
test "$result" = "done"
test ! -s "$state/fingerprint"
test ! -f "$box/sent"
for f in "$mem/MEMORY.md" "$box/AGENTS.md"; do
  ! grep -Fq '[[' "$f" || exit 1
done
echo 'PASS: deletion through the last entry refreshes both blocks without the model'

LOCKDIR=$(lock_acquire "$mem"); workspace_open "$LOCKDIR"
for markers in 'end start' 'start start end' 'start' 'end' 'start end end'; do
  printf '%s\n' outside $markers footer >"$box/markers"
  cp "$box/markers" "$box/markers.before"
  if managed_block_upsert "$box/markers" start end <<<body; then exit 1; fi
  cmp "$box/markers.before" "$box/markers"
done
echo 'PASS: broken marker pairs leave unmanaged content intact'

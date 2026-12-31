#!/usr/bin/env bash
# An entry keeps its text whatever its Markdown looks like, and an entry that
# cannot be read reliably is neither changed nor recorded as processed.
# All files live in a temporary HOME. Run: bash agentops/scripts/tests/dream-body-test.sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
base=$(cd "${TMPDIR:-/tmp}" && pwd -P)
top=$(mktemp -d "$base/dream-body-test.XXXXXX")
step=setup
finish() {
  status=$?
  [ "$status" = 0 ] || { echo "FAIL: $step" >&2; cat "$HOME/.claude/agentops/dream.log" >&2 2>/dev/null; }
  # Delete only the directory that this run created.
  case "$top" in "$base"/dream-body-test.??????) [ -L "$top" ] || rm -rf "$top" ;; esac
}
trap finish EXIT
unset AGENTOPS_DREAM_MEMORY_DIR AGENTOPS_DREAM_MAX_BYTES AGENTOPS_DREAM_DISABLE CLAUDE_CONFIG_DIR
export CLAUDE_PLUGIN_ROOT="$root" AGENTOPS_DREAM_PROMOTE=apply AGENTOPS_DREAM_MIRROR_AGENTS=0

start() {
  step=$1
  HOME=$(mktemp -d "$top/case.XXXXXX")
  export HOME TMPDIR="$HOME"
  mem="$HOME/memory"
  mkdir -p "$mem" "$HOME/bin"
  . "$root/scripts/dream-lib.sh"
  state=$(state_dir_for "$mem")
  mkdir -p "$state"
  printf '%s\n' '#!/usr/bin/env bash' 'cat >"$HOME/sent"' 'cat "$HOME/response"' >"$HOME/model"
  chmod +x "$HOME/model"
}
run() {
  local lock delta
  printf '{"ops":[%s]}' "$1" >"$HOME/response"
  shift
  rm -f "$HOME/sent"
  lock=$(lock_acquire "$mem")
  delta=$(mktemp "$state/delta.XXXXXX")
  for id in "$@"; do echo "$id"; done >"$delta"
  PATH="$HOME/bin:$PATH" AGENTOPS_RT_MEMDIR="$mem" AGENTOPS_RT_STATE_DIR="$state" AGENTOPS_RT_CWD="$HOME" \
    AGENTOPS_RT_CLAUDE_BIN="$HOME/model" AGENTOPS_RT_LOCKDIR="$lock" AGENTOPS_RT_DELTA="$delta" \
    bash "$root/scripts/dream-worker.sh"
}
flag() { printf '{"op":"flag","target_ids":["%s"],"confidence":1,"rationale":"check"}' "$1"; }
relink() { printf '{"op":"relink","target_ids":["%s"],"links":["%s"],"confidence":1}' "$1" "$2"; }
describe() { printf '{"op":"update","target_ids":["%s"],"new_frontmatter":{"description":"new"},"new_body":null,"confidence":1}' "$1"; }
rename() { printf '{"op":"update","target_ids":["%s"],"new_name":"%s","new_body":null,"delete_source":true,"confidence":1}' "$1" "$2"; }
delete() { printf '{"op":"delete","target_ids":["%s"],"confidence":1}' "$1"; }
other() { printf -- '---\nname: other\ndescription: d\ntype: project\n---\nother text\n' >"$mem/other.md"; }
processed() { cut -f1 "$state/fingerprint" 2>/dev/null | grep -qxF "$1"; }
# Files under HOME, other than the listed ones, that contain the text.
copies() {
  local text="$1" file skip
  shift
  { grep -rlF -- "$text" "$HOME" || true; } | while IFS= read -r file; do
    for skip in "$@"; do [ "$file" != "$skip" ] || continue 2; done
    printf '%s\n' "$file"
  done
}
pass() { echo "PASS: $step"; }

start 'plain Markdown is all body'
other
printf '# Title\n\nfact one\n---\nfact two' >"$mem/plain.md"
for op in "$(flag plain)" "$(relink plain other)" "$(describe plain)"; do
  run "$op" plain
  for line in '# Title' 'fact one' 'fact two'; do grep -qxF -- "$line" "$mem/plain.md"; done
  grep -qxF 'fact one' "$HOME/sent"
done
grep -qF '[agentops:dreaming flag] dreaming: check' "$mem/plain.md"; grep -qxF -- '- [[other]]' "$mem/plain.md"
run "$(rename plain moved)" plain
grep -qxF 'fact one' "$mem/moved.md"; [ ! -e "$mem/plain.md" ]
processed moved; [ -z "$(copies 'fact one' "$mem/moved.md" "$HOME/sent")" ]
pass

start 'CRLF entries keep their fields and text'
other
printf -- '---\r\nname: win\r\ndescription: about\r\nmetadata:\r\n  type: feedback\r\n---\r\nfact one\r\nfact two\r\n' >"$mem/win.md"
run "$(flag win),$(relink win other)" win
[ "$(grep -c $'^fact .*\r$' "$mem/win.md")" = 2 ]
for line in 'description: about' '  type: feedback' '  flagged: true'; do grep -qxF -- "$line"$'\r' "$mem/win.md"; done
[ "$(grep -c '^name:' "$mem/win.md")" = 1 ]
pass

start 'bytes that are not UTF-8 survive'
printf 'before\n\377\376 middle\nafter\n' >"$mem/bytes.md"
run "$(flag bytes)" bytes
LC_ALL=C grep -qxF 'after' "$mem/bytes.md"; LC_ALL=C grep -qF ' middle' "$mem/bytes.md"
pass

start 'an unreadable entry is neither changed, sent nor recorded'
other
printf -- '---\nname: open\nfact without a closing fence [[other]]\n' >"$mem/open.md"
printf -- '---\nA rule, then prose [[other]]\n---\nmore\n' >"$mem/rule.md"
printf -- '---\nname: folded\ndescription: >-\n  long text\n---\nbody\n' >"$mem/folded.md"
printf 'nul \000 byte\n' >"$mem/nul.md"
printf -- '---\n# Heading between rules\n---\nmore\n' >"$mem/heading.md"
for id in open rule folded nul heading; do cksum <"$mem/$id.md"; done >"$HOME/before"
run "$(flag open),$(relink rule other),$(describe folded),$(delete nul),$(flag heading)" open rule folded nul heading
[ ! -e "$HOME/sent" ]; [ ! -e "$state/rate" ]
run "$(flag open),$(flag rule),$(flag folded),$(delete nul),$(flag heading),$(rename other renamed)" open rule folded nul heading other
[ -e "$mem/renamed.md" ]
for id in open rule folded nul heading; do cksum <"$mem/$id.md"; done | cmp - "$HOME/before"
for id in open rule folded nul heading; do ! processed "$id" || exit 1; ! grep -q "ENTRY id=$id " "$HOME/sent" || exit 1; done
processed renamed
pass

start 'the hook leaves an unreadable entry alone until it is repaired'
printf -- '---\nname: open\nfact\n' >"$mem/open.md"
export AGENTOPS_DREAM_MEMORY_DIR="$mem" AGENTOPS_DREAM_CLAUDE_BIN="$HOME/model"
printf '%s\n' '#!/bin/sh' 'echo started >"$HOME/started"' >"$HOME/bin/nohup"; chmod +x "$HOME/bin/nohup"
printf '{"cwd":"%s"}' "$HOME" | PATH="$HOME/bin:$PATH" command bash "$root/scripts/dream.sh"
[ ! -e "$state/lock" ]
printf -- '---\nname: open\n---\nfact\n' >"$mem/open.md"
printf '{"cwd":"%s"}' "$HOME" | PATH="$HOME/bin:$PATH" command bash "$root/scripts/dream.sh"
[ -e "$state/lock" ]
unset AGENTOPS_DREAM_MEMORY_DIR AGENTOPS_DREAM_CLAUDE_BIN
pass

start 'a write that would drop text is refused'
other
printf 'fact one\nfact two\n' >"$mem/a.md"
real_sed=$(command -v sed)
# A masker that stops early, as sed does when the disk is full.
printf '%s\n' '#!/usr/bin/env bash' "case \"\$*\" in *AKIA*) [ \"\${LC_ALL:-}\" != C ] || exec head -n 1 ;; esac" "exec $real_sed \"\$@\"" >"$HOME/bin/sed"
chmod +x "$HOME/bin/sed"
cp "$mem/a.md" "$HOME/a.before"
run "$(flag a)" a
cmp "$HOME/a.before" "$mem/a.md"
pass

# A project with its own rules, two entries and an unmasked secret in one of them.
# $HOME/stop holds what the model or mv does at the point where a case interrupts the run.
secret='token: raw-secret-value'
interrupted() {
  start "$1"
  export AGENTOPS_DREAM_MIRROR_AGENTS=1
  mkdir "$HOME/other-memory"
  printf -- '---\nname: a\ndescription: about a\ntype: project\n---\noriginal text\n%s\n' "$secret" >"$mem/a.md"
  other
  printf 'project rules\n' >"$HOME/AGENTS.md"
  printf 'my index\n' >"$mem/MEMORY.md"
  real_mv=$(command -v mv)
  printf '%s\n' '#!/usr/bin/env bash' 'cat >/dev/null' '[ "$(cat "$HOME/stop-at")" != model ] || . "$HOME/stop"' 'cat "$HOME/response"' >"$HOME/model"
  printf '%s\n' '#!/usr/bin/env bash' '[ "${!#}" != "$(cat "$HOME/stop-at")" ] || . "$HOME/stop"' "exec $real_mv \"\$@\"" >"$HOME/bin/mv"
  # The worker's pid, also when the model runs below timeout.
  printf '%s\n' '#!/bin/sh' 'case "$1" in */dream-worker.sh) echo "$$" >"$HOME/pid" ;; esac' 'exec /bin/bash "$@"' >"$HOME/bin/bash"
  chmod +x "$HOME/model" "$HOME/bin/mv" "$HOME/bin/bash"
}
bash() { PATH="$HOME/bin:$PATH" command bash "$@"; }
# The start of a run for another project, which has nothing to do there.
next_start() { printf '{"cwd":"%s"}' "$HOME" | AGENTOPS_DREAM_MEMORY_DIR="$HOME/other-memory" bash "$root/scripts/dream.sh"; }

for at in model memory/a.md memory/MEMORY.md AGENTS.md; do
  interrupted "a run killed at $at leaves no text after the next start"
  case "$at" in model) echo model ;; *) echo "$HOME/$at" ;; esac >"$HOME/stop-at"
  echo 'kill -9 "$(cat "$HOME/pid")"' >"$HOME/stop"
  run "$(flag a)" a 2>/dev/null || true
  ! kill -0 "$(cat "$HOME/pid")" 2>/dev/null || exit 1
  [ -d "$state/lock" ]
  grep -qxF 'original text' "$mem/a.md"; grep -qxF "$secret" "$mem/a.md"; grep -qxF 'project rules' "$HOME/AGENTS.md"
  # While the model runs, the unmasked text is nowhere else.
  [ "$at" != model ] || [ -z "$(copies raw-secret-value "$mem/a.md")" ]
  next_start
  for text in 'original text' raw-secret-value; do [ -z "$(copies "$text" "$mem/a.md")" ]; done
  [ -z "$(copies 'project rules' "$HOME/AGENTS.md")" ]
  [ -z "$(copies 'about a' "$mem/a.md" "$mem/MEMORY.md" "$HOME/AGENTS.md")" ]
  grep -qxF 'original text' "$mem/a.md"; grep -qxF 'project rules' "$HOME/AGENTS.md"
  pass
done

interrupted 'a start leaves the workspace of a running worker alone'
echo model >"$HOME/stop-at"
cat >"$HOME/stop" <<'STOP'
ls -d "$HOME/.claude/agentops/work"/run.* >"$HOME/workspace"
printf '{"cwd":"%s"}' "$HOME" | AGENTOPS_DREAM_MEMORY_DIR="$HOME/other-memory" bash "$CLAUDE_PLUGIN_ROOT/scripts/dream.sh"
[ ! -s "$(cat "$HOME/workspace")/owner" ] || touch "$HOME/kept"
STOP
run "$(flag a)" a
[ -e "$HOME/kept" ]; grep -qF 'dreaming: check' "$mem/a.md"; [ ! -e "$(cat "$HOME/workspace")" ]
pass

start 'only the workspace and temp file of a finished run are removed'
sh -c 'echo "$$"' >"$HOME/dead"
printf '%s\n' '#!/bin/sh' 'cat "$HOME/ps"' >"$HOME/bin/ps"; chmod +x "$HOME/bin/ps"
mkdir -p "$WORK_ROOT" "$HOME/target"; echo keep >"$HOME/target/text"
workspace() { mkdir "$WORK_ROOT/run.$1"; printf '%s\n%s\n%s\n' "$2" "$3" "${4:-}" >"$WORK_ROOT/run.$1/owner"; }
here=$(uname -n)
workspace dead0001 "$(cat "$HOME/dead")" "$here"; echo x >"$mem/.dwtmp.dead0001"; printf '%s' "$mem/.dwtmp.dead0001" >"$WORK_ROOT/run.dead0001/commit"
workspace dead0002 "$(cat "$HOME/dead")" "$here"; printf '%s' "$HOME/target/text" >"$WORK_ROOT/run.dead0002/commit"
workspace reused01 "$$" "$here"
workspace remote01 "$(cat "$HOME/dead")" elsewhere "$HOME/lease"; mkdir "$HOME/lease"
mkdir "$WORK_ROOT/run.starting" "$WORK_ROOT/run.a.b" "$WORK_ROOT/keep"; ln -s "$HOME/target" "$WORK_ROOT/run.linked01"
touch -t 200001010000 "$WORK_ROOT/run.a.b" "$HOME/target" "$WORK_ROOT/run.remote01"
echo 'another program' >"$HOME/ps"
(PATH="$HOME/bin:$PATH"; workspace_reclaim)
[ "$(cd "$WORK_ROOT" && echo *)" = 'keep run.a.b run.linked01 run.remote01 run.starting' ]
[ ! -e "$mem/.dwtmp.dead0001" ]; grep -qx keep "$HOME/target/text"
touch -t 200001010000 "$WORK_ROOT/run.starting" "$HOME/lease"
workspace running1 "$$" "$here"; echo "bash $root/scripts/dream-worker.sh" >"$HOME/ps"
(PATH="$HOME/bin:$PATH"; workspace_reclaim)
[ "$(cd "$WORK_ROOT" && echo *)" = 'keep run.a.b run.linked01 run.running1' ]
mv "$WORK_ROOT" "$HOME/moved"; ln -s "$HOME/moved" "$WORK_ROOT"; : >"$HOME/ps"
workspace dead0003 "$(cat "$HOME/dead")" "$here"
(PATH="$HOME/bin:$PATH"; workspace_reclaim)
[ -e "$HOME/moved/run.dead0003/owner" ]
pass

# A deletion reaches the index and the mirror whatever happens to the model.
deleted_entry() {
  start "$1"
  export AGENTOPS_DREAM_MIRROR_AGENTS=1
  other
  printf -- '---\nname: gone\ndescription: deleted fact\ntype: project\n---\ntext\n' >"$mem/gone.md"
  run '' other gone
  grep -qF 'deleted fact' "$mem/MEMORY.md"; grep -qF 'deleted fact' "$HOME/AGENTS.md"
  rm "$mem/gone.md"
  printf 'long new text %s\n' 1 2 3 4 5 6 7 8 9 >"$mem/new.md"
}
reflected() {
  [ -z "$(copies 'deleted fact')" ]; grep -qF '[[other]]' "$mem/MEMORY.md"
  ! processed new || exit 1
}
deleted_entry 'a deletion is reflected when the new text does not fit the payload'
AGENTOPS_DREAM_MAX_BYTES=100 run '' new
[ ! -e "$HOME/sent" ]; reflected
pass
deleted_entry 'a deletion is reflected when the model call fails'
printf '%s\n' '#!/bin/sh' 'cat >/dev/null' 'exit 1' >"$HOME/model"
run '' new
reflected
pass
deleted_entry 'a deletion is reflected when the model is killed'
printf '%s\n' '#!/bin/sh' 'kill -9 "$$"' >"$HOME/model"
run '' new 2>/dev/null
reflected
pass
deleted_entry 'audit mode changes neither the index nor the mirror'
AGENTOPS_DREAM_PROMOTE=audit run '' new
grep -qF 'deleted fact' "$mem/MEMORY.md"; grep -qF 'deleted fact' "$HOME/AGENTS.md"
pass
export AGENTOPS_DREAM_MIRROR_AGENTS=0

start 'the memory directory follows CLAUDE_CONFIG_DIR'
[ "$(memory_dir_from_cwd /x/y)" = "$HOME/.claude/projects/-x-y/memory" ]
[ "$(CLAUDE_CONFIG_DIR="$HOME/other config/" memory_dir_from_cwd /x/y)" = "$HOME/other config/projects/-x-y/memory" ]
[ "$(CLAUDE_CONFIG_DIR='' memory_dir_from_cwd /x/y)" = "$HOME/.claude/projects/-x-y/memory" ]
[ "$(CLAUDE_CONFIG_DIR="$HOME/c" AGENTOPS_DREAM_MEMORY_DIR=/set memory_dir_from_cwd /x/y)" = /set ]
pass
echo 'RESULT: all tests passed'

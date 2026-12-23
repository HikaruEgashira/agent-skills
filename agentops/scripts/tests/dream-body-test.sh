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
no_copies() { [ -z "$(find "$HOME" \( -name 'agentops-dream*' -o -name '*.bak' -o -name '.dwtmp*' \))" ]; }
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
processed moved; no_copies
pass

start 'CRLF entries keep their fields and text'
other
printf -- '---\r\nname: win\r\ndescription: about\r\nmetadata:\r\n  type: feedback\r\n---\r\nfact one\r\nfact two\r\n' >"$mem/win.md"
run "$(flag win),$(relink win other)" win
[ "$(grep -c $'^fact .*\r$' "$mem/win.md")" = 2 ]
grep -qxF 'description: "about"' "$mem/win.md"; grep -qxF '  type: feedback' "$mem/win.md"; grep -qxF '  flagged: true' "$mem/win.md"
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
printf '{"cwd":"%s"}' "$HOME" | PATH="$HOME/bin:$PATH" bash "$root/scripts/dream.sh"
[ ! -e "$state/lock" ]
printf -- '---\nname: open\n---\nfact\n' >"$mem/open.md"
printf '{"cwd":"%s"}' "$HOME" | PATH="$HOME/bin:$PATH" bash "$root/scripts/dream.sh"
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

start 'a run leaves no copy of the memory, also when it is killed'
printf 'original text\n' >"$mem/a.md"
real_mv=$(command -v mv)
printf '%s\n' '#!/usr/bin/env bash' 'case "${!#}" in "$HOME/memory/"*) kill -9 "$PPID" ;; esac' "exec $real_mv \"\$@\"" >"$HOME/bin/mv"
chmod +x "$HOME/bin/mv"
run "$(flag a)" a 2>/dev/null || true
grep -qxF 'original text' "$mem/a.md"
[ -z "$(find "$HOME" -name 'agentops-dream-bak*' -o -name '*.bak')" ]
pass

start 'the memory directory follows CLAUDE_CONFIG_DIR'
[ "$(memory_dir_from_cwd /x/y)" = "$HOME/.claude/projects/-x-y/memory" ]
[ "$(CLAUDE_CONFIG_DIR="$HOME/other config/" memory_dir_from_cwd /x/y)" = "$HOME/other config/projects/-x-y/memory" ]
[ "$(CLAUDE_CONFIG_DIR='' memory_dir_from_cwd /x/y)" = "$HOME/.claude/projects/-x-y/memory" ]
[ "$(CLAUDE_CONFIG_DIR="$HOME/c" AGENTOPS_DREAM_MEMORY_DIR=/set memory_dir_from_cwd /x/y)" = /set ]
pass
echo 'RESULT: all tests passed'

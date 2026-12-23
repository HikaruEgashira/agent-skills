#!/usr/bin/env bash
# Private entries never reach AGENTS.md, whatever their type looks like, and the index and
# the mirror follow a changed entry while the model cannot run. Every case goes from the Stop
# hook or the worker to the written files. All files live in a temporary HOME.
# Run: bash agentops/scripts/tests/dream-type-test.sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
base=$(cd "${TMPDIR:-/tmp}" && pwd -P)
top=$(mktemp -d "$base/dream-type-test.XXXXXX")
step=setup
finish() {
  status=$?
  [ "$status" = 0 ] || { echo "FAIL: $step" >&2; cat "$HOME/.claude/agentops/dream.log" >&2 2>/dev/null; }
  # Delete only the directory that this run created.
  case "$top" in "$base"/dream-type-test.??????) [ -L "$top" ] || rm -rf "$top" ;; esac
}
trap finish EXIT
unset AGENTOPS_DREAM_MAX_BYTES AGENTOPS_DREAM_DISABLE CLAUDE_CONFIG_DIR
export CLAUDE_PLUGIN_ROOT="$root" AGENTOPS_DREAM_PROMOTE=apply AGENTOPS_DREAM_MIRROR_AGENTS=1

start() {
  step=$1
  HOME=$(mktemp -d "$top/case.XXXXXX")
  export HOME TMPDIR="$HOME"
  mem="$HOME/memory"
  mkdir -p "$mem" "$HOME/bin"
  . "$root/scripts/dream-lib.sh"
  state=$(state_dir_for "$mem")
  mkdir -p "$state"
  export AGENTOPS_DREAM_MEMORY_DIR="$mem" AGENTOPS_DREAM_CLAUDE_BIN="$HOME/model"
  export AGENTOPS_DREAM_MIN_INTERVAL=0 AGENTOPS_DREAM_MAX_PER_DAY=99
  printf '%s\n' '#!/usr/bin/env bash' 'cat >"$HOME/sent"' 'cat "$HOME/response"' >"$HOME/model"
  printf '%s\n' '#!/bin/sh' '"$@"' 'echo done >"$HOME/hook-done"' >"$HOME/bin/nohup"
  chmod +x "$HOME/model" "$HOME/bin/nohup"
}
# The Stop hook, with the detached worker run in the foreground: hook OPS, or hook idle.
hook() {
  rm -f "$HOME/sent" "$HOME/hook-done"; mkfifo "$HOME/hook-done"
  exec 3<>"$HOME/hook-done"
  printf '{"ops":[%s]}' "$1" >"$HOME/response"
  printf '{"cwd":"%s"}' "$HOME" | PATH="$HOME/bin:$PATH" bash "$root/scripts/dream.sh" 2>"$HOME/hook-stderr"
  if [ -s "$HOME/hook-stderr" ]; then cat "$HOME/hook-stderr" >&2; exit 1; fi
  if [ "$1" = idle ]; then [ ! -e "$state/lock" ]; else read -r -t 20 _ <&3; fi
  exec 3>&-
}
public() { printf -- '---\nname: %s\ndescription: public %s\nmetadata:\n  type: project\n---\ntext %s\n' "$1" "$1" "$1" >"$mem/$1.md"; }
# private ID FRONTMATTER-LINES
private() { printf -- '---\nname: %s\ndescription: hidden fact\n%s\n---\ntext %s\n' "$1" "$2" "$1" >"$mem/$1.md"; }
relink() { printf '{"op":"relink","target_ids":["%s"],"links":["%s"],"confidence":1}' "$1" "$2"; }
flag() { printf '{"op":"flag","target_ids":["%s"],"confidence":1,"rationale":"check"}' "$1"; }
retype() { printf '{"op":"update","target_ids":["%s"],"new_frontmatter":{"type":"%s"},"new_body":"refined text","confidence":1}' "$1" "$2"; }
front() { awk '{ print } $0 ~ /^---\r?$/ && ++n == 2 { exit }' "$1"; }
mirrored() { grep -qF "[[$1]]" "$HOME/AGENTS.md"; }
unpublished() { ! grep -qF 'hidden fact' "$HOME/AGENTS.md" && ! mirrored "$1"; }
pass() { echo "PASS: $step"; }

n=0
while IFS= read -r lines; do
  n=$((n + 1))
  start "relink keeps the frontmatter and the entry private: $lines"
  public other
  private secret "$(printf '%b' "$lines")"
  front "$mem/secret.md" >"$HOME/front"
  hook "$(relink secret other)"
  grep -qxF -- '- [[other]]' "$mem/secret.md"; grep -qxF 'text secret' "$mem/secret.md"
  front "$mem/secret.md" | cmp - "$HOME/front"
  mirrored other; unpublished secret
  # The worker's own edit needs no new pass, so edit the entry before each one.
  echo more >>"$mem/secret.md"; hook "$(flag secret)"
  echo more >>"$mem/secret.md"; hook "$(relink secret other)"
  [ "$(fm_flagged "$mem/secret.md")" = 1 ]; unpublished secret
  [ "$(front "$mem/secret.md" | grep -vc flagged)" = "$(grep -vc flagged "$HOME/front")" ]
  pass
done <<'CASES'
metadata:\n  type: 'feedback'
metadata:\n  type: "feedback"
metadata:\n  type: feedback # from the owner
metadata:\n  type: feedback\040\040
metadata:\n  type: Feedback
metadata:\n  type: 'project
metadata:\n  type: "project # private"
type: project\nmetadata:\n  - origin: elsewhere\n    type: feedback
type: reference\nmetadata:\n- type: feedback
metadata:\n  type: project\n    feedback
metadata:\n  type: project\n  type: feedback
metadata:\n  type: feedback\ntype: project
metadata: {type: feedback, node_type: memory}
metadata:\n  origin:\n    type: project\n  sessionId: 1
metadata:\n  node_type: memory\n  originSessionId: 0a1b
type: 'user'
metadata:\r\n  type: 'feedback'\r
CASES
[ "$n" = 17 ]

start 'quoted public types stay public, and a quoted flag hides them'
printf -- "---\nname: 'it''s a'\ndescription: \"say \\\\\"hi\\\\\"\"\nmetadata:\n  type: 'project'\n---\ntext\n" >"$mem/a.md"
printf -- "---\nname: b\ndescription: hidden fact\nmetadata:\n  type: \"reference\"\n  flagged: 'true'\n---\ntext\n" >"$mem/b.md"
hook ''
grep -qxF "## it's a ([[a]])" "$HOME/AGENTS.md"; grep -qxF 'say "hi"' "$HOME/AGENTS.md"; unpublished b
grep -qF -- '- [[a]] (project) — say "hi"' "$mem/MEMORY.md"
hook idle
pass

start 'a rewritten description reads the same as before'
printf -- '---\nname: a\ndescription: "C:\\\\dir \\"x\\" #1"\nmetadata:\n  type: project\n---\ntext\n' >"$mem/a.md"
for _ in 1 2 3; do hook "$(retype a reference)"; echo again >>"$mem/a.md"; done
[ "$(fm_field "$mem/a.md" description)" = 'C:\dir "x" #1' ]; [ "$(fm_type "$mem/a.md")" = reference ]
pass

start 'the model cannot turn a private or unknown entry into a public one'
public other
private f "metadata:
  type: 'feedback'"
private odd "metadata:
  type: Project"
printf 'hidden fact\n' >"$mem/plain.md"
cksum <"$mem/odd.md" >"$HOME/odd"
hook "$(retype f project),$(retype odd project),$(retype plain reference),$(retype other nonsense)"
grep -qxF 'refined text' "$mem/f.md"; [ "$(fm_type "$mem/f.md")" = feedback ]
cksum <"$mem/odd.md" | cmp - "$HOME/odd"
grep -qxF 'refined text' "$mem/plain.md"; ! grep -q 'type:' "$mem/plain.md" || exit 1
[ "$(fm_type "$mem/other.md")" = project ]
for id in f odd plain; do unpublished "$id"; done; mirrored other
grep -qF '[[odd]] (unknown)' "$mem/MEMORY.md"
echo more >>"$mem/f.md"
hook "$(retype f user)"
[ "$(fm_type "$mem/f.md")" = user ]
pass

start 'a merge with a private entry stays private'
public a; public b; public c
private p "metadata:
  type: 'feedback'"
private odd "metadata:
  type: Project"
merge() { printf '{"op":"merge","target_ids":["%s","%s"],"new_name":"%s","new_frontmatter":{"type":"project","description":"hidden fact"},"new_body":"merged","confidence":1}' "$1" "$2" "$1"; }
hook "$(merge a p),$(merge b odd)"
[ ! -e "$mem/p.md" ]; grep -qxF merged "$mem/a.md"; [ "$(fm_type "$mem/a.md")" = feedback ]; unpublished a
[ -e "$mem/odd.md" ]; grep -qxF 'text b' "$mem/b.md"
private odd "metadata:
  type: Project
  hint: '[[c]]'"
front "$mem/odd.md" >"$HOME/front"
echo '[[c]]' >>"$mem/odd.md"
echo '[[c]]' >>"$mem/b.md"
hook "$(printf '{"op":"merge","target_ids":["b","c"],"new_name":"b","new_body":"merged","confidence":1}')"
[ ! -e "$mem/c.md" ]; [ "$(fm_type "$mem/b.md")" = project ]; mirrored b
front "$mem/odd.md" | cmp - "$HOME/front"
grep -qxF '[[b]]' "$mem/odd.md"; unpublished odd
public d
private e "metadata:
  type: reference
  flagged: true"
hook "$(merge d e)"
[ ! -e "$mem/e.md" ]; [ "$(fm_flagged "$mem/d.md")" = 1 ]; unpublished d
pass

# The model is unavailable from here on. The entry was processed and is on both lists.
changed() {
  start "$1"
  public keep
  printf -- '---\nname: a\ndescription: first text\nmetadata:\n  type: project\n---\nbody\n' >"$mem/a.md"
  hook ''
  grep -qF 'first text' "$HOME/AGENTS.md"; grep -qF 'first text' "$mem/MEMORY.md"
  hook idle
  cut -f1,2 "$state/fingerprint" >"$HOME/processed"
}
stale_model() { printf '%s\n' '#!/bin/sh' 'cat >/dev/null' 'exit 1' >"$HOME/model"; }
edited() { # edited DESCRIPTION TYPE [LINE]
  printf -- '---\nname: a\ndescription: %s\nmetadata:\n  type: %s\n%s---\nbody\n' "$1" "$2" "${3:+  $3
}" >"$mem/a.md"
}
waits() { cmp "$HOME/processed" "$state/fingerprint"; [ ! -e "$HOME/sent" ]; mirrored keep; }

for why in 'the model fails' 'the rate limit is reached' 'there is no model'; do
  changed "a new description replaces the old one while $why"
  case "$why" in
    'the model fails') stale_model ;;
    'the rate limit is reached') export AGENTOPS_DREAM_MIN_INTERVAL=99999 ;;
    *) export AGENTOPS_DREAM_CLAUDE_BIN="$HOME/absent" ;;
  esac
  edited 'second text' project
  hook ''
  for f in "$HOME/AGENTS.md" "$mem/MEMORY.md"; do grep -qF 'second text' "$f"; ! grep -qF 'first text' "$f" || exit 1; done
  waits
  # The next Stop has nothing to list. Only a model that is available is tried again.
  [ "$why" = 'the model fails' ] || hook idle
  pass
done
changed 'an entry that becomes private or flagged leaves the mirror without the model'
stale_model
edited 'first text' "'feedback'"
hook ''
! grep -qF 'first text' "$HOME/AGENTS.md" || exit 1; grep -qF '(feedback) — first text' "$mem/MEMORY.md"; waits
edited 'first text' project
hook ''; mirrored a
edited 'first text' project 'flagged: true'
hook ''; ! mirrored a || exit 1; waits
pass
changed 'a secret added to the body removes the entry from the mirror without the model'
stale_model
echo 'password: hunter2hunter2' >>"$mem/a.md"
hook ''; ! mirrored a || exit 1; waits
pass
changed 'a masked value in the description is replaced in the index'
export AGENTOPS_DREAM_MIN_INTERVAL=99999
edited 'token: aaaaaaaa1' project; hook ''; edited 'token: bbbbbbbb2' project; hook ''
grep -qF 'bbbbbbbb2' "$mem/MEMORY.md"; ! grep -qF 'aaaaaaaa1' "$mem/MEMORY.md" || exit 1
! grep -rqF 'bbbbbbbb2' "$HOME/.claude" || exit 1
pass
changed 'audit mode neither refreshes nor starts a worker for a list'
export AGENTOPS_DREAM_PROMOTE=audit AGENTOPS_DREAM_MIN_INTERVAL=99999
edited 'second text' project
hook idle
grep -qF 'first text' "$mem/MEMORY.md"
export AGENTOPS_DREAM_PROMOTE=apply
hook ''; grep -qF 'second text' "$mem/MEMORY.md"
pass
start 'the lists of the previous version are refreshed once'
public keep
hook ''
echo keep >"$state/listed"
export AGENTOPS_DREAM_MIN_INTERVAL=99999
private keep "metadata:
  type: 'feedback'"
hook ''; unpublished keep
hook idle
pass
echo 'RESULT: all tests passed'

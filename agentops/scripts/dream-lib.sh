#!/usr/bin/env bash
# agentops dreaming -- shared library sourced by dispatcher (dream.sh) and worker (dream-worker.sh).
#
# Design constraints (verified ground truth):
#   - bash 3.2 safe: no associative arrays, no mapfile, no `${var^^}`, uses process substitution for comm.
#   - runtime deps: jq + coreutils only. No python/yq/shellcheck at runtime.
#   - every helper is fail-safe; callers always exit 0.
#
# This file only DEFINES functions/vars; it performs no work on source.

# --------------------------------------------------------------------------
# config: env-driven with sane defaults. cfg() honors an explicitly-set var
# (even empty string) as intentional; only a TRULY-UNSET var falls back.
# Numeric getters coerce to digits and fall back when empty/non-numeric so a
# bad override (e.g. AGENTOPS_DREAM_TIMEOUT=fast) can never reach arithmetic
# or an external binary.  (Finding: cfg empty-string + unvalidated numerics.)
# --------------------------------------------------------------------------

cfg() {
  # cfg NAME DEFAULT  -> prints value; set-but-empty counts as set.
  local name="$1" def="$2"
  if [ "${!name+x}" = "x" ]; then
    printf '%s' "${!name}"
  else
    printf '%s' "$def"
  fi
}

cfg_num() {
  # cfg_num NAME DEFAULT  -> integer only; non-numeric/empty -> DEFAULT.
  local name="$1" def="$2" v
  v=$(cfg "$name" "$def")
  v=$(printf '%s' "$v" | tr -dc '0-9')
  [ -n "$v" ] || v="$def"
  printf '%s' "$v"
}

cfg_disable()    { cfg AGENTOPS_DREAM_DISABLE ""; }
cfg_model()      { cfg AGENTOPS_DREAM_MODEL "claude-haiku-4-5-20251001"; }
cfg_min_interval(){ cfg_num AGENTOPS_DREAM_MIN_INTERVAL 1800; }
cfg_max_per_day(){ cfg_num AGENTOPS_DREAM_MAX_PER_DAY 8; }
cfg_threshold()  { cfg AGENTOPS_DREAM_EVIDENCE_THRESHOLD "0.7"; }
cfg_promote()    { cfg AGENTOPS_DREAM_PROMOTE "apply"; }
cfg_timeout()    { cfg_num AGENTOPS_DREAM_TIMEOUT 120; }
cfg_memory_dir() { cfg AGENTOPS_DREAM_MEMORY_DIR ""; }
cfg_max_bytes()  { cfg_num AGENTOPS_DREAM_MAX_BYTES 60000; }
cfg_mirror()     { cfg AGENTOPS_DREAM_MIRROR_AGENTS "1"; }
cfg_max_destructive() { cfg_num AGENTOPS_DREAM_MAX_DESTRUCTIVE 6; }

# threshold as a 0-100 integer for bash 3.2 integer comparison.
threshold_centi() {
  local t; t=$(cfg_threshold)
  # accept 0.7 / .7 / 70 / 0 ; coerce to centi (0-100); default 70.
  t=$(printf '%s' "$t" | awk '
    { v=$0+0; if (v<=1 && v>0) v=v*100; if ($0=="0") v=0;
      v=int(v+0.5); if (v<0) v=0; if (v>100) v=100; print v }')
  [ -n "$t" ] || t=70
  printf '%s' "$t"
}

# --------------------------------------------------------------------------
# logging + secret hygiene
# --------------------------------------------------------------------------

LOG_DIR="${HOME}/.claude/agentops"
LOG_FILE="${LOG_DIR}/dream.log"

log() {
  # log MESSAGE... -> appends a redacted, timestamped line. Never fails.
  mkdir -p "$LOG_DIR" 2>/dev/null || true
  local ts
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "?")
  printf '%s %s\n' "$ts" "$*" | redact >>"$LOG_FILE" 2>/dev/null || true
}

# redact: AGGRESSIVE masker for the LOG and for the DATA region sent to the
# model. Broadened well beyond the original key-name-only rule.
# (Findings: generic/.env/url-cred secrets unredacted.)
#
# NOTE: a separate, CONSERVATIVE masker (redact_write) is used for content
# written BACK into memory files, to avoid mangling ordinary prose.
redact() {
  sed -E \
    -e 's#(://[^:/@[:space:]]+):[^@/[:space:]]+@#\1:[REDACTED]@#g' \
    -e 's/AKIA[0-9A-Z]{16}/[REDACTED_AWS_KEY]/g' \
    -e 's/ASIA[0-9A-Z]{16}/[REDACTED_AWS_KEY]/g' \
    -e 's/(gh[pousr]_)[A-Za-z0-9]{20,}/\1[REDACTED]/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/[REDACTED_PAT]/g' \
    -e 's/xox[baprs]-[A-Za-z0-9-]{10,}/[REDACTED_SLACK]/g' \
    -e 's/sk-[A-Za-z0-9_-]{16,}/[REDACTED_SK]/g' \
    -e 's/(eyJ[A-Za-z0-9_-]{8,})\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/[REDACTED_JWT]/g' \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----/[REDACTED_PRIVATE_KEY]/g' \
    -e 's/([Bb]earer )[A-Za-z0-9._-]{12,}/\1[REDACTED]/g' \
    -e 's/^([A-Z][A-Z0-9_]{2,}[[:space:]]*=[[:space:]]*).{8,}$/\1[REDACTED_VALUE]/g' \
    -e 's/([A-Za-z0-9_]*(secret|token|password|passwd|api[_-]?key|client[_-]?secret|access[_-]?key|private[_-]?key|dsn)[A-Za-z0-9_]*[[:space:]]*[:=][[:space:]]*)"?[^"[:space:]]{6,}/\1[REDACTED_VALUE]/Ig' \
    2>/dev/null || cat
}

# redact_write: HIGH-PRECISION only -- for bytes written back into memory
# files. Drops the broad KEY=VALUE rule so legitimate prose like
# "the token: bearer of bad news" is not corrupted.
# (Finding: redact() corrupts non-secret body content.)
redact_write() {
  # C locale: otherwise sed stops at the first byte that is not valid UTF-8.
  LC_ALL=C sed -E \
    -e 's#(://[^:/@[:space:]]+):[^@/[:space:]]+@#\1:[REDACTED]@#g' \
    -e 's/AKIA[0-9A-Z]{16}/[REDACTED_AWS_KEY]/g' \
    -e 's/ASIA[0-9A-Z]{16}/[REDACTED_AWS_KEY]/g' \
    -e 's/(gh[pousr]_)[A-Za-z0-9]{20,}/\1[REDACTED]/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/[REDACTED_PAT]/g' \
    -e 's/xox[baprs]-[A-Za-z0-9-]{10,}/[REDACTED_SLACK]/g' \
    -e 's/sk-[A-Za-z0-9_-]{16,}/[REDACTED_SK]/g' \
    -e 's/(eyJ[A-Za-z0-9_-]{8,})\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/[REDACTED_JWT]/g' \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----/[REDACTED_PRIVATE_KEY]/g' \
    2>/dev/null || cat
}

# secret_present: the OP REJECT GATE. Must be >= redact() so any op carrying a
# secret is rejected rather than silently masked. Covers the same generic
# KEY=VALUE / KEY: VALUE secret-name pattern plus the .env-shaped long value.
# (Finding: secret_present weaker than redact.)
secret_present() {
  # reads stdin; rc 0 if a secret-shape is found.
  grep -Eiq \
    -e '://[^:/@[:space:]]+:[^@/[:space:]]+@' \
    -e 'AKIA[0-9A-Z]{16}' \
    -e 'ASIA[0-9A-Z]{16}' \
    -e 'gh[pousr]_[A-Za-z0-9]{20,}' \
    -e 'github_pat_[A-Za-z0-9_]{20,}' \
    -e 'xox[baprs]-[A-Za-z0-9-]{10,}' \
    -e 'sk-[A-Za-z0-9_-]{16,}' \
    -e 'eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}' \
    -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' \
    -e '[Bb]earer [A-Za-z0-9._-]{12,}' \
    -e '[A-Za-z0-9_]*(secret|token|password|passwd|api[_-]?key|client[_-]?secret|access[_-]?key|private[_-]?key|dsn)[A-Za-z0-9_]*[[:space:]]*[:=][[:space:]]*"?[^"[:space:]]{6,}' \
    -e '^[A-Z][A-Z0-9_]{2,}[[:space:]]*=[[:space:]]*.{12,}$' \
    2>/dev/null
}

# --------------------------------------------------------------------------
# binary resolution
# --------------------------------------------------------------------------

claude_bin() {
  # robust: aliases do not load in a non-interactive hook shell.
  local b
  # explicit override wins. Set AGENTOPS_DREAM_CLAUDE_BIN to an absolute path or a
  # name on PATH when the default `claudex`-first resolution points at an
  # unconfigured/non-headless wrapper. An override that resolves to nothing fails
  # closed (no dream) rather than silently falling back to a different binary.
  b="${AGENTOPS_DREAM_CLAUDE_BIN:-}"
  if [ -n "$b" ]; then
    if [ -x "$b" ]; then printf '%s' "$b"; return 0; fi
    b=$(command -v "$b" 2>/dev/null) && { printf '%s' "$b"; return 0; }
    return 1
  fi
  b=$(command -v claudex 2>/dev/null) && { printf '%s' "$b"; return 0; }
  b=$(command -v claude 2>/dev/null)  && { printf '%s' "$b"; return 0; }
  if [ -x "${HOME}/.claude/local/claude" ]; then
    printf '%s' "${HOME}/.claude/local/claude"; return 0
  fi
  return 1
}

timeout_bin() {
  local b
  b=$(command -v timeout 2>/dev/null)  && { printf '%s' "$b"; return 0; }
  b=$(command -v gtimeout 2>/dev/null) && { printf '%s' "$b"; return 0; }
  return 1
}

# --------------------------------------------------------------------------
# memory dir + state/staging dirs
# --------------------------------------------------------------------------

sanitize_cwd() {
  # absolute cwd -> Claude Code project-dir slug. Claude replaces every character
  # except ASCII letters and digits with one '-' per UTF-16 unit, so '/', '.',
  # '_', spaces and Japanese all count. Missing one of them derives a directory
  # that does not exist, and the Stop hook silently does nothing.
  jq -rn --arg s "$1" '[$s | explode[] |
    if (. >= 48 and . <= 57) or (. >= 65 and . <= 90) or (. >= 97 and . <= 122) then [.] | implode
    elif . > 65535 then "--" else "-" end] | join("")'
}

memory_dir_from_cwd() {
  # honor explicit override; else derive from cwd.
  local cwd="$1" ovr
  ovr=$(cfg_memory_dir)
  if [ -n "$ovr" ]; then printf '%s' "$ovr"; return 0; fi
  [ -n "$cwd" ] || return 1
  printf '%s/%s/memory' "$(projects_dir)" "$(sanitize_cwd "$cwd")"
}

projects_dir() {
  # Claude Code keeps projects under CLAUDE_CONFIG_DIR when it is set.
  local dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  printf '%s/projects' "${dir%/}"
}

state_key() {
  # stable key for a memory dir path (used to namespace state/staging/lock).
  printf '%s' "$1" | sed -e 's#/#-#g' -e 's#^-##'
}

state_dir_for()   { printf '%s/state/%s' "$LOG_DIR" "$(state_key "$1")"; }
staging_dir_for() { printf '%s/staging/%s' "$LOG_DIR" "$(state_key "$1")"; }

# --------------------------------------------------------------------------
# slug + id safety
#   logical id  = frontmatter name (may contain spaces; in-file value only).
#   on-disk slug = sanitized, safe charset, used for FILENAME and [[token]].
# (Findings: path traversal, sed-injection, fingerprint churn, link parse.)
# --------------------------------------------------------------------------

ID_SAFE_RE='^[A-Za-z0-9._-]+$'

is_safe_id() {
  # rc 0 if arg is a safe bare slug (no /, no .., no leading dot/dash).
  case "$1" in
    ""|.|..) return 1 ;;
    */*|*..*) return 1 ;;
    .*|-*) return 1 ;;
  esac
  printf '%s' "$1" | grep -Eq "$ID_SAFE_RE"
}

slugify() {
  # arbitrary text -> safe slug. Collapses unsafe chars to '-', trims,
  # lowercases nothing (preserve case), caps length, ensures non-empty.
  local s
  s=$(printf '%s' "$1" \
        | tr '\t\r\n' '   ' \
        | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^[-.]+//; s/[-.]+$//' \
        | cut -c1-80)
  [ -n "$s" ] || s="entry"
  printf '%s' "$s"
}

# --------------------------------------------------------------------------
# frontmatter parsing (between a first line '---' and the next '---' line)
#   Fences may end in blanks or CR, and a BOM may precede the first one.
#   Without a fence on the first line the whole file is the body.
# --------------------------------------------------------------------------

FM_AWK='
  function fence(s) { sub(/[ \t\r]+$/,"",s); return s=="---" }
  NR==1 { sub(/^\357\273\277/,"") }
'

entry_readable() {
  # rc 0 if FILE splits into frontmatter and body without losing text. Anything
  # else (no closing fence, prose between two rules, a name or description that
  # spans lines, NUL bytes) must be left alone and stay pending.
  [ -f "$1" ] && [ -r "$1" ] || return 1
  LC_ALL=C tr -d '\000' <"$1" | cmp -s - "$1" || return 1
  LC_ALL=C awk "$FM_AWK"'
    NR==1 { if (!fence($0)) exit; f=1; next }
    fence($0) { f=0; exit }
    { sub(/[ \t\r]+$/,"") }
    $0=="" || (/^#/ && key!="") { next }
    /^[A-Za-z0-9_-]+[ \t]*:/ { key=$0; sub(/[ \t]*:.*/,"",key); next }
    key=="" || key=="name" || key=="description" || !/^[ \t-]/ { exit }
    END { exit f }
  ' "$1" 2>/dev/null
}

fm_block() {
  # prints the frontmatter block (without the fences or CR) of FILE.
  LC_ALL=C awk "$FM_AWK"'
    NR==1 { if (!fence($0)) exit; next }
    fence($0) { printf "%s", block; exit }
    { sub(/\r$/,""); block=block $0 "\n" }
  ' "$1" 2>/dev/null
}

# scalar(S): the value of a one-line YAML scalar, quoted or plain. "odd" is set when
# YAML would read S differently or not at all; the text is then kept as it stands.
SCALAR_AWK='
  function scalar(s,  q,out,i,c,d) {
    odd=0
    sub(/^[ \t]+/,"",s); sub(/[ \t\r]+$/,"",s)
    q=substr(s,1,1)
    if (q!="\"" && q!="\047") return s
    for (i=2; i<=length(s); i++) {
      c=substr(s,i,1); d=substr(s,i+1,1)
      if (q=="\"" && c=="\\") {
        if (d=="\"" || d=="\\") c=""; else odd=1
        out=out c d; i++
      } else if (c!=q) out=out c
      else if (q=="\047" && d==q) { out=out c; i++ }
      else if (substr(s,i+1) ~ /^([ \t]+#.*)?$/) return out
      else break
    }
    odd=1
    gsub(/^"|"$/,"",s)
    return s
  }
'

fm_field() {
  # fm_field FILE KEY (top-level scalar) -> value (trimmed, first match).
  local f="$1" k="$2"
  fm_block "$f" | LC_ALL=C awk -v k="$k" "$SCALAR_AWK"'
    $0 ~ "^"k"[ \t]*:" {
      sub("^"k"[ \t]*:","",$0)
      print scalar($0); exit
    }'
}

fm_type() {
  # metadata.type, or the top-level type without one:
  #   user|feedback|project|reference   the type
  #   (nothing)                         the entry has no type
  #   ?                                 it has one that is not exactly one of these
  # Only project and reference are public, so a doubtful type must never read as one.
  fm_block "$1" | LC_ALL=C awk "$SCALAR_AWK"'
    function seen(s) {
      if (s !~ /^[ \t]*["\047]/) sub(/[ \t]+#.*$/,"",s)
      s=scalar(s)
      if (odd) s="?"
      if (s !~ /^(user|feedback|project|reference)$/ || (type!="" && type!=s)) s="?"
      type=s
    }
    /^[ \t]*(#.*)?$/ { next }
    { match($0,/^[ \t]*/); depth=RLENGTH }
    # A deeper line below a type belongs to its value.
    typed && depth>at { type="?" }
    { typed=0 }
    # A sequence under metadata is not a mapping, even with an unindented dash.
    meta && (!inner || depth<=inner) && /^[ \t]*-([ \t]|$)/ { type="?"; meta=0; next }
    depth==0 {
      meta=0; inner=0
      if ($0 ~ /^["\047]?metadata["\047]?[ \t]*:/) {
        sub(/^[^:]*:[ \t]*/,"")
        if ($0=="" || $0 ~ /^#/) meta=1
        else type="?"
        next
      }
    }
    meta && !inner { inner=depth }
    (depth==0 || (meta && depth==inner)) && /^[ \t]*["\047]?type["\047]?[ \t]*:/ {
      if ($0 !~ /^[ \t]*(type|"type"|\047type\047)[ \t]*:[ \t]/) type="?"
      typed=1; at=depth
      sub(/^[^:]*:/,""); seen($0)
    }
    END { printf "%s", type }'
}

settled_type() {
  # settled_type CURRENT PROPOSED -> the type to write. The model may correct a type,
  # but not make an entry public that was private or whose type is unknown.
  case "$1:$2" in
    *:user|*:feedback|project:project|project:reference|reference:project|reference:reference) printf '%s' "$2" ;;
    *) printf '%s' "$1" ;;
  esac
}

fm_flagged() {
  # prints "1" if the entry is flagged (metadata.flagged: true or flagged: true).
  if fm_block "$1" | grep -Eiq "flagged[\"']?[[:space:]]*:[[:space:]]*[\"']?(true|yes)"; then printf '1'; else printf '0'; fi
}

fm_front() {
  # fm_front FILE [flag] -> FILE up to its closing fence, byte for byte. With "flag",
  # only metadata.flagged is set to true. Prints nothing without frontmatter.
  LC_ALL=C awk -v flag="${2:-}" '{ raw=$0 }'"$FM_AWK"'
    NR==1 { if (!fence($0)) exit; print raw; next }
    fence($0) {
      cr=(raw ~ /\r$/) ? "\r" : ""
      if (flag!="") {
        for (i=1; i<=n; i++) if (line[i] ~ /^[ \t]*["\047]?flagged["\047]?[ \t]*:/) {
          sub(/:.*/,": true" cr,line[i]); flag=""
        }
        for (i=1; i<n && flag!=""; i++)
          if (line[i] ~ /^metadata[ \t]*:[ \t\r]*(#.*)?$/ && match(line[i+1],/^[ \t]+[^ \t\r-]/)) {
            line[i]=line[i] "\n" substr(line[i+1],1,RLENGTH-1) "flagged: true" cr; flag=""
          }
        if (flag!="") line[++n]="flagged: true" cr
      }
      for (i=1; i<=n; i++) print line[i]
      print raw
      exit
    }
    { line[++n]=raw }
  ' "$1" 2>/dev/null
}

entry_name_of() {
  # logical name (frontmatter name). tabs/newlines -> space; trimmed.
  local n
  n=$(fm_field "$1" name | tr '\t\r\n' '   ' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  [ -n "$n" ] || n=$(basename "$1" .md)
  printf '%s' "$n"
}

# entry_id_of: the STABLE identity used for fingerprint/index/links.
# Keyed on the ON-DISK FILENAME (slug), which is unique by construction and
# stable across content edits -- a name edit is a content-change of the same
# file, not delete+add. (Finding: fingerprint keyed on mutable name.)
entry_id_of() {
  basename "$1" .md
}

body_of() {
  # prints the body: all lines after the frontmatter, or all lines without one.
  LC_ALL=C awk "$FM_AWK"'
    NR==1 && fence($0) { f=1; next }
    f { if (fence($0)) f=0; next }
    { print }
  ' "$1" 2>/dev/null
}

keeps_body() {
  # keeps_body NEW OLD TMP -> rc 0 if NEW's body starts with all of OLD's body
  # (secrets masked). TMP is a scratch path.
  local size
  entry_readable "$1" && entry_readable "$2" || return 1
  body_of "$2" | redact_write >"$3" || return 1
  [ "$(body_of "$2" | wc -l)" -eq "$(wc -l <"$3")" ] || return 1
  size=$(wc -c <"$3") || return 1
  body_of "$1" | head -c "$((size))" | cmp -s - "$3"
}

# --------------------------------------------------------------------------
# versions
#   version_of  raw content; decides whether a file is still the one we read.
#   digest_of   content with secrets masked; what the fingerprint stores.
# --------------------------------------------------------------------------

hash_stdin() {
  local h
  h=$(shasum 2>/dev/null) || h=$(cksum | tr ' ' '-')
  printf '%s' "${h%% *}"
}

version_of() {
  # "-" means that nothing has this name, in any letter case the volume folds.
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then printf -- '-'; return 0; fi
  [ -f "$1" ] && [ -r "$1" ] || { printf '?'; return 0; }
  hash_stdin <"$1"
}

digest_of() { cat "$1" 2>/dev/null | redact | hash_stdin; }

# --------------------------------------------------------------------------
# fingerprint + delta
#   id = on-disk slug (stable). MEMORY.md is EXCLUDED so the worker's own
#   index write never re-triggers a dream. Duplicate slugs are impossible
#   (filename is unique), so no silent collision.
# --------------------------------------------------------------------------

entry_files() {
  # entry_files MEMDIR -> one path per entry. Skips the index, whatever letter
  # case a case-insensitive volume gives it, and names no line format can hold.
  local dir="$1" f
  for f in "$dir"/*.md; do
    [ -e "$f" ] || continue
    [ "$f" -ef "$dir/MEMORY.md" ] && continue
    case "${f##*/}" in MEMORY.md|*[$'\t\r\n']*) continue ;; esac
    printf '%s\n' "$f"
  done
}

entry_ids() { entry_files "$1" | while IFS= read -r f; do entry_id_of "$f"; done | sort; }

fingerprint() {
  # fingerprint MEMDIR -> lines "id<TAB>digest" sorted by id.
  entry_files "$1" | while IFS= read -r f; do
    printf '%s\t%s\n' "$(entry_id_of "$f")" "$(digest_of "$f")"
  done | sort
}

fingerprint_delta() {
  # fingerprint_delta CUR_FILE OLD_FILE -> ids that are NEW or CHANGED.
  # Deletions alone do NOT appear (we only emit ids present in CUR).
  local cur="$1" old="$2"
  if [ ! -s "$old" ]; then
    awk -F'\t' '{print $1}' "$cur"
    return 0
  fi
  # lines present in cur but not byte-identical in old -> id is new/changed.
  comm -23 <(sort "$cur") <(sort "$old") | awk -F'\t' '{print $1}' | sort -u
}

listing_version() {
  # One hash over everything that the index and the mirror are made from. The body counts,
  # because a secret in it keeps an entry out of the mirror. Text that no list shows
  # unmasked is masked here too.
  local f
  entry_files "$1" | while IFS= read -r f; do
    printf '%s\n' "$f"
    LC_ALL=C redact 2>/dev/null <"$f"
    fm_block "$f" | redact_write
  done | hash_stdin
}

lists_stale() {
  # lists_stale STATE_DIR MEMDIR -> rc 0 if the index and mirror must be rebuilt.
  # They show entries that the model has not processed yet, so the fingerprint cannot
  # tell. "listed" holds the listing_version they show; "unlisted" exists from the first
  # change until they are rebuilt. Audit mode changes no list.
  [ "$(cfg_promote)" != "audit" ] || return 1
  [ ! -f "$1/unlisted" ] || return 0
  if [ -f "$1/listed" ]; then [ "$(cat "$1/listed")" != "$(listing_version "$2")" ]
  else [ -s "$1/fingerprint" ]; fi
}

# --------------------------------------------------------------------------
# lock: atomic via mkdir; stale reclaim is race-safe via a per-pid token.
# (Finding: stale-lock TOCTOU allows two workers.)
# --------------------------------------------------------------------------

LOCK_STALE_SECS=900

_now() { date +%s 2>/dev/null || echo 0; }

# The returned handle is an empty directory unique to this acquisition.
# rmdir on that exact name is the ownership check and the release in one step.
lock_acquire() {
  local ld lease now stamp
  ld="$(state_dir_for "$1")/lock"
  mkdir -p "$(dirname "$ld")" || return 1
  if ! mkdir "$ld" 2>/dev/null; then
    now=$(_now)
    stamp=$(stat -c %Y "$ld" 2>/dev/null || stat -f %m "$ld" 2>/dev/null) || return 1
    [ "$((now - stamp))" -ge "$LOCK_STALE_SECS" ] || return 1
    # An abandoned lock from the previous format contains a plain owner file.
    if [ -f "$ld/owner" ]; then rm "$ld/owner" 2>/dev/null || return 1; fi
    for lease in "$ld"/lease.*; do
      [ -d "$lease" ] || break
      now=$(_now)
      stamp=$(stat -c %Y "$lease" 2>/dev/null || stat -f %m "$lease" 2>/dev/null) || return 1
      [ "$((now - stamp))" -ge "$LOCK_STALE_SECS" ] || return 1
      rmdir "$lease" 2>/dev/null || return 1
    done
    # Also recover an interrupted acquisition. Never remove a populated lock.
    rmdir "$ld" 2>/dev/null && mkdir "$ld" 2>/dev/null || return 1
  fi
  lease=$(mktemp -d "$ld/lease.XXXXXXXX" 2>/dev/null) || return 1
  set -- "$ld"/lease.*
  if [ "$#" != 1 ] || [ "$1" != "$lease" ]; then
    rmdir "$lease" 2>/dev/null
    return 1
  fi
  printf '%s' "$lease"
}

lock_release() {
  case "$1" in
    */lock/lease.*) rmdir "$1" 2>/dev/null && rmdir "${1%/*}" 2>/dev/null ;;
  esac
  return 0
}

# --------------------------------------------------------------------------
# workspace: the one directory that holds the files of a run. SIGKILL skips every
# trap, so the next start of any run removes what a finished run left here.
# "owner" says whose it is: pid, host, lease. "commit" names the temp file that
# the run may have had next to a file it was replacing.
# --------------------------------------------------------------------------

WORK_ROOT="${LOG_DIR}/work"
WORK=""

workspace_root_ok() { [ -d "$WORK_ROOT" ] && [ ! -L "$WORK_ROOT" ] && [ -O "$WORK_ROOT" ]; }

workspace_open() {
  # workspace_open LEASE -> sets WORK. No text goes in before the owner is recorded.
  mkdir -p "$WORK_ROOT" 2>/dev/null && workspace_root_ok || return 1
  WORK=$(mktemp -d "$WORK_ROOT/run.XXXXXXXX" 2>/dev/null) || { WORK=""; return 1; }
  printf '%s\n%s\n%s\n' "$$" "$(uname -n)" "$1" >"$WORK/owner.new" && mv -f "$WORK/owner.new" "$WORK/owner" && return 0
  rm -rf "${WORK:?}"
  WORK=""
  return 1
}

idle_for() {
  # idle_for PATH SECS -> rc 0 if PATH was last modified at least SECS ago.
  local stamp
  stamp=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null) || return 1
  [ "$(($(_now) - stamp))" -ge "$2" ]
}

worker_alive() {
  # The pid may have been reused by another program. Without ps, any process counts.
  local args
  args=$(ps -ww -o args= -p "$1" 2>/dev/null)
  case "$args" in *dream-worker.sh*) return 0 ;; ?*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null
}

workspace_finished() {
  # rc 0 only if the run that owns workspace DIR cannot be running any more.
  local pid="" host="" lease=""
  if [ -f "$1/owner" ]; then
    { IFS= read -r pid; IFS= read -r host; lease=$(cat); } <"$1/owner"
  fi
  case "$pid" in ''|*[!0-9]*) idle_for "$1" "$LOCK_STALE_SECS"; return ;; esac
  if [ "$host" = "$(uname -n)" ]; then ! worker_alive "$pid"; return; fi
  # A pid of another host or container says nothing here. A running worker keeps its lease fresh.
  idle_for "$1" "$LOCK_STALE_SECS" && { [ ! -d "$lease" ] || idle_for "$lease" "$LOCK_STALE_SECS"; }
}

workspace_remove() {
  # Remove workspace DIR and the temp file it recorded, after checking both paths.
  local run="${1#"$WORK_ROOT"/run.}" tmp
  [ "$1" = "$WORK_ROOT/run.$run" ] && [ "${#run}" = 8 ] || return 1
  case "$run" in *[!A-Za-z0-9]*) return 1 ;; esac
  workspace_root_ok && [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] || return 1
  if [ -f "$1/commit" ]; then
    tmp=$(cat "$1/commit") || return 1
    # The name holds this run's id, so no other run or program uses it.
    if [ "${tmp##*/}" = ".dwtmp.$run" ] && [ -f "$tmp" ] && [ ! -L "$tmp" ] && [ -O "$tmp" ]; then
      rm -f "$tmp" 2>/dev/null || return 1
    fi
  fi
  rm -rf "${1:?}" 2>/dev/null
}

workspace_reclaim() {
  local dir
  for dir in "$WORK_ROOT"/run.*; do
    [ -d "$dir" ] && [ "$dir" != "$WORK" ] && workspace_finished "$dir" || continue
    if workspace_remove "$dir"; then log "workspace: removed $dir of a finished run"
    else log "workspace: $dir could not be removed"; fi
  done
}

# --------------------------------------------------------------------------
# rate limiting: min interval + max/day, per memory-dir.
# --------------------------------------------------------------------------

rate_file_for() { printf '%s/rate' "$(state_dir_for "$1")"; }

rate_ok() {
  # rate_ok MEMDIR -> rc 0 if allowed by min-interval AND max/day.
  local dir="$1" rf last cnt day today now interval maxd
  rf=$(rate_file_for "$dir")
  interval=$(cfg_min_interval)
  maxd=$(cfg_max_per_day)
  now=$(_now)
  today=$(date -u +%Y%m%d 2>/dev/null || echo 0)
  last=0; cnt=0; day="$today"
  if [ -f "$rf" ]; then
    last=$(awk 'NR==1{print $1+0}' "$rf" 2>/dev/null)
    day=$(awk 'NR==2{print $1}' "$rf" 2>/dev/null)
    cnt=$(awk 'NR==3{print $1+0}' "$rf" 2>/dev/null)
    [ "$day" = "$today" ] || cnt=0
  fi
  if [ "$((now - last))" -lt "$interval" ]; then return 1; fi
  if [ "$cnt" -ge "$maxd" ]; then return 1; fi
  return 0
}

rate_record() {
  # rate_record MEMDIR -> bump last-run + daily counter.
  local dir="$1" rf last cnt day today now
  rf=$(rate_file_for "$dir")
  mkdir -p "$(dirname "$rf")" 2>/dev/null || true
  now=$(_now)
  today=$(date -u +%Y%m%d 2>/dev/null || echo 0)
  cnt=0; day="$today"
  if [ -f "$rf" ]; then
    day=$(awk 'NR==2{print $1}' "$rf" 2>/dev/null)
    cnt=$(awk 'NR==3{print $1+0}' "$rf" 2>/dev/null)
    [ "$day" = "$today" ] || cnt=0
  fi
  cnt=$((cnt + 1))
  printf '%s\n%s\n%s\n' "$now" "$today" "$cnt" >"$rf" 2>/dev/null || true
}

# --------------------------------------------------------------------------
# body refinement guard (fail-closed)
#   The dreaming contract is REFINEMENT-ONLY: a proposed replacement body can
#   never be null, empty, whitespace-only, or drastically smaller than the
#   body it replaces. Reject -> caller skips the op, original file untouched.
# (Finding: model "new_body": null was written as the literal string "null",
#  wiping the entry body.)
# --------------------------------------------------------------------------

body_guard_ok() {
  # body_guard_ok NEW_BODY_FILE ORIG_FILE -> rc 0 if NEW is an acceptable
  # replacement for ORIG's body.
  local nf="$1" of="$2" stripped ns os
  [ -f "$nf" ] && entry_readable "$of" || return 1
  stripped=$(tr -d '[:space:]' <"$nf" 2>/dev/null)
  [ -n "$stripped" ] || return 1          # empty / whitespace-only
  [ "$stripped" = "null" ] && return 1    # literal null leaked from JSON
  ns=$(wc -c <"$nf" 2>/dev/null | tr -dc '0-9'); [ -n "$ns" ] || ns=0
  os=$(body_of "$of" 2>/dev/null | wc -c | tr -dc '0-9'); [ -n "$os" ] || os=0
  # refinement sharpens, it does not erase: if the original body is
  # substantial, refuse a replacement smaller than half of it.
  if [ "$os" -ge 200 ] && [ "$ns" -lt $((os / 2)) ]; then return 1; fi
  return 0
}

# --------------------------------------------------------------------------
# commit_file: the only function that changes a memory entry, MEMORY.md or
# AGENTS.md. Whatever the caller checked earlier, it checks again right before
# the change: the lock is still ours, and the destination is still the version
# the new content was made from. LOCKDIR is set by the worker.
# A change is one rename of a complete, compared temp file, so a failure leaves
# the old file in place. No copy of the old content is kept: it could be read later.
# The temp file is recorded in the workspace first, so that a killed run's is found.
# --------------------------------------------------------------------------

lock_owned() {
  # rc 0 while this run holds the lock; also restarts its stale timer. A worker
  # whose lease was reclaimed can never pass this again: lease names are unique.
  [ -n "${LOCKDIR:-}" ] && [ -d "$LOCKDIR" ] && touch -c "$LOCKDIR" 2>/dev/null
}

resolve_inside() {
  # Follow a symlink DEST to the file it names, but never out of DEST's directory.
  local p="$1" link n=0 root real
  root=$(cd "${1%/*}" 2>/dev/null && pwd -P) || return 1
  while [ -L "$p" ]; do
    n=$((n + 1)); [ "$n" -le 20 ] || return 1
    link=$(readlink "$p") || return 1
    case "$link" in /*) p="$link" ;; *) p="${p%/*}/$link" ;; esac
  done
  real=$(cd "${p%/*}" 2>/dev/null && pwd -P) || return 1
  case "$real/" in "$root"/*) printf '%s/%s' "$real" "${p##*/}" ;; *) return 1 ;; esac
}

COMMIT_TMP=""
commit_file() {
  # commit_file DEST EXPECTED [SRC]
  #   EXPECTED  version_of DEST that this change is based on; "-" = must not exist.
  #   SRC       file with the new content; without it DEST is removed.
  # rc 1 = refused or failed, DEST untouched.
  local dest="$1" expected="$2" src="${3:-}" rc=1
  if [ -n "$src" ]; then
    dest=$(resolve_inside "$dest") || { log "commit: $1 leads outside its directory -> refused"; return 1; }
    [ -n "$WORK" ] || return 1
    COMMIT_TMP="${dest%/*}/.dwtmp.${WORK##*/run.}"
    printf '%s' "$COMMIT_TMP" >"$WORK/commit" && (umask 077; set -C; : >"$COMMIT_TMP") 2>/dev/null ||
      { COMMIT_TMP=""; return 1; }
    # Keep the mode of an existing file.
    [ ! -f "$dest" ] || cp -p "$dest" "$COMMIT_TMP" 2>/dev/null
    cat "$src" >"$COMMIT_TMP" 2>/dev/null && cmp -s "$src" "$COMMIT_TMP" || { commit_discard; return 1; }
  fi
  if [ "$(version_of "$dest")" != "$expected" ]; then
    log "commit: $dest is not the version this change was made from -> refused"
  elif ! lock_owned; then
    log "commit: lock lost -> refused ($dest)"
  elif [ -z "$src" ]; then
    rm -f "$dest" 2>/dev/null && rc=0
  elif [ "$expected" = "-" ]; then
    # link(2) fails if the name was taken meanwhile. mv -n is for volumes without links.
    if ln "$COMMIT_TMP" "$dest" 2>/dev/null; then rc=0
    elif [ "$(version_of "$dest")" = "-" ]; then
      mv -n "$COMMIT_TMP" "$dest" 2>/dev/null && [ ! -e "$COMMIT_TMP" ] && rc=0
    fi
  else
    mv -f "$COMMIT_TMP" "$dest" 2>/dev/null && rc=0
  fi
  commit_discard
  return "$rc"
}

commit_discard() {
  [ -z "$COMMIT_TMP" ] || rm -f "$COMMIT_TMP" 2>/dev/null
  COMMIT_TMP=""
}

# --------------------------------------------------------------------------
# managed-block upsert: rewrite ONLY between markers; never touch the rest.
# --------------------------------------------------------------------------

managed_block_upsert() {
  # managed_block_upsert FILE START END <stdin=block-content>
  # If file lacks the markers, append a fresh block. An edit made meanwhile is
  # kept: the block is rebuilt on top of it.
  local file="$1" start="$2" end="$3" content expected old try rc=1
  # Never replace a link that leads elsewhere, for example into a dotfiles store.
  if [ -L "$file" ] && ! resolve_inside "$file" >/dev/null; then log "block: $file links outside its directory -> skip"; return 0; fi
  content=$(cat) || return 1
  case "$content" in *"$start"*|*"$end"*) return 1 ;; esac
  [ -n "$WORK" ] && printf '%s\n' "$content" >"$WORK/block" || return 1
  for try in 1 2 3; do
    # The version is taken before the text is read: commit_file then refuses the
    # result if the file changed in between.
    old=/dev/null
    if [ -e "$file" ]; then
      old="$file"
      expected=$(version_of "$file")
    else
      expected=$(version_of "$file")
      [ "$expected" = "-" ] || expected=$(version_of "$(resolve_inside "$file")")
    fi
    awk -v s="$start" -v e="$end" -v cf="$WORK/block" '
      function body( line,rc) {
        while ((rc=getline line < cf)>0) print line
        if (rc<0) exit 1
        close(cf)
      }
      index($0,s) { if ($0!=s || state!=0) exit 1; print; body(); state=1; next }
      index($0,e) { if ($0!=e || state!=1) exit 1; print; state=2; next }
      state!=1 { print }
      END {
        if (state==1) exit 1
        if (!state) { print ""; print s; body(); print e }
      }
    ' "$old" >"$WORK/block.new" || break
    if [ "$expected" != "-" ] && cmp -s "$old" "$WORK/block.new"; then rc=0; break; fi
    commit_file "$file" "$expected" "$WORK/block.new" && { rc=0; break; }
    lock_owned || break
  done
  rm -f "$WORK/block" "$WORK/block.new"
  return "$rc"
}

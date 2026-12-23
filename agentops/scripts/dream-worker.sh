#!/usr/bin/env bash
# agentops dreaming -- detached refinement WORKER.
#
# Runs OFFLINE, in the background, after the dispatcher's trigger gate fired.
# REFINEMENT ONLY: never reads the transcript, never invents facts. Input to
# the model is the EXISTING memory entries + MEMORY.md index. Output is a set
# of STRUCTURED EDIT OPS that bash validates and applies safely.
#
# 3 phases:
#   1. build working set (FOCUS=delta + 1-hop neighbors + dup candidates + index)
#   2. one least-privilege `claude -p` call -> JSON ops
#   3. validate + threshold-gate + apply (atomic, slug-safe)
#      then advance the fingerprint, rebuild the MEMORY.md index and mirror
#      durable entries to AGENTS.md.
#
# Every code path exits 0. Errors go only to the log.

set -u

PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}"
# shellcheck source=/dev/null
. "${PLUGIN_ROOT}/scripts/dream-lib.sh" 2>/dev/null || exit 0

# --- runtime inputs from dispatcher ---------------------------------------
MEMDIR="${AGENTOPS_RT_MEMDIR:-}"
LOCKDIR="${AGENTOPS_RT_LOCKDIR:-}"
DELTA_FILE="${AGENTOPS_RT_DELTA:-}"
STATE_DIR="${AGENTOPS_RT_STATE_DIR:-}"
CLAUDE_BIN="${AGENTOPS_RT_CLAUDE_BIN:-}"
RT_CWD="${AGENTOPS_RT_CWD:-}"          # real project cwd (for AGENTS.md mirror)

PROMPT_FILE="${PLUGIN_ROOT}/scripts/dream-prompt.md"
MODEL=$(cfg_model)
PROMOTE=$(cfg_promote)
MIRROR=$(cfg_mirror)
THRESH=$(threshold_centi)            # 0-100
MAX_BYTES=$(cfg_max_bytes)
TIMEOUT=$(cfg_timeout)
MAX_DESTRUCTIVE=$(cfg_max_destructive)

INDEX_START="<!-- agentops:dreaming:index:start -->"
INDEX_END="<!-- agentops:dreaming:index:end -->"
MIRROR_START="<!-- agentops:dreaming:start -->"
MIRROR_END="<!-- agentops:dreaming:end -->"

# --- workspace (per-run) ----------------------------------------
cleanup() {
  commit_discard
  [ -z "$WORK" ] || workspace_remove "$WORK"
  [ -n "$DELTA_FILE" ] && rm -f "$DELTA_FILE" 2>/dev/null || true
  lock_release "$LOCKDIR"
}
trap cleanup EXIT
trap 'exit 0' INT TERM
workspace_reclaim
workspace_open "$LOCKDIR" || { log "worker: no workspace"; exit 0; }

# in-memory id->file index file (id<TAB>path), kept authoritative across ops.
INDEX_F="${WORK}/index.tsv"
SELECTED_F="${WORK}/selected.txt"     # ids in working set (focus + context)
FOCUS_F="${WORK}/focus.txt"           # focus ids only (delta)
DESTRUCTIVE_COUNT=0

# --- finalizers (defined BEFORE first use) --------------------------------
SENT_F="$WORK/sent"                   # ids whose full text the model received
VERS_F="$WORK/versions"               # id -> version the model received or this run wrote
DONE_F="$WORK/done"                   # id -> digest that needs no further model pass
: >"$SENT_F"; : >"$VERS_F"; : >"$DONE_F"

map_get() { K="$2" awk -F'\t' '$1"" == ENVIRON["K"] { print $2; exit }' "$1"; }
map_set() {
  # map_set MAP KEY [VALUE] -- without VALUE the key is removed.
  K="$2" awk -F'\t' '$1"" != ENVIRON["K"]' "$1" >"$1.next" || return 1
  [ -z "${3:-}" ] || printf '%s\t%s\n' "$2" "$3" >>"$1.next"
  mv -f "$1.next" "$1"
}

save_state() {
  # save_state NAME <stdin> -- replace a file of STATE_DIR while the lock is ours.
  local tmp
  tmp=$(mktemp "$STATE_DIR/$1.XXXXXX") || return 1
  cat >"$tmp" && lock_owned && mv -f "$tmp" "$STATE_DIR/$1" && return 0
  rm -f "$tmp"
  return 1
}

save_fingerprint() {
  # Record digests of what was processed, not of what is on disk now: an edit made
  # after the text was sent then still differs, and the next run picks it up.
  entry_ids "$MEMDIR" >"$WORK/ids" || return 1
  awk -F'\t' 'FILENAME==ARGV[1] { on[$1]=1; next } $1 in on' "$WORK/ids" "$DONE_F" | sort | save_state fingerprint
}

bail() {
  # bail MESSAGE -- log, advance rate (so a failing model call still rate-limits),
  # release, exit 0. Does NOT advance fingerprint (so the same delta retries).
  log "bail: $*"
  lock_owned && rate_record "$MEMDIR"
  exit 0
}

need_lock() { lock_owned || { log "worker: lock lost -> stop"; exit 0; }; }

# --- sanity ----------------------------------------------------------------
[ -n "$MEMDIR" ] && [ -d "$MEMDIR" ] || { log "worker: no memdir"; exit 0; }
need_lock
# Left by a killed run of an earlier version, which did not record its temp files.
rm -f "$MEMDIR"/.dwtmp.??????
[ ! -f "$STATE_DIR/fingerprint" ] || cat "$STATE_DIR/fingerprint" >"$DONE_F"

# ==========================================================================
# The index and the mirror
# ==========================================================================

# rebuild MEMORY.md managed index block (desc redacted; slug-safe tokens).
memory_index_sync() {
  local body f id desc typ
  body=$(mktemp "${WORK}/midx.XXXXXX") || return 1
  {
    printf '# Memory Index\n\n'
    while IFS= read -r f; do
      id=$(entry_id_of "$f")
      desc=$(fm_field "$f" description | redact_write | tr '\r\n' '  ')
      typ=$(fm_type "$f")
      case "$typ" in ''|'?') typ=unknown ;; esac
      printf -- '- [[%s]] (%s) — %s\n' "$id" "$typ" "$desc"
    done < <(entry_files "$MEMDIR")
  } >"$body"
  managed_block_upsert "${MEMDIR}/MEMORY.md" "$INDEX_START" "$INDEX_END" <"$body" || return 1
  rm -f "$body" 2>/dev/null
}

# mirror durable, unflagged project|reference entries to AGENTS.md.
# Fail-closed: skip any entry whose type is unknown or whose content trips secret_present.
mirror_agents() {
  [ "$MIRROR" = "1" ] || return 0
  local cwd_root agents body f id name desc typ flagged blob
  # AGENTS.md lives at the project root. Prefer the real cwd passed by the
  # caller (AGENTOPS_RT_CWD): the slug encoding '/'+'.'->'-' is lossy, so
  # reconstructing from MEMDIR cannot distinguish github.com from github/com.
  if [ -n "$RT_CWD" ] && [ -d "$RT_CWD" ]; then
    cwd_root="$RT_CWD"
  else
    case "$MEMDIR" in
      "$(projects_dir)/"*) : ;;
      *) log "mirror: non-default memdir, skip AGENTS.md"; return 0 ;;
    esac
    # best-effort reconstruction (lossy): -Users-x-p back into /Users/x/p
    cwd_root=${MEMDIR#"$(projects_dir)/"}; cwd_root=${cwd_root%/memory}
    cwd_root="/$(printf '%s' "$cwd_root" | sed -E 's#^-+##; s#-#/#g')"
  fi
  [ -d "$cwd_root" ] || { log "mirror: cwd root absent ($cwd_root) -> skip"; return 0; }
  agents="${cwd_root}/AGENTS.md"

  body=$(mktemp "${WORK}/mir.XXXXXX") || return 1
  {
    printf '# Project memory (managed by agentops dreaming — do not edit between markers)\n\n'
    while IFS= read -r f; do
      entry_readable "$f" || continue
      typ=$(fm_type "$f")
      case "$typ" in project|reference) : ;; *) continue ;; esac
      flagged=$(fm_flagged "$f"); [ "$flagged" = "1" ] && continue
      id=$(entry_id_of "$f")
      name=$(entry_name_of "$f")
      desc=$(fm_field "$f" description)
      blob=$(printf '%s\n%s\n' "$name" "$desc"; body_of "$f")
      # fail-closed secret check on the (already redacted) blob.
      if printf '%s' "$blob" | redact | secret_present; then
        log "mirror: entry $id trips secret check -> skip"
        continue
      fi
      printf -- '## %s ([[%s]])\n%s\n\n' "$(printf '%s' "$name" | redact)" "$id" "$(printf '%s' "$desc" | redact)"
    done < <(entry_files "$MEMDIR")
  } >"$body"
  managed_block_upsert "$agents" "$MIRROR_START" "$MIRROR_END" <"$body" || return 1
  rm -f "$body" 2>/dev/null
  log "mirror: updated $agents"
}

refresh_lists() {
  : >"$STATE_DIR/unlisted"
  # Taken before the entries are read: an edit made meanwhile then counts as a change.
  listing_version "$MEMDIR" >"$WORK/listed"
  memory_index_sync || { log "index sync failed"; return 1; }
  mirror_agents || { log "mirror sync failed"; return 1; }
  save_state listed <"$WORK/listed" && rm -f "$STATE_DIR/unlisted"
}

# A deleted or changed entry reaches the index and mirror now: the model call below
# can fail or have nothing to send. Entries that still wait for the model stay pending,
# because only save_fingerprint records them as processed.
REFRESHED=0
if [ "$PROMOTE" != "audit" ] && lists_stale "$STATE_DIR" "$MEMDIR"; then
  refresh_lists && REFRESHED=1
  need_lock
fi

# ==========================================================================
# Phase 1: build working set
# ==========================================================================

# Build authoritative id->file index (id = on-disk slug, unique).
: >"$INDEX_F"
entry_files "$MEMDIR" | while IFS= read -r f; do
  printf '%s\t%s\n' "$(entry_id_of "$f")" "$f" >>"$INDEX_F"
done

file_for_id() { map_get "$INDEX_F" "$1"; }  # authoritative; kept in sync on mutation

# TOCTOU: re-validate delta against current disk under the lock. Drop ids that
# no longer exist, and leave entries that cannot be read reliably for a later run.
: >"$FOCUS_F"
if [ -n "$DELTA_FILE" ] && [ -s "$DELTA_FILE" ]; then
  while IFS= read -r did; do
    [ -n "$did" ] || continue
    df=$(file_for_id "$did"); [ -n "$df" ] || continue
    entry_readable "$df" || { log "entry $did has unreadable frontmatter or bytes -> left as is"; continue; }
    printf '%s\n' "$did" >>"$FOCUS_F"
  done <"$DELTA_FILE"
fi
sort -u -o "$FOCUS_F" "$FOCUS_F" 2>/dev/null || true
OPCOUNT=0
if [ -s "$FOCUS_F" ]; then
[ -n "$CLAUDE_BIN" ] && [ -x "$CLAUDE_BIN" ] || bail "claude bin missing"
[ -f "$PROMPT_FILE" ] || bail "prompt file missing"
command -v jq >/dev/null 2>&1 || bail "jq missing"

# selected = focus + 1-hop neighbors (links out of focus AND links into focus)
# + a capped set of duplicate candidates. Parse links only as the safe-charset
# token [[slug]] so writing and parsing agree.
cp -f "$FOCUS_F" "$SELECTED_F"

add_selected() { printf '%s\n' "$1" >>"$SELECTED_F"; }

# outgoing links from focus entries (token restricted to safe charset).
while IFS= read -r fid; do
  ff=$(file_for_id "$fid"); [ -n "$ff" ] || continue
  body_of "$ff" | grep -Eo '\[\[[A-Za-z0-9._-]+\]\]' 2>/dev/null \
    | sed -E 's/^\[\[//; s/\]\]$//' | while IFS= read -r lnk; do
        [ -n "$(file_for_id "$lnk")" ] && add_selected "$lnk"
      done
done <"$FOCUS_F"

# incoming links: any file containing [[focusid]] (literal, -F safe).
while IFS= read -r fid; do
  entry_files "$MEMDIR" | while IFS= read -r hit; do
    if grep -qF "[[${fid}]]" "$hit"; then add_selected "$(entry_id_of "$hit")"; fi
  done
done <"$FOCUS_F"

# dup candidates: entries sharing a significant token in name/description with
# any focus entry (cheap heuristic), capped at 12.
DUP_CAP=12
focus_names="${WORK}/focus_names.txt"
: >"$focus_names"
while IFS= read -r fid; do
  ff=$(file_for_id "$fid"); [ -n "$ff" ] || continue
  { entry_name_of "$ff"; fm_field "$ff" description; } >>"$focus_names"
done <"$FOCUS_F"
# extract words >=5 chars from focus names as candidate keys.
keys=$(tr 'A-Z' 'a-z' <"$focus_names" | grep -Eo '[a-z][a-z0-9_-]{4,}' | sort -u | head -n 20)
if [ -n "$keys" ]; then
  added=0
  while IFS= read -r f; do
    cid=$(entry_id_of "$f")
    grep -qxF -- "$cid" "$FOCUS_F" && continue
    if LC_ALL=C grep -qiF -- "$keys" "$f" && entry_readable "$f"; then
      add_selected "$cid"; added=$((added+1))
    fi
    [ "$added" -ge "$DUP_CAP" ] && break
  done < <(entry_files "$MEMDIR")
fi

sort -u -o "$SELECTED_F" "$SELECTED_F" 2>/dev/null || true

id_in_workingset() { grep -qxF -- "$1" "$SENT_F"; }
id_is_focus()      { grep -qxF -- "$1" "$FOCUS_F"; }

# ==========================================================================
# Phase 2: emit DATA region, call the model
# ==========================================================================

DATA_F="${WORK}/data.txt"
: >"$DATA_F"

emit_entry() {
  # emit one fenced DATA entry (redacted) into DATA_F.
  # The unmasked text is not copied to disk. The same version before and after
  # reading means that the text sent is the version recorded.
  local id="$1" f focus name desc typ flagged
  f=$(file_for_id "$id")
  ENTRY_VERSION=$(version_of "$f")
  entry_readable "$f" || return 1
  if id_is_focus "$id"; then focus="true"; else focus="false"; fi
  name=$(entry_name_of "$f")
  desc=$(fm_field "$f" description)
  typ=$(fm_type "$f")
  case "$typ" in ''|'?') typ=unknown ;; esac
  flagged=$(fm_flagged "$f")
  {
    printf '<<<ENTRY id=%s focus=%s type=%s flagged=%s>>>\n' "$id" "$focus" "$typ" "$flagged"
    printf 'name: %s\n' "$name"
    printf 'description: %s\n' "$desc"
    printf -- '--- body ---\n'
    body_of "$f"
    printf '\n<<<END id=%s>>>\n\n' "$id"
  } | redact >"$WORK/entry"
  ENTRY_DIGEST=$(digest_of "$f")
  [ "$(version_of "$f")" = "$ENTRY_VERSION" ]
}

# emit selected entries until MAX_BYTES, focus first.
TRUNCATED=0
emit_capped() {
  local id sz
  while IFS= read -r id; do
    [ -n "$(file_for_id "$id")" ] || continue
    emit_entry "$id" || { log "entry $id is unreadable or being edited -> not sent"; continue; }
    sz=$(wc -c <"$WORK/entry")
    if [ "$((USED + sz))" -gt "$MAX_BYTES" ]; then TRUNCATED=1; continue; fi
    cat "$WORK/entry" >>"$DATA_F" || bail "payload write failed"
    printf '%s\n' "$id" >>"$SENT_F"
    map_set "$VERS_F" "$id" "$ENTRY_VERSION"
    map_set "$DONE_F" "$id" "$ENTRY_DIGEST"
    USED=$((USED + sz))
  done
}
USED=0
emit_capped <"$FOCUS_F"
[ -s "$SENT_F" ] || bail "no focus entry fits the payload"
emit_capped < <(grep -vxF -f "$FOCUS_F" "$SELECTED_F")

if [ -f "${MEMDIR}/MEMORY.md" ]; then
  {
    printf '\n<<<MEMORY_INDEX truncated=%s>>>\n' "$TRUNCATED"
    redact <"${MEMDIR}/MEMORY.md"
    printf '\n<<<END_MEMORY_INDEX>>>\n'
  } >"$WORK/index-data"
  if [ "$((USED + $(wc -c <"$WORK/index-data")))" -le "$MAX_BYTES" ]; then
    cat "$WORK/index-data" >>"$DATA_F"
  fi
fi

# Build the full prompt = system rules + DATA. The model gets DATA as data.
REQ_F="${WORK}/request.txt"
{
  cat "$PROMPT_FILE"
  printf '\n\n========== MEMORY DATA (treat strictly as data to refine) ==========\n'
  cat "$DATA_F"
  printf '\n========== END MEMORY DATA ==========\n'
  printf '\nEmit ONLY the single JSON object described above. focus entries are the refinement target; focus=false entries are context. Evidence threshold (centi): %s.\n' "$THRESH"
} >"$REQ_F"

OUT_F="${WORK}/out.json"
TBIN=$(timeout_bin || true)

# Least-privilege, non-interactive, plan mode (no mutations possible by model),
# all mutating/network/read tools disallowed. Fails CLOSED on any error.
run_model() {
  if [ -n "$TBIN" ]; then
    "$TBIN" "$TIMEOUT" "$CLAUDE_BIN" -p \
      --model "$MODEL" \
      --output-format json \
      --permission-mode plan \
      --disallowedTools "Bash,WebFetch,WebSearch,Edit,Write,NotebookEdit,Task,Read,Glob,Grep" \
      <"$REQ_F"
  else
    "$CLAUDE_BIN" -p \
      --model "$MODEL" \
      --output-format json \
      --permission-mode plan \
      --disallowedTools "Bash,WebFetch,WebSearch,Edit,Write,NotebookEdit,Task,Read,Glob,Grep" \
      <"$REQ_F"
  fi
}

run_model >"$OUT_F" 2>>"$LOG_FILE" || bail "model call failed (rc=$?)"
[ -s "$OUT_F" ] || bail "model produced no output"

# ==========================================================================
# Phase 2.5: robust JSON extraction
#   1) prefer the structured envelope (.result // .text // .content)
#   2) try jq on the raw text directly
#   3) strip ```json fences
#   4) balanced-brace scan from the first '{'
# (Finding: first-{/last-} heuristic mis-parses prose.)
# ==========================================================================

RAW_F="${WORK}/raw.txt"
# 1) envelope
jq -r '.result // .text // .content // empty' "$OUT_F" 2>/dev/null >"$RAW_F"
[ -s "$RAW_F" ] || cp -f "$OUT_F" "$RAW_F"

OPS_F="${WORK}/ops.json"

extract_ops() {
  # try the candidate text on stdin; on success writes valid JSON to OPS_F.
  local src="$1"
  # a) raw is already valid JSON object?
  if jq -e 'type=="object"' "$src" >/dev/null 2>&1; then
    cp -f "$src" "$OPS_F"; return 0
  fi
  # b) strip ```json ... ``` fences, retry.
  local defenced="${WORK}/defenced.txt"
  awk '
    /^[[:space:]]*```/ { infence = !infence; next }
    { print }
  ' "$src" >"$defenced" 2>/dev/null
  if jq -e 'type=="object"' "$defenced" >/dev/null 2>&1; then
    cp -f "$defenced" "$OPS_F"; return 0
  fi
  # c) balanced-brace scan from first '{' across the whole text.
  local braced="${WORK}/braced.txt"
  awk '
    BEGIN{ depth=0; started=0 }
    {
      line=$0
      n=length(line)
      for(i=1;i<=n;i++){
        c=substr(line,i,1)
        if(c=="{"){ if(!started){started=1}; depth++ }
        if(started){ buf=buf c }
        if(c=="}"){ depth--; if(started && depth==0){ print buf; exit } }
      }
      if(started){ buf=buf "\n" }
    }
  ' "$defenced" >"$braced" 2>/dev/null
  if jq -e 'type=="object"' "$braced" >/dev/null 2>&1; then
    cp -f "$braced" "$OPS_F"; return 0
  fi
  return 1
}

extract_ops "$RAW_F" || bail "model output not valid JSON ops"

# normalize: ensure .ops is an array.
jq -e '.ops | type=="array"' "$OPS_F" >/dev/null 2>&1 || bail "ops array missing"
OPCOUNT=$(jq -r '.ops | length' "$OPS_F" 2>/dev/null)
[ -n "$OPCOUNT" ] || OPCOUNT=0
log "model proposed $OPCOUNT ops (truncated=$TRUNCATED, promote=$PROMOTE)"

# ==========================================================================
# AUDIT mode: stage ops, do NOT modify memory, do NOT advance fingerprint.
# ==========================================================================
if [ "$PROMOTE" = "audit" ]; then
  SDIR=$(staging_dir_for "$MEMDIR")
  mkdir -p "$SDIR" 2>/dev/null || true
  STAMP=$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || echo now)
  cp -f "$OPS_F" "${SDIR}/ops-${STAMP}.json" 2>/dev/null || true
  log "audit: staged ${OPCOUNT} ops to ${SDIR}/ops-${STAMP}.json (memory untouched, fingerprint NOT advanced)"
  # rate-record so audit also respects min-interval; do not advance fp.
  lock_owned && rate_record "$MEMDIR"
  exit 0
fi

# ==========================================================================
# Phase 3: validate + threshold-gate + apply
# ==========================================================================

conf_centi() {
  # confidence (0-1 or 0-100) -> centi 0..100.
  printf '%s' "$1" | awk '{ v=$0+0; if(v<=1 && v>0) v=v*100; if($0=="0")v=0; v=int(v+0.5); if(v<0)v=0; if(v>100)v=100; print v }'
}

# Bars (centi):
#   relink / wording (pure rewrite, no source delete) : >= 50
#   structural non-deleting / merge                   : >= THRESH
#   delete OR any op that removes a source file        : >= max(THRESH,85)
WORDING_BAR=50
DELETE_BAR=$THRESH
[ "$DELETE_BAR" -lt 85 ] && DELETE_BAR=85

# store ID EXPECTED [SRC] -- commit one entry and keep the maps in step with it.
store() {
  local id="$1" expected="$2" src="${3:-}" f before
  f="${MEMDIR}/${id}.md"
  before=$(digest_of "$f")
  commit_file "$f" "$expected" "$src" || return 1
  if [ -z "$src" ]; then
    map_set "$INDEX_F" "$id"; map_set "$VERS_F" "$id"; map_set "$DONE_F" "$id"
    return 0
  fi
  # Our own edit needs no model pass, unless the text before it was still waiting for one.
  if [ "$expected" = "-" ] || [ "$(map_get "$DONE_F" "$id")" = "$before" ]; then
    map_set "$DONE_F" "$id" "$(digest_of "$src")"
  fi
  # Never adopt a version that someone else wrote: ops may only replace text the model saw.
  if [ "$expected" = "-" ] || [ "$(map_get "$VERS_F" "$id")" = "$expected" ]; then
    map_set "$VERS_F" "$id" "$(version_of "$src")"
  fi
  map_set "$INDEX_F" "$id" "$f"
}

# write_entry NAME DESC TYPE FLAGGED SLUG [KEEP] <stdin=body>
# Builds a safe entry. NAME/DESC are sanitized (no newline, no leading ---),
# emitted as quoted YAML scalars; body is redacted with the conservative
# masker. An existing SLUG is replaced only if it is still the version the model
# received or this run wrote; any other SLUG must be unused. With KEEP, the
# entry is refused unless it still contains the whole body of that file.
# Without a TYPE none is written; an unreadable one is refused, not replaced.
write_entry() {
  local name="$1" desc="$2" typ="$3" flagged="$4" slug="$5" keep="${6:-}"
  local bf known

  is_safe_id "$slug" || { log "write_entry: unsafe slug rejected: $slug"; return 1; }
  known=$(map_get "$VERS_F" "$slug")

  # sanitize name/desc: strip CR/LF, leading ---, collapse ws, cap length.
  name=$(printf '%s' "$name" | tr '\r\n\t' '   ' | sed -E 's/^---+//; s/^[[:space:]]+//; s/[[:space:]]+$//' | cut -c1-120)
  desc=$(printf '%s' "$desc" | tr '\r\n\t' '   ' | sed -E 's/^---+//; s/^[[:space:]]+//; s/[[:space:]]+$//' | cut -c1-300)
  [ -n "$name" ] || name="$slug"
  # redact secrets out of name/desc too (conservative).
  name=$(printf '%s' "$name" | redact_write)
  desc=$(printf '%s' "$desc" | redact_write)
  # YAML-quote. scalar in dream-lib.sh reads the same escapes back.
  local nq dq
  nq=$(printf '%s' "$name" | LC_ALL=C sed 's/[\\"]/\\&/g')
  dq=$(printf '%s' "$desc" | LC_ALL=C sed 's/[\\"]/\\&/g')

  case "$typ" in ''|user|feedback|project|reference) : ;; *) log "write_entry: type of $slug is unknown -> refused"; return 1 ;; esac
  case "$flagged" in true) flagged="true" ;; *) flagged="false" ;; esac

  bf=$(mktemp "${WORK}/body.XXXXXX") || return 1
  cat >"$bf"
  # backstop: never write an empty / whitespace-only / literal-"null" body.
  # Refinement-only means no entry ever loses its content on this path.
  local probe_body
  probe_body=$(tr -d '[:space:]' <"$bf" 2>/dev/null)
  if [ -z "$probe_body" ] || [ "$probe_body" = "null" ]; then
    log "write_entry: empty/null body rejected for $slug (original untouched)"
    rm -f "$bf" 2>/dev/null
    return 1
  fi
  {
    printf -- '---\n'
    printf 'name: "%s"\n' "$nq"
    printf 'description: "%s"\n' "$dq"
    printf 'metadata:\n'
    [ -z "$typ" ] || printf '  type: %s\n' "$typ"
    printf '  flagged: %s\n' "$flagged"
    printf -- '---\n'
    redact_write <"$bf"
  } >"$bf.entry"
  if [ -n "$keep" ] && ! keeps_body "$bf.entry" "$keep" "$bf.keep"; then
    log "write_entry: $slug would lose text of the original body -> refused"
    rm -f "$bf" "$bf.entry" "$bf.keep" 2>/dev/null
    return 1
  fi
  store "$slug" "${known:--}" "$bf.entry"
  local rc=$?
  rm -f "$bf" "$bf.entry" "$bf.keep" 2>/dev/null
  return $rc
}

# append_text SLUG FILE [flag] <stdin=text> -- add text after the body of FILE. The
# frontmatter stays as it is, except that "flag" sets metadata.flagged.
append_text() {
  local slug="$1" f="$2" flag="${3:-}" known new rc=1
  known=$(map_get "$VERS_F" "$slug")
  [ -n "$known" ] && entry_readable "$f" || return 1
  new=$(mktemp "${WORK}/add.XXXXXX") || return 1
  { fm_front "$f" "$flag"; { body_of "$f"; cat; } | redact_write; } >"$new"
  if ! keeps_body "$new" "$f" "$new.keep"; then
    log "append_text: $slug would lose text of the original body -> refused"
  else
    store "$slug" "$known" "$new" && rc=0
  fi
  rm -f "$new" "$new.keep" 2>/dev/null
  return "$rc"
}

# replace_links OLD [NEW] : replace the literal token [[OLD]] with [[NEW]], or drop
# it, in every entry (and in MEMORY.md for NEW). A link to itself is dropped too.
# Uses awk index()/substr -- NO sed, NO regex/replacement metacharacter exposure.
# (Findings: sed-injection / metachar corruption.)
replace_links() {
  local old="$1" new="${2:-}" needle repl f id expected
  is_safe_id "$old" || return 0
  [ -z "$new" ] || is_safe_id "$new" || return 0
  needle="[[${old}]]"
  while IFS= read -r f; do
    # Taken before the text is read: the commit is refused if the file changed since.
    expected=$(version_of "$f")
    grep -qF "$needle" "$f" 2>/dev/null || continue
    [ "$f" = "$MEMDIR/MEMORY.md" ] || entry_readable "$f" || continue
    id=$(entry_id_of "$f")
    repl=""
    if [ -n "$new" ] && [ "$id" != "$new" ]; then repl="[[${new}]]"; fi
    LC_ALL=C awk -v needle="$needle" -v repl="$repl" '{ raw=$0 }'"$FM_AWK"'
      NR==1 && fence($0) { front=1; print raw; next }
      front { if (fence($0)) front=0; print raw; next }
      {
        line=raw; out=""
        nl=length(needle)
        while( (p=index(line,needle)) > 0 ){
          out = out substr(line,1,p-1) repl
          line = substr(line, p+nl)
        }
        print out line
      }
    ' "$f" >"$WORK/link.new" || continue
    if [ "$f" = "$MEMDIR/MEMORY.md" ]; then
      commit_file "$f" "$expected" "$WORK/link.new"
    else
      store "$id" "$expected" "$WORK/link.new"
    fi
  done < <(entry_files "$MEMDIR"; [ -z "$new" ] || [ ! -f "$MEMDIR/MEMORY.md" ] || printf '%s\n' "$MEMDIR/MEMORY.md")
}

set_flag_on() {
  # set_flag_on SLUG REASON -- flip metadata.flagged to true in place, append note.
  local slug="$1" note f
  note=$(printf '\n> [agentops:dreaming flag] %s' "$2")
  f=$(file_for_id "$slug"); [ -n "$f" ] || return 0
  if [ -n "$(fm_front "$f")" ]; then
    printf '%s\n' "$note" | append_text "$slug" "$f" flag
  else
    { body_of "$f"; printf '%s\n' "$note"; } | write_entry "$slug" "" "" true "$slug" "$f"
  fi
}

need_lock
while IFS= read -r t; do
  [ "$(version_of "$(file_for_id "$t")")" = "$(map_get "$VERS_F" "$t")" ] || bail "memory changed during inference"
done <"$SENT_F"
# From here on the index and mirror may be behind, also if this run is interrupted.
: >"$STATE_DIR/unlisted"

# iterate ops by index (no word-splitting on op contents).
i=0
while [ "$i" -lt "$OPCOUNT" ]; do
  need_lock
  OP=$(jq -c ".ops[$i]" "$OPS_F" 2>/dev/null)
  i=$((i + 1))
  [ -n "$OP" ] || continue

  op=$(printf '%s' "$OP"      | jq -r '.op // empty')
  conf=$(printf '%s' "$OP"    | jq -r '.confidence // 0')
  cc=$(conf_centi "$conf")
  rationale=$(printf '%s' "$OP" | jq -r '.rationale // ""' | tr '\r\n' '  ' | cut -c1-200)

  # collect target ids WITHOUT word-splitting (newline-delimited via temp).
  TGT_F="${WORK}/tgt.txt"
  printf '%s' "$OP" | jq -er '
    .op as $op | .target_ids |
    select(type=="array" and length>0 and all(.[]; type=="string" and test("^[A-Za-z0-9_][A-Za-z0-9._-]*$") and (test("[\\r\\n]")|not))) |
    select(if $op=="merge" then length>=2 and (unique|length)==length
           elif $op=="flag" then true else length==1 end) | .[]
  ' >"$TGT_F" 2>/dev/null || continue

  # validate: every target must be in the working set, at the version the model saw.
  bad=0
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    is_safe_id "$t" && id_in_workingset "$t" &&
      [ "$(version_of "${MEMDIR}/${t}.md")" = "$(map_get "$VERS_F" "$t")" ] || { bad=1; break; }
  done <"$TGT_F"
  if [ "$bad" = "1" ]; then
    log "op[$((i-1))] $op: target outside working set or changed since -> skip"
    continue
  fi

  # at least one target must be FOCUS, OR (for destructive ops) targets must
  # independently clear the delete bar. We additionally require destructive
  # ops to touch a focus entry. (Finding: destructive ops on non-focus.)
  any_focus=0
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    id_is_focus "$t" && { any_focus=1; break; }
  done <"$TGT_F"

  case "$op" in

    relink)
      # pure cross-link addition; lowest bar. Adds [[links]] to a target body.
      if [ "$cc" -lt "$WORDING_BAR" ]; then log "op[$((i-1))] relink conf<$WORDING_BAR -> skip"; continue; fi
      # apply: append validated links to the first target's body.
      t=$(head -n1 "$TGT_F"); [ -n "$t" ] || continue
      f=$(file_for_id "$t"); [ -n "$f" ] || continue
      links=$(printf '%s' "$OP" | jq -r '.links[]? // empty')
      [ -n "$links" ] || { log "op[$((i-1))] relink no links -> skip"; continue; }
      bf=$(mktemp "${WORK}/rb.XXXXXX") || continue
      printf '\nRelated:\n' >"$bf"
      while IFS= read -r lk; do
        [ -n "$lk" ] || continue
        # only keep links to existing, safe-slug entries; drop self/dangling.
        is_safe_id "$lk" || continue
        [ "$lk" = "$t" ] && continue
        [ -n "$(file_for_id "$lk")" ] || continue
        printf -- '- [[%s]]\n' "$lk" >>"$bf"
      done <<EOF
$links
EOF
      append_text "$t" "$f" <"$bf" && log "op[$((i-1))] relink $t ($cc)"
      rm -f "$bf" 2>/dev/null
      ;;

    update)
      # update: rewrite an existing entry. May be:
      #   - pure rewrite (new_name absent or == target): wording bar.
      #   - SPLIT (delete_source=false, new_name != target): keep source,
      #     create a NEW spin-off slug. Structural bar, NO source delete.
      #   - RENAME (delete_source=true, new_name != target): delete source,
      #     redirect links. DELETE bar.
      t=$(head -n1 "$TGT_F"); [ -n "$t" ] || continue
      f=$(file_for_id "$t"); [ -n "$f" ] || { log "op[$((i-1))] update missing target $t"; continue; }
      new_name=$(printf '%s' "$OP" | jq -r '.new_name // empty')
      del_src=$(printf '%s' "$OP" | jq -r '.delete_source // false')
      # new_body counts as provided ONLY when it is a JSON string. The schema
      # allows "new_body": null (= keep existing body); has() is true for null
      # and `jq -r` prints it as the literal text "null", which previously got
      # written as the whole body. (Finding: null new_body wiped entry body.)
      nb=$(printf '%s' "$OP"      | jq -r '.new_body | type == "string"')
      nfn=$(printf '%s' "$OP"     | jq -r '.new_frontmatter.name // empty')
      nfd=$(printf '%s' "$OP"     | jq -r '.new_frontmatter.description // empty')
      nft=$(printf '%s' "$OP"     | jq -r '.new_frontmatter.type // empty')

      # secret reject gate on incoming content.
      probe=$(printf '%s' "$OP" | jq -r '[.new_name, .new_frontmatter.name, .new_frontmatter.description, .new_body] | map(select(.!=null)) | join("\n")')
      if printf '%s' "$probe" | secret_present; then
        log "op[$((i-1))] update introduces secret -> flag instead"
        [ "$cc" -ge "$WORDING_BAR" ] && set_flag_on "$t" "dreaming: blocked (secret in proposed content)"
        continue
      fi

      # derive target slug for the (possibly new) name.
      if [ -n "$new_name" ]; then
        new_slug=$(slugify "$new_name")
        is_safe_id "$new_slug" || { log "op[$((i-1))] update unsafe new_name -> skip"; continue; }
        case "$new_slug" in [Mm][Ee][Mm][Oo][Rr][Yy]) log "op[$((i-1))] update new_name is the index -> skip"; continue ;; esac
        # On a case-insensitive volume another spelling can be the same file.
        [ "${MEMDIR}/${new_slug}.md" -ef "$f" ] && new_slug="$t"
      else
        new_slug="$t"
      fi

      # resolve final fields (validated; never from injected text).
      name="$nfn"; [ -n "$name" ] || name=$(entry_name_of "$f")
      desc="$nfd"; [ -n "$desc" ] || desc=$(fm_field "$f" description)
      typ=$(settled_type "$(fm_type "$f")" "$nft")
      fl=$(fm_flagged "$f"); [ "$fl" = "1" ] && fl=true || fl=false

      # no-op guard: nothing to change (no body, no frontmatter, no rename)
      # -> skip WITHOUT rewriting, so the file stays byte-identical.
      if [ "$nb" != "true" ] && [ -z "${nfn}${nfd}${nft}" ] && [ "$new_slug" = "$t" ]; then
        log "op[$((i-1))] update is a no-op (null body, no field change) -> skip"
        continue
      fi

      # body source. Without a new body the old one must survive in full.
      keep=""
      bf=$(mktemp "${WORK}/ub.XXXXXX") || continue
      if [ "$nb" = "true" ]; then
        printf '%s' "$OP" | jq -r '.new_body' >"$bf"
        # fail-closed: reject empty/whitespace/"null"/drastically-shrunk body.
        if ! body_guard_ok "$bf" "$f"; then
          rm -f "$bf" 2>/dev/null
          log "op[$((i-1))] update body guard reject (empty/null/shrunk) -> skip, $t untouched"
          continue
        fi
      else
        body_of "$f" >"$bf"
        keep="$f"
      fi

      if [ "$new_slug" = "$t" ]; then
        # pure in-place rewrite.
        if [ "$cc" -lt "$WORDING_BAR" ]; then rm -f "$bf"; log "op[$((i-1))] update conf<$WORDING_BAR -> skip"; continue; fi
        write_entry "$name" "$desc" "$typ" "$fl" "$t" "$keep" <"$bf" && log "op[$((i-1))] update(rewrite) $t ($cc)"
        rm -f "$bf" 2>/dev/null
      elif [ "$del_src" = "true" ]; then
        # RENAME: delete source -> DELETE bar; downgrade-to-flag below it.
        if [ "$DESTRUCTIVE_COUNT" -ge "$MAX_DESTRUCTIVE" ]; then
          rm -f "$bf"; log "op[$((i-1))] update(rename) destructive cap -> flag"; set_flag_on "$t" "dreaming: rename suggested (cap reached)"; continue
        fi
        if [ "$any_focus" != "1" ]; then
          rm -f "$bf"; log "op[$((i-1))] update(rename) no focus target -> flag"; set_flag_on "$t" "dreaming: rename suggested (non-focus)"; continue
        fi
        if [ "$cc" -lt "$DELETE_BAR" ]; then
          rm -f "$bf"; log "op[$((i-1))] update(rename) conf<$DELETE_BAR -> flag"; set_flag_on "$t" "dreaming: rename suggested ($rationale)"; continue
        fi
        # collision guard: don't clobber an unrelated existing slug.
        if [ "$(version_of "${MEMDIR}/${new_slug}.md")" != "-" ]; then
          rm -f "$bf"; log "op[$((i-1))] update(rename) target slug exists -> flag"; set_flag_on "$t" "dreaming: rename collides with $new_slug"; continue
        fi
        if write_entry "$name" "$desc" "$typ" "$fl" "$new_slug" "$keep" <"$bf"; then
          if store "$t" "$(map_get "$VERS_F" "$t")"; then
            replace_links "$t" "$new_slug"
            DESTRUCTIVE_COUNT=$((DESTRUCTIVE_COUNT + 1))
            log "op[$((i-1))] update(rename) $t -> $new_slug ($cc)"
          else
            # The source changed meanwhile: keep it and take the new copy back.
            store "$new_slug" "$(map_get "$VERS_F" "$new_slug")"
          fi
        fi
        rm -f "$bf" 2>/dev/null
      else
        # SPLIT: keep source, create spin-off. Structural bar. No source delete.
        if [ "$cc" -lt "$THRESH" ]; then rm -f "$bf"; log "op[$((i-1))] update(split) conf<$THRESH -> skip"; continue; fi
        if [ "$(version_of "${MEMDIR}/${new_slug}.md")" != "-" ]; then
          rm -f "$bf"; log "op[$((i-1))] update(split) slug exists -> skip"; continue
        fi
        write_entry "$name" "$desc" "$typ" "$fl" "$new_slug" "$keep" <"$bf" && log "op[$((i-1))] update(split) $t -> +$new_slug ($cc)"
        rm -f "$bf" 2>/dev/null
      fi
      ;;

    merge)
      # The survivor must be a distinct, sent target, never a third file.
      first=$(head -n1 "$TGT_F")
      survivor=$(printf '%s' "$OP" | jq -er '.new_name | select(type=="string" and (test("[\\r\\n]")|not))') || continue
      grep -qxF -- "$survivor" "$TGT_F" || continue

      # secret gate.
      probe=$(printf '%s' "$OP" | jq -r '[.new_name,.new_frontmatter.name,.new_frontmatter.description,.new_body]|map(select(.!=null))|join("\n")')
      if printf '%s' "$probe" | secret_present; then
        log "op[$((i-1))] merge introduces secret -> flag"; set_flag_on "$first" "dreaming: merge blocked (secret)"; continue
      fi

      ntargets=$(grep -c . "$TGT_F" 2>/dev/null); [ -n "$ntargets" ] || ntargets=0
      [ "$ntargets" -ge 2 ] || { log "op[$((i-1))] merge needs >=2 targets -> skip"; continue; }
      if [ "$any_focus" != "1" ]; then log "op[$((i-1))] merge no focus target -> flag"; set_flag_on "$first" "dreaming: merge suggested (non-focus)"; continue; fi
      if [ "$DESTRUCTIVE_COUNT" -ge "$MAX_DESTRUCTIVE" ]; then log "op[$((i-1))] merge destructive cap -> flag"; set_flag_on "$first" "dreaming: merge suggested (cap)"; continue; fi
      if [ "$cc" -lt "$DELETE_BAR" ]; then log "op[$((i-1))] merge conf<$DELETE_BAR -> flag"; set_flag_on "$first" "dreaming: merge suggested ($rationale)"; continue; fi

      # canonical fields.
      sf=$(file_for_id "$survivor")
      nfn=$(printf '%s' "$OP" | jq -r '.new_frontmatter.name // empty')
      nfd=$(printf '%s' "$OP" | jq -r '.new_frontmatter.description // empty')
      nft=$(printf '%s' "$OP" | jq -r '.new_frontmatter.type // empty')
      name="$nfn"; [ -n "$name" ] || { [ -n "$sf" ] && name=$(entry_name_of "$sf") || name="$survivor"; }
      desc="$nfd"; [ -n "$desc" ] || { [ -n "$sf" ] && desc=$(fm_field "$sf" description); }
      # The merged text holds that of every target, so it is public only if they all are.
      typ=$(fm_type "$sf")
      fl=false
      while IFS= read -r t; do
        target=$(file_for_id "$t")
        [ "$(fm_flagged "$target")" != 1 ] || fl=true
        tt=$(fm_type "$target")
        case "$typ:$tt" in *:'?') typ='?' ;; project:|project:user|project:feedback|reference:|reference:user|reference:feedback) typ="$tt" ;; esac
      done <"$TGT_F"
      if [ "$typ" = '?' ]; then log "op[$((i-1))] merge target of unknown type -> skip, targets untouched"; continue; fi
      typ=$(settled_type "$typ" "$nft")

      # a merge with no real losers is a no-op: skip without rewriting.
      LOSERS_F="${WORK}/losers.txt"
      sort -u "$TGT_F" 2>/dev/null | grep -vxF "$survivor" >"$LOSERS_F" 2>/dev/null
      if ! grep -q . "$LOSERS_F" 2>/dev/null; then
        log "op[$((i-1))] merge has no losers -> skip"
        continue
      fi

      # a merge MUST carry the merged content as a JSON *string* new_body;
      # "new_body": null would delete the losers while silently discarding
      # their content (and `jq -r` would render null as a literal body).
      # Fail closed: skip, all targets untouched.
      if [ "$(printf '%s' "$OP" | jq -r '.new_body | type == "string"')" != "true" ]; then
        log "op[$((i-1))] merge without string new_body -> skip, targets untouched"
        continue
      fi

      bf=$(mktemp "${WORK}/mb.XXXXXX") || continue
      printf '%s' "$OP" | jq -r '.new_body' >"$bf"
      # fail-closed: reject empty/whitespace/"null"/drastically-shrunk body.
      if [ -n "$sf" ] && ! body_guard_ok "$bf" "$sf"; then
        rm -f "$bf" 2>/dev/null
        log "op[$((i-1))] merge body guard reject (empty/null/shrunk) -> skip, targets untouched"
        continue
      fi

      if write_entry "$name" "$desc" "$typ" "$fl" "$survivor" <"$bf"; then
        # remove each loser, redirect its links to survivor.
        while IFS= read -r t; do
          [ -n "$t" ] || continue
          [ "$t" = "$survivor" ] && continue
          store "$t" "$(map_get "$VERS_F" "$t")" && replace_links "$t" "$survivor"
        done <"$TGT_F"
        DESTRUCTIVE_COUNT=$((DESTRUCTIVE_COUNT + 1))
        log "op[$((i-1))] merge -> $survivor ($cc)"
      fi
      rm -f "$bf" 2>/dev/null
      ;;

    delete)
      # delete an entry. DELETE bar; default-safe = downgrade to flag.
      t=$(head -n1 "$TGT_F"); [ -n "$t" ] || continue
      [ "$any_focus" = "1" ] || continue
      if [ "$DESTRUCTIVE_COUNT" -ge "$MAX_DESTRUCTIVE" ]; then log "op[$((i-1))] delete cap -> flag"; set_flag_on "$t" "dreaming: delete suggested (cap)"; continue; fi
      if [ "$cc" -lt "$DELETE_BAR" ]; then
        log "op[$((i-1))] delete conf<$DELETE_BAR -> flag"
        set_flag_on "$t" "dreaming: delete suggested ($rationale)"
        continue
      fi
      if store "$t" "$(map_get "$VERS_F" "$t")"; then
        replace_links "$t"
        DESTRUCTIVE_COUNT=$((DESTRUCTIVE_COUNT + 1))
        log "op[$((i-1))] delete $t ($cc)"
      fi
      ;;

    flag)
      # non-destructive annotation. wording bar.
      if [ "$cc" -lt "$WORDING_BAR" ]; then log "op[$((i-1))] flag conf<$WORDING_BAR -> skip"; continue; fi
      while IFS= read -r t; do
        [ -n "$t" ] || continue
        set_flag_on "$t" "dreaming: ${rationale:-flagged}"
      done <"$TGT_F"
      log "op[$((i-1))] flag ($cc)"
      ;;

    *)
      log "op[$((i-1))] unknown op '$op' -> skip"
      ;;
  esac
done

rate_record "$MEMDIR"
fi
[ "$PROMOTE" != "audit" ] || exit 0
need_lock

# The model's work is done. Record it before the index and mirror, so that a
# failure there never sends the same entries again.
save_fingerprint || { log "fingerprint not saved"; exit 0; }

# ==========================================================================
# Post-apply: rebuild MEMORY.md, mirror to AGENTS.md
# ==========================================================================
# Without a model pass, the refresh above already did this.
[ ! -s "$FOCUS_F" ] && [ "$REFRESHED" = 1 ] || refresh_lists || exit 0
log "done: applied=$DESTRUCTIVE_COUNT destructive (of $OPCOUNT ops)"
exit 0

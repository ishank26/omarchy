#!/bin/bash

# The launcher's optional Lumen section, driven against a stand-in
# `lumen-search stdio` worker that speaks the frozen NDJSON contract: what is
# asserted here is what the real worker answers.
#
# The section is opt-in, so most of what is checked is that nothing at all
# happens until it is asked for: no probe, no worker, no query. The rest is the
# protocol client -- two lanes, answers matched to the request they belong to,
# one clipboard owner, one activation path for keys and clicks.

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

require_quickshell "menu Lumen section"
require_command jq

qml_fixture_scratch
# Deliberately not in the fixture's bin/ for the absent run: that directory is
# on PATH, and a PATH with no lumen-search at all is what it needs.
mkdir -p "$QML_FIXTURE_TMP/mock"

# The menu copies through wl-copy directly, with no shell in between, so a
# stand-in on PATH is the whole clipboard: every argument it is handed is logged
# on a line of its own, and each call is closed with "--", so where one argument
# ends and the next begins is what the log says it is.
cat >"$QML_FIXTURE_TMP/bin/wl-copy" <<'SH'
#!/bin/bash
log=${WL_COPY_LOG:?}
for arg in "$@"; do printf '%s\n' "$arg" >>"$log"; done
printf -- '--\n' >>"$log"
SH
chmod +x "$QML_FIXTURE_TMP/bin/wl-copy"

# The setup row opens a terminal on `omarchy-file-search setup`. A stand-in on
# PATH records the command line instead of opening a window during the test.
cat >"$QML_FIXTURE_TMP/bin/omarchy-launch-floating-terminal-with-presentation" <<'SH'
#!/bin/bash
printf 'launch %s\n' "$*" >>"${LUMEN_LAUNCH_LOG:?}"
SH
chmod +x "$QML_FIXTURE_TMP/bin/omarchy-launch-floating-terminal-with-presentation"

# A stand-in `lumen-search stdio`: NDJSON in, NDJSON out, one answer per
# request, exits at EOF. Every request is logged, so the lanes the menu chose can
# be read back afterwards.
cat >"$QML_FIXTURE_TMP/mock/lumen-search" <<'SH'
#!/bin/bash

log=${LUMEN_MOCK_LOG:?}
eof_marker=${LUMEN_MOCK_EOF:?}

file_hit() {
  jq -cn --arg item "$1" --arg title "$2" --arg kind "$3" --arg snippet "$4" --arg path "$5" '
    {item: $item, kind: "file", title: $title, subtitle: $snippet,
     path: ("/tmp" + ($item | ltrimstr("file:"))), display_path: $path,
     match_kind: $kind, score: 0.9, previewable: true,
     copy_value: ("/tmp" + ($item | ltrimstr("file:"))),
     actions: ["open", "reveal", "copy_path"]}
  '
}

search_reply() {
  local id=$1 q=$2 keyword=$3 results
  case $q in
    *delay*)
      sleep 0.7
      results="[$(file_hit 'file:/tmp/stale.md' 'STALE hit' fts5 'stale' '~/Docs')]"
      ;;
    *quicklink*)
      # Opens and copies, and has nothing to reveal: its actions say so. Its
      # copy value is its URL, which is the only thing worth copying.
      results="[$(jq -cn '
        {item: "quicklink:docs", kind: "quicklink", title: "Docs site",
         subtitle: "https://example.com/docs", path: "", display_path: "",
         match_kind: "name", score: 0.7, previewable: false,
         copy_value: "https://example.com/docs", actions: ["open", "copy"]}
      ')]"
      ;;
    *empty*index*)
      jq -cn --argjson id "$id" '
        {id: $id, ok: true, op: "search", elapsed_ms: 0.2, lane: "keyword",
         semantic: "empty", status: "empty",
         message: "index not built: run omarchy-file-search build", results: []}
      '
      return
      ;;
    *nothing*)
      results="[]"
      ;;
    *broken*)
      results="[$(file_hit 'file:/tmp/broken.pdf' 'Broken file' fts5 'a file that cannot be read' '~/Docs')]"
      ;;
    *'<img'*)
      results="[$(file_hit 'file:/tmp/markup.md' '<img src="https://example.invalid/t">' fts5 'markup' '~/Docs')]"
      ;;
    *quote*|*roof*)
      if [[ $keyword == "true" ]]; then
        results="[$(file_hit 'file:/tmp/roof-quote.md' 'Roof quote.md' fts5 'bounded plain text from the file' '~/Docs'),$(file_hit 'file:/tmp/roof-index.md' 'Roof index' name 'index of roofs' '~/Notes')]"
      else
        results="[$(file_hit 'file:/tmp/roof-passage.md' 'Passage about roofs' semantic 'a passage about roofs' '~/Notes')]"
      fi
      ;;
    *)
      results="[$(file_hit 'file:/tmp/other.md' 'Other hit' fts5 'other' '~/Docs')]"
      ;;
  esac

  jq -cn --argjson id "$id" --argjson results "$results" \
    --arg lane "$([[ $keyword == "true" ]] && echo keyword || echo semantic)" '
    {id: $id, ok: true, op: "search", elapsed_ms: 0.4, lane: $lane,
     semantic: "ready", vectors_compared: 2, vectors_total: 2, results: $results}
  '
}

preview_reply() {
  local id=$1 item=$2
  case $item in
    *nothing*)
      results="[]"
      ;;
    *broken*)
      jq -cn --argjson id "$id" '{id: $id, ok: false, op: "preview", error: "cannot excerpt"}'
      return
      ;;
    # The answer for the row the cursor leaves arrives late on purpose, so the
    # pane has to reject it rather than draw it.
    *roof-index*) sleep 0.5 ;;
  esac
  jq -cn --argjson id "$id" --arg item "$item" '
    {id: $id, ok: true, op: "preview", elapsed_ms: 0.3, item: $item,
     title: (if ($item | contains("roof-quote")) then "Roof quote.md"
             elif ($item | contains("roof-index")) then "Roof index"
             elif ($item | contains("binary")) then "Binary blob"
             else "Preview title" end),
     path: "/tmp/preview.md", display_path: "~/Docs/preview.md",
     snippet: (if ($item | contains("binary")) then "" else "bounded plain text the worker excerpts" end),
     size_bytes: 4820, mtime_unix: 1763100000,
     encoding: (if ($item | contains("binary")) then "binary" else "UTF-8" end),
     match_kind: "fts5", actions: ["open", "reveal", "copy_path"]}
  '
}

while IFS= read -r line; do
  printf '%s\n' "$line" >>"$log"
  op=$(jq -r '.op' <<<"$line" 2>/dev/null) || continue
  [[ -n $op && $op != "null" ]] || continue
  id=$(jq -r '.id' <<<"$line")
  case $op in
    search) search_reply "$id" "$(jq -r '.q' <<<"$line")" "$(jq -r '.keyword' <<<"$line")" ;;
    preview) preview_reply "$id" "$(jq -r '.item' <<<"$line")" ;;
    act)
      item=$(jq -r '.item' <<<"$line")
      action=$(jq -r '.action' <<<"$line")
      # The quick link refuses in this stand-in, which is how the menu's own
      # error path gets a refusal of its own to keep.
      if [[ $item == quicklink:* ]]; then
        jq -cn --argjson id "$id" '{id: $id, ok: false, op: "act", error: "denied"}'
      elif [[ $action == copy || $action == copy_path ]]; then
        # stdio mode never forks a clipboard of its own: it validates and hands
        # the exact string back, and the host writes it.
        jq -cn --argjson id "$id" --arg action "$action" --arg item "$item" '
          {id: $id, ok: true, op: "act", action: $action, copied: true,
           copy_value: ($item | ltrimstr("file:"))}'
      else
        jq -cn --argjson id "$id" --arg action "$action" \
          '{id: $id, ok: true, op: "act", action: $action}'
      fi
      ;;
  esac
done

printf 'eof\n' >"$eof_marker"
exit 0
SH
chmod +x "$QML_FIXTURE_TMP/mock/lumen-search"

lumen_log="$QML_FIXTURE_TMP/lumen-requests.log"
lumen_eof="$QML_FIXTURE_TMP/lumen-eof"
lumen_copy_log="$QML_FIXTURE_TMP/lumen-copies.log"
lumen_launch_log="$QML_FIXTURE_TMP/lumen-launch.log"
: >"$lumen_log"
: >"$lumen_copy_log"
: >"$lumen_launch_log"

LUMEN_TEST_MODE=mock \
OMARCHY_FILE_SEARCH=1 \
OMARCHY_LUMEN_BIN="$QML_FIXTURE_TMP/mock/lumen-search" \
LUMEN_MOCK_LOG="$lumen_log" \
LUMEN_MOCK_EOF="$lumen_eof" \
WL_COPY_LOG="$lumen_copy_log" \
LUMEN_LAUNCH_LOG="$lumen_launch_log" \
  run_qml_fixture lumen-menu "the menu merges Lumen hits, previews them, and drops stale answers" Ui Commons

fixture_log=$QML_FIXTURE_LOG

requests=$(jq -s '.' "$lumen_log")

# The two lanes: the keyword search goes out with the keystroke, and the
# semantic one follows once the index says it is ready.
if ! jq -e --argjson log "$requests" '
  [ $log[] | select(.op == "search" and .q == "roof quote" and .keyword == true) ] as $lane1
  | [ $log[] | select(.op == "search" and .q == "roof quote" and .keyword == false) ] as $lane2
  | [ $log[] | select(.op == "search" and .q == "roof quote") ] as $all
  | ($lane1 | length) >= 1 and ($lane2 | length) >= 1
    and ([ $all[] | (.limit == 6 and .kind == "files,quicklinks") ] | all)
' <<<"$requests" >/dev/null; then
  printf '%s\n' "$requests" >&2
  fail "the menu sends one keyword lane and one semantic lane per query"
fi
pass "the menu sends one keyword lane and one semantic lane per query"

# A preview is asked for over the same pipe, for the row under the cursor.
if ! jq -e --argjson log "$requests" \
  '[ $log[] | select(.op == "preview" and .item == "file:/tmp/roof-quote.md") ] | length >= 1' <<<"$requests" >/dev/null; then
  printf '%s\n' "$requests" >&2
  fail "Tab asks the worker to preview the focused file"
fi
pass "Tab asks the worker to preview the focused file"

# A click on a file row is the same path the keys take: it sends the hit's own
# open, and the menu closes behind it.
if ! jq -e --argjson log "$requests" \
  '[ $log[] | select(.op == "act" and .item == "file:/tmp/roof-quote.md" and .action == "open") ] | length >= 1' <<<"$requests" >/dev/null; then
  printf '%s\n' "$requests" >&2
  fail "a click on a file row opens it"
fi
pass "a click on a file row opens it"

# And with Ctrl held, the same entry reveals instead.
if ! jq -e --argjson log "$requests" \
  '[ $log[] | select(.op == "act" and .item == "file:/tmp/roof-quote.md" and .action == "reveal") ] | length >= 1' <<<"$requests" >/dev/null; then
  printf '%s\n' "$requests" >&2
  fail "Ctrl+click on a file row reveals it"
fi
pass "Ctrl+click on a file row reveals it"

# "/" is files only: the request asks for files alone, with no quick links.
if ! jq -e --argjson log "$requests" \
  '[ $log[] | select(.op == "search" and .q == "roof" and .kind == "files") ] | length >= 1' <<<"$requests" >/dev/null; then
  printf '%s\n' "$requests" >&2
  fail "\"/\" asks the worker for files only"
fi
pass "\"/\" asks the worker for files only"

# A sum answers itself: no file search is asked for it, and none is shown.
if jq -e --argjson log "$requests" \
  '[ $log[] | select(.op == "search" and .q == "1480 * 1.085") ] | length > 0' <<<"$requests" >/dev/null; then
  printf '%s\n' "$requests" >&2
  fail "a sum suppresses the file search"
fi
pass "a sum suppresses the file search"

# What the menu put on the clipboard itself, as the argv wl-copy received. A
# quick link copies its URL -- never its title -- exactly once, even though the
# worker also answers "copied" with the same value.
copies=$(<"$lumen_copy_log")
if [[ $(grep -cxF -- 'https://example.com/docs' <<<"$copies") != 1 ]]; then
  printf '%s\n' "$copies" >&2
  fail "Ctrl+Shift+C copies a quick link's URL once"
fi
pass "Ctrl+Shift+C copies a quick link's URL once"
grep -qxF -- '--' <<<"$copies" || fail "the clipboard call is made at all" "$copies"
if grep -qxF -- 'Docs site' <<<"$copies"; then
  printf '%s\n' "$copies" >&2
  fail "a quick link's title is never what it copies"
fi
pass "a quick link's title is never what it copies"
# The sum, too: one copy, as one argument.
if [[ $(grep -cxF -- '1605.8' <<<"$copies") != 1 ]]; then
  printf '%s\n' "$copies" >&2
  fail "the calculator's answer is copied once"
fi
pass "the calculator's answer is copied once"

# The setup row is a real row: choosing it opens the guide in a terminal, on
# the command that walks through the folders and builds the index.
grep -qxF -- 'launch omarchy-file-search setup' "$lumen_launch_log" ||
  fail "the setup row opens omarchy-file-search setup in a terminal" "$(cat "$lumen_launch_log")"
pass "the setup row opens omarchy-file-search setup in a terminal"

# Closing the menu closes the worker's stdin, and the worker is what proves it.
for _ in {1..50}; do
  [[ -s $lumen_eof ]] && break
  sleep 0.1
done
[[ -s $lumen_eof ]] || fail "closing the menu closes the worker's stdin" "$(tail -5 "$fixture_log")"
pass "closing the menu closes the worker's stdin"

[[ -s $fixture_log ]] || fail "the fixture logged its run"
if grep -qiE "Cannot assign|Unable to assign|TypeError|ReferenceError|is not a function|Failed to start" "$fixture_log"; then
  sed -n '1,120p' "$fixture_log" >&2
  fail "the menu with lumen-search raises no QML errors"
fi
pass "the menu with lumen-search raises no QML errors"

# --- the opt-in -----------------------------------------------------------
# A worker on PATH, an index on disk, and file search never asked for: nothing
# starts, nothing is probed and nothing is sent -- until the flag appears, at
# which point the same open menu starts working without a restart.
cp "$QML_FIXTURE_TMP/mock/lumen-search" "$QML_FIXTURE_TMP/bin/lumen-search"
chmod +x "$QML_FIXTURE_TMP/bin/lumen-search"
rm -rf "$QML_FIXTURE_TMP/lumen-menu"
# A real home has the toggles directory by the time the shell starts; the
# watcher cannot watch a path that is not there yet, and the point of this run
# is the flag appearing in a directory that already exists.
mkdir -p "$QML_FIXTURE_TMP/home/.local/state/omarchy/toggles"
optin_log="$QML_FIXTURE_TMP/optin-requests.log"
: >"$optin_log"
LUMEN_TEST_MODE=optin \
OMARCHY_FILE_SEARCH= \
OMARCHY_LUMEN_BIN= \
LUMEN_MOCK_LOG="$optin_log" \
LUMEN_MOCK_EOF="$QML_FIXTURE_TMP/optin-eof" \
WL_COPY_LOG="$lumen_copy_log" \
  run_qml_fixture lumen-menu "file search follows the file-search toggle, live" Ui Commons

optin_requests=$(jq -s '.' "$optin_log" 2>/dev/null || printf '[]')
# The query typed before the toggle went on is answered afterwards, and that
# answer is what proves the worker started: everything before it had to be a
# silent no-op, so the toggle is what asked for it.
if ! jq -e --argjson log "$optin_requests" '
  [ $log[] | select(.op == "search" and .q == "roof quote") ] | length >= 1
' <<<"$optin_requests" >/dev/null; then
  printf '%s\n' "$optin_requests" >&2
  fail "turning the toggle on starts the search without a restart"
fi
pass "turning the toggle on starts the search without a restart"

# --- found on PATH --------------------------------------------------------
# The production path: no override, so the menu has to find the binary by
# walking PATH itself. The fixture's own bin/ is first on it.
rm -rf "$QML_FIXTURE_TMP/lumen-menu"
path_log="$QML_FIXTURE_TMP/path-requests.log"
: >"$path_log"
LUMEN_TEST_MODE=path \
OMARCHY_FILE_SEARCH=1 \
LUMEN_MOCK_LOG="$path_log" \
LUMEN_MOCK_EOF="$QML_FIXTURE_TMP/path-eof" \
WL_COPY_LOG="$lumen_copy_log" \
  run_qml_fixture lumen-menu "the menu finds lumen-search on PATH and searches with it" Ui Commons

jq -s -e 'any(.[]; .op == "search" and .q == "roof quote" and .keyword == true)' "$path_log" >/dev/null 2>&1 ||
  fail "a lumen-search found on PATH answers the menu's query" "$(cat "$path_log")"
pass "a lumen-search found on PATH answers the menu's query"

# The walk moves by re-pointing one FileView at the next candidate, so a PATH
# that names the same directory twice used to hand it the path it was already
# on -- a no-op that never answers -- and stop there for good. The binary sits
# past two copies of a directory that has none, and has to be found anyway.
mkdir -p "$QML_FIXTURE_TMP/empty" "$QML_FIXTURE_TMP/deep"
cp "$QML_FIXTURE_TMP/mock/lumen-search" "$QML_FIXTURE_TMP/deep/lumen-search"
chmod +x "$QML_FIXTURE_TMP/deep/lumen-search"
rm -rf "$QML_FIXTURE_TMP/lumen-menu"
dedupe_log="$QML_FIXTURE_TMP/dedupe-requests.log"
: >"$dedupe_log"
PATH="$QML_FIXTURE_TMP/empty:$QML_FIXTURE_TMP/empty:$QML_FIXTURE_TMP/deep:$PATH" \
LUMEN_TEST_MODE=path \
OMARCHY_FILE_SEARCH=1 \
LUMEN_MOCK_LOG="$dedupe_log" \
LUMEN_MOCK_EOF="$QML_FIXTURE_TMP/dedupe-eof" \
WL_COPY_LOG="$lumen_copy_log" \
  run_qml_fixture lumen-menu "a duplicated PATH directory does not stall the walk to lumen-search" Ui Commons

grep -qiE "Cannot assign|Unable to assign|TypeError|ReferenceError|is not a function|Failed to start" "$QML_FIXTURE_LOG" &&
  fail "a duplicated PATH directory raises no errors" "$(sed -n '1,120p' "$QML_FIXTURE_LOG")"
pass "a duplicated PATH directory raises no errors"

jq -s -e 'any(.[]; .op == "search" and .q == "roof quote" and .keyword == true)' "$dedupe_log" >/dev/null 2>&1 ||
  fail "a duplicated PATH directory still finds lumen-search in a later one" "$(cat "$dedupe_log" 2>/dev/null)"
pass "a duplicated PATH directory still finds lumen-search in a later one"

# --- without a worker -----------------------------------------------------
# With file search on but nothing installed, the launcher is exactly what it
# always was: its own search, no worker, no preview, nothing to fail. A real
# lumen-search may well be installed on the machine running this, so the search
# goes out on a PATH of directories that have none.
absent_path=""
while IFS= read -r dir; do
  [[ -n $dir && ! -e $dir/lumen-search ]] || continue
  absent_path="${absent_path:+$absent_path:}$dir"
done <<<"${PATH//:/$'\n'}"
[[ -n $absent_path ]] || fail "the absent-binary run has a PATH without lumen-search"

qml_fixture_scratch
# The binary the PATH runs left in the fixture's own bin/ has to go: that
# directory is prepended to PATH for every run, so it would be found here too.
rm -f "$QML_FIXTURE_TMP/bin/lumen-search"
rm -rf "$QML_FIXTURE_TMP/lumen-menu"
absent_log="$QML_FIXTURE_TMP/absent-requests.log"
: >"$absent_log"
PATH="$absent_path" \
LUMEN_TEST_MODE=absent \
OMARCHY_FILE_SEARCH=1 \
OMARCHY_LUMEN_BIN= \
LUMEN_MOCK_LOG="$absent_log" \
LUMEN_MOCK_EOF="$QML_FIXTURE_TMP/absent-eof" \
WL_COPY_LOG="$lumen_copy_log" \
  run_qml_fixture lumen-menu "the menu opens unchanged when lumen-search is absent" Ui Commons

if grep -qiE "Cannot assign|Unable to assign|TypeError|ReferenceError|is not a function|Failed to start" "$QML_FIXTURE_LOG"; then
  sed -n '1,120p' "$QML_FIXTURE_LOG" >&2
  fail "an absent lumen-search raises no errors"
fi
pass "an absent lumen-search raises no errors"

[[ ! -s $absent_log ]] || fail "an absent lumen-search starts no worker" "$(<"$absent_log")"
pass "an absent lumen-search starts no worker"

# --- the helper -----------------------------------------------------------
# omarchy-file-search is the only supported way in: every action it names does
# what it says, against stand-ins for the worker and the watcher.
HELPER="$ROOT/bin/omarchy-file-search"

filesearch_home=$(mktemp -d)
mkdir -p "$filesearch_home/bin" "$filesearch_home/docs"
filesearch_log="$filesearch_home/calls.log"

cat >"$filesearch_home/bin/lumen-search" <<SH
#!/bin/bash
printf 'lumen-search %s\n' "\$*" >>"$filesearch_log"
if [[ \${1:-} == index ]]; then
  mkdir -p "$filesearch_home/.local/share/lumen-search"
  : >"$filesearch_home/.local/share/lumen-search/index.sqlite"
fi
SH
cat >"$filesearch_home/bin/systemctl" <<SH
#!/bin/bash
printf 'systemctl %s\n' "\$*" >>"$filesearch_log"
SH
chmod +x "$filesearch_home/bin/lumen-search" "$filesearch_home/bin/systemctl"

filesearch_run() {
  HOME="$filesearch_home" PATH="$filesearch_home/bin:$ROOT/bin:$PATH" "$HELPER" "$@"
}

filesearch_run status >"$filesearch_home/status.txt"
grep -q "file search: off" "$filesearch_home/status.txt" ||
  fail "status says file search starts off" "$(cat "$filesearch_home/status.txt")"
grep -q "Index: not built" "$filesearch_home/status.txt" ||
  fail "status says there is no index yet" "$(cat "$filesearch_home/status.txt")"
pass "status reports the toggle and the missing index"

filesearch_run enable >/dev/null
[[ -f $filesearch_home/.local/state/omarchy/toggles/file-search ]] ||
  fail "enable turns the file-search toggle on"
pass "enable turns the file-search toggle on"

filesearch_run build >/dev/null
grep -qx "lumen-search index" "$filesearch_log" || fail "build runs the worker's index" "$(cat "$filesearch_log")"
[[ -f $filesearch_home/.local/share/lumen-search/index.sqlite ]] || fail "build leaves an index behind"
pass "build builds the index"

filesearch_run watch >/dev/null
grep -q "systemctl --user enable --now lumen-watch.service" "$filesearch_log" ||
  fail "watch starts the index watcher" "$(cat "$filesearch_log")"
pass "watch keeps the index updated"

filesearch_run status >"$filesearch_home/status.txt"
grep -q "file search: on" "$filesearch_home/status.txt" ||
  fail "status follows the toggle" "$(cat "$filesearch_home/status.txt")"
grep -q "Index: .*index.sqlite" "$filesearch_home/status.txt" ||
  fail "status names the index it found" "$(cat "$filesearch_home/status.txt")"
pass "status reports the index once there is one"

# Removal is destructive, so it asks first: an answer of nothing leaves the
# index alone.
printf 'n\n' | filesearch_run remove-index >/dev/null 2>&1 || true
[[ -f $filesearch_home/.local/share/lumen-search/index.sqlite ]] ||
  fail "remove-index keeps the index when the answer is no"
pass "remove-index asks before it deletes"

filesearch_run remove-index --yes >/dev/null
[[ ! -e $filesearch_home/.local/share/lumen-search/index.sqlite ]] ||
  fail "remove-index deletes the index when it is told to"
pass "remove-index deletes the index"

filesearch_run disable >/dev/null
[[ ! -e $filesearch_home/.local/state/omarchy/toggles/file-search ]] ||
  fail "disable turns the file-search toggle off"
pass "disable turns the file-search toggle off"

rm -rf "$filesearch_home"

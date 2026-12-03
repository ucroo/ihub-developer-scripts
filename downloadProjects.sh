#!/usr/bin/env bash
#
# Downloads projects - the recipes made or uploaded on a flow server - as
# unpacked directories, one per project, ready to commit. Downloading again
# with nothing changed on the server leaves every file as it was.
#
# usage: downloadProjects.sh [ENV] [PROJECT...] [--out DIR] [--prune] [--no-reformat]
#
#   ENV            creds alias, as for the other scripts (default: local). It
#                  is always the first argument, so give it when naming projects.
#   PROJECT        a project's base id (e.g. __stellic_connector) for its newest
#                  version, or a versioned id (__stellic_connector_1_0_0) for
#                  that version. Give none to download every project.
#   --out DIR      where the project directories go (default: src/main/projects)
#   --prune        when downloading every project, also delete the directories
#                  under DIR whose project is no longer on the server
#   --no-reformat  keep the files exactly as the server wrote them, including
#                  the fields it stamps on every save (installTime, source)
#
# Each project lands in DIR/<baseId>/, named without its version so that a new
# version shows up as a change to the same files: metadata.json, a file for
# each separate part (bindings.json, prototypes.json, ...) and the attachment
# directories its fileReferences name. uploadProjects.sh sends it back.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/syncHelpers.sh"

require curl
require jq
require unzip

usage() {
    echo "usage: $(basename "$0") [ENV] [PROJECT...] [--out DIR] [--prune] [--no-reformat]"
    exit 1
}

ENVIRONMENT=""
OUT="src/main/projects"
PRUNE=false
REFORMAT=true
NAMES=()

while [ $# -gt 0 ]; do
    case "$1" in
        --out) [ $# -ge 2 ] || usage; OUT="$2"; shift 2 ;;
        --prune) PRUNE=true; shift ;;
        --no-reformat|-n) REFORMAT=false; shift ;;
        -h|--help) usage ;;
        -*) echo "unknown option: $1"; usage ;;
        *)
            if [ -z "$ENVIRONMENT" ]; then ENVIRONMENT="$1"; else NAMES+=("$1"); fi
            shift
            ;;
    esac
done
[ -z "$ENVIRONMENT" ] && ENVIRONMENT="local"

if [ "$PRUNE" = true ] && [ ${#NAMES[@]} -gt 0 ]; then
    die "--prune only applies when downloading every project"
fi

CURL_ARGS="${CURL_ARGS:-}"
unset FLOW_TOKEN
source "$SCRIPT_DIR/setEnvForUpload.sh" "$ENVIRONMENT"
[ -n "${FLOW_TOKEN:-}" ] || exit 1

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Every version of every project, as `baseId <TAB> versionedId`. The listing
# gives an id-only placeholder (readable: false) for a recipe the caller may
# list but not read; those are left out, as the Projects page leaves them out.
fetchTo "$HOST/ihub-viewer/repository/recipes?summaryOnly=true&source=local" \
    "$WORK/recipes.json" "project listing" "application/json" || exit 1

VERSIONS=$(jq -r '
    def nums: (. // "0") | split(".") | map((capture("^(?<n>[0-9]+)")? // {n: "0"}).n | tonumber);
    [ .[]
      | select(.readable != false and .id != null)
      | ("_" + ((.version // "") | gsub("\\."; "_"))) as $suffix
      | { id, version,
          base: (if .version != null and (.id | endswith($suffix))
                 then .id[0:(.id | length) - ($suffix | length)] else .id end) } ]
    # by project, newest version first
    | sort_by(.base, (.version | nums | map(-.)))
    | .[] | [.base, .id] | @tsv' "$WORK/recipes.json") || die "could not read the project listing"

# Every project the server lists, readable or not, as directory names. Pruning
# keeps these: a project you may list but not read is not downloaded, but it is
# still on the server. A placeholder has only an id, so its version suffix is
# cut off the way a base id never ends.
LISTED=$(jq -r '.[] | select(.id != null) | .id' "$WORK/recipes.json" | sed -E 's/_[0-9]+_[0-9]+_[0-9]+$//' | sort -u \
    | while IFS= read -r b; do fsName "$b"; echo; done)

# Which versions to download, as `baseId <TAB> versionedId`.
failures=0
TARGETS=""
if [ ${#NAMES[@]} -eq 0 ]; then
    # The first line for each base id is its newest version.
    TARGETS=$(printf '%s\n' "$VERSIONS" | awk -F'\t' 'NF == 2 && !seen[$1]++')
    [ -n "$TARGETS" ] || { echo "no projects on $ENVIRONMENT"; exit 0; }
else
    for name in "${NAMES[@]}"; do
        line=$(printf '%s\n' "$VERSIONS" | awk -F'\t' -v n="$name" '$2 == n { print; exit }')
        [ -z "$line" ] && line=$(printf '%s\n' "$VERSIONS" | awk -F'\t' -v n="$name" '$1 == n { print; exit }')
        if [ -z "$line" ]; then
            >&2 echo "error: there is no project '$name' on $ENVIRONMENT"
            failures=$((failures + 1))
            continue
        fi
        TARGETS="${TARGETS}${line}"$'\n'
    done
fi

downloaded=""

while IFS=$'\t' read -r base id; do
    [ -z "$base" ] && continue
    dirName=$(fsName "$base")
    # Two base ids can share a directory name: 'a b' encodes to a_SP_b, which
    # is also an id of its own. Refuse rather than let one replace the other.
    existing=""
    [ -f "$OUT/$dirName/metadata.json" ] && existing=$(jq -r '.id // empty' "$OUT/$dirName/metadata.json" 2>/dev/null \
        | sed -E 's/_[0-9]+_[0-9]+_[0-9]+$//')
    if printf '%s' "$downloaded" | grep -Fxq -- "$dirName" || { [ -n "$existing" ] && [ "$existing" != "$base" ]; }; then
        >&2 echo "error: $id would be written to $OUT/$dirName, which holds another project; not downloaded"
        failures=$((failures + 1))
        continue
    fi
    zip="$WORK/$dirName.zip"
    unpacked="$WORK/unpacked/$dirName"

    if ! fetchTo "$HOST/ihub-viewer/repository/recipes/$(urlEncode "$id")?format=flow-zip" \
            "$zip" "$id" "application/zip"; then
        failures=$((failures + 1))
        continue
    fi
    if ! unzipTo "$zip" "$unpacked"; then
        >&2 echo "error: the download of $id is not a zip"
        failures=$((failures + 1))
        continue
    fi

    # The zip holds one directory, named for the versioned id. Its contents are
    # the project.
    roots=("$unpacked"/*)
    if [ ${#roots[@]} -ne 1 ] || [ ! -d "${roots[0]}" ]; then
        >&2 echo "error: the download of $id does not hold exactly one directory"
        failures=$((failures + 1))
        continue
    fi
    if [ "$REFORMAT" = true ] && ! normaliseProject "${roots[0]}"; then
        failures=$((failures + 1))
        continue
    fi

    if replaceDir "${roots[0]}" "$OUT/$dirName"; then
        echo "downloaded $id to $OUT/$dirName"
        downloaded="${downloaded}${dirName}"$'\n'
    else
        failures=$((failures + 1))
    fi
done <<< "$TARGETS"

# Only a complete download of every project may prune: a project that failed to
# download is not a project that was deleted.
if [ "$PRUNE" = true ]; then
    if [ "$failures" -ne 0 ]; then
        echo "not pruning, as some projects failed to download"
    else
        for dir in "$OUT"/*/; do
            dir="${dir%/}"
            [ -f "$dir/metadata.json" ] || continue
            if ! printf '%s\n%s' "$downloaded" "$LISTED" | grep -Fxq -- "$(basename "$dir")"; then
                rm -rf "$dir"
                echo "pruned $dir, which is no longer on $ENVIRONMENT"
            fi
        done
    fi
fi

if [ "$failures" -ne 0 ]; then
    >&2 echo "$failures project(s) failed"
    exit 1
fi

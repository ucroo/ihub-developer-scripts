#!/usr/bin/env bash
#
# Downloads integrations, each with the parts it owns, as unpacked directories
# ready to commit. Downloading again with nothing changed on the server leaves
# every file as it was.
#
# usage: downloadIntegrations.sh [ENV] [INTEGRATION...] [--out DIR] [--prune] [--no-reformat]
#
#   ENV            creds alias, as for the other scripts (default: local). It
#                  is always the first argument, so give it when naming
#                  integrations.
#   INTEGRATION    an integration's id. Give none to download every integration.
#   --out DIR      where the integration directories go (default: src/main/integrations)
#   --prune        when downloading every integration, also delete the
#                  directories under DIR whose integration is no longer on the server
#   --no-reformat  keep the JSON exactly as the server wrote it
#
# Each integration lands in DIR/<id>/ in the server's flow-zip layout:
#
#   integration.json                  the integration
#   parts/<kind>/<id>.json            each part it owns: flows, statefulBehaviours, sharedConfigs, ...
#   flow-attachments/..., ...         scripts and files the parts name by fileReference
#   withheld.json                     parts left out because you may not read them, if any
#
# Shared config secrets come down encrypted, as any config download does.
# uploadIntegrations.sh sends a directory back.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/syncHelpers.sh"

require curl
require jq
require unzip

usage() {
    echo "usage: $(basename "$0") [ENV] [INTEGRATION...] [--out DIR] [--prune] [--no-reformat]"
    exit 1
}

ENVIRONMENT=""
OUT="src/main/integrations"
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
    die "--prune only applies when downloading every integration"
fi

CURL_ARGS="${CURL_ARGS:-}"
unset FLOW_TOKEN
source "$SCRIPT_DIR/setEnvForUpload.sh" "$ENVIRONMENT"
[ -n "${FLOW_TOKEN:-}" ] || exit 1

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fetchTo "$HOST/ihub-viewer/repository/integrations" \
    "$WORK/integrations.json" "integration listing" "application/json" || exit 1
# The listing gives an id-only placeholder (readable: false) for an integration
# the caller may list but not read. Those are not downloaded, but pruning keeps
# them: they are still on the server.
ALL_IDS=$(jq -r '.[] | select(.readable != false and .id != null) | .id' "$WORK/integrations.json") \
    || die "could not read the integration listing"
UNREADABLE_IDS=$(jq -r '.[] | select(.readable == false and .id != null) | .id' "$WORK/integrations.json")
LISTED=$(jq -r '.[] | select(.id != null) | .id' "$WORK/integrations.json" | while IFS= read -r i; do fsName "$i"; echo; done)

failures=0
TARGETS=""
if [ ${#NAMES[@]} -eq 0 ]; then
    TARGETS=$(printf '%s\n' "$ALL_IDS" | sort)
    [ -n "$TARGETS" ] || { echo "no integrations on $ENVIRONMENT"; exit 0; }
else
    for name in "${NAMES[@]}"; do
        if printf '%s' "$TARGETS" | grep -Fxq -- "$name"; then
            continue
        elif printf '%s\n' "$ALL_IDS" | grep -Fxq -- "$name"; then
            TARGETS="${TARGETS}${name}"$'\n'
        elif printf '%s\n' "$UNREADABLE_IDS" | grep -Fxq -- "$name"; then
            >&2 echo "error: you may list integration '$name' on $ENVIRONMENT but not read it"
            failures=$((failures + 1))
        else
            >&2 echo "error: there is no integration '$name' on $ENVIRONMENT"
            failures=$((failures + 1))
        fi
    done
fi

downloaded=""

while IFS= read -r id; do
    [ -z "$id" ] && continue
    dirName=$(fsName "$id")
    # Two ids can share a directory name: 'a b' encodes to a_SP_b, which is
    # also an id of its own. Refuse rather than let one replace the other. An
    # integration.json that cannot be read (say, merge-conflict markers) is no
    # conflict: downloading over it is how it gets repaired.
    existing=""
    [ -f "$OUT/$dirName/integration.json" ] \
        && existing=$(jq -r '.id // empty' "$OUT/$dirName/integration.json" 2>/dev/null)
    if printf '%s' "$downloaded" | grep -Fxq -- "$dirName" || { [ -n "$existing" ] && [ "$existing" != "$id" ]; }; then
        >&2 echo "error: $id would be written to $OUT/$dirName, which holds another integration; not downloaded"
        failures=$((failures + 1))
        continue
    fi
    zip="$WORK/$dirName.zip"
    unpacked="$WORK/unpacked/$dirName"

    if ! fetchTo "$HOST/ihub-viewer/repository/integrations?format=flow-zip&id=$(urlEncode "$id")" \
            "$zip" "$id" "application/zip"; then
        failures=$((failures + 1))
        continue
    fi
    if ! unzipTo "$zip" "$unpacked"; then
        >&2 echo "error: the download of $id is not a zip"
        failures=$((failures + 1))
        continue
    fi
    if [ ! -f "$unpacked/integration.json" ]; then
        >&2 echo "error: the download of $id has no integration.json"
        failures=$((failures + 1))
        continue
    fi
    if [ "$REFORMAT" = true ] && ! normaliseIntegration "$unpacked"; then
        failures=$((failures + 1))
        continue
    fi

    if replaceDir "$unpacked" "$OUT/$dirName"; then
        echo "downloaded $id to $OUT/$dirName"
        downloaded="${downloaded}${dirName}"$'\n'
        if [ -f "$OUT/$dirName/withheld.json" ]; then
            echo "  warning: some of its parts were left out, as you may not read them; see $OUT/$dirName/withheld.json"
        fi
    else
        failures=$((failures + 1))
    fi
done <<< "$TARGETS"

# Only a complete download of every integration may prune: one that failed to
# download is not one that was deleted.
if [ "$PRUNE" = true ]; then
    if [ "$failures" -ne 0 ]; then
        echo "not pruning, as some integrations failed to download"
    else
        for dir in "$OUT"/*/; do
            dir="${dir%/}"
            [ -f "$dir/integration.json" ] || continue
            if ! printf '%s\n%s' "$downloaded" "$LISTED" | grep -Fxq -- "$(basename "$dir")"; then
                rm -rf "$dir"
                echo "pruned $dir, which is no longer on $ENVIRONMENT"
            fi
        done
    fi
fi

if [ "$failures" -ne 0 ]; then
    >&2 echo "$failures integration(s) failed"
    exit 1
fi

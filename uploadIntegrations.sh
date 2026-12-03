#!/usr/bin/env bash
#
# Uploads integration directories, as downloadIntegrations.sh lays them out,
# back to a flow server, with the parts each one owns. An integration whose
# files match what the server has is skipped.
#
# usage: uploadIntegrations.sh ENV (INTEGRATION|DIR)... [--dir DIR] [--resume] [--force] [--dry-run]
#        uploadIntegrations.sh ENV --all [--dir DIR] [--resume] [--force] [--dry-run]
#
#   ENV          creds alias, as for the other scripts
#   INTEGRATION  an integration's directory name under DIR (its id), or a path
#                to an integration directory
#   --all        every integration directory under DIR
#   --dir DIR    where integration directories are (default: src/main/integrations)
#   --resume     resume, running its onReactivate steps, each integration
#                that was running before it was uploaded, and each integration
#                named on the command line that is paused, uploaded or not.
#                With --all, integrations that were paused stay paused.
#   --force      upload even when the files match the server
#   --dry-run    say what would be uploaded, and upload nothing
#
# The server's rules for an integration upload apply:
#
#   * IT ARRIVES PAUSED. The server writes every uploaded integration with
#     active false and its triggers stopped, even one that was running. Resume
#     it on its page, or pass --resume. Unchanged integrations are skipped so
#     that --all does not pause them.
#   * Its parts are created or replaced; nothing is removed. A part deleted
#     from the directory stays on the server.
#   * Nothing is written if you may not write any one part, or if the
#     integration itself would be refused.
#   * withheld.json is never sent: parts it names are left as the server has them.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/syncHelpers.sh"

require curl
require jq
require unzip
require zip

usage() {
    echo "usage: $(basename "$0") ENV (INTEGRATION|DIR)... [--dir DIR] [--resume] [--force] [--dry-run]"
    echo "       $(basename "$0") ENV --all [--dir DIR] [--resume] [--force] [--dry-run]"
    exit 1
}

ENVIRONMENT=""
DIR="src/main/integrations"
ALL=false
RESUME=false
FORCE=false
DRY_RUN=false
NAMES=()

while [ $# -gt 0 ]; do
    case "$1" in
        --dir) [ $# -ge 2 ] || usage; DIR="$2"; shift 2 ;;
        --all) ALL=true; shift ;;
        --resume) RESUME=true; shift ;;
        --force) FORCE=true; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) usage ;;
        -*) echo "unknown option: $1"; usage ;;
        *)
            if [ -z "$ENVIRONMENT" ]; then ENVIRONMENT="$1"; else NAMES+=("$1"); fi
            shift
            ;;
    esac
done

[ -n "$ENVIRONMENT" ] || usage
if [ "$ALL" = true ]; then
    [ ${#NAMES[@]} -eq 0 ] || die "give either --all or integration names, not both"
    for d in "$DIR"/*/; do
        [ -f "${d}integration.json" ] && NAMES+=("${d%/}")
    done
    [ ${#NAMES[@]} -gt 0 ] || die "there are no integration directories under $DIR"
fi
[ ${#NAMES[@]} -gt 0 ] || usage

CURL_ARGS="${CURL_ARGS:-}"
unset FLOW_TOKEN
source "$SCRIPT_DIR/setEnvForUpload.sh" "$ENVIRONMENT"
[ -n "${FLOW_TOKEN:-}" ] || exit 1

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# What the server has now: each integration's id and whether it is running.
fetchTo "$HOST/ihub-viewer/repository/integrations" \
    "$WORK/integrations.json" "integration listing" "application/json" || exit 1

# Resume an integration: run its onReactivate steps. Prints the outcome.
resume() {
    local id="$1" code curlStatus
    code=$(curl $CURL_ARGS -sS -o "$WORK/response.txt" -w "%{http_code}" -X POST \
        -H "flow-token: $FLOW_TOKEN" \
        "$HOST/ihub-viewer/repository/integrations/reactivate?id=$(urlEncode "$id")")
    curlStatus=$?
    if validateHttpResponse "$curlStatus" "$code" "resume $id" "$WORK/response.txt"; then
        echo "  resumed $id"
        cat "$WORK/response.txt"; echo
        return 0
    fi
    >&2 echo "  error: $id could not be resumed"
    return 1
}

# An integration's directory, normalised as a download is and without the
# files and fields an upload does not carry (withheld.json, and active, which
# the server sets false on every upload), so two can be compared.
comparable() {
    local dir="$1"
    rm -f "$dir/withheld.json"
    find "$dir" -name .DS_Store -delete
    normaliseIntegration "$dir" && rewriteJson "$dir/integration.json" 'del(.active)'
}

failures=0
uploaded=0
paused=""

for name in "${NAMES[@]}"; do
    if [ -f "$name/integration.json" ]; then
        src="${name%/}"
    elif ! src=$(dirFor "$DIR" "$name" integration.json); then
        >&2 echo "error: '$name' is not an integration directory, nor one under $DIR"
        failures=$((failures + 1))
        continue
    fi

    id=$(jq -r '.id // empty' "$src/integration.json") || { failures=$((failures + 1)); continue; }
    if [ -z "$id" ]; then
        >&2 echo "error: $src/integration.json has no id"
        failures=$((failures + 1))
        continue
    fi
    echo "$src: $id"

    stage="$WORK/stage"
    rm -rf "$stage" && cp -R "$src" "$stage" || { failures=$((failures + 1)); continue; }
    rm -f "$stage/withheld.json"
    find "$stage" -name .DS_Store -delete

    wasActive=$(jq -r --arg id "$id" 'map(select(.id == $id)) | if length == 0 then "new" else (.[0].active | tostring) end' \
        "$WORK/integrations.json")

    if [ "$wasActive" = "new" ]; then
        echo "  new integration on $ENVIRONMENT"
    elif [ "$FORCE" != true ]; then
        # Skip it if nothing changed, so an upload does not pause it for nothing.
        serverZip="$WORK/server.zip"
        serverDir="$WORK/server"
        mine="$WORK/mine"
        rm -rf "$mine" && cp -R "$stage" "$mine"
        if ! comparable "$mine"; then
            >&2 echo "  error: $src has a file that is not valid JSON (above); not uploaded"
            failures=$((failures + 1))
            continue
        fi
        # A server copy that cannot be read is a failure, not a change:
        # uploading on it would pause the integration for nothing.
        if ! fetchTo "$HOST/ihub-viewer/repository/integrations?format=flow-zip&id=$(urlEncode "$id")" \
                "$serverZip" "$id" "application/zip" \
                || ! unzipTo "$serverZip" "$serverDir" \
                || ! comparable "$serverDir" >/dev/null 2>&1; then
            >&2 echo "  error: could not read $ENVIRONMENT's copy of $id to compare it; not uploaded (--force skips the comparison)"
            failures=$((failures + 1))
            continue
        fi
        # An upload never removes anything, so what only the server has stays
        # whatever is sent: it is no reason to upload. Name the parts, as their
        # owner still lists them.
        (cd "$serverDir" && find . -type f) | while IFS= read -r f; do
            if [ ! -e "$mine/$f" ]; then
                case "$f" in
                    ./parts/*/*.json) echo "  warning: ${f#./} is on $ENVIRONMENT but not here; an upload leaves it there. Delete it on the server if it should go." ;;
                esac
                rm -f "$serverDir/$f"
            fi
        done
        dropEmptyDirs "$serverDir"
        if diff -r -q "$serverDir" "$mine" > /dev/null; then
            echo "  unchanged on $ENVIRONMENT, skipped"
            # A paused integration named with --resume is resumed even when
            # unchanged: that is how one left paused by an earlier upload is
            # brought back.
            if [ "$RESUME" = true ] && [ "$ALL" != true ] && [ "$wasActive" != true ]; then
                if [ "$DRY_RUN" = true ]; then
                    echo "  dry run: would resume it"
                elif ! resume "$id"; then
                    paused="${paused}  ${id}"$'\n'
                    failures=$((failures + 1))
                fi
            fi
            continue
        fi
        echo "  changed; it is $([ "$wasActive" = true ] && echo running || echo paused) on $ENVIRONMENT"
    fi

    if [ "$DRY_RUN" = true ]; then
        echo "  dry run: not uploaded"
        if [ "$RESUME" = true ] && { [ "$wasActive" = true ] || [ "$ALL" != true ]; }; then
            echo "  dry run: an upload would pause it, then resume it"
        elif [ "$wasActive" = true ]; then
            echo "  dry run: an upload would pause it, and leave it paused"
        fi
        continue
    fi


    zipFile="$WORK/upload.zip"
    rm -f "$zipFile"
    if ! ( cd "$stage" && zip -q -r "$zipFile" . ); then
        >&2 echo "  error: could not zip $src"
        failures=$((failures + 1))
        continue
    fi

    code=$(curl $CURL_ARGS -sS -o "$WORK/response.txt" -w "%{http_code}" -X POST \
        -H "flow-token: $FLOW_TOKEN" -H "Content-Type: application/octet-stream" \
        "$HOST/ihub-viewer/repository/integrations?format=flow-zip" --data-binary "@$zipFile")
    curlStatus=$?
    if ! validateHttpResponse "$curlStatus" "$code" "$id" "$WORK/response.txt"; then
        failures=$((failures + 1))
        continue
    fi
    echo "  uploaded $id; it is now paused"
    uploaded=$((uploaded + 1))

    if [ "$RESUME" = true ] && { [ "$wasActive" = true ] || [ "$ALL" != true ]; }; then
        if ! resume "$id"; then
            [ "$wasActive" = true ] && paused="${paused}  ${id}"$'\n'
            failures=$((failures + 1))
        fi
    elif [ "$wasActive" = true ]; then
        paused="${paused}  ${id}"$'\n'
    fi
done

echo "$uploaded uploaded, $failures failed"
if [ -n "$paused" ]; then
    echo "These were running before the upload and are now paused. Resume them on their pages, or name them again with --resume (an unchanged one is resumed without being uploaded):"
    printf '%s' "$paused" | sed "s|^  |  $(basename "$0") $ENVIRONMENT |; s|\$| --resume|"
fi
[ "$failures" -eq 0 ]

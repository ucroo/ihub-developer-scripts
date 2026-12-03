#!/usr/bin/env bash
#
# Uploads project directories, as downloadProjects.sh lays them out, back to a
# flow server. A project whose files match what the server has is skipped.
#
# usage: uploadProjects.sh ENV (PROJECT|DIR)... [--dir DIR] [--force] [--dry-run]
#        uploadProjects.sh ENV --all [--dir DIR] [--force] [--dry-run]
#
#   ENV        creds alias, as for the other scripts
#   PROJECT    a project's directory name under DIR (its base id), or a path to
#              a project directory
#   --all      every project directory under DIR
#   --dir DIR  where project directories are (default: src/main/projects)
#   --force    upload even when the files match the server, or when the
#              version is older than the server's newest
#   --dry-run  say what would be uploaded, and upload nothing
#
# The `version` in metadata.json decides where an upload goes, as it does in a
# project's Files tab:
#
#   * above the server's newest version: saved as that new version
#   * equal to the newest: replaces it in place. Bump the version instead if
#     something on the server was installed from it and you want to keep it.
#   * below the newest: refused unless --force, as it would rewrite an old
#     version rather than change the project
#
# The uploaded copy's id is set from the directory's id and version, so
# changing only `version` is enough to make a new version. Your files are not
# changed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/syncHelpers.sh"

require curl
require jq
require unzip
require zip

usage() {
    echo "usage: $(basename "$0") ENV (PROJECT|DIR)... [--dir DIR] [--force] [--dry-run]"
    echo "       $(basename "$0") ENV --all [--dir DIR] [--force] [--dry-run]"
    exit 1
}

ENVIRONMENT=""
DIR="src/main/projects"
ALL=false
FORCE=false
DRY_RUN=false
NAMES=()

while [ $# -gt 0 ]; do
    case "$1" in
        --dir) [ $# -ge 2 ] || usage; DIR="$2"; shift 2 ;;
        --all) ALL=true; shift ;;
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
    [ ${#NAMES[@]} -eq 0 ] || die "give either --all or project names, not both"
    for d in "$DIR"/*/; do
        [ -f "${d}metadata.json" ] && NAMES+=("${d%/}")
    done
    [ ${#NAMES[@]} -gt 0 ] || die "there are no project directories under $DIR"
fi
[ ${#NAMES[@]} -gt 0 ] || usage

CURL_ARGS="${CURL_ARGS:-}"
unset FLOW_TOKEN
source "$SCRIPT_DIR/setEnvForUpload.sh" "$ENVIRONMENT"
[ -n "${FLOW_TOKEN:-}" ] || exit 1

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Compare two versions: prints -1, 0 or 1.
compareVersions() {
    jq -n --arg a "$1" --arg b "$2" "$JQ_VERSION_KEY"'
        ($a | vkey) as $x | ($b | vkey) as $y
        | if $x < $y then -1 elif $x > $y then 1 else 0 end'
}

# Fill a missing minVersion or maxVersion, as uploadRecipe.sh does: the flow
# server refuses a recipe that declares no compatibility range.
fillVersionRange() {
    local metadata="$1" filled
    filled=$(jq -r '[(if (.minVersion // "") == "" then "minVersion 1.0.0" else empty end),
                     (if (.maxVersion // "") == "" then "maxVersion 100.0.0" else empty end)] | join(" and ")' "$metadata")
    if [ -n "$filled" ]; then
        rewriteJson "$metadata" '
            (if (.minVersion // "") == "" then .minVersion = "1.0.0" else . end)
            | (if (.maxVersion // "") == "" then .maxVersion = "100.0.0" else . end)' || return 1
        echo "  set $filled in the uploaded copy, as metadata.json does not declare it"
    fi
}

failures=0
uploaded=0

for name in "${NAMES[@]}"; do
    if [ -f "$name/metadata.json" ]; then
        src="${name%/}"
    elif ! src=$(dirFor "$DIR" "$name" metadata.json); then
        >&2 echo "error: '$name' is not a project directory, nor one under $DIR"
        failures=$((failures + 1))
        continue
    fi

    id=$(jq -r '.id // empty' "$src/metadata.json") || { failures=$((failures + 1)); continue; }
    version=$(jq -r '.version // empty' "$src/metadata.json")
    # Any version the server stored is accepted back; the server says if it
    # will not take one.
    if [ -z "$id" ] || [ -z "$version" ]; then
        >&2 echo "error: $src/metadata.json needs an id and a version"
        failures=$((failures + 1))
        continue
    fi
    base=$(baseIdOf "$id" "$version")
    versioned="${base}_${version//./_}"
    echo "$src: $base version $version"

    # Stage a copy to upload, and normalise it as a download is, so it can be
    # compared with the server's.
    # Named for the versioned id, as the server's own zip names its directory.
    stage="$WORK/stage/$(fsName "$versioned")"
    rm -rf "$stage" && mkdir -p "$(dirname "$stage")" && cp -R "$src" "$stage" || { failures=$((failures + 1)); continue; }
    find "$stage" -name .DS_Store -delete
    # The range is filled before comparing, as the server's copy has it filled
    # from the last upload; the server's copy is filled the same way below.
    rewriteJson "$stage/metadata.json" ".id = $(jq -n --arg id "$versioned" '$id')" \
        && normaliseProject "$stage" && rangeNote=$(fillVersionRange "$stage/metadata.json") \
        || { failures=$((failures + 1)); continue; }

    # Where the server is: its newest version of this project, if it has one.
    code=$(curl $CURL_ARGS -sS -o "$WORK/project.json" -w "%{http_code}" -H "flow-token: $FLOW_TOKEN" \
        "$HOST/ihub-viewer/repository/projects/$(urlEncode "$base")")
    curlStatus=$?
    newest=""
    if [ "$code" = "200" ]; then
        newest=$(jq -r "$JQ_VERSION_KEY"'.versions | map(.version // empty) | max_by(vkey) // empty' "$WORK/project.json")
    elif [ "$code" != "404" ]; then
        validateHttpResponse "$curlStatus" "$code" "$base" "$WORK/project.json"
        failures=$((failures + 1))
        continue
    fi

    if [ -z "$newest" ]; then
        echo "  new project on $ENVIRONMENT"
    else
        ordering=$(compareVersions "$version" "$newest")
        if [ "$ordering" = "-1" ]; then
            if [ "$FORCE" != true ]; then
                >&2 echo "  error: version $version is older than $ENVIRONMENT's newest, $newest. Give a version above $newest to save a new one, or --force to rewrite $version."
                failures=$((failures + 1))
                continue
            fi
            echo "  rewriting version $version, older than the newest ($newest), as --force was given"
        elif [ "$ordering" = "0" ] && [ "$version" != "$newest" ]; then
            # 1.0 and 1.0.0 are one version written two ways, but the server
            # keys versions by the string: uploading would make a second one.
            >&2 echo "  error: version $version is $ENVIRONMENT's newest, $newest, written differently. Write it as $newest to replace it, or give a higher version."
            failures=$((failures + 1))
            continue
        elif [ "$ordering" = "0" ]; then
            # Same version: skip it if nothing changed.
            if [ "$FORCE" != true ]; then
                serverZip="$WORK/server.zip"
                serverDir="$WORK/server"
                # A server copy that cannot be read is a failure, not a change:
                # uploading on it would replace the version blind.
                if ! fetchTo "$HOST/ihub-viewer/repository/recipes/$(urlEncode "$versioned")?format=flow-zip" \
                        "$serverZip" "$versioned" "application/zip" || ! unzipTo "$serverZip" "$serverDir"; then
                    >&2 echo "  error: could not read $ENVIRONMENT's copy of $versioned to compare it; not uploaded (--force skips the comparison)"
                    failures=$((failures + 1))
                    continue
                fi
                roots=("$serverDir"/*)
                # Fill the server copy's range as the stage's was, so a range
                # neither declares is not a difference.
                if [ ${#roots[@]} -ne 1 ] || [ ! -d "${roots[0]}" ] || ! normaliseProject "${roots[0]}" >/dev/null 2>&1 \
                        || ! fillVersionRange "${roots[0]}/metadata.json" >/dev/null; then
                    >&2 echo "  error: $ENVIRONMENT's copy of $versioned is not a project zip; not uploaded (--force skips the comparison)"
                    failures=$((failures + 1))
                    continue
                fi
                if diff -r -q "${roots[0]}" "$stage" > /dev/null; then
                    echo "  unchanged on $ENVIRONMENT, skipped"
                    continue
                fi
            fi
            echo "  replacing version $version in place"
        else
            echo "  new version, after $ENVIRONMENT's newest ($newest)"
        fi
    fi

    [ -n "$rangeNote" ] && echo "$rangeNote"

    if [ "$DRY_RUN" = true ]; then
        echo "  dry run: not uploaded"
        continue
    fi

    zipFile="$WORK/upload.zip"
    rm -f "$zipFile"
    if ! ( cd "$(dirname "$stage")" && zip -q -r "$zipFile" "$(basename "$stage")" ); then
        >&2 echo "  error: could not zip $src"
        failures=$((failures + 1))
        continue
    fi

    code=$(curl $CURL_ARGS -sS -o "$WORK/response.txt" -w "%{http_code}" -X POST \
        -H "flow-token: $FLOW_TOKEN" -H "Content-Type: application/octet-stream" \
        -H "format: zip" -H "name: $versioned" \
        "$HOST/ihub-viewer/repository/recipes" --data-binary "@$zipFile")
    curlStatus=$?
    if validateHttpResponse "$curlStatus" "$code" "$versioned" "$WORK/response.txt"; then
        echo "  uploaded $versioned"
        uploaded=$((uploaded + 1))
    else
        failures=$((failures + 1))
    fi
done

echo "$uploaded uploaded, $failures failed"
[ "$failures" -eq 0 ]

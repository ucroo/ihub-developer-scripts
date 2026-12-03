#!/usr/bin/env bash
#
# Shared by downloadProjects.sh, uploadProjects.sh, downloadIntegrations.sh and
# uploadIntegrations.sh. Source it; it does nothing on its own.
#
# Those scripts keep projects and integrations in version control as unpacked
# directories. Two rules make that work:
#
#   * Stable: downloading again with nothing changed on the server rewrites
#     every file byte for byte, so `git status` shows only real changes. Fields
#     the server stamps on every save (install time, source host) are dropped,
#     JSON is pretty-printed with jq (key order kept), and a directory is
#     replaced whole, so a file the server no longer has does not linger.
#   * Round-trips: the directory zips back into what the server's own
#     Download gave, so the upload scripts can send it back.
#
# Attachments (scripts, resource files) are never reformatted: their bytes are
# what the server serves.

die() {
    >&2 echo "error: $*"
    exit 1
}

require() {
    command -v "$1" > /dev/null || die "$1 is not in the \$PATH"
}

# jq: `vkey` turns a version into a key that sorts and compares the way
# versions do: numeric parts padded to the same length, so 1.2 equals 1.2.0; a
# release after its pre-releases, so 1.0.0-beta is older than 1.0.0; and a
# pre-release compared as semver does, identifier by identifier, numbers as
# numbers and before words, so beta.2 is older than beta.10. (jq orders numbers
# before strings, and a shorter array before a longer one it starts.)
JQ_VERSION_KEY='def vkey: (. // "0") | tostring
    | (split("-") | .[0]) as $core | (split("-") | .[1:] | join("-")) as $pre
    | ((($core | split(".") | map((capture("^(?<n>[0-9]+)")? // {n: "0"}).n | tonumber)) + [0,0,0,0,0,0])[0:6])
      + [(if $pre == "" then 1 else 0 end),
         ($pre | if . == "" then [] else split(".") | map(if test("^[0-9]+$") then tonumber else . end) end)];
# jq: `baseof` is baseIdOf below, for a listing entry {id, version}.
def baseof: ("_" + ((.version // "") | gsub("\\."; "_"))) as $suffix
    | if .version != null and .version != "" and (.id | endswith($suffix))
      then .id[0:(.id | length) - ($suffix | length)]
      else .id | sub("_[0-9]+_[0-9]+_[0-9]+$"; "") end;'

#------------------------------------------------------------------------------
# A project's base id from its id and version, the way the server and the
# Projects page take it: the id less "_" + the version with dots as
# underscores. An id that does not end so (a version bumped by hand, its id
# left) loses an X_Y_Z suffix if it has one, as a base id never ends like that.
# usage: baseIdOf <id> <version>
#------------------------------------------------------------------------------
baseIdOf() {
    local id="$1" version="$2" suffix
    suffix="_${version//./_}"
    if [ -n "$version" ] && [ "${id%"$suffix"}" != "$id" ]; then
        printf '%s' "${id%"$suffix"}"
    else
        printf '%s' "$id" | sed -E 's/_[0-9]+_[0-9]+_[0-9]+$//'
    fi
}

# Fields the recipe store sets on every save. ProjectAPIs keeps the same set out
# of the Files tab's documents; the server stamps them again on upload.
PROJECT_STORE_FIELDS='["installTime","publishTime","originalPublishTime","parseWarnings","source"]'

#------------------------------------------------------------------------------
# A directory name for an id: the id itself when it is already file-safe,
# otherwise the server's own stableFsName encoding (as uploadBundle.sh uses).
#------------------------------------------------------------------------------
fsName() {
    local s="$1"
    if [[ "$s" =~ ^[A-Za-z0-9._-]+$ && "$s" != "." && "$s" != ".." ]]; then
        printf '%s' "$s"
        return
    fi
    s=${s//_/_US_}
    s=${s//\*/_A_}
    s=${s//@/_AT_}
    s=${s//\\/_BS_}
    s=${s//:/_CL_}
    s=${s//,/_CM_}
    s=${s//^/_CT_}
    s=${s//\$/_D_}
    s=${s//\"/_DQ_}
    s=${s//./_DT_}
    s=${s//>/_GT_}
    s=${s//#/_H_}
    s=${s//</_LT_}
    s=${s//|/_P_}
    s=${s//%/_PC_}
    s=${s//\?/_QM_}
    s=${s//\//_S_}
    s=${s// /_SP_}
    s=${s//\'/_SQ_}
    s=${s//\~/_T_}
    printf '%s' "$s"
}

#------------------------------------------------------------------------------
# Rewrite a JSON file with jq's pretty-printing, optionally through a filter.
# usage: rewriteJson <file> [jq filter]
#------------------------------------------------------------------------------
rewriteJson() {
    local file="$1" filter="${2:-.}" tmp
    tmp=$(mktemp) || return 1
    # Copy back rather than mv, so the file keeps its own permissions rather
    # than mktemp's 600.
    if jq "$filter" "$file" > "$tmp"; then
        cat "$tmp" > "$file" && rm -f "$tmp"
    else
        rm -f "$tmp"
        >&2 echo "error: jq could not rewrite $file"
        return 1
    fi
}

#------------------------------------------------------------------------------
# Normalise an unpacked project in place: drop the store's fields from
# metadata.json and pretty-print the recipe's own JSON files (metadata.json and
# the part files beside it). Attachment directories are left alone.
#------------------------------------------------------------------------------
normaliseProject() {
    local dir="$1" f
    [ -f "$dir/metadata.json" ] || { >&2 echo "error: $dir has no metadata.json"; return 1; }
    rewriteJson "$dir/metadata.json" "del(.[$PROJECT_STORE_FIELDS[]])" || return 1
    for f in "$dir"/*.json; do
        [ "$f" = "$dir/metadata.json" ] && continue
        [ -f "$f" ] && { rewriteJson "$f" || return 1; }
    done
    dropEmptyDirs "$dir"
}

#------------------------------------------------------------------------------
# Normalise an unpacked integration in place: pretty-print integration.json,
# withheld.json and every part. Attachment directories are left alone.
#------------------------------------------------------------------------------
normaliseIntegration() {
    local dir="$1" f
    [ -f "$dir/integration.json" ] || { >&2 echo "error: $dir has no integration.json"; return 1; }
    rewriteJson "$dir/integration.json" || return 1
    [ -f "$dir/withheld.json" ] && { rewriteJson "$dir/withheld.json" || return 1; }
    for f in "$dir"/parts/*/*.json; do
        [ -f "$f" ] && { rewriteJson "$f" || return 1; }
    done
    dropEmptyDirs "$dir"
}

#------------------------------------------------------------------------------
# Remove empty directories under <dir>, and .DS_Store files. Git keeps no empty
# directory, so a checkout never has one; dropping them on download and before
# every comparison keeps a server zip that holds one from always differing.
#------------------------------------------------------------------------------
dropEmptyDirs() {
    find "$1" -name .DS_Store -type f -delete
    find "$1" -mindepth 1 -type d -empty -delete
}

#------------------------------------------------------------------------------
# The directory under <root> for an id, if one exists: its own name, or its
# fsName encoding, as the download scripts write it.
# usage: dirFor <root> <id> <marker file>
#------------------------------------------------------------------------------
dirFor() {
    local root="$1" id="$2" marker="$3" enc
    if [ -f "$root/$id/$marker" ]; then
        printf '%s' "$root/$id"
        return 0
    fi
    enc=$(fsName "$id")
    if [ -f "$root/$enc/$marker" ]; then
        printf '%s' "$root/$enc"
        return 0
    fi
    return 1
}

#------------------------------------------------------------------------------
# GET a URL into a file, validating the response.
# usage: fetchTo <url> <outFile> <context> [accept]
#------------------------------------------------------------------------------
fetchTo() {
    local url="$1" out="$2" context="$3" accept="${4:-*/*}" code curlStatus
    code=$(curl $CURL_ARGS -sS -o "$out" -w "%{http_code}" -H "flow-token: $FLOW_TOKEN" -H "Accept: $accept" "$url")
    curlStatus=$?
    validateHttpResponse "$curlStatus" "$code" "$context" "$out"
}

#------------------------------------------------------------------------------
# Unzip into a fresh directory. usage: unzipTo <zip> <dir>
#------------------------------------------------------------------------------
unzipTo() {
    rm -rf "$2" && mkdir -p "$2" && unzip -q -o "$1" -d "$2"
}

#------------------------------------------------------------------------------
# Replace <dest> with <src>, whole, so nothing is left from the old directory.
# <src> is usually on another filesystem (mktemp's), where mv copies, so it is
# moved beside <dest> first, into a hidden directory of its own that no id's
# directory can be: the old directory is removed only once the new one is fully
# there, and the last step is a same-filesystem rename.
#------------------------------------------------------------------------------
replaceDir() {
    local src="$1" dest="$2" holder
    mkdir -p "$(dirname "$dest")" || return 1
    holder=$(mktemp -d "$(dirname "$dest")/.replacing.XXXXXX") || return 1
    if ! mv "$src" "$holder/new"; then
        rm -rf "$holder"
        return 1
    fi
    rm -rf "$dest" && mv "$holder/new" "$dest"
    local status=$?
    rm -rf "$holder"
    return $status
}

#!/bin/sh
# Brings the files from github.com/RATR2/dabuisnessegg (root/) up to date, then starts the server with flags.sh.
# "launcher.sh update" only does the first half, for the installer.

URL=${ANYCRAFT_FILES:-https://codeload.github.com/RATR2/dabuisnessegg/tar.gz/refs/heads/main}
STATE=.any-craft
HEAVY=30 # percent of a file's lines a customer may have changed before it is left alone

say() { echo "[files] $*"; }

put() {
    mkdir -p "$(dirname "$2")" || return 1
    if [ -f "$2" ]; then
        mkdir -p "$STATE/old/$(dirname "$2")" && cp -f "$2" "$STATE/old/$2"
    fi
    cp -f "$1" "$2.part" && mv -f "$2.part" "$2"
}

heavily_modified() {
    lines=$(grep -c '' "$1")
    gone=$(diff "$1" "$2" | grep -c '^<')
    added=$(diff "$1" "$2" | grep -c '^>')
    [ "$gone" -gt "$added" ] || gone=$added
    [ $((gone * 100)) -gt $((lines * HEAVY)) ]
}

script_ok() {
    case "$1" in *.sh) ;; *) return 0 ;; esac
    command -v bash >/dev/null 2>&1 || return 0
    bash -n "$2" 2>/dev/null
}

# Our changes and the customer's in one file, theirs where both touched the same lines. Not for scripts: half of each
# would not run.
merge() {
    diff3 -m -L MINE -L BASE -L NEW "$1" "$2" "$3" > "$STATE/merged" 2>/dev/null
    case $? in
        0) return 0 ;;
        1) case "$1" in *.sh) return 1 ;; esac ;;
        *) return 1 ;;
    esac
    awk '
        $0 == "<<<<<<< MINE" { keep = 1; both = 1; next }
        $0 == "<<<<<<< BASE" { keep = 0; both = 1; same = 1; next }
        both && $0 == "||||||| BASE" { keep = 0; next }
        both && $0 == "=======" { keep = same; next }
        both && $0 == ">>>>>>> NEW" { both = 0; same = 0; next }
        !both || keep' "$STATE/merged" > "$STATE/merged.ours" && mv -f "$STATE/merged.ours" "$STATE/merged"
}

update_file() {
    f=$1 new=$2 base="$STATE/base/$1"
    if [ -L "$f" ] || [ -d "$f" ]; then return; fi
    if ! script_ok "$f" "$new"; then
        say "$f on GitHub is broken, keeping the one here."
        return
    fi
    if [ ! -e "$f" ]; then
        # A file the customer deleted stays deleted, unless the server cannot start without it.
        case "$f" in launcher.sh|flags.sh|eula.txt) ;; *) [ ! -f "$base" ] || return ;; esac
        put "$new" "$f" && say "$f added."
    elif cmp -s "$f" "$new"; then
        :
    elif [ "$f" = launcher.sh ] || [ "$f" = eula.txt ]; then
        put "$new" "$f" && say "$f updated."
    elif [ ! -f "$base" ]; then
        # Nothing to compare with yet. flags.sh is code and may be replaced, the rest may be the customer's settings.
        if [ "$f" = flags.sh ]; then put "$new" "$f" && say "$f updated."; else say "$f kept as it is."; fi
    elif cmp -s "$base" "$new"; then
        return
    elif cmp -s "$f" "$base"; then
        put "$new" "$f" && say "$f updated."
    elif heavily_modified "$base" "$f"; then
        say "$f has changed on GitHub, but yours is heavily modified, so it is kept."
    elif merge "$f" "$base" "$new" && script_ok "$f" "$STATE/merged"; then
        cmp -s "$STATE/merged" "$f" || { put "$STATE/merged" "$f" && say "$f updated, your changes are kept."; }
    else
        say "$f has changed on GitHub and here, so yours is kept."
    fi
    mkdir -p "$(dirname "$base")" && cp -f "$new" "$base"
}

update() {
    rm -rf "$STATE/new"
    mkdir -p "$STATE/new" || return 1
    if ! curl -fsSL --connect-timeout 5 --max-time 20 -o "$STATE/new.tar.gz" "$URL" ||
        ! tar -xzf "$STATE/new.tar.gz" -C "$STATE/new" 2>/dev/null; then
        say "GitHub did not answer, using the files already here."
        rm -rf "$STATE/new" "$STATE/new.tar.gz"
        return 1
    fi
    for root in "$STATE"/new/*/root; do :; done
    tar -tzf "$STATE/new.tar.gz" | sed -n 's#^[^/]*/root/\(.*[^/]\)$#\1#p' > "$STATE/list"
    while IFS= read -r f; do
        case "/$f/" in */../*|/"$STATE"/*) continue ;; esac
        if [ -f "$root/$f" ] && [ ! -L "$root/$f" ]; then update_file "$f" "$root/$f"; fi
    done < "$STATE/list"
    rm -rf "$STATE/new" "$STATE/new.tar.gz" "$STATE/list" "$STATE/merged"
}

# In a function, so the shell has read all of it before this file replaces itself.
main() {
    cd "$(dirname "$0")" || exit 1
    if [ "$1" = update ]; then
        update
        exit
    fi
    if [ "${FILE_AUTO_UPDATE:-1}" = 1 ]; then update; fi
    if [ ! -s flags.sh ]; then
        echo "flags.sh is missing and could not be downloaded. Reinstall the server, or try again in a moment."
        exit 1
    fi
    exec bash flags.sh
}
main "$@"; exit

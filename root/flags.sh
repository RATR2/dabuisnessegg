#!/bin/bash

SERVER_TYPE=${SERVER_TYPE:-leaf}
SERVER_JARFILE=${SERVER_JARFILE:-server.jar}
JVM_PROFILE=${JVM_PROFILE:-auto}
HEAP_PERCENT=${HEAP_PERCENT:-90}

BANNER=$(java -version 2>&1)
RAW=$(printf '%s\n' "$BANNER" | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -n1)
case "$RAW" in
    1.*) JAVA_MAJOR=${RAW#1.}; JAVA_MAJOR=${JAVA_MAJOR%%[._-]*} ;;
    *)   JAVA_MAJOR=${RAW%%[._+-]*} ;;
esac
case "$JAVA_MAJOR" in ''|*[!0-9]*) JAVA_MAJOR=17 ;; esac
RUNTIME=OpenJDK
printf '%s\n' "$BANNER" | grep -qi graalvm && RUNTIME=GraalVM

case "$HEAP_PERCENT" in ''|*[!0-9]*) HEAP_PERCENT=90 ;; esac
[ "$HEAP_PERCENT" -lt 50 ] && HEAP_PERCENT=50
[ "$HEAP_PERCENT" -gt 100 ] && HEAP_PERCENT=100
MEM=${SERVER_MEMORY:-0}
case "$MEM" in ''|*[!0-9]*) MEM=0 ;; esac
if [ "$MEM" -gt 0 ]; then HEAP=$(( MEM * HEAP_PERCENT / 100 )); else HEAP=2048; fi
[ "$HEAP" -lt 512 ] && HEAP=512

CORES=$(nproc 2>/dev/null || echo 1)
NUMA_NODES=$(ls -d /sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l)
THP=no
grep -q '\[\(madvise\|always\)\]' /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null && THP=yes

PROFILE=$JVM_PROFILE
if [ "$PROFILE" = auto ]; then
    if [ "$JAVA_MAJOR" -ge 21 ] && [ "$HEAP" -ge 16384 ] && [ "$CORES" -ge 8 ]; then PROFILE=zgc; else PROFILE=g1; fi
fi
if [ "$PROFILE" = zgc ] && [ "$JAVA_MAJOR" -lt 21 ]; then PROFILE=g1; fi
[ "$PROFILE" = zgc ] || PROFILE=g1

TUNE="-Dfile.encoding=UTF-8 -XX:+DisableExplicitGC -XX:+PerfDisableSharedMem"
if [ "$PROFILE" = zgc ]; then
    TUNE="$TUNE -XX:+UseZGC"
    [ "$JAVA_MAJOR" -le 23 ] && TUNE="$TUNE -XX:+ZGenerational"
else
    if [ "$HEAP" -ge 12288 ]; then REGION=16M; RESERVE=15; IHOP=20
    else REGION=8M; RESERVE=20; IHOP=15; fi
    TUNE="$TUNE -XX:+UseG1GC -XX:+ParallelRefProcEnabled -XX:MaxGCPauseMillis=200 -XX:+UnlockExperimentalVMOptions"
    TUNE="$TUNE -XX:G1NewSizePercent=5 -XX:G1MaxNewSizePercent=30 -XX:G1HeapRegionSize=$REGION"
    TUNE="$TUNE -XX:G1ReservePercent=$RESERVE -XX:G1HeapWastePercent=5 -XX:G1MixedGCCountTarget=4"
    TUNE="$TUNE -XX:InitiatingHeapOccupancyPercent=$IHOP -XX:G1MixedGCLiveThresholdPercent=90"
    TUNE="$TUNE -XX:G1RSetUpdatingPauseTimePercent=5 -XX:SurvivorRatio=32 -XX:MaxTenuringThreshold=1"
    [ "$JAVA_MAJOR" -ge 12 ] && TUNE="$TUNE -XX:G1PeriodicGCInterval=300000"
    if [ "$NUMA_NODES" -gt 1 ] && { compgen -G '/usr/lib*/libnuma.so*' || compgen -G '/usr/lib/*/libnuma.so*'; } >/dev/null; then
        TUNE="$TUNE -XX:+UseNUMA"
    fi
fi
[ "$THP" = yes ] && TUNE="$TUNE -XX:+UseTransparentHugePages"
[ "$JAVA_MAJOR" -ge 16 ] && TUNE="$TUNE --add-modules jdk.incubator.vector"
[ "$JAVA_MAJOR" -ge 25 ] && TUNE="$TUNE -XX:+UseCompactObjectHeaders"
[ "$RUNTIME" = GraalVM ] && [ "$JAVA_MAJOR" -eq 25 ] && TUNE="$TUNE -XX:-UseJVMCICompiler"

if ! CHECK=$(java -Xms${HEAP}M -Xmx${HEAP}M $TUNE -version 2>&1); then
    echo "[flags] This JVM rejected the tuned flags, using plain G1 instead: $(printf '%s\n' "$CHECK" | grep -v 'Picked up' | head -n2 | tr '\n' ' ')"
    PROFILE=g1
    TUNE="-Dfile.encoding=UTF-8 -XX:+UseG1GC -XX:MaxGCPauseMillis=200"
fi

SIZE="-Xms${HEAP}M -Xmx${HEAP}M"

LEAF_AUTO_UPDATE=${LEAF_AUTO_UPDATE:-1}
LEAF_API=${LEAF_API:-https://dl.leafmc.one/v3/projects/leaf/versions}
LEAF_DL=${LEAF_DL:-https://dl-data.leafmc.one/leaf}
LEAF_MARK=.leaf-build

leaf_url() {
    printf '%s/%s/%s/leaf-%s-%s.jar\n' "$LEAF_DL" "$1" "$2" "$1" "$2"
}
leaf_latest() {
    local ver=$1 from=$2 id="" n last=0 hits urls
    id=$(curl -fsS --connect-timeout 5 --max-time 10 "$LEAF_API/$ver/builds/latest" 2>/dev/null | grep -oE '"id" *: *[0-9]+' | head -n1 | grep -oE '[0-9]+$')
    if [ -n "$id" ]; then
        printf '%s\n' "$id"
        return
    fi
    while [ "$from" -le 2000 ]; do
        urls=()
        for (( n = from; n < from + 40; n++ )); do urls+=("$(leaf_url "$ver" "$n")"); done
        hits=$(curl -sI --connect-timeout 5 --max-time 20 -w '\n%{http_code} %{url_effective}\n' "${urls[@]}" 2>/dev/null | sed -n 's/^200 .*-\([0-9]*\)\.jar$/\1/p' | sort -n | tail -n1)
        [ -n "$hits" ] || break
        last=$hits
        from=$((last + 1))
    done
    [ "$last" -gt 0 ] && printf '%s\n' "$last"
}
leaf_update() {
    local want=${MINECRAFT_VERSION:-} jar=$SERVER_JARFILE have="" build="" size latest mver mbuild msize
    [ "$SERVER_TYPE" = leaf ] && [ -z "${CUSTOM_JAR_URL:-}" ] && [ -n "$want" ] || return
    [ "$LEAF_AUTO_UPDATE" = 1 ] && [ "${LEAF_BUILD:-latest}" = latest ] || return
    command -v curl >/dev/null || return
    [ -s "$jar" ] || return
    if ! grep -aq 'cn/dreeam/leaper/' "$jar"; then
        echo "[leaf] $jar is not a Leaf jar, so it is not updated."
        return
    fi
    have=$(grep -aoE 'META-INF/versions/[0-9][0-9A-Za-z.-]*/' "$jar" | head -n1 | cut -d/ -f3)
    [ -n "$have" ] || return
    size=$(wc -c < "$jar" | tr -d ' ')
    if [ -r "$LEAF_MARK" ] && read -r mver mbuild msize < "$LEAF_MARK" && [ "$mver" = "$have" ] && [ "$msize" = "$size" ]; then
        build=$mbuild
    fi
    if [ "$have" != "$want" ] && [ "$(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -n1)" = "$have" ]; then
        echo "[leaf] This server runs $have and the panel asks for the older $want. Worlds cannot go back, so nothing is changed."
        return
    fi
    if [ "$have" != "$want" ] && [ -z "$build" ]; then
        echo "[leaf] This server runs a $have jar that was put here by hand, and the panel asks for $want. Reinstall to change it."
        return
    fi
    if [ "$have" = "$want" ] && [ -n "$build" ]; then latest=$(leaf_latest "$want" "$build"); else latest=$(leaf_latest "$want" 1); fi
    if [ -z "$latest" ]; then
        echo "[leaf] No answer about Leaf $want, starting what is installed."
        return
    fi
    if [ "$have" = "$want" ]; then
        if [ -n "$build" ] && [ "$latest" -le "$build" ]; then
            echo "[leaf] Leaf $have build $build is up to date."
            return
        fi
        if [ -z "$build" ] && [ "$(curl -sI --connect-timeout 5 --max-time 10 "$(leaf_url "$want" "$latest")" 2>/dev/null | tr -d '\r' | sed -n 's/^[Cc]ontent-[Ll]ength: *//p' | tail -n1)" = "$size" ]; then
            printf '%s %s %s\n' "$want" "$latest" "$size" > "$LEAF_MARK"
            echo "[leaf] Leaf $want build $latest is up to date."
            return
        fi
    fi
    echo "[leaf] Updating Leaf $have${build:+ build $build} to $want build $latest..."
    if ! curl -fsSL --connect-timeout 10 --max-time 600 -o "$jar.part" "$(leaf_url "$want" "$latest")" || [ "$(head -c 2 "$jar.part" 2>/dev/null)" != PK ]; then
        rm -f "$jar.part"
        echo "[leaf] The download failed, starting what is installed."
        return
    fi
    if cp -f "$jar" "$jar.old" && mv -f "$jar.part" "$jar"; then
        printf '%s %s %s\n' "$want" "$latest" "$(wc -c < "$jar" | tr -d ' ')" > "$LEAF_MARK"
        echo "[leaf] Done. The jar from before is $jar.old."
    else
        rm -f "$jar.part"
        echo "[leaf] The new jar could not be put in place, starting what is installed."
    fi
}

resolve_args_file() {
    local f newest=""
    for f in "$1"/*/unix_args.txt; do
        [ -f "$f" ] || continue
        if [ -z "$newest" ] || ! [ "$newest" -nt "$f" ]; then newest=$f; fi
    done
    printf '%s\n' "$newest"
}
launch_loader() {
    ARGS_FILE=$(resolve_args_file "$1")
    if [ -z "$ARGS_FILE" ]; then
        echo "$2 is not installed yet. Running the installer from ${SERVER_JARFILE}..."
        java -jar "${SERVER_JARFILE}" --installServer
        ARGS_FILE=$(resolve_args_file "$1")
    fi
    if [ -z "$ARGS_FILE" ]; then
        echo "$2 installation failed: no unix_args.txt found. Falling back to -jar ${SERVER_JARFILE}."
        LAUNCH_TARGET="-jar ${SERVER_JARFILE}"
    else
        LAUNCH_TARGET="@${ARGS_FILE}"
    fi
}
[ "${DACORE_DRY_RUN:-}" = 1 ] || leaf_update
case "$SERVER_TYPE" in
    forge)    launch_loader "libraries/net/minecraftforge/forge" "Forge" ;;
    neoforge) launch_loader "libraries/net/neoforged/neoforge" "NeoForge" ;;
    *)        LAUNCH_TARGET="-jar ${SERVER_JARFILE}" ;;
esac

read -r -a EXTRA <<< "${EXTRA_JVM_FLAGS:-}"
REVOCATION="-Dcom.sun.net.ssl.checkRevocation=false"
CMD=(java $SIZE $TUNE $REVOCATION "${EXTRA[@]}" $LAUNCH_TARGET nogui)

echo "=================================================="
echo " Java ${JAVA_MAJOR} (${RUNTIME}) | heap ${HEAP}M of ${MEM}M (${HEAP_PERCENT}%) | ${CORES} cores | ${NUMA_NODES} NUMA node(s)"
echo " Collector: ${PROFILE} | huge pages: ${THP} | type: ${SERVER_TYPE}"
echo "=================================================="
if [ "${DACORE_DRY_RUN:-}" = 1 ]; then
    printf '%s\n' "${CMD[*]}"
    exit 0
fi
exec "${CMD[@]}"

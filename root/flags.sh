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

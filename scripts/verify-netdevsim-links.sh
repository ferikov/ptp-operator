#!/bin/bash
# Capture netdevsim PCI bus diagnostics and verify that all 6 configured
# netdevsim pairs pass frames. Replaces a silent topology breakage with a
# fast, loud failure right after the links are created (otherwise it only
# surfaces 30 minutes later as an L2 discovery failure in the test suite).
#
# Usage: verify-netdevsim-links.sh <phase-tag>   (e.g. "deploy" or "pre-test")
#
# Captures (to /tmp/artifacts/netdevsim-diagnostics/, picked up by the
# workflow's artifact upload):
#   - netdevsim pci_bus_nr module parameter
#   - full PCI inventory (address, vendor, device, class) showing real vs
#     fake devices sharing a bus
#   - netdevsim-related kernel messages
#   - per-pair link states and a bidirectional frame probe
#
# Exits non-zero when any pair is dead or half-duplex.

set -uo pipefail

PHASE=${1:-manual}
TS=$(date +%Y%m%d-%H%M%S)
OUT=/tmp/artifacts/netdevsim-diagnostics
mkdir -p "$OUT"

# Pairs exactly as wired by scripts/configServers.sh
PAIRS=(
    "kind-netdevsim-worker:ens1f0 kind-netdevsim-worker2:ens3f0"
    "kind-netdevsim-worker:ens2f0 kind-netdevsim-worker2:ens3f1"
    "kind-netdevsim-worker:ens1f1 kind-netdevsim-worker3:ens5f0"
    "kind-netdevsim-worker:ens2f1 kind-netdevsim-worker3:ens6f0"
    "kind-netdevsim-worker2:ens4f0 kind-netdevsim-worker3:ens7f0"
    "kind-netdevsim-worker2:ens4f1 kind-netdevsim-worker3:ens7f1"
)

{
    echo "=== netdevsim diagnostics ($PHASE) $(date -u) kernel $(uname -r)"
    echo "--- pci_bus_nr: $(cat /sys/module/netdevsim/parameters/pci_bus_nr 2>/dev/null || echo 'module not loaded')"
    echo "--- netdevsim devices: $(ls /sys/bus/netdevsim/devices/ 2>/dev/null | tr '\n' ' ')"
    echo "--- PCI inventory (address vendor device class):"
    for d in /sys/bus/pci/devices/*; do
        [ -d "$d" ] || continue
        printf '%s %s %s %s\n' "$(basename "$d")" \
            "$(cat "$d/vendor" 2>/dev/null)" \
            "$(cat "$d/device" 2>/dev/null)" \
            "$(cat "$d/class" 2>/dev/null)"
    done | sort
    echo "--- kernel messages (netdevsim/fakepci):"
    dmesg 2>/dev/null | grep -iE 'netdevsim|fakepci' | tail -60
} | tee "$OUT/diagnostics-$PHASE-$TS.log"

probe_all() {
    local failed=0 i=0
    echo "=== netdevsim link probe ($PHASE) $(date -u)"
    for p in "${PAIRS[@]}"; do
        set -- $p
        e1=$1; e2=$2
        n1=${e1%%:*}; if1=${e1##*:}
        n2=${e2%%:*}; if2=${e2##*:}
        i=$((i+1))
        ns1=$(podman inspect --format '{{ .NetworkSettings.SandboxKey }}' "$n1" 2>/dev/null | xargs -r basename)
        ns2=$(podman inspect --format '{{ .NetworkSettings.SandboxKey }}' "$n2" 2>/dev/null | xargs -r basename)
        if [ -z "$ns1" ] || [ -z "$ns2" ]; then
            echo "PAIR $i ($n1/$if1 <-> $n2/$if2): NETNS MISSING (ns1='$ns1' ns2='$ns2')"
            failed=$((failed+1))
            continue
        fi
        echo "PAIR $i ($n1/$if1 <-> $n2/$if2):"
        ip -n "$ns1" -o link show dev "$if1" 2>&1 | sed 's/^/  /'
        ip -n "$ns2" -o link show dev "$if2" 2>&1 | sed 's/^/  /'
        # Temporary addresses for a bidirectional frame probe; removed after.
        a=169.254.$((10+i*2)).1
        b=169.254.$((10+i*2)).2
        ip -n "$ns1" addr add "$a/30" dev "$if1" 2>/dev/null || true
        ip -n "$ns2" addr add "$b/30" dev "$if2" 2>/dev/null || true
        if ip netns exec "$ns1" ping -c1 -W2 -I "$if1" "$b" >/dev/null 2>&1; then
            echo "PAIR $i: OK (frames pass)"
        elif ip netns exec "$ns2" ping -c1 -W2 -I "$if2" "$a" >/dev/null 2>&1; then
            echo "PAIR $i: HALF-DUPLEX (reverse direction only)"
            failed=$((failed+1))
        else
            echo "PAIR $i: DEAD (no frames either way)"
            ip -n "$ns1" -o -s link show dev "$if1" 2>&1 | sed 's/^/    /'
            ip -n "$ns2" -o -s link show dev "$if2" 2>&1 | sed 's/^/    /'
            failed=$((failed+1))
        fi
        ip -n "$ns1" addr del "$a/30" dev "$if1" 2>/dev/null || true
        ip -n "$ns2" addr del "$b/30" dev "$if2" 2>/dev/null || true
    done
    echo "=== RESULT ($PHASE): $failed dead/marginal pairs out of $i"
}

PROBE_LOG="$OUT/link-probe-$PHASE-$TS.log"
probe_all | tee "$PROBE_LOG"

if grep -qE 'RESULT .*: 0 dead' "$PROBE_LOG"; then
    echo "[verify-links:$PHASE] all netdevsim links healthy"
    exit 0
fi
echo "[verify-links:$PHASE] DEAD NETDEVSIM LINKS DETECTED - see $OUT" >&2
exit 1

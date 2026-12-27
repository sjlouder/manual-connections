#!/usr/bin/env bash
# PIA WireGuard container supervisor.
# Installs a persistent kill switch at startup, then keeps the PIA WireGuard
# connection up by reconnecting in place when the periodic IP check fails.
set -u

CONF=/config/pia.conf
INTERFACE=pia
CHECK_INTERVAL="${CHECK_INTERVAL:-60}"
RETRY_DELAY="${RETRY_DELAY:-5}"
MAX_RETRY_DELAY="${MAX_RETRY_DELAY:-60}"
FAIL_COUNT=0

log() { echo "$(date '+%Y-%m-%dT%H:%M:%S%z') [startup] $*"; }

cleanup() {
    log "Shutting down: removing VPN interface"
    wg-quick down "$CONF" 2>/dev/null || true
    exit 0
}

trap cleanup TERM INT

install_killswitch() {
    log "Installing persistent nftables kill switch (inet pia_fw)"
    nft delete table inet pia_fw 2>/dev/null || true
    nft -f - <<'EOF'
table inet pia_fw {
    chain output {
        type filter hook output priority 0; policy drop;

        oifname "lo" accept
        ct state established,related accept

        # LAN / Docker bridge destinations (same ranges as PIA's PostUp)
        ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept

        # WireGuard underlay traffic (wg-quick sets fwmark 51820)
        meta mark 51820 accept
        oifname "pia" accept

        # Root-run PIA bootstrap scripts need token/serverlist/addKey HTTPS
        # and (if enabled) port-forwarding API while reconnecting.
        meta skuid 0 tcp dport { 53, 443, 1337, 19999 } accept
        meta skuid 0 udp dport 53 accept
    }
}
EOF
}

check_current_ip() {
    currentIP="$(curl --silent --show-error --fail \
        --connect-timeout 5 --max-time 20 \
        --retry 3 --retry-delay 5 \
        https://www.privateinternetaccess.com/site-api/get-location-info \
        | jq -r '.ip' 2>/dev/null)" || return 1
    [[ -n "$currentIP" && "$currentIP" == "$VPN_IP" ]]
}

if ! install_killswitch; then
    log "Failed to install nftables kill switch; refusing to start without firewall"
    exit 1
fi

while :; do
    # Force get_region.sh to fetch a fresh token on every reconnect attempt.
    rm -f /config/piavpn-manual/token
    unset PIA_TOKEN

    # Remove any half-created interface from a previous failed attempt.
    wg-quick down "$CONF" 2>/dev/null || true

    if ! ./get_region.sh; then
        log "Connection attempt failed (get_region.sh returned non-zero)"
    elif ! wg show "$INTERFACE" >/dev/null 2>&1; then
        log "WireGuard interface $INTERFACE is not up after connect attempt"
    else
        VPN_IP="$(grep -Po 'Endpoint\s=\s\K[^:]*' "$CONF" 2>/dev/null || true)"
        if [[ -z "$VPN_IP" ]]; then
            log "Could not determine VPN endpoint IP from $CONF"
        else
            log "Connected to PIA endpoint $VPN_IP; checking IP every ${CHECK_INTERVAL}s"
            FAIL_COUNT=0
            currentIP=""
            while check_current_ip; do
                sleep "$CHECK_INTERVAL"
            done
            log "VPN IP check failed (got '${currentIP:-}', expected '$VPN_IP'); reconnecting in place"
        fi
    fi

    # Tear down the interface but keep the container/namespace and kill switch.
    wg-quick down "$CONF" 2>/dev/null || true

    FAIL_COUNT=$((FAIL_COUNT + 1))
    delay=$((RETRY_DELAY * FAIL_COUNT))
    if (( delay > MAX_RETRY_DELAY )); then
        delay=$MAX_RETRY_DELAY
    fi
    log "Retrying in ${delay}s (consecutive failures: $FAIL_COUNT)"
    sleep "$delay"
done

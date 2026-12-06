#!/usr/bin/env bash
# Egress firewall of the CI runner network (CI-13 (3)): containers on the `aird-ci` docker network may reach the
# internet, DNS and the one remote-cache endpoint, and nothing else on the private networks, including the host
# itself, the other containers on this host and the rest of 10.42.0.0/24.
#
#   firewall.sh print   print the iptables-restore input (no root, no changes)
#   firewall.sh apply   load the AIRD-CI / AIRD-CI-IN chains and hook them (needs root)
#   firewall.sh remove  unhook and delete both chains (needs root)
#   firewall.sh check   exit 0 only if both hooks are in place (needs root)
#
# Environment: AIRD_BRIDGE (default br-aird), AIRD_CACHE_HOST (required: the cache host IP, install.sh --cache), AIRD_CACHE_PORT (default 47093).
# Only IPv4 is filtered; the network is created without IPv6 (install.sh).
set -euo pipefail

BRIDGE="${AIRD_BRIDGE:-br-aird}"
CACHE_HOST="${AIRD_CACHE_HOST:?AIRD_CACHE_HOST is required (the remote cache host IP; install.sh --cache sets it in the unit)}"
CACHE_PORT="${AIRD_CACHE_PORT:-47093}"
PRIVATE=(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10)

die() { printf 'firewall.sh: %s\n' "$*" >&2; exit 1; }
[[ "$BRIDGE" =~ ^[a-zA-Z0-9_.-]{1,15}$ ]] || die "AIRD_BRIDGE must be a short interface name, got '$BRIDGE'"
[[ "$CACHE_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "AIRD_CACHE_HOST must be an IPv4 address, got '$CACHE_HOST'"
[[ "$CACHE_PORT" =~ ^[0-9]{1,5}$ ]] || die "AIRD_CACHE_PORT must be a port number, got '$CACHE_PORT'"

print_rules() {
    printf '*filter\n:AIRD-CI - [0:0]\n:AIRD-CI-IN - [0:0]\n'
    # Forwarded traffic (container -> elsewhere). A published port is DNAT-ed before DOCKER-USER, so match the
    # original destination as well as the plain one.
    printf -- '-A AIRD-CI -p tcp -d %s --dport %s -j RETURN\n' "$CACHE_HOST" "$CACHE_PORT"
    printf -- '-A AIRD-CI -p tcp -m conntrack --ctorigdst %s --ctorigdstport %s -j RETURN\n' "$CACHE_HOST" "$CACHE_PORT"
    local net
    for net in "${PRIVATE[@]}"; do
        printf -- '-A AIRD-CI -d %s -j REJECT --reject-with icmp-admin-prohibited\n' "$net"
    done
    printf -- '-A AIRD-CI -j RETURN\n'
    # Traffic to the host itself (INPUT): only the cache port when the cache runs on this host; replies pass.
    printf -- '-A AIRD-CI-IN -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n'
    printf -- '-A AIRD-CI-IN -p tcp -d %s --dport %s -j ACCEPT\n' "$CACHE_HOST" "$CACHE_PORT"
    printf -- '-A AIRD-CI-IN -j DROP\n'
    printf 'COMMIT\n'
}

hook() {  # hook <table chain> <our chain>: insert the jump once, at the top
    iptables -C "$1" -i "$BRIDGE" -j "$2" 2>/dev/null || iptables -I "$1" 1 -i "$BRIDGE" -j "$2"
}

case "${1:-}" in
    print) print_rules ;;
    apply)
        [ "$(id -u)" -eq 0 ] || die "apply needs root (run it through sudo)"
        iptables -N AIRD-CI 2>/dev/null || true
        iptables -N AIRD-CI-IN 2>/dev/null || true
        iptables -F AIRD-CI
        iptables -F AIRD-CI-IN
        print_rules | iptables-restore --noflush
        iptables -L DOCKER-USER >/dev/null 2>&1 || die "no DOCKER-USER chain: is docker running?"
        hook DOCKER-USER AIRD-CI
        hook INPUT AIRD-CI-IN
        printf 'firewall.sh: applied (bridge %s, cache %s:%s)\n' "$BRIDGE" "$CACHE_HOST" "$CACHE_PORT"
        ;;
    remove)
        [ "$(id -u)" -eq 0 ] || die "remove needs root (run it through sudo)"
        while iptables -D DOCKER-USER -i "$BRIDGE" -j AIRD-CI 2>/dev/null; do :; done
        while iptables -D INPUT -i "$BRIDGE" -j AIRD-CI-IN 2>/dev/null; do :; done
        for chain in AIRD-CI AIRD-CI-IN; do
            iptables -F "$chain" 2>/dev/null || true
            iptables -X "$chain" 2>/dev/null || true
        done
        printf 'firewall.sh: removed\n'
        ;;
    check)
        iptables -C DOCKER-USER -i "$BRIDGE" -j AIRD-CI 2>/dev/null || die "DOCKER-USER does not jump to AIRD-CI"
        iptables -C INPUT -i "$BRIDGE" -j AIRD-CI-IN 2>/dev/null || die "INPUT does not jump to AIRD-CI-IN"
        printf 'firewall.sh: in place\n'
        ;;
    *) die "usage: firewall.sh print|apply|remove|check" ;;
esac

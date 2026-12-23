#!/bin/bash
# SPDX-FileCopyrightText: 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Runs N3IWUE, and removes what it leaves behind, before it starts and after it
# exits. Any other command is run as is.
#
# On SIGTERM N3IWUE deregisters, but often exits before it removed all of its
# interfaces, and it removes nothing when it is killed or crashes. It runs in the
# network namespace of the host, where its interfaces and IPsec state then stay,
# and as it always uses the same names, they make the next start fail with "file
# exists". Only objects of this UE are removed. They are recognized by the if_id,
# which N3IWUE counts up from XfrmiId, one per IPsec SA:
# - interfaces: the configured name prefix, followed by such an if_id
# - VRFs: named vrf-pdu-<n> by every N3IWUE, so only those that hold a GRE
#   interface of this UE, and no interface of anyone else
# - IPsec SAs and policies: such an if_id, and the configured pair of addresses
#
# UEs that share a network namespace therefore need different interface name
# prefixes, or values of XfrmiId that are at least MAX_IF_IDS apart.
#
# The N3IWF also keeps the session of a killed UE, until it notices that the UE is
# gone. N3IWUE takes its SPIs from the config; were they the same again, the
# N3IWF could not set up the new session next to the old one. They are therefore
# replaced by random ones in the config at every start.

set -euo pipefail

CONFIG=/opt/n3iwue/config/n3ue.yaml
# N3IWUE uses one SA for the control plane and requests one PDU session, for which
# the N3IWF may set up several SAs (TS 23.502 clause 4.12.5). This leaves a margin.
MAX_IF_IDS=16

if [ "${1:-}" != "n3iwue" ]; then
    exec "$@"
fi

if [ ! -f "$CONFIG" ]; then
    echo "N3IWUE config $CONFIG not found: mount the directory that contains n3ue.yaml" >&2
    exit 1
fi

# value <section> <key>: the scalar <key> inside the block <section>
value() {
    awk -v section="$1:" -v key="$2:" '
        /^ *(N3IWFInformation|N3UEInformation):/ { current = $1 }
        current == section && $1 == key { gsub(/["\047]/, "", $2); print $2; exit }
    ' "$CONFIG"
}

n3iwf=$(value N3IWFInformation IPSecIfaceAddr)
ue=$(value N3UEInformation IPSecIfaceAddr)
xfrmi=$(value N3UEInformation XfrmiName)
gre=$(value N3UEInformation GreIfaceName)
first_if_id=$(value N3UEInformation XfrmiId)

if [ -z "$n3iwf" ] || [ -z "$ue" ] || [ -z "$xfrmi" ] || [ -z "$gre" ]; then
    echo "$CONFIG lacks IPSecIfaceAddr, XfrmiName or GreIfaceName" >&2
    exit 1
fi
if ! [[ "$first_if_id" =~ ^[1-9][0-9]*$ ]]; then
    echo "$CONFIG lacks XfrmiId, or it is not a positive decimal number" >&2
    exit 1
fi

# is_own <if_id>: whether this UE uses the (decimal or 0x hexadecimal) if_id
is_own() {
    (($1 >= first_if_id && $1 < first_if_id + MAX_IF_IDS))
}

# links <ip link show filter>: the names of the matching interfaces
links() {
    ip -o link show "$@" | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }'
}

# xfrm_objects <state|policy>: one line "<if_id> <arguments to delete it>" for
# each SA or policy between the configured pair of addresses
xfrm_objects() {
    ip xfrm "$1" | awk -v a="$ue" -v b="$n3iwf" '
        function between(src, dst) { return (src == a && dst == b) || (src == b && dst == a) }
        function flush() { if (match_ && id != "") print ifid, id }
        /^src/        { flush(); id = ""; ifid = 0; match_ = between($2, $4); selector = $0 }
        $1 == "proto" && id == "" { id = selector " proto " $2 " spi " $4 }
        $1 == "dir"   { id = selector " dir " $2; match_ = 0 }
        $1 == "tmpl" && between($3, $5) { match_ = 1 }
        $1 == "if_id" { ifid = $2 }
        END { flush() }
    '
}

cleanup() {
    local link vrf kind if_id object
    local -A vrfs=()

    # Outer (GRE) before inner (XFRM) interfaces
    for link in $(links type gre); do
        if [[ "$link" =~ ^"$gre"-id-([0-9]+)-[0-9]+$ ]] && is_own "${BASH_REMATCH[1]}"; then
            vrf=$(ip -o link show "$link" | sed -nE 's/.* master (vrf-pdu-[0-9]+) .*/\1/p')
            if [ -n "$vrf" ]; then
                vrfs[$vrf]=1
            fi
            echo "Removing stale interface $link"
            ip link delete "$link"
        fi
    done
    for vrf in "${!vrfs[@]}"; do
        if [ -z "$(links master "$vrf")" ]; then
            echo "Removing stale interface $vrf"
            ip link delete "$vrf"
        fi
    done
    for link in $(links type xfrm); do
        if [[ "$link" =~ ^"$xfrmi"-([0-9]+)$ ]] && is_own "${BASH_REMATCH[1]}"; then
            echo "Removing stale interface $link"
            ip link delete "$link"
        fi
    done

    for kind in state policy; do
        xfrm_objects "$kind" | while read -r if_id object; do
            if is_own "$if_id"; then
                echo "Removing stale IPsec $kind: $object if_id $if_id"
                if [ "$kind" = policy ]; then
                    object+=" if_id $if_id"
                fi
                # shellcheck disable=SC2086 # $object is a list of arguments
                ip xfrm "$kind" delete $object
            fi
        done
    done
}

cleanup

# random <bytes>: a hex number whose first digit is not 0, as SPIs below 256 are reserved
random() {
    printf '0x%x%s' $((RANDOM % 15 + 1)) "$(od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n' | cut -c2-)"
}
sed -i -E \
    -e "s/^( *IkeSaSPI:).*/\1 $(random 8)/" \
    -e "s/^( *IPSecSA3gppControlPlaneSPI:).*/\1 $(random 4)/" \
    "$CONFIG"

"$@" &
pid=$!
trap 'interrupted=1; kill -TERM "$pid" 2>/dev/null || true' TERM INT

# N3IWUE does not repeat an attach that got stuck, for example because the N3IWF
# assigned it an address with leftovers of an earlier session. Attaching takes
# about 2 seconds; end N3IWUE when it has no PDU session after ATTACH_TIMEOUT
# seconds, so that the restart policy of the container starts it over.
(
    for ((i = 0; i < ${ATTACH_TIMEOUT:-20}; i++)); do
        sleep 1
        # Another UE can have a route in a VRF of the same name
        route=$(ip -4 route show vrf vrf-pdu-1 default 2>/dev/null || true)
        if [[ "$route" =~ " dev $gre-id-"([0-9]+)- ]] && is_own "${BASH_REMATCH[1]}"; then
            exit
        fi
    done
    echo "No PDU session after ${ATTACH_TIMEOUT:-20} seconds, giving up this attempt"
    kill -TERM "$pid"
    sleep 6
    kill -KILL "$pid"
) 2>/dev/null &

# A trapped signal interrupts `wait`, so wait until the process is really gone
interrupted=1
while [ -n "$interrupted" ]; do
    interrupted=
    rc=0
    wait "$pid" || rc=$?
done

# From here on $pid may be reused by another process, so nothing may signal it
# anymore. The same holds for the watchdog: it is only signaled if it still runs.
trap '' TERM INT
for watchdog in $(jobs -pr); do
    kill -TERM "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
done

cleanup
exit "$rc"

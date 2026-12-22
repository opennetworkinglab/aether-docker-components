#!/bin/bash
# SPDX-FileCopyrightText: 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Runs N3IWUE, and removes what it leaves behind, before it starts and after it
# exits. Any other command is run as is.
#
# On SIGTERM N3IWUE deregisters, but often exits before it removed all of its
# interfaces, and it removes nothing when it is killed or crashes. It runs in the network namespace of the host, where its interfaces
# and IPsec state then stay, and as it always uses the same names and SPI, they
# make the next start fail with "file exists". Only objects of this UE are
# removed: interfaces with the configured name prefixes, and IPsec state between
# the configured pair of addresses.
#
# The N3IWF also keeps the session of a killed UE, until it notices that the UE is
# gone. N3IWUE takes its SPIs from the config; were they the same again, the
# N3IWF could not set up the new session next to the old one. They are therefore
# replaced by random ones in the config at every start.

set -euo pipefail

CONFIG=/opt/n3iwue/config/n3ue.yaml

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

if [ -z "$n3iwf" ] || [ -z "$ue" ] || [ -z "$xfrmi" ] || [ -z "$gre" ]; then
    echo "$CONFIG lacks IPSecIfaceAddr, XfrmiName or GreIfaceName" >&2
    exit 1
fi

cleanup() {
    # Outer (GRE) before inner (XFRM) interfaces
    for prefix in "$gre-id-" vrf-pdu- "$xfrmi-"; do
        for link in $(ip -o link show | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }'); do
            if [[ "$link" == "$prefix"* ]]; then
                echo "Removing stale interface $link"
                ip link delete "$link"
            fi
        done
    done

    ip xfrm state deleteall src "$ue" dst "$n3iwf"
    ip xfrm state deleteall src "$n3iwf" dst "$ue"

    # `deleteall` can not select policies by the addresses of their template
    ip xfrm policy | awk -v a="$ue" -v b="$n3iwf" '
        function flush() { if (match_ && dir != "") print selector, "dir", dir, (ifid != "" ? "if_id " ifid : "") }
        /^src/      { flush(); selector = $0; dir = ""; ifid = ""; match_ = 0; next }
        $1 == "dir" { dir = $2 }
        $1 == "tmpl" && (($3 == a && $5 == b) || ($3 == b && $5 == a)) { match_ = 1 }
        { for (i = 1; i < NF; i++) if ($i == "if_id") ifid = $(i + 1) }
        END { flush() }
    ' | while read -r policy; do
        echo "Removing stale IPsec policy: $policy"
        # shellcheck disable=SC2086 # $policy is a list of arguments
        ip xfrm policy delete $policy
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
trap 'kill -TERM "$pid" 2>/dev/null || true' TERM INT

# N3IWUE does not repeat an attach that got stuck, for example because the N3IWF
# assigned it an address with leftovers of an earlier session. Attaching takes
# about 2 seconds; end N3IWUE when it has no PDU session after ATTACH_TIMEOUT
# seconds, so that the restart policy of the container starts it over.
(
    for ((i = 0; i < ${ATTACH_TIMEOUT:-20}; i++)); do
        sleep 1
        if [ -n "$(ip -4 route show vrf vrf-pdu-1 default 2>/dev/null)" ]; then
            exit
        fi
    done
    echo "No PDU session after ${ATTACH_TIMEOUT:-20} seconds, giving up this attempt"
    kill -TERM "$pid"
    sleep 6
    kill -KILL "$pid"
) 2>/dev/null &

# A trapped signal interrupts `wait`, so wait until the process is really gone
rc=0
wait "$pid" || rc=$?
while kill -0 "$pid" 2>/dev/null; do
    rc=0
    wait "$pid" || rc=$?
done

cleanup
exit "$rc"

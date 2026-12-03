#!/bin/sh
# SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# End-to-end test on a PC: fresh Mosquitto broker (TLS, per-node users and
# ACL, made by tools/broker-setup.sh), the agent with a fake node id, and the
# dummy backend (tools/backend.sh).
#
# Needs: mosquitto, mosquitto-clients, openssl, lua5.1, lua-mosquitto, lua-cjson
#   apt install mosquitto mosquitto-clients openssl lua5.1 liblua5.1-0-dev \
#               libmosquitto-dev lua-cjson luarocks
#   luarocks --lua-version 5.1 install lua-mosquitto
#
#   sh tests/e2e_mosquitto.sh      (KEEP=1 keeps the temp dir)

set -u
POC=$(cd "$(dirname "$0")/.." && pwd)
LUA=${LUA:-lua5.1}
PORT=${PORT:-18883}
NODE=AA-BB-CC-00-00-01
T=$(mktemp -d)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $1"; }

cleanup() {
    [ -n "${AGENT_PID:-}" ] && kill "$AGENT_PID" 2>/dev/null
    [ -n "${SUB_PID:-}" ] && kill "$SUB_PID" 2>/dev/null
    [ -n "${BROKER_PID:-}" ] && kill "$BROKER_PID" 2>/dev/null
    if [ -n "${KEEP:-}" ]; then echo "kept $T"; else rm -rf "$T"; fi
}
trap cleanup EXIT INT TERM

wait_for() { # wait_for <seconds> <grep -E pattern>
    i=0
    while [ $i -lt $(($1 * 4)) ]; do
        grep -Eq "$2" "$T/capture.txt" 2>/dev/null && return 0
        sleep 0.25; i=$((i+1))
    done
    return 1
}

# == fresh broker ==
BACKEND_PASSWORD=backendpass sh "$POC/tools/broker-setup.sh" init "$T/broker" localhost "$PORT" > /dev/null
sh "$POC/tools/broker-setup.sh" add-node "$T/broker" "$NODE" nodepass > /dev/null
mosquitto -c "$T/broker/mosquitto.conf" > "$T/broker.log" 2>&1 &
BROKER_PID=$!
sleep 1

export MDPOC_HOST=localhost MDPOC_PORT=$PORT MDPOC_CA=$T/broker/ca.crt MDPOC_PASS=backendpass
BE="sh $POC/tools/backend.sh"
$BE watch > "$T/capture.txt" 2>&1 &
SUB_PID=$!
sleep 0.5

# == node ==
echo boot-1 > "$T/boot_id"
cat > "$T/settings.json" <<EOF
{
  "host": "localhost", "port": $PORT, "protocol": "5",
  "tls": "1", "cafile": "$T/broker/ca.crt", "password": "nodepass",
  "node_id": "$NODE", "boot_id_file": "$T/boot_id",
  "state_dir": "$T/state", "apply_hook": "$POC/files/usr/lib/mdpoc/apply-example.sh",
  "keepalive": 5, "stats_interval": 60,
  "confirm_timeout": 20, "confirm_grace": 3
}
EOF
$LUA "$POC/files/usr/sbin/mdpoc-agent" -s "$T/settings.json" > "$T/agent.log" 2>&1 &
AGENT_PID=$!

S="md/$NODE/status"
# 1. online + first report
wait_for 10 "$S .*\"state\":\"online\"" && ok "node online (retained status)" || bad "node online"
wait_for 5 "md/$NODE/stats .*\"dummy\"" && ok "stats report with dummy data" || bad "stats report"

# 2. config 1 from the backend: applied and committed
$BE push "$NODE" 1 '{"hostname":"poc-1","ssid":"POC","report_interval":5}' > /dev/null
wait_for 20 "$S .*\"state\":\"committed\".*|$S .*committed" && ok "config 1 committed" || bad "config 1 committed"
grep -q '"config_version":"1"' "$T/capture.txt" && ok "status reports config_version 1" || bad "config_version 1"
grep -q '"hostname":"poc-1"' "$T/state/current.json" && ok "current.json holds config 1" || bad "current.json holds config 1"

# 3. report_interval from the config takes effect (5 s)
n1=$(grep -c "md/$NODE/stats" "$T/capture.txt"); sleep 12
n2=$(grep -c "md/$NODE/stats" "$T/capture.txt")
[ $((n2 - n1)) -ge 2 ] && ok "report_interval from config used ($((n2 - n1)) reports in 12 s)" || bad "report_interval ($((n2 - n1)))"

# 4. ping
$BE ping "$NODE"
wait_for 5 "md/$NODE/resp .*pong" && ok "ping -> pong" || bad "ping"

# 5. config 2 cuts the node off: rolled back to 1, and not re-applied although still retained
$BE push "$NODE" 2 '{"hostname":"poc-2","simulate_offline":true}' > /dev/null
wait_for 10 "$S .*confirming" && ok "config 2 applying" || bad "config 2 applying"
wait_for 60 "$S .*rolled_back" && ok "config 2 rolled back" || bad "config 2 rolled back"
grep -q '"hostname":"poc-1"' "$T/state/current.json" && ok "current.json back at config 1" || bad "back at config 1"
sleep 6   # the agent reconnects and gets the retained config 2 again
[ "$(grep -c 'Applying config 2' "$T/agent.log")" = 1 ] && ok "rolled-back config not retried" || bad "rolled-back config not retried"

R=$(timeout 3 mosquitto_sub -h localhost -p $PORT --cafile "$T/broker/ca.crt" -u backend -P backendpass \
    -t "$S" -C 1 -W 2 2>/dev/null)
echo "$R" | grep -q '"state":"rolled_back"' && ok "retained status is the rollback (no stale replay)" \
    || bad "retained status after rollback: $R"

# 6. ACL: another node cannot read this node's topics
sh "$POC/tools/broker-setup.sh" add-node "$T/broker" AA-BB-CC-00-00-02 otherpass > /dev/null; sleep 0.5
timeout 3 mosquitto_sub -h localhost -p $PORT --cafile "$T/broker/ca.crt" -u AA-BB-CC-00-00-02 -P otherpass \
    -t "md/$NODE/#" -C 1 -W 2 > "$T/acl_probe.txt" 2>&1
grep -q "$NODE" "$T/acl_probe.txt" && bad "ACL blocks other nodes" || ok "ACL blocks other nodes"

# 7. hard kill -> Last Will
kill -9 "$AGENT_PID"; AGENT_PID=
wait_for 20 "$S .*\"state\":\"offline\"" && ok "Last Will offline" || bad "Last Will offline"

echo; echo "$PASS passed, $FAIL failed"
[ $FAIL -eq 0 ] || { echo "--- agent log"; cat "$T/agent.log"; echo "--- capture"; cut -c1-300 "$T/capture.txt"; }
[ $FAIL -eq 0 ]

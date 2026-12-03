#!/bin/sh
# SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# End to end test of the MQTT agent against a real Mosquitto broker, on a
# development machine (no node needed). The node is simulated (sim platform).
#
# Needs: mosquitto, mosquitto-clients, openssl, lua5.1, lua-mosquitto, lua-cjson
#   Debian/Ubuntu: apt install mosquitto mosquitto-clients openssl lua5.1 \
#                  liblua5.1-0-dev libmosquitto-dev lua-cjson luarocks
#                  luarocks --lua-version 5.1 install lua-mosquitto
#
# What it shows:
#   - TLS + per-device username/password + per-device ACL (md/<username>/#)
#   - retained online status, Last Will offline
#   - commands and responses (ping, execute_and_reply)
#   - config pull on a retained desired-version notice, committed
#   - config that breaks connectivity, rolled back automatically
#
# Usage: sh agent/tests/e2e_mosquitto.sh   (KEEP=1 keeps the temp dir)

set -u
AGENT_DIR=$(cd "$(dirname "$0")/.." && pwd)
LUA=${LUA:-lua5.1}
PORT=${PORT:-18883}
MAC=AA-BB-CC-00-00-01
T=$(mktemp -d)
PASS=0; FAIL=0

ok()   { PASS=$((PASS+1)); echo "ok   $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL $1"; }

cleanup() {
    [ -n "${AGENT_PID:-}" ] && kill "$AGENT_PID" 2>/dev/null
    [ -n "${SUB_PID:-}" ] && kill "$SUB_PID" 2>/dev/null
    [ -n "${BROKER_PID:-}" ] && kill "$BROKER_PID" 2>/dev/null
    if [ -n "${KEEP:-}" ]; then echo "kept $T"; else rm -rf "$T"; fi
}
trap cleanup EXIT INT TERM

# wait_for <seconds> <grep -E pattern>: wait until the capture has a matching line
wait_for() {
    i=0
    while [ $i -lt $(($1 * 4)) ]; do
        grep -Eq "$2" "$T/capture.txt" 2>/dev/null && return 0
        sleep 0.25; i=$((i+1))
    done
    return 1
}

# == certificates (test CA + server cert for localhost) ==
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=md-test-ca" \
    -keyout "$T/ca.key" -out "$T/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" \
    -keyout "$T/server.key" -out "$T/server.csr" 2>/dev/null
printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\n' > "$T/san.ext"
openssl x509 -req -in "$T/server.csr" -CA "$T/ca.crt" -CAkey "$T/ca.key" -CAcreateserial \
    -days 2 -extfile "$T/san.ext" -out "$T/server.crt" 2>/dev/null

# == broker: TLS, no anonymous, one user per node, ACL by username ==
touch "$T/passwd"; chmod 600 "$T/passwd"
mosquitto_passwd -b "$T/passwd" "$MAC" nodepass
mosquitto_passwd -b "$T/passwd" backend backendpass
cat > "$T/acl" <<EOF
user backend
topic readwrite md/#

# every node may only touch its own subtree
pattern readwrite md/%u/#
EOF
chmod 600 "$T/acl"
cat > "$T/mosquitto.conf" <<EOF
listener $PORT 127.0.0.1
cafile $T/ca.crt
certfile $T/server.crt
keyfile $T/server.key
allow_anonymous false
password_file $T/passwd
acl_file $T/acl
persistence false
EOF
# When run as root mosquitto would drop to user 'mosquitto' and lose access to $T.
[ "$(id -u)" = 0 ] && echo "user root" >> "$T/mosquitto.conf"
mosquitto -c "$T/mosquitto.conf" > "$T/broker.log" 2>&1 &
BROKER_PID=$!
sleep 1

B="-h localhost -p $PORT --cafile $T/ca.crt -u backend -P backendpass -V mqttv5"

# Backend side listener: everything from all nodes.
mosquitto_sub $B -t 'md/+/status' -t 'md/+/resp' -t 'md/+/stats' -v > "$T/capture.txt" 2>&1 &
SUB_PID=$!
sleep 0.5

# == simulated node ==
mkdir -p "$T/sim/server" "$T/sim/configs"
cfg() { # cfg <version> [extra config_settings json]
    printf '{"success":true,"meta_data":{"config_version":"%s","mode":"mesh"},"config_settings":{"system":{}%s}}' "$1" "${2:-}"
}
cfg 1 > "$T/sim/configs/current.json"
cfg 1 > "$T/sim/server/config.json"
echo boot-1 > "$T/sim/boot_id"

cat > "$T/settings.json" <<EOF
{
  "platform": "sim", "sim_dir": "$T/sim", "sim_mac": "$MAC",
  "host": "localhost", "port": $PORT, "protocol": "5",
  "tls": "1", "cafile": "$T/ca.crt",
  "password": "nodepass",
  "keepalive": 5, "stats_interval": 30,
  "confirm_timeout": 20, "confirm_grace": 3
}
EOF
$LUA "$AGENT_DIR/md_agent.lua" -s "$T/settings.json" > "$T/agent.log" 2>&1 &
AGENT_PID=$!

# 1. online
wait_for 10 "md/$MAC/status .*\"state\":\"online\"" && ok "node online (retained status)" || bad "node online"
wait_for 5 "md/$MAC/stats " && ok "stats published" || bad "stats published"

# 2. ping
mosquitto_pub $B -q 1 -t "md/$MAC/cmd" -m '{"id":"t1","type":"ping"}'
wait_for 5 "md/$MAC/resp .*\"id\":\"t1\".*pong|md/$MAC/resp .*pong.*\"id\":\"t1\"" && ok "ping -> pong" || bad "ping"

# 3. execute_and_reply
mosquitto_pub $B -q 1 -t "md/$MAC/cmd" -m '{"id":"t2","type":"execute_and_reply","cmd":"echo hello-from-node"}'
wait_for 5 "hello-from-node" && ok "execute_and_reply" || bad "execute_and_reply"

# 4. desired config version 2 via retained notice -> pulled, applied, committed
cfg 2 > "$T/sim/server/config.json"
mosquitto_pub $B -q 1 -r -t "md/$MAC/config" -m '{"version":"2"}'
wait_for 30 "md/$MAC/status .*\"state\":\"committed\"" && ok "config 2 committed" || bad "config 2 committed"
grep -q '"config_version":"2"' "$T/sim/configs/current.json" && ok "current.json is v2" || bad "current.json is v2"

# 5. config 3 breaks the network -> no confirmation -> rolled back to 2
cfg 3 ',"sim_break_network":true' > "$T/sim/server/config.json"
mosquitto_pub $B -q 1 -t "md/$MAC/cmd" -m '{"id":"t3","type":"config_changed","version":"3"}'
wait_for 10 "md/$MAC/resp .*applying" && ok "config 3 applying" || bad "config 3 applying"
wait_for 60 "md/$MAC/resp .*rolled_back" && ok "config 3 rolled back" || bad "config 3 rolled back"
wait_for 20 "md/$MAC/status .*\"state\":\"rolled_back\"" && ok "status reports rollback" || bad "status reports rollback"
grep -q '"config_version":"2"' "$T/sim/configs/current.json" && ok "current.json back at v2" || bad "current.json back at v2"
mosquitto_pub $B -q 1 -r -t "md/$MAC/config" -n   # clear retained notice

# 6. per-device ACL: another device's credentials cannot read this node's commands
mosquitto_passwd -b "$T/passwd" AA-BB-CC-00-00-02 otherpass
kill -HUP "$BROKER_PID"; sleep 0.5
timeout 3 mosquitto_sub -h localhost -p $PORT --cafile "$T/ca.crt" -u AA-BB-CC-00-00-02 -P otherpass \
    -t "md/$MAC/#" -C 1 -W 2 > "$T/acl_probe.txt" 2>&1
grep -q "$MAC" "$T/acl_probe.txt" && bad "ACL blocks other devices" || ok "ACL blocks other devices"

# 7. hard kill -> broker publishes the Last Will (offline)
kill -9 "$AGENT_PID"; AGENT_PID=
wait_for 20 "md/$MAC/status .*\"state\":\"offline\"" && ok "Last Will offline" || bad "Last Will offline"

echo
echo "$PASS passed, $FAIL failed"
[ $FAIL -eq 0 ] || { echo "--- agent log"; cat "$T/agent.log"; echo "--- capture"; cat "$T/capture.txt"; }
[ $FAIL -eq 0 ]

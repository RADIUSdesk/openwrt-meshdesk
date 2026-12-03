#!/bin/sh
# SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Set up a fresh Mosquitto broker for the proof of concept in one directory:
# test CA + server certificate, password file, per-node ACL, mosquitto.conf.
#
#   broker-setup.sh init <dir> <hostname> [port]   create everything (backend user/password printed)
#   broker-setup.sh add-node <dir> <node_id> <password>
#   mosquitto -c <dir>/mosquitto.conf               run it
#
# Nodes get read/write on md/<their username>/# only; user "backend" gets md/#.

set -eu
cmd=${1:-}; D=${2:-}
[ -n "$cmd" ] && [ -n "$D" ] || { sed -n '6,13p' "$0"; exit 1; }

case "$cmd" in
init)
    HOST=${3:?hostname}; PORT=${4:-8883}
    mkdir -p "$D"
    openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=mdpoc-ca" \
        -keyout "$D/ca.key" -out "$D/ca.crt" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$HOST" \
        -keyout "$D/server.key" -out "$D/server.csr" 2>/dev/null
    case "$HOST" in
        *[!0-9.]*) SAN="DNS:$HOST" ;;
        *)         SAN="IP:$HOST" ;;
    esac
    printf 'subjectAltName=%s,DNS:localhost,IP:127.0.0.1\n' "$SAN" > "$D/san.ext"
    openssl x509 -req -in "$D/server.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial \
        -days 825 -extfile "$D/san.ext" -out "$D/server.crt" 2>/dev/null
    touch "$D/passwd"; chmod 600 "$D/passwd"
    BPASS=${BACKEND_PASSWORD:-$(head -c 12 /dev/urandom | base64 | tr -d '/+=')}
    mosquitto_passwd -b "$D/passwd" backend "$BPASS"
    cat > "$D/acl" <<ACL
user backend
topic readwrite md/#

# every node may only touch its own subtree
pattern readwrite md/%u/#
ACL
    chmod 600 "$D/acl"
    cat > "$D/mosquitto.conf" <<CONF
listener $PORT
cafile $D/ca.crt
certfile $D/server.crt
keyfile $D/server.key
allow_anonymous false
password_file $D/passwd
acl_file $D/acl
persistence true
persistence_location $D/
CONF
    [ "$(id -u)" = 0 ] && echo "user root" >> "$D/mosquitto.conf"
    echo "broker dir: $D   port: $PORT   backend password: $BPASS"
    echo "copy $D/ca.crt to the node as /etc/mdpoc/ca.crt"
    ;;
add-node)
    NODE=${3:?node id}; PW=${4:?password}
    mosquitto_passwd -b "$D/passwd" "$NODE" "$PW"
    pkill -HUP -f "mosquitto -c $D/mosquitto.conf" 2>/dev/null || true
    echo "added $NODE"
    ;;
*) sed -n '6,13p' "$0"; exit 1 ;;
esac

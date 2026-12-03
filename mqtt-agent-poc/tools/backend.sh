#!/bin/sh
# SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Dummy backend: everything the server side does in the proof of concept,
# with the Mosquitto command line clients.
#
#   backend.sh watch                         print everything nodes send
#   backend.sh push <node> <version> [settings-json]
#                                            publish the config (retained)
#   backend.sh ping <node>
#   backend.sh report <node> [stats|status]  ask for a report now
#   backend.sh clear <node>                  remove the retained config
#
# Connection from the environment:
#   MDPOC_HOST (localhost) MDPOC_PORT (8883) MDPOC_CA (ca.crt)
#   MDPOC_USER (backend)   MDPOC_PASS        MDPOC_PREFIX (md)

set -eu
H=${MDPOC_HOST:-localhost}; P=${MDPOC_PORT:-8883}; CA=${MDPOC_CA:-ca.crt}
U=${MDPOC_USER:-backend};   W=${MDPOC_PASS:?set MDPOC_PASS}; PF=${MDPOC_PREFIX:-md}
B="-h $H -p $P --cafile $CA -u $U -P $W -V mqttv5"
id() { date +%s%N | cut -c1-13; }

case "${1:-}" in
watch)  exec mosquitto_sub $B -t "$PF/+/status" -t "$PF/+/resp" -t "$PF/+/stats" -v ;;
push)
    N=${2:?node}; V=${3:?version}
    S=${4:-"{\"hostname\":\"node-$V\",\"ssid\":\"MDPOC-$V\",\"report_interval\":30}"}
    mosquitto_pub $B -q 1 -r -t "$PF/$N/config" -m "{\"version\":\"$V\",\"settings\":$S}"
    echo "pushed config $V to $N" ;;
ping)   mosquitto_pub $B -q 1 -t "$PF/${2:?node}/cmd" -m "{\"id\":\"$(id)\",\"type\":\"ping\"}" ;;
report) mosquitto_pub $B -q 1 -t "$PF/${2:?node}/cmd" -m "{\"id\":\"$(id)\",\"type\":\"report_now\",\"what\":\"${3:-stats}\"}" ;;
clear)  mosquitto_pub $B -q 1 -r -t "$PF/${2:?node}/config" -n ;;
*)      sed -n '6,19p' "$0"; exit 1 ;;
esac

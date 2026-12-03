# mdpoc: MQTT management agent, proof of concept

A clean, standalone start for next-generation MESHdesk management. It is an
OpenWrt package that talks only to a fresh MQTT broker. It receives a config,
applies it with automatic rollback, and reports status and stats. It uses
none of the existing MESHdesk code, and the config and stats are dummy data.

## Why Lua

ucode is OpenWrt's newer scripting language, but it has no MQTT module. Using
it would mean writing MQTT and TLS from scratch, or a C module. Lua already
has `lua-mosquitto` in the OpenWrt feed, which wraps the same libmosquitto
that `mosquitto-client` uses. The whole agent is under 1,000 lines of Lua, comments included, and
needs `lua`, `lua-mosquitto`, `lua-cjson` and `libuci-lua`. Only the
transport file touches MQTT, so moving the core to ucode or C later stays
contained.

## Pieces

```
files/usr/sbin/mdpoc-agent           entry point (settings from UCI, or -s file.json)
files/usr/lib/mdpoc/mdCore.lua       config, reporting, commands. No MQTT inside.
files/usr/lib/mdpoc/mdConfigStore.lua  stage, swap, apply, commit / rollback
files/usr/lib/mdpoc/mdTransportMqtt.lua  topics, TLS, Last Will, reconnect
files/usr/lib/mdpoc/mdPlatform.lua   node id, /proc stats, apply hook
files/usr/lib/mdpoc/apply-example.sh example apply hook (logs the dummy settings)
files/etc/config/mdpoc               UCI settings
files/etc/init.d/mdpoc               procd service with respawn
tools/broker-setup.sh                fresh Mosquitto: CA, certs, users, ACL, conf
tools/backend.sh                     dummy backend: push config, watch reports
tests/test_core.lua                  unit tests (no broker)
tests/e2e_mosquitto.sh               broker + agent + backend, end to end
```

`mdCore` turns events (connected, config arrived, command, message delivered,
timer tick) into messages on abstract channels (`status`, `stats`, `resp`).
A USP front end would call the same functions.

## Topics

`{id}` is the node id. By default it is the MAC of `br-lan`, e.g. `AA-BB-CC-00-11-22`.

| Topic | Direction | QoS | Retained | Payload |
|---|---|---|---|---|
| `md/{id}/config` | backend → node | 1 | yes | `{"version":"7","settings":{...}}` |
| `md/{id}/cmd` | backend → node | 1 | no | `{"id":"..","type":"ping"}`, `{"id":"..","type":"report_now","what":"stats"}` |
| `md/{id}/status` | node → backend | 1 | yes | presence and config state; the Last Will is `{"state":"offline"}` |
| `md/{id}/stats` | node → backend | 0 | no | periodic report |
| `md/{id}/resp` | node → backend | 1 | no | command responses |

The config travels in full over MQTT and is retained. A node that was offline
gets the current config as soon as it reconnects, without broker sessions or
queues. With the dummy settings it is a few hundred bytes. For large real
configs, the same topic could carry only `{"version":..,"url":..}` and the
node would fetch the body over HTTPS.

Status example:

```json
{"state":"online","id":"AA-BB-CC-00-11-22","agent":"0.2.0","fw":"OpenWrt 24.10.0",
 "uptime":3600,"config_version":"7","apply":{"state":"committed","version":"7","ts":1796279582}}
```

`apply.state` is one of `confirming`, `committed`, `rolled_back`,
`rolled_back_to_nothing` or `interrupted_by_reboot`. When it is
`rolled_back`, `apply.failed_version` names the rejected config.

Stats example (real counters from `/proc` plus dummy values):

```json
{"id":"AA-BB-CC-00-11-22","ts":1796279582,"config_version":"7","load":"0.08 0.03 0.01",
 "mem_total_kb":249000,"mem_free_kb":180000,
 "interfaces":{"br-lan":{"rx_bytes":123,"tx_bytes":456}},
 "dummy":{"wifi_clients":12,"channel":6,"noise_dbm":-92}}
```

`settings.report_interval` in the config sets how often stats are sent, so
pushing a config visibly changes the node's behaviour.

## Config apply and rollback

1. A config arrives. It is checked for a `version` and a `settings` object.
2. If the version is the one in force, nothing happens. If it is a version
   that was rolled back before, it is ignored until the backend publishes a
   different one. The bad config stays retained on the broker, so without
   this check the node would loop.
3. The config is written to `staging.json`. `current.json` is copied to
   `previous.json`, then `staging.json` is renamed over `current.json` in one
   atomic step. A pending marker is written and the apply hook runs.
4. After a grace period (`confirm_grace`, 20 s) the node publishes its status
   at QoS 1. When the broker acknowledges it, the config is committed.
5. If no acknowledgement arrives by `confirm_timeout` (120 s), the node
   restores `previous.json`, runs the hook again and reports `rolled_back`.
6. If the node reboots while a config is pending, it restores the previous
   config on start. The new config never proved itself.

To show a rollback without breaking a router, push a config with
`"simulate_offline": true`. While that config is in force, the agent acts as
if the network were down.

State lives in `/etc/mdpoc/` and survives reboots.

## Security

* TLS on 8883 with the broker's CA in `/etc/mdpoc/ca.crt`.
* Each node logs in as itself, with username = node id and its own
  password, or with a client certificate (`certfile`/`keyfile`).
* Broker ACL: `pattern readwrite md/%u/#`. A node can only see and write its
  own topics. The end-to-end test checks this.
* Retained messages on `cmd` are ignored, so a stray retained command cannot
  run again on every reconnect.

## Try it on a PC

```sh
sudo apt install mosquitto mosquitto-clients openssl lua5.1 liblua5.1-0-dev \
                 libmosquitto-dev lua-cjson luarocks
sudo luarocks --lua-version 5.1 install lua-mosquitto

lua5.1 tests/test_core.lua          # 27 unit tests
sh tests/e2e_mosquitto.sh           # 14 end-to-end checks against a real broker
```

## Try it with a router

On the broker host:

```sh
sh tools/broker-setup.sh init ~/mdpoc-broker broker.example.com 8883
sh tools/broker-setup.sh add-node ~/mdpoc-broker AA-BB-CC-00-11-22 s3cret
mosquitto -c ~/mdpoc-broker/mosquitto.conf
```

On the router (after installing the `mdpoc` package, or copying `files/` over
the root filesystem and installing `lua-mosquitto lua-cjson`):

```sh
scp ~/mdpoc-broker/ca.crt root@router:/etc/mdpoc/ca.crt
uci set mdpoc.agent.host=broker.example.com
uci set mdpoc.agent.password=s3cret
uci set mdpoc.agent.enabled=1
uci commit mdpoc
/etc/init.d/mdpoc enable; /etc/init.d/mdpoc start
logread -f -e mdpoc
```

From the backend side:

```sh
export MDPOC_HOST=broker.example.com MDPOC_CA=~/mdpoc-broker/ca.crt MDPOC_PASS=<backend password>
sh tools/backend.sh watch &
sh tools/backend.sh push AA-BB-CC-00-11-22 1 '{"ssid":"POC","report_interval":15}'
sh tools/backend.sh push AA-BB-CC-00-11-22 2 '{"ssid":"POC","simulate_offline":true}'   # watch it roll back
sh tools/backend.sh ping AA-BB-CC-00-11-22
```

## Limits

* Tested on a PC (Ubuntu, Mosquitto 2.0.18, lua-mosquitto 0.4.1), not yet
  on a router.
* lua-mosquitto speaks MQTT 5 on the wire but does not expose MQTT 5
  properties (response topic, correlation data, message expiry). Ids, expiry
  and ordering (`seq` in responses) are carried in the JSON payload instead.
* A message that was in flight when the link dropped is not resent; the
  status sent on reconnect replaces it.
* The apply hook is the only thing that "applies". Real UCI writes and
  service reloads are the next step.

# MESHdesk MQTT management agent (prototype)

Status: prototype on a branch, off by default (`meshdesk.mqtt_agent.enabled = 0`).
Nothing in the existing boot, config or reporting path changes when it is off.

## Why

Today a node learns about a config change slowly and expensively:

| What | How it works today | Where |
|---|---|---|
| Config fetch | Only at boot. `a.lua` GETs `get-config-for-node.json?mac=..&gateway=..&version=22.03` over HTTP(S) into `configs/current.json`, after moving the old one to `previous.json`, then `rdConfig:configureDevice()` applies it. | `a.lua`, `libs/rdConfig.lua` |
| Config change | The backend sets `reboot_flag` in the reply to the next report (or queues a reboot action). The node reboots and `a.lua` fetches again. Worst case is one light-report interval (60 s) plus a full reboot. | `reporting/report_to_server.lua` `afterReport()` |
| Reporting | `heartbeat.lua` loops: light report every 60 s, full report every 600 s, sampling every 60 s, each a `curl` POST to `submit_report.json`. The reply carries action ids, `reboot_flag` and new intervals. | `heartbeat.lua`, `reporting/*` |
| Actions | Action ids from the report reply go in `mesh_status/waiting/`; `check_for_actions.lua` POSTs to `get_actions_for.json` and replies to `reply_to_action.json`. | `libs/rdActions.lua` |
| MQTT today | `mqtt.lua` (lua-mosquitto) subscribes to `/RD/MESH/{node_id}/COMMAND` or `/RD/AP/{ap_id}/COMMAND` and runs `execute` / `execute_and_reply`. Each reply opens a new connection to publish on `/RD/NODE/COMMAND/RESPONSE`. Shared user/password from `config_settings.system`, no TLS, no presence. `mqtt_watcher.lua` restarts it. | `mqtt.lua`, `libs/rdMqttUtils.lua` |

So MQTT is already on the node and the backend already has a broker. The
agent builds on that: one long-lived connection, presence, a config-changed
notice that triggers a pull over the existing HTTPS endpoint, and an apply
that rolls itself back if the node loses the broker afterwards.

## Shape

```
          +------------------+       +---------------------+
 MQTT --> | mdTransportMqtt  |       | (later) USP agent   |
          |  topics, TLS,    |       |  same core calls    |
          |  LWT, reconnect  |       +----------+----------+
          +--------+---------+                  |
                   | events / msgs              |
          +--------v-----------------------------v--+
          | mdCore  (no MQTT inside)                 |
          |  commands, de-dup, stats/status timers,  |
          |  confirmation probes                     |
          +--------+-----------------------+---------+
                   |                       |
          +--------v---------+    +--------v---------+
          | mdConfigStore    |    | platform         |
          |  fetch -> stage  |    |  device: rdConfig|
          |  swap, apply,    |    |  rdSystemstats.. |
          |  commit/rollback |    |  sim: files      |
          +------------------+    +------------------+
```

* `agent/lib/mdCore.lua` turns transport events into messages on abstract
  channels (`resp`, `status`, `stats`). It never sees a topic. A USP front end
  would call the same `on_command` / `on_connected` / `tick` functions.
* `agent/lib/mdConfigStore.lua` owns the config files and the rollback state.
* `agent/lib/mdPlatformDevice.lua` reuses `rdConfig:fetchSettings()` (same URL
  and query string as `a.lua`) and `rdConfig:configureDevice()` (what `b.lua`
  does), plus `rdSystemstats` / `rdJsonReports` / `rdVis` for stats.
* `agent/sim/mdPlatformSim.lua` fakes a node in a directory, for testing on a PC.
* Language: Lua 5.1 + `lua-mosquitto` (already used by `mqtt.lua`), so no new
  packages. lua-mosquitto 0.4.1 can speak MQTT 5 on the wire
  (`OPT_PROTOCOL_VERSION`) but does not expose MQTT 5 properties, so
  correlation ids live in the JSON payload. See "Limits".

## Topic contract

`{p}` is `topic_prefix` (default `md`), `{mac}` is the node MAC as the backend
already knows it (`rdNetwork:getMac()`, e.g. `A8-40-41-13-60-E3`).

| Topic | Dir | QoS | Retained | Payload |
|---|---|---|---|---|
| `{p}/{mac}/cmd` | backend -> node | 1 | no (node ignores retained) | command |
| `{p}/{mac}/config` | backend -> node | 1 | **yes** | `{"version":"N"}` desired config version |
| `{p}/{mac}/resp` | node -> backend | 1 | no | command response |
| `{p}/{mac}/status` | node -> backend | 1 | **yes** | presence + state; Last Will = offline |
| `{p}/{mac}/stats` | node -> backend | 0 | no | same body as a full report |

### Commands (`cmd`)

```json
{"id":"8f3a","type":"config_changed","version":"42"}
{"id":"8f3b","type":"execute","cmd":"wifi reload"}
{"id":"8f3c","type":"execute_and_reply","cmd":"logread | tail -20"}
{"id":"8f3d","type":"report_now","what":"stats"}      // or "status"
{"id":"8f3e","type":"reboot"}
{"id":"8f3f","type":"ping"}
```

Optional `"expires": <unix time>` drops stale commands. The legacy body from
`/RD/.../COMMAND` (`{"action":"execute","cmd":"..","cmd_id":12}`) is accepted
as-is, so the backend's existing command builder can be pointed at the new
topic with no change to its payload.

Commands are de-duplicated by `id` (QoS 1 can deliver twice).

### Responses (`resp`)

```json
{"id":"8f3a","seq":1796278546001,"ts":1796278546,"status":"accepted"}
{"id":"8f3a","seq":1796278546002,"ts":1796278546,"status":"applying","version":"42"}
{"id":"8f3a","seq":1796278571003,"ts":1796278571,"status":"done","result":"committed","version":"42"}
{"id":"8f3c","seq":...,"status":"replied","reply":"..."}
{"id":"8f3a","seq":...,"status":"error","result":"rolled_back","reason":"confirm_timeout","failed_version":"42","version":"41"}
```

`status`: `accepted`, `applying`, `done`, `replied`, `busy`, `expired`, `error`.
A response can arrive twice or late after a reconnect (QoS 1 resend), so the
backend should keep, per `id`, the response with the highest `seq`.

### Status (`status`, retained)

```json
{"state":"online","mac":"A8-40-41-13-60-E3","mode":"mesh","agent":"0.1.0",
 "fw":"OpenWrt 24.10.0","md_version":"9.6.1-01","uptime":3600,"load":"0.10 0.05 0.01",
 "config_version":"42",
 "apply":{"state":"committed","version":"42","ts":1796278571}}
```

`apply.state` is `confirming`, `committed`, `rolled_back`,
`interrupted_by_reboot`, or an error result. The Last Will (set at connect)
is `{"state":"offline","mac":"..."}`, also retained, so the broker always holds
the node's latest presence.

### Stats (`stats`)

Same keys as the full report body POSTed by `report_to_server.lua`
(`report_type`, `mac`, `mode`, `unix_timestamp`, `system_info`,
`network_info`, `vis`), so the backend can feed MQTT stats into the handler
behind `submit_report.json`.

## Config update flow

1. Backend saves a change and publishes the new version, retained, on
   `{p}/{mac}/config` (or sends a `config_changed` command).
2. Node compares it with the version in force. Same: nothing to do.
3. Node downloads the config over the **existing HTTPS endpoint** into
   `configs/staging.json`. Nothing in force has changed yet.
4. Validate: parses, `success == true`, `config_settings` present. A
   `{"success":false,"error":...}` reply is never applied.
5. `current.json` is copied to `previous.json`, `staging.json` is renamed over
   `current.json` (atomic rename on the same filesystem), a pending marker is
   written, then `configureDevice()` applies it.
6. Confirmation: after a grace period (`confirm_grace`, 20 s, so a pending
   `network reload` has had time to bite) the node publishes its status at
   QoS 1. When the broker acknowledges it (PUBACK) the config is committed.
7. If that has not happened by `confirm_timeout` (180 s), `previous.json` is
   copied back over `current.json` and applied again. The node reports
   `rolled_back` once it is back on the broker.
8. If the node reboots while a config is pending, the next start records
   `interrupted_by_reboot` (a.lua refetches at boot anyway).

Because the desired version is retained, a node that was offline when the
change happened picks it up on its next connect. No broker-side session or
queued messages are needed, and HTTPS stays the source of the config itself,
so a node without MQTT still works exactly as today.

## Security

* TLS to the broker (port 8883), CA from `cafile`.
* Per-device identity: a client certificate (`certfile`/`keyfile`, broker uses
  `use_identity_as_username`) or username = node MAC with a per-device password.
* Broker ACL keeps each node in its own subtree; with Mosquitto:

  ```
  user backend
  topic readwrite md/#
  pattern readwrite md/%u/#
  ```
* Retained messages on `cmd` are ignored, so a stray retained command cannot
  re-run on every reconnect.

## What this needs from the backend (open questions)

These change the backend contract, so they are proposals, not decisions:

1. **Config version.** Add `meta_data.config_version` (a counter or a hash of
   the mesh/AP config) to the `get-config-for-node.json` reply. Until then the
   node uses the md5 of the file, which only works if the reply has no
   per-request content (timestamps etc.).
2. **Topic scheme.** `md/{mac}/...` instead of `/RD/MESH/{node_id}/COMMAND`.
   Keyed by MAC so one ACL pattern covers every node and the topic does not
   change when a node moves between meshes or between mesh and AP mode.
3. **Publish the desired version** (retained) on `md/{mac}/config` whenever a
   node's config changes, instead of setting `reboot_flag`.
4. **Ingest** `md/+/status`, `md/+/resp`, `md/+/stats` (one subscriber on the
   backend side; stats can reuse the `submit_report.json` handler).
5. **Per-device credentials**: who issues them (password in the config reply,
   or a client certificate at enrolment)?

## Coexistence

* The agent is off by default. When on, `mqtt.lua`, `heartbeat.lua` and the
  HTTP reports keep running; the agent only adds a second channel. Turning
  the HTTP reports down is a later step once the backend ingests MQTT stats.
* With `host` empty the agent borrows `mqtt_server_url`, `mqtt_user` and
  `mqtt_password` from `config_settings.system` (the broker `mqtt.lua` uses),
  without TLS, so it can be tried on a node before the backend changes.

## Limits of this prototype

* Not yet run on a node. The device platform reuses existing libraries but
  has only been syntax-checked; the end-to-end test runs on the sim platform.
* `configureDevice()` blocks the agent while it runs (it sleeps for captive
  portals and restarts services). Keepalive is 60 s, so a very long apply can
  make the broker drop and re-send the Will; the node reconnects afterwards.
* `configureDevice()` was written for boot and restarts `heartbeat.lua`; a
  live re-apply works the same as `b.lua` today but is not proven idempotent
  for every feature (captive portals, VPNs, firewall sets).
* `a.lua` still refetches at boot, so a rolled-back node that reboots takes
  the backend's (bad) config again. Fixing that needs a.lua to honour
  `apply_last.json` or the backend to stop handing out a config that failed.
* No MQTT 5 properties (response topic, correlation data, message expiry)
  because lua-mosquitto does not expose them; ids, expiry and ordering are in
  the payload. A small C or ucode binding could add them later.

## Trying it

Unit tests (no broker, fake clock):

```sh
lua5.1 MESHdesk/files/MESHdesk/agent/tests/test_core.lua
```

End-to-end against a real Mosquitto broker on your PC (Debian/Ubuntu):

```sh
sudo apt install mosquitto mosquitto-clients openssl lua5.1 liblua5.1-0-dev \
                 libmosquitto-dev lua-cjson luarocks
sudo luarocks --lua-version 5.1 install lua-mosquitto
sh MESHdesk/files/MESHdesk/agent/tests/e2e_mosquitto.sh
```

It starts a TLS broker with per-device users and ACLs on port 18883, runs a
simulated node, and checks: online status, stats, ping, execute_and_reply,
a retained config notice that is applied and committed, a config that "breaks
the network" and is rolled back, the ACL keeping another device out, and the
Last Will after `kill -9`.

Driving a node by hand (sim or real) with the Mosquitto clients:

```sh
B="-h broker.example.com -p 8883 --cafile ca.crt -u backend -P secret -V mqttv5"
mosquitto_sub $B -t 'md/+/#' -v &
mosquitto_pub $B -q 1 -t md/A8-40-41-13-60-E3/cmd -m '{"id":"1","type":"ping"}'
mosquitto_pub $B -q 1 -r -t md/A8-40-41-13-60-E3/config -m '{"version":"43"}'
```

On a node:

```sh
uci set meshdesk.mqtt_agent.enabled=1
uci set meshdesk.mqtt_agent.host=broker.example.com
uci set meshdesk.mqtt_agent.password=<per-device password>
uci commit meshdesk
/etc/init.d/md_agent enable && /etc/init.d/md_agent start
logread -f -e md_agent
```

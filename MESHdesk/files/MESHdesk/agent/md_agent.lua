#!/usr/bin/lua

-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
MESHdesk management agent (prototype).

  md_agent.lua                    run on a node, settings from UCI meshdesk.mqtt_agent
  md_agent.lua -s settings.json   run with settings from a JSON file (sim mode for testing)

See docs/mqtt-agent.md for the design and the topic contract.
--]]--

local here = (arg and arg[0] or ''):match('^(.*)/[^/]*$') or '.'
package.path = here .. '/lib/?.lua;' .. here .. '/sim/?.lua;'
            .. here .. '/../libs/?.lua;/etc/MESHdesk/libs/?.lua;' .. package.path

local json  = require('mdJson')
local util  = require('mdUtil')
local Core  = require('mdCore')
local Store = require('mdConfigStore')
local MQTT  = require('mdTransportMqtt')

local settings_file
for i = 1, #arg do
    if arg[i] == '-s' then settings_file = arg[i + 1] end
end

local function log(m)
    io.stderr:write(os.date('%H:%M:%S') .. ' md_agent: ' .. tostring(m) .. '\n')
    if not settings_file then
        os.execute("logger -t md_agent '" .. tostring(m):gsub("'", '') .. "'")
    end
end

-- == settings ==

local function settings_from_uci()
    local x = require('uci').cursor()
    local s = x:get_all('meshdesk', 'mqtt_agent') or {}
    s.platform = 'device'
    -- Prototype convenience: no broker configured here, so borrow the one the
    -- backend already hands out in config_settings.system (used by mqtt.lua).
    if (s.host == nil or s.host == '') then
        local cfg = json.decode(util.read('/etc/MESHdesk/configs/current.json') or '')
        local sys = cfg and cfg.config_settings and cfg.config_settings.system
        if sys and sys.mqtt_server_url then
            log('mqtt_agent.host not set; using mqtt_server_url from the node config (no TLS)')
            s.host     = sys.mqtt_server_url
            s.port     = s.port or '1883'
            s.tls      = s.tls or '0'
            s.username = (s.username and s.username ~= '') and s.username or sys.mqtt_user
            s.password = (s.password and s.password ~= '') and s.password or sys.mqtt_password
        end
    end
    return s
end

local settings
if settings_file then
    settings = json.decode(util.read(settings_file) or '')
    if not settings then
        log('Cannot read settings from ' .. settings_file)
        os.exit(1)
    end
else
    settings = settings_from_uci()
    if settings.enabled ~= '1' then
        log('mqtt_agent disabled in /etc/config/meshdesk')
        os.exit(0)
    end
end

if not settings.host or settings.host == '' then
    log('No broker configured')
    os.exit(1)
end

-- == wiring ==

local platform
if settings.platform == 'sim' then
    platform = require('mdPlatformSim')(settings)
else
    platform = require('mdPlatformDevice')
end

local mac = platform.mac()
if not mac then
    log('Cannot determine MAC address')
    os.exit(1)
end

-- Per device identity: unless a username is given (or a client certificate is
-- used, where the broker takes the identity from the certificate), log in as
-- the node MAC.
if (settings.username == nil or settings.username == '') and not settings.certfile then
    settings.username = mac
end

local config_dir = settings.config_dir
    or (settings.sim_dir and (settings.sim_dir .. '/configs'))
    or '/etc/MESHdesk/configs'

local store = Store.new({
    dir             = config_dir,
    json            = json,
    platform        = platform,
    log             = log,
    confirm_timeout = settings.confirm_timeout,
    confirm_grace   = settings.confirm_grace,
})

local core = Core.new({
    platform        = platform,
    store           = store,
    log             = log,
    stats_interval  = settings.stats_interval,
    status_interval = settings.status_interval,
})

local recovered = store:recover(os.time())
if recovered then log('Recovered: ' .. json.encode(recovered)) end

local transport = MQTT.new({
    settings = settings,
    mac      = mac,
    json     = json,
    core     = core,
    platform = platform,
    log      = log,
})

log('Agent ' .. Core.VERSION .. ' for ' .. mac .. ' -> ' .. settings.host .. ':' .. tostring(settings.port)
    .. ' (config ' .. tostring(store:current_version()) .. ')')
transport:run()

-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdPlatformDevice: the agent's view of a real MESHdesk node.

It reuses the existing firmware libraries instead of duplicating them:
  - rdConfig:fetchSettings() for the HTTPS config pull (same URL, same query
    string as a.lua / b.lua, so the backend sees nothing new)
  - rdConfig:configureDevice() to apply it (what b.lua does today)
  - rdSystemstats / rdJsonReports for the stats payload (same building blocks
    as report_to_server.lua full reports)
Requires package.path to include /etc/MESHdesk/libs.
--]]--

local util = require('mdUtil')

local P = {}

local uci = require('uci')
local x   = uci.cursor()

require('rdNetwork')
local network = rdNetwork()

local cached_mac

function P.mac()
    if not cached_mac then
        local id_if = x:get('meshdesk', 'settings', 'id_if') or 'eth0'
        cached_mac = network:getMac(id_if)
    end
    return cached_mac
end

function P.mode()
    local ok, m = pcall(function() return network:getMode() end)
    return ok and m or nil
end

function P.boot_id()
    return util.read('/proc/sys/kernel/random/boot_id') or ''
end

function P.network_up()
    return true
end

-- Build the same config URL as rdConfig:fetchFreshConfig().
local function config_url(c)
    local server_tbl = c:getIpForHostname()
    local server     = server_tbl.fallback and server_tbl.ip or server_tbl.hostname
    local proto      = x:get('meshdesk', 'internet1', 'protocol')
    local url        = x:get('meshdesk', 'internet1', 'url')
    local http_port  = x:get('meshdesk', 'internet1', 'http_port')
    local https_port = x:get('meshdesk', 'internet1', 'https_port')
    local port_string = '/'
    if proto == 'http' and http_port ~= '80' then port_string = ':' .. http_port .. '/' end
    if proto == 'https' and https_port ~= '443' then port_string = ':' .. https_port .. '/' end
    if server_tbl.v6_enabled then
        return proto .. '://[' .. server_tbl.ip_6 .. ']' .. port_string .. url
    end
    return proto .. '://' .. server .. port_string .. url
end

function P.fetch_config(dest)
    require('rdConfig')
    local c = rdConfig()
    -- fetchSettings() writes to new_file and first moves an existing new_file
    -- to old_file. Point both at scratch paths so current.json and
    -- previous.json are left alone; mdConfigStore does the swap itself.
    c.new_file = dest
    c.old_file = dest .. '.old'
    local gateway = util.exists('/tmp/gw')
    local ok = c:fetchSettings(config_url(c), P.mac(), gateway)
    os.remove(dest .. '.old')
    return ok
end

function P.apply_config(path)
    require('rdConfig')
    local c = rdConfig()
    local r = c:configureDevice(path, false)
    if type(r) == 'table' and r.config_success then return true end
    return false, (type(r) == 'table' and r.mac_not_defined) and 'mac_not_defined' or 'configure_failed'
end

function P.exec(cmd)
    return util.capture(cmd .. ' 2>&1')
end

function P.exec_bg(cmd)
    os.execute(cmd .. ' &')
end

function P.reboot()
    os.execute('sleep 2 && reboot &')
end

function P.status_info()
    local info = {}
    local up = util.read('/proc/uptime')
    if up then info.uptime = math.floor(tonumber(up:match('^(%S+)')) or 0) end
    local rel = util.read('/etc/openwrt_release') or ''
    info.fw = rel:match("DISTRIB_DESCRIPTION='([^']*)'")
    local mdv = util.capture("opkg status MESHdesk 2>/dev/null | sed -n 's/^Version: //p'")
    if mdv and mdv ~= '' then info.md_version = mdv end
    local la = util.read('/proc/loadavg')
    if la then info.load = la:match('^(%S+ %S+ %S+)') end
    return info
end

function P.collect_stats()
    local json = require('mdJson')
    local s = { report_type = 'full', mac = P.mac(), mode = P.mode(), unix_timestamp = os.time() }

    local ok, sys = pcall(function()
        require('rdSystemstats')
        return json.decode(rdSystemstats():getStats())
    end)
    if ok then s.system_info = sys end

    -- runReport() only reads the station tables; purging stays with the
    -- HTTP reporter (report_to_server.lua) for as long as that runs too.
    local ok2, net = pcall(function()
        require('rdJsonReports')
        return json.decode(rdJsonReports():runReport())
    end)
    if ok2 then s.network_info = net end

    local ok3, vis = pcall(function()
        require('rdVis')
        return json.decode(rdVis():getVis() or '[]')
    end)
    if ok3 then s.vis = vis end
    return s
end

return P

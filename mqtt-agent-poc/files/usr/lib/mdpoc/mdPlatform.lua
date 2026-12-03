-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdPlatform: what the agent needs from the box it runs on. Works on OpenWrt
and on any Linux PC (that is how the tests run it).

Settings it reads:
  node_id       id used in topics; default: MAC of id_if, e.g. AA-BB-CC-00-11-22
  id_if         interface whose MAC is the id (default br-lan, then eth0)
  boot_id_file  default /proc/sys/kernel/random/boot_id (tests point it at a file)
  apply_hook    optional script run as  <hook> <path to current.json>
                after a config is swapped in; non-zero exit = apply failed

Proof-of-concept behaviour:
  - "Applying" a config just runs the hook (if any). The settings are dummy.
  - settings.simulate_offline = true makes network_up() return false while
    that config is in force, so the transport drops the broker and the
    rollback can be shown without really breaking the router.
  - Stats are real counters from /proc plus a few dummy values.
--]]--

local util = require('mdUtil')
local json = require('mdJson')

return function(settings, store_dir)
    local P = {}

    local function mac_of(ifname)
        local a = util.read('/sys/class/net/' .. ifname .. '/address')
        if not a or a == '' then return nil end
        return (a:gsub('%s+$', ''):gsub(':', '-'):upper())
    end

    local id = settings.node_id
    if not id or id == '' then
        id = mac_of(settings.id_if or 'br-lan') or mac_of('eth0')
    end
    function P.id() return id end

    function P.boot_id()
        local b = util.read(settings.boot_id_file or '/proc/sys/kernel/random/boot_id') or ''
        return (b:gsub('%s+$', ''))
    end

    function P.network_up()
        local doc = json.decode(util.read(store_dir .. '/current.json') or '')
        return not (doc and doc.settings and doc.settings.simulate_offline == true)
    end

    function P.apply_config(path)
        local hook = settings.apply_hook
        if hook and hook ~= '' then
            local rc = os.execute("'" .. hook .. "' '" .. path .. "'")
            if not (rc == 0 or rc == true) then return false, 'apply_hook exit ' .. tostring(rc) end
        end
        return true
    end

    function P.status_info()
        local info = {}
        local up = util.read('/proc/uptime')
        if up then info.uptime = math.floor(tonumber(up:match('^(%S+)')) or 0) end
        local rel = util.read('/etc/openwrt_release')
        info.fw = rel and rel:match("DISTRIB_DESCRIPTION='([^']*)'") or util.capture('uname -sr')
        local model = util.read('/tmp/sysinfo/model')
        if model then info.model = (model:gsub('%s+$', '')) end
        return info
    end

    function P.collect_stats()
        local s = {}
        local la = util.read('/proc/loadavg')
        if la then s.load = la:match('^(%S+ %S+ %S+)') end
        local mi = util.read('/proc/meminfo') or ''
        s.mem_total_kb = tonumber(mi:match('MemTotal:%s+(%d+)'))
        s.mem_free_kb  = tonumber(mi:match('MemAvailable:%s+(%d+)') or mi:match('MemFree:%s+(%d+)'))
        s.interfaces = {}
        for line in (util.read('/proc/net/dev') or ''):gmatch('[^\n]+') do
            local name, rest = line:match('^%s*([^:%s]+):(.*)$')
            if name and name ~= 'lo' then
                local f = {}
                for n in rest:gmatch('%d+') do f[#f + 1] = tonumber(n) end
                s.interfaces[name] = { rx_bytes = f[1], tx_bytes = f[9] }
            end
        end
        -- Dummy values standing in for what a real node would report.
        s.dummy = { wifi_clients = math.random(0, 25), channel = ({ 1, 6, 11 })[math.random(1, 3)],
                    noise_dbm = -math.random(88, 97) }
        return s
    end

    return P
end

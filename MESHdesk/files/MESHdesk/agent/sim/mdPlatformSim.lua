-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdPlatformSim: a fake node for running the agent on a development machine.

Everything lives under one directory (settings.sim_dir):
  server/config.json   what the "backend" would return from get-config-for-node.json
                       (fetch uses curl when settings.sim_config_url is set instead)
  configs/             current.json, previous.json, ... (mdConfigStore files)
  applied.log          one line per apply: the config_version that was applied
  net_down             present = "network is down"; the transport cannot connect
  boot_id              change it to simulate a reboot

Applying a config whose config_settings.sim_break_network is true creates
net_down, which is how the end to end test drives a rollback.
--]]--

local util = require('mdUtil')
local json = require('mdJson')

return function(settings)
    local dir = settings.sim_dir
    local P = {}

    function P.mac() return settings.sim_mac or 'AA-BB-CC-00-00-01' end
    function P.mode() return 'mesh' end
    function P.boot_id() return util.read(dir .. '/boot_id') or 'boot-1' end
    function P.network_up() return not util.exists(dir .. '/net_down') end

    function P.fetch_config(dest)
        if settings.sim_config_url then
            local rc = os.execute("curl -sf -o '" .. dest .. "' '" .. settings.sim_config_url .. "'")
            return rc == 0 or rc == true
        end
        return util.copy_atomic(dir .. '/server/config.json', dest)
    end

    function P.apply_config(path)
        local cfg = json.decode(util.read(path) or '')
        if type(cfg) ~= 'table' then return false, 'bad json' end
        local v = cfg.meta_data and cfg.meta_data.config_version or '?'
        local f = io.open(dir .. '/applied.log', 'a')
        f:write(tostring(v) .. '\n')
        f:close()
        if cfg.config_settings and cfg.config_settings.sim_break_network then
            util.write_atomic(dir .. '/net_down', '1')
        else
            os.remove(dir .. '/net_down')
        end
        if cfg.config_settings and cfg.config_settings.sim_apply_fails then
            return false, 'simulated failure'
        end
        return true
    end

    function P.exec(cmd) return util.capture(cmd .. ' 2>&1') end
    function P.exec_bg(cmd) os.execute(cmd .. ' &') end
    function P.reboot() util.write_atomic(dir .. '/reboot_requested', '1') end

    function P.status_info()
        local up = util.read('/proc/uptime')
        return { uptime = up and math.floor(tonumber(up:match('^(%S+)')) or 0) or nil, fw = 'sim' }
    end

    function P.collect_stats()
        local la = util.read('/proc/loadavg') or ''
        return { report_type = 'full', system_info = { load = la:match('^(%S+ %S+ %S+)') } }
    end

    return P
end

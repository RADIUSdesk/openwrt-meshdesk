#!/usr/bin/env lua
-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
Unit tests for mdCore + mdConfigStore with a fake platform and a fake clock.
No broker needed. Run from anywhere:  lua agent/tests/test_core.lua
--]]--

local here = (arg and arg[0] or ''):match('^(.*)/[^/]*$') or '.'
package.path = here .. '/../lib/?.lua;' .. package.path

local json  = require('mdJson')
local util  = require('mdUtil')
local Core  = require('mdCore')
local Store = require('mdConfigStore')

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then
        passed = passed + 1
        print('ok   ' .. name)
    else
        failed = failed + 1
        print('FAIL ' .. name .. (extra and ('  -- ' .. tostring(extra)) or ''))
    end
end

local dir = util.capture('mktemp -d')

local function config(version, extra)
    local c = { success = true, meta_data = { config_version = version, mode = 'mesh' },
                config_settings = { system = {} } }
    for k, v in pairs(extra or {}) do c.config_settings[k] = v end
    return json.encode(c)
end

-- fake platform
local server_config = config('1')
local applied = {}
local apply_fail = false
local boot = 'boot-A'
local platform = {
    mac = function() return 'AA-BB-CC-00-00-01' end,
    mode = function() return 'mesh' end,
    boot_id = function() return boot end,
    fetch_config = function(dest)
        if server_config == nil then return false end
        return util.write_atomic(dest, server_config)
    end,
    apply_config = function(path)
        local c = json.decode(util.read(path))
        table.insert(applied, c.meta_data.config_version)
        if apply_fail then return false, 'boom' end
        return true
    end,
    exec = function(cmd) return 'out:' .. cmd end,
    exec_bg = function() end,
    reboot = function() end,
    status_info = function() return { uptime = 1 } end,
    collect_stats = function() return { system_info = {} } end,
}

local t = 1000
local function clock() return t end

util.write_atomic(dir .. '/current.json', config('1'))

local store = Store.new({ dir = dir, json = json, platform = platform, clock = clock,
                          confirm_timeout = 120, confirm_grace = 20 })
local core = Core.new({ platform = platform, store = store, stats_interval = 300 })

local function find(msgs, channel, field, value)
    for _, m in ipairs(msgs) do
        if m.channel == channel and (field == nil or m.payload[field] == value) then return m end
    end
end

-- 1. connect -> retained online status with config version
local out = core:on_connected(t)
local st = find(out, 'status')
check('online status on connect', st and st.retain and st.payload.state == 'online')
check('status carries config_version', st and st.payload.config_version == '1')

-- 2. ping
out = core:on_command({ id = 'c1', type = 'ping' }, t)
check('ping -> pong', find(out, 'resp', 'result', 'pong'))

-- 3. duplicate id ignored
out = core:on_command({ id = 'c1', type = 'ping' }, t)
check('duplicate id ignored', #out == 0)

-- 4. legacy format accepted
out = core:on_command({ cmd_id = 7, action = 'execute_and_reply', cmd = 'uptime' }, t)
check('legacy command accepted', find(out, 'resp', 'status', 'accepted'))
out = core:run_jobs(t)
check('legacy execute_and_reply replies', find(out, 'resp', 'reply', 'out:uptime'))

-- 5. config_changed with the version we already have
out = core:on_command({ id = 'c2', type = 'config_changed', version = '1' }, t)
check('config_changed accepted', find(out, 'resp', 'status', 'accepted'))
out = core:run_jobs(t)
check('same version -> up_to_date', find(out, 'resp', 'result', 'up_to_date'))
check('nothing applied', #applied == 0)

-- 6. new version, confirmed by a delivery after the grace period
server_config = config('2')
core:on_command({ id = 'c3', type = 'config_changed', version = '2' }, t)
out = core:run_jobs(t)
check('new version -> applying', find(out, 'resp', 'status', 'applying'))
check('v2 applied', applied[#applied] == '2')
check('pending marker written', util.exists(dir .. '/apply_pending.json'))
check('previous.json holds v1', json.decode(util.read(dir .. '/previous.json')).meta_data.config_version == '1')
out = core:on_delivered('probe', t + 5)
check('delivery inside grace does not commit', #out == 0 and store:is_pending())
t = t + 25
out = core:tick(t, true)
local probe = find(out, 'status')
check('probe sent after grace', probe and probe.token == 'probe')
out = core:on_delivered('probe', t)
check('probe delivery commits', find(out, 'resp', 'result', 'committed') and not store:is_pending())
check('status after commit shows committed', find(out, 'status') and find(out, 'status').payload.apply.state == 'committed')
check('pending marker removed', not util.exists(dir .. '/apply_pending.json'))

-- 7. new version, connection never comes back -> rollback after timeout
server_config = config('3', { sim_break_network = true })
core:on_command({ id = 'c4', type = 'config_changed', version = '3' }, t)
core:run_jobs(t)
check('v3 applied', applied[#applied] == '3')
t = t + 60
out = core:tick(t, false)
check('no rollback before deadline', store:is_pending())
t = t + 61
out = core:tick(t, false)
local r = find(out, 'resp', 'result', 'rolled_back')
check('rollback after deadline', r and r.payload.failed_version == '3' and r.payload.version == '2')
check('previous re-applied', applied[#applied] == '2')
check('current.json is v2 again', json.decode(util.read(dir .. '/current.json')).meta_data.config_version == '2')

-- 8. apply failure -> immediate rollback
server_config = config('4')
apply_fail = true
core:on_command({ id = 'c5', type = 'config_changed', version = '4' }, t)
out = core:run_jobs(t)
apply_fail = false
check('apply failure rolls back at once', find(out, 'resp', 'result', 'rolled_back') ~= nil
    or find(out, 'resp', 'status', 'error') ~= nil)
check('not pending after failed apply', not store:is_pending())

-- 9. invalid config from server is never applied
server_config = json.encode({ success = false, error = 'MAC not known' })
local n_applied = #applied
core:on_command({ id = 'c6', type = 'config_changed', version = '5' }, t)
out = core:run_jobs(t)
check('invalid config rejected', find(out, 'resp', 'status', 'error') and #applied == n_applied)
check('current.json untouched', json.decode(util.read(dir .. '/current.json')).meta_data.config_version == '2')

-- 10. retained desired-state notice
server_config = config('6')
out = core:on_config_notice({ version = '6' }, t)
core:run_jobs(t)
check('config notice triggers apply', applied[#applied] == '6' and store:is_pending())

-- 11. reboot while pending -> recorded as interrupted
boot = 'boot-B'
local store2 = Store.new({ dir = dir, json = json, platform = platform, clock = clock })
local rec = store2:recover(t)
check('reboot during confirm recorded', rec and rec.result == 'interrupted_by_reboot' and not store2:is_pending())

-- 12. stats on tick
local core2 = Core.new({ platform = platform, store = store2, stats_interval = 300 })
out = core2:tick(t, true)
check('stats published on first tick', find(out, 'stats') and find(out, 'stats').payload.mac == 'AA-BB-CC-00-00-01')
out = core2:tick(t + 10, true)
check('stats not repeated before interval', find(out, 'stats') == nil)

-- 13. expired / unknown
out = core:on_command({ id = 'c7', type = 'ping', expires = t - 1 }, t)
check('expired command', find(out, 'resp', 'status', 'expired'))
out = core:on_command({ id = 'c8', type = 'format_disk' }, t)
check('unknown type', find(out, 'resp', 'error', 'unknown_type'))

os.execute("rm -rf '" .. dir .. "'")
print(string.format('\n%d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)

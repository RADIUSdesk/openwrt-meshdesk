#!/usr/bin/env lua
-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
Unit tests for mdCore + mdConfigStore: fake platform, fake clock, no broker.
  lua5.1 tests/test_core.lua
--]]--

local here = (arg and arg[0] or ''):match('^(.*)/[^/]*$') or '.'
package.path = here .. '/../files/usr/lib/mdpoc/?.lua;' .. package.path

local json  = require('mdJson')
local util  = require('mdUtil')
local Core  = require('mdCore')
local Store = require('mdConfigStore')

local passed, failed = 0, 0
local function check(name, cond)
    if cond then passed = passed + 1; print('ok   ' .. name)
    else failed = failed + 1; print('FAIL ' .. name) end
end

local dir = util.capture('mktemp -d')
local function doc(v, s) s = s or {}; s.report_interval = s.report_interval or 30
    return { version = v, settings = s } end

local applied, apply_fail, boot = {}, false, 'boot-A'
local platform = {
    id = function() return 'AA-BB-CC-00-00-01' end,
    boot_id = function() return boot end,
    apply_config = function(path)
        table.insert(applied, tostring(json.decode(util.read(path)).version))
        if apply_fail then return false, 'boom' end
        return true
    end,
    status_info = function() return { uptime = 1 } end,
    collect_stats = function() return { load = '0 0 0' } end,
}

local t = 1000
local function clock() return t end
local function find(msgs, channel, f)
    for _, m in ipairs(msgs) do
        if m.channel == channel and (f == nil or f(m.payload)) then return m end
    end
end
local function new_store() return Store.new({ dir = dir, json = json, platform = platform, clock = clock,
                                              confirm_timeout = 120, confirm_grace = 20 }) end

local store = new_store()
local core = Core.new({ platform = platform, store = store, stats_interval = 60 })

-- 1. first connect, no config yet
local out = core:on_connected(t)
local st = find(out, 'status')
check('online status, retained', st and st.retain and st.payload.state == 'online')
check('no config yet', st.payload.config_version == nil)

-- 2. first config: applied, pending, committed by a late enough delivery
core:on_config(doc(1), t)
out = core:run_jobs(t)
check('v1 applied', applied[#applied] == '1' and store:is_pending())
check('status shows confirming', find(out, 'status', function(p) return p.apply.state == 'confirming' end))
check('delivery inside grace does not commit', #core:on_delivered('probe', t + 5) == 0 and store:is_pending())
t = t + 21
out = core:tick(t, true)
local probe = find(out, 'status', function(p) return true end)
check('probe after grace', probe and probe.token == 'probe')
out = core:on_delivered('probe', t)
check('probe delivery commits', not store:is_pending()
    and find(out, 'status', function(p) return p.apply.state == 'committed' and p.config_version == '1' end))
check('report_interval from config used', core.stats_interval == 30)

-- 3. same version again (retained message on reconnect): nothing happens
local n = #applied
core:on_config(doc(1), t); core:run_jobs(t)
check('same version ignored', #applied == n)

-- 4. bad config (breaks connectivity): rollback after timeout
core:on_config(doc(2, { simulate_offline = true }), t)
core:run_jobs(t)
check('v2 applied', applied[#applied] == '2')
check('previous.json is v1', json.decode(util.read(dir .. '/previous.json')).version == 1)
t = t + 60; core:tick(t, false)
check('still pending before deadline', store:is_pending())
t = t + 61
out = core:tick(t, false)
check('rolled back after deadline', find(out, 'status', function(p)
    return p.apply.state == 'rolled_back' and p.apply.failed_version == '2' and p.config_version == '1' end))
check('v1 re-applied', applied[#applied] == '1')

-- 5. the bad version is still retained on the broker: do not loop on it
n = #applied
core:on_config(doc(2, { simulate_offline = true }), t); core:run_jobs(t)
check('rolled-back version not re-applied', #applied == n)

-- 6. a newer version is taken again
core:on_config(doc(3), t); core:run_jobs(t)
check('v3 applied', applied[#applied] == '3' and store:is_pending())

-- 7. config arriving while pending is kept and handled afterwards
core:on_config(doc(4), t)
check('v4 deferred while pending', core.desired ~= nil and applied[#applied] == '3')
t = t + 25
core:on_delivered('probe', t)
core:tick(t, true); core:run_jobs(t)
check('v4 applied after v3 settled', applied[#applied] == '4')
t = t + 25; core:on_delivered('probe', t)

-- 8. apply failure: immediate rollback
apply_fail = true
core:on_config(doc(5), t); out = core:run_jobs(t)
apply_fail = false
check('apply failure rolls back', not store:is_pending() and store.last.failed_version == '5')

-- 9. invalid documents
n = #applied
core:on_config({ settings = {} }, t); core:run_jobs(t)
core:on_config({ version = 9 }, t); core:run_jobs(t)
check('invalid documents rejected', #applied == n and store:current_version() == '4')

-- 10. reboot while pending -> previous restored on start
core:on_config(doc(6), t); core:run_jobs(t)
boot = 'boot-B'
local s2 = new_store()
local rec = s2:recover(t)
check('reboot during confirm restores previous', rec and rec.result == 'interrupted_by_reboot'
    and s2:current_version() == '4' and not s2:is_pending())

-- 11. agent restart (same boot) keeps waiting
boot = 'boot-B'
local core3 = Core.new({ platform = platform, store = s2 })
core3:on_config(doc(7), t); core3:run_jobs(t)
local s3 = new_store()
check('agent restart keeps pending', s3:recover(t) == nil and s3:is_pending())

-- 12. commands and stats
out = core:on_command({ id = 'c1', type = 'ping' }, t)
check('ping -> pong', find(out, 'resp', function(p) return p.result == 'pong' end))
check('duplicate id ignored', #core:on_command({ id = 'c1', type = 'ping' }, t) == 0)
out = core:on_command({ id = 'c2', type = 'report_now' }, t)
check('report_now -> stats', find(out, 'stats', function(p) return p.id == 'AA-BB-CC-00-00-01' end))
check('unknown command', find(core:on_command({ id = 'c3', type = 'format' }, t), 'resp',
    function(p) return p.error == 'unknown_type' end))
check('expired command', find(core:on_command({ id = 'c4', type = 'ping', expires = t - 1 }, t), 'resp',
    function(p) return p.status == 'expired' end))

os.execute("rm -rf '" .. dir .. "'")
print(string.format('\n%d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)

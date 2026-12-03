-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdCore: the transport-independent part of the management agent.

The core knows nothing about MQTT. A transport (MQTT today, USP later) feeds it
events and sends whatever it returns:

  core:on_connected(now)            -> {msg...}
  core:on_disconnected(now)
  core:on_command(cmd_table, now)   -> {msg...}   (decoded command)
  core:on_config_notice(tbl, now)   -> {msg...}   (desired config version)
  core:run_jobs(now)                -> {msg...}   (slow work, run after the
                                                   transport flushed the acks)
  core:on_delivered(token, now)     -> {msg...}   (a QoS 1 message with this
                                                   token reached the broker)
  core:tick(now, connected)         -> {msg...}   (call about once a second)

A msg is { channel = 'resp'|'status'|'stats', payload = table,
           qos = 0|1, retain = bool, token = string|nil }.
The transport maps channels to its own addressing (MQTT topics, USP paths).
--]]--

local Core = {}
Core.__index = Core

Core.VERSION = '0.1.0'

local MAX_REPLY  = 32 * 1024   -- bytes of command output we send back
local SEEN_IDS   = 64          -- remember this many command ids for de-duplication
local PROBE_EVERY = 10         -- seconds between confirmation probes

function Core.new(opts)
    local self = setmetatable({
        platform       = opts.platform,
        store          = opts.store,
        log            = opts.log or function() end,
        stats_interval = tonumber(opts.stats_interval) or 300,
        status_interval= tonumber(opts.status_interval) or 0,
        jobs           = {},
        seen           = {},
        seen_order     = {},
        last_stats     = 0,
        last_status    = 0,
        last_probe     = 0,
        connected      = false,
        seq            = os.time() * 1000, -- keeps growing across restarts
    }, Core)
    return self
end

-- == message builders ==

function Core:_resp(id, status, extra)
    -- seq grows with every response we send. QoS 1 may deliver a
    -- response twice or late (after a reconnect), so the backend keeps, per
    -- command id, the response with the highest seq.
    self.seq = self.seq + 1
    local p = { id = id, status = status, ts = os.time(), seq = self.seq }
    for k, v in pairs(extra or {}) do p[k] = v end
    return { channel = 'resp', payload = p, qos = 1, retain = false }
end

function Core:status_msg(now, token)
    local p = {
        state   = 'online',
        ts      = now,
        mac     = self.platform.mac(),
        mode    = self.platform.mode(),
        agent   = Core.VERSION,
    }
    local ok, info = pcall(self.platform.status_info)
    if ok and type(info) == 'table' then
        for k, v in pairs(info) do p[k] = v end
    end
    for k, v in pairs(self.store:summary()) do p[k] = v end
    self.last_status = now
    return { channel = 'status', payload = p, qos = 1, retain = true, token = token }
end

function Core:stats_msg(now)
    local ok, stats = pcall(self.platform.collect_stats)
    if not ok or type(stats) ~= 'table' then
        self.log('collect_stats failed: ' .. tostring(stats))
        stats = { error = tostring(stats) }
    end
    stats.mac            = stats.mac or self.platform.mac()
    stats.mode           = stats.mode or self.platform.mode()
    stats.unix_timestamp = stats.unix_timestamp or now
    self.last_stats = now
    return { channel = 'stats', payload = stats, qos = 0, retain = false }
end

-- == de-duplication (QoS 1 can deliver a command twice) ==

function Core:_seen(id)
    if id == nil then return false end
    id = tostring(id)
    if self.seen[id] then return true end
    self.seen[id] = true
    table.insert(self.seen_order, id)
    if #self.seen_order > SEEN_IDS then
        self.seen[table.remove(self.seen_order, 1)] = nil
    end
    return false
end

-- == config apply ==

-- Turns a store result into the messages that report it.
function Core:_report_apply(res, now, cmd_id)
    local out = {}
    if res == nil then return out end
    local id = cmd_id or res.cmd_id
    if res.status == 'pending' then
        -- Confirmation follows from on_delivered()/tick(); say what is going on.
        if id then table.insert(out, self:_resp(id, 'applying', { version = res.version })) end
        self.last_probe = 0
    elseif res.status == 'up_to_date' then
        if id then table.insert(out, self:_resp(id, 'done', { result = 'up_to_date', version = res.version })) end
    elseif res.status == 'busy' then
        if id then table.insert(out, self:_resp(id, 'busy', { version = res.version })) end
    elseif res.result == 'committed' then
        if id then table.insert(out, self:_resp(id, 'done', { result = 'committed', version = res.version })) end
        table.insert(out, self:status_msg(now))
    elseif res.status == 'rolled_back' or res.result == 'rolled_back' then
        if id then table.insert(out, self:_resp(id, 'error', { result = 'rolled_back', reason = res.reason,
            failed_version = res.failed_version, version = res.version })) end
        table.insert(out, self:status_msg(now))
    else
        if id then table.insert(out, self:_resp(id, 'error', { result = res.result, error = res.error })) end
        table.insert(out, self:status_msg(now))
    end
    return out
end

function Core:_queue_config_check(version, cmd_id)
    table.insert(self.jobs, function(now)
        local res = self.store:handle_notice(version, now, cmd_id)
        return self:_report_apply(res, now, cmd_id)
    end)
end

-- == transport events ==

function Core:on_connected(now)
    self.connected = true
    local out = {}
    -- A status message announces us (retained, replaces the Last Will).
    -- If a config is waiting for confirmation it doubles as the probe.
    local token = self.store:is_pending() and 'probe' or nil
    table.insert(out, self:status_msg(now, token))
    self.last_probe = now
    return out
end

function Core:on_disconnected(now)
    self.connected = false
end

-- Retained desired-state message: {"version": "N"}.
function Core:on_config_notice(notice, now)
    if type(notice) ~= 'table' or notice.version == nil then return {} end
    local v = tostring(notice.version)
    if self.store:is_pending() then return {} end
    if v == self.store:current_version() then return {} end
    self.log('Desired config ' .. v .. ' differs from ours, fetching')
    self:_queue_config_check(v, nil)
    return {}
end

-- Normalise a command. The legacy format from /RD/.../COMMAND
-- ({"action":"execute","cmd":"..","cmd_id":12}) is accepted too.
local function normalise(cmd)
    if type(cmd) ~= 'table' then return nil end
    local c = {}
    for k, v in pairs(cmd) do c[k] = v end
    c.type = c.type or c.action
    c.id   = c.id or c.cmd_id
    return c
end

function Core:on_command(raw, now)
    local cmd = normalise(raw)
    if not cmd or not cmd.type then
        return { self:_resp(raw and raw.id, 'error', { error = 'bad_command' }) }
    end
    if self:_seen(cmd.id) then
        self.log('Ignoring duplicate command ' .. tostring(cmd.id))
        return {}
    end
    if cmd.expires and tonumber(cmd.expires) and now > tonumber(cmd.expires) then
        return { self:_resp(cmd.id, 'expired') }
    end

    local t = cmd.type
    if t == 'ping' then
        return { self:_resp(cmd.id, 'done', { result = 'pong' }) }

    elseif t == 'config_changed' then
        self:_queue_config_check(cmd.version, cmd.id)
        return { self:_resp(cmd.id, 'accepted') }

    elseif t == 'report_now' then
        if cmd.what == 'status' then
            return { self:_resp(cmd.id, 'done'), self:status_msg(now) }
        end
        return { self:_resp(cmd.id, 'done'), self:stats_msg(now) }

    elseif t == 'execute' then
        if type(cmd.cmd) ~= 'string' then return { self:_resp(cmd.id, 'error', { error = 'no_cmd' }) } end
        table.insert(self.jobs, function()
            self.platform.exec_bg(cmd.cmd)
            return { self:_resp(cmd.id, 'done') }
        end)
        return { self:_resp(cmd.id, 'accepted') }

    elseif t == 'execute_and_reply' then
        if type(cmd.cmd) ~= 'string' then return { self:_resp(cmd.id, 'error', { error = 'no_cmd' }) } end
        table.insert(self.jobs, function()
            local r = self.platform.exec(cmd.cmd) or ''
            local truncated = false
            if #r > MAX_REPLY then r = r:sub(1, MAX_REPLY); truncated = true end
            return { self:_resp(cmd.id, 'replied', { reply = r, truncated = truncated or nil }) }
        end)
        return { self:_resp(cmd.id, 'accepted') }

    elseif t == 'reboot' then
        table.insert(self.jobs, function()
            self.platform.reboot()
            return {}
        end)
        return { self:_resp(cmd.id, 'accepted') }
    end

    return { self:_resp(cmd.id, 'error', { error = 'unknown_type', type = t }) }
end

-- Run queued slow work. The transport calls this after it has flushed the
-- acks returned by on_command, so the backend hears "accepted" first.
function Core:run_jobs(now)
    local out = {}
    while #self.jobs > 0 do
        local job = table.remove(self.jobs, 1)
        local ok, msgs = pcall(job, now)
        if ok and type(msgs) == 'table' then
            for _, m in ipairs(msgs) do table.insert(out, m) end
        elseif not ok then
            self.log('job failed: ' .. tostring(msgs))
        end
    end
    return out
end

function Core:has_jobs()
    return #self.jobs > 0
end

-- A QoS 1 message reached the broker.
function Core:on_delivered(token, now)
    if token == 'probe' and self.store:confirm_ready(now) then
        local res = self.store:commit(now)
        return self:_report_apply(res, now)
    end
    return {}
end

function Core:tick(now, connected)
    local out = {}

    -- Confirmation window.
    if self.store:is_pending() then
        local res = self.store:check_timeout(now)
        if res then
            for _, m in ipairs(self:_report_apply(res, now)) do table.insert(out, m) end
        elseif connected and self.store:confirm_ready(now) and now - self.last_probe >= PROBE_EVERY then
            self.last_probe = now
            table.insert(out, self:status_msg(now, 'probe'))
        end
    end

    if connected and self.stats_interval > 0 and now - self.last_stats >= self.stats_interval then
        table.insert(out, self:stats_msg(now))
    end
    if connected and self.status_interval > 0 and now - self.last_status >= self.status_interval then
        table.insert(out, self:status_msg(now))
    end
    return out
end

return Core

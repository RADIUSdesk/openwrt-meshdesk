-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdCore: the transport-independent part of the agent.

It knows nothing about MQTT. A transport (MQTT now, USP later) feeds it events
and sends whatever it returns:

  core:on_connected(now)          -> {msg...}
  core:on_disconnected(now)
  core:on_config(doc, now)        -> {msg...}  desired config document
  core:on_command(cmd, now)       -> {msg...}  decoded command
  core:run_jobs(now)              -> {msg...}  slow work, after acks are out
  core:on_delivered(token, now)   -> {msg...}  a QoS 1 msg with this token reached the server
  core:tick(now, connected)       -> {msg...}  about once a second

msg = { channel = 'status'|'stats'|'resp', payload = table,
        qos = 0|1, retain = bool, token = string|nil }
--]]--

local Core = {}
Core.__index = Core

Core.VERSION = '0.2.0'

local SEEN_IDS    = 64
local PROBE_EVERY = 10

function Core.new(opts)
    local self = setmetatable({
        platform        = opts.platform,
        store           = opts.store,
        log             = opts.log or function() end,
        default_interval= tonumber(opts.stats_interval) or 60,
        jobs            = {},
        seen            = {},
        seen_order      = {},
        last_stats      = 0,
        last_probe      = 0,
        connected       = false,
        desired         = nil,     -- config doc that arrived while busy
        seq             = os.time() * 1000,
    }, Core)
    self:_refresh()
    return self
end

-- Settings from the config in force that the agent itself uses.
function Core:_refresh()
    local doc = self.store:current_doc()
    local iv = doc and doc.settings and tonumber(doc.settings.report_interval)
    self.stats_interval = iv or self.default_interval
end

-- == message builders ==

function Core:_resp(id, status, extra)
    -- seq grows with every response; QoS 1 can deliver one twice or late,
    -- so the backend keeps the highest seq per id.
    self.seq = self.seq + 1
    local p = { id = id, status = status, ts = os.time(), seq = self.seq }
    for k, v in pairs(extra or {}) do p[k] = v end
    return { channel = 'resp', payload = p, qos = 1, retain = false }
end

function Core:status_msg(now, token)
    local p = { state = 'online', ts = now, id = self.platform.id(), agent = Core.VERSION }
    local ok, info = pcall(self.platform.status_info)
    if ok and type(info) == 'table' then for k, v in pairs(info) do p[k] = v end end
    for k, v in pairs(self.store:summary()) do p[k] = v end
    return { channel = 'status', payload = p, qos = 1, retain = true, token = token }
end

function Core:stats_msg(now)
    local ok, stats = pcall(self.platform.collect_stats)
    if not ok or type(stats) ~= 'table' then stats = { error = tostring(stats) } end
    stats.id = self.platform.id()
    stats.ts = now
    stats.config_version = self.store:current_version()
    self.last_stats = now
    return { channel = 'stats', payload = stats, qos = 0, retain = false }
end

function Core:_seen(id)
    if id == nil then return false end
    id = tostring(id)
    if self.seen[id] then return true end
    self.seen[id] = true
    table.insert(self.seen_order, id)
    if #self.seen_order > SEEN_IDS then self.seen[table.remove(self.seen_order, 1)] = nil end
    return false
end

-- == config ==

function Core:_after_apply(res, now)
    if res == nil then return {} end
    if res.status == 'busy' or res.status == 'up_to_date' or res.status == 'ignored' then
        if res.status == 'ignored' then
            self.log('Ignoring config ' .. tostring(res.version) .. ' (rolled back before)')
        end
        return {}
    end
    if res.status == 'pending' then
        self.last_probe = 0
    else
        self:_refresh()
    end
    -- status carries config_version and apply.state; it is the report the
    -- backend watches for this node's config.
    return { self:status_msg(now) }
end

function Core:on_config(doc, now)
    if self.store:is_pending() then
        self.desired = doc        -- look at it again once this apply settles
        return {}
    end
    table.insert(self.jobs, function(t)
        return self:_after_apply(self.store:handle_config(doc, t), t)
    end)
    return {}
end

-- == transport events ==

function Core:on_connected(now)
    self.connected = true
    self.last_probe = now
    local token = self.store:is_pending() and 'probe' or nil
    return { self:status_msg(now, token) }
end

function Core:on_disconnected(now)
    self.connected = false
end

function Core:on_command(cmd, now)
    if type(cmd) ~= 'table' or not cmd.type then
        return { self:_resp(type(cmd) == 'table' and cmd.id or nil, 'error', { error = 'bad_command' }) }
    end
    if self:_seen(cmd.id) then return {} end
    if tonumber(cmd.expires) and now > tonumber(cmd.expires) then
        return { self:_resp(cmd.id, 'expired') }
    end
    if cmd.type == 'ping' then
        return { self:_resp(cmd.id, 'done', { result = 'pong' }) }
    elseif cmd.type == 'report_now' then
        if cmd.what == 'status' then return { self:_resp(cmd.id, 'done'), self:status_msg(now) } end
        return { self:_resp(cmd.id, 'done'), self:stats_msg(now) }
    end
    return { self:_resp(cmd.id, 'error', { error = 'unknown_type', type = cmd.type }) }
end

function Core:has_jobs() return #self.jobs > 0 end

function Core:run_jobs(now)
    local out = {}
    while #self.jobs > 0 do
        local ok, msgs = pcall(table.remove(self.jobs, 1), now)
        if ok and type(msgs) == 'table' then
            for _, m in ipairs(msgs) do table.insert(out, m) end
        elseif not ok then
            self.log('job failed: ' .. tostring(msgs))
        end
    end
    return out
end

function Core:on_delivered(token, now)
    if token == 'probe' and self.store:confirm_ready(now) then
        return self:_after_apply(self.store:commit(now), now)
    end
    return {}
end

function Core:tick(now, connected)
    local out = {}
    if self.store:is_pending() then
        local res = self.store:check_timeout(now)
        if res then
            for _, m in ipairs(self:_after_apply(res, now)) do table.insert(out, m) end
        elseif connected and self.store:confirm_ready(now) and now - self.last_probe >= PROBE_EVERY then
            self.last_probe = now
            table.insert(out, self:status_msg(now, 'probe'))
        end
    elseif self.desired then
        local doc = self.desired
        self.desired = nil
        self:on_config(doc, now)
    end
    if connected and self.stats_interval > 0 and now - self.last_stats >= self.stats_interval then
        table.insert(out, self:stats_msg(now))
    end
    return out
end

return Core

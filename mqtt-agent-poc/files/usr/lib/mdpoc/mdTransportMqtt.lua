-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdTransportMqtt: MQTT front end for mdCore, built on lua-mosquitto
(OpenWrt package lua-mosquitto, which wraps libmosquitto).

Topics ({p} = topic prefix, default "md"; {id} = node id, default its MAC):
  {p}/{id}/config  down  QoS 1 retained the config document {"version":..,"settings":{..}}
  {p}/{id}/cmd     down  QoS 1          commands (ping, report_now)
  {p}/{id}/resp    up    QoS 1          command responses
  {p}/{id}/status  up    QoS 1 retained presence + config state; Last Will = offline
  {p}/{id}/stats   up    QoS 0          periodic report

One long lived connection. The loop runs the client with a 1 s timeout so the
core's timers (stats, confirmation window) keep running, and it reconnects
with exponential back-off when the link drops.
--]]--

local has_socket, socket = pcall(require, 'socket')
local function sleep(sec)
    if has_socket then socket.select(nil, nil, sec) else os.execute('sleep ' .. sec) end
end

local Transport = {}
Transport.__index = Transport

local BACKOFF_MIN = 2
local BACKOFF_MAX = 60
local MAX_QUEUE   = 50   -- outbound messages kept while offline

function Transport.new(opts)
    local s = opts.settings
    local self = setmetatable({
        mosquitto = opts.mosquitto or require('mosquitto'),
        json      = opts.json,
        core      = opts.core,
        platform  = opts.platform,
        log       = opts.log or function() end,
        clock     = opts.clock or os.time,
        s         = s,
        connected = false,
        queue     = {},
        inflight  = {},   -- mid -> token
        backoff   = BACKOFF_MIN,
        next_try  = 0,
        running   = true,
    }, Transport)
    local base = (s.topic_prefix or 'md') .. '/' .. opts.id
    self.topics = {
        cmd    = base .. '/cmd',
        config = base .. '/config',
        resp   = base .. '/resp',
        status = base .. '/status',
        stats  = base .. '/stats',
    }
    self.id = opts.id
    return self
end

function Transport:_client()
    local m = self.mosquitto
    if not Transport._init_done then m.init(); Transport._init_done = true end
    local s = self.s
    local client_id = s.client_id or ('md-' .. self.id)
    -- clean_session = true: we do not depend on broker side sessions; the
    -- retained config topic hands us the desired config on every (re)connect.
    local c = m.new(client_id, true)

    if s.protocol == '5' or s.protocol == 5 then
        c:option(m.OPT_PROTOCOL_VERSION, m.MQTT_PROTOCOL_V5)
    elseif s.protocol == '311' then
        c:option(m.OPT_PROTOCOL_VERSION, m.MQTT_PROTOCOL_V311)
    end

    if s.username and s.username ~= '' then
        c:login_set(s.username, s.password)
    end

    if s.tls == true or s.tls == '1' then
        local ok, err = c:tls_set(s.cafile, s.capath, s.certfile, s.keyfile)
        if not ok then self.log('tls_set failed: ' .. tostring(err)) end
        if s.tls_insecure == '1' then c:tls_insecure_set(true) end
    end

    local will = self.json.encode({ state = 'offline', id = self.id })
    c:will_set(self.topics.status, will, 1, true)

    if s.debug == '1' or s.debug == true then
        c.ON_LOG = function(level, str) self.log('mosq: ' .. tostring(str)) end
    end

    c.ON_CONNECT = function(success, rc, str)
        if success then
            self:_on_connect()
        else
            self.log('Connect refused: ' .. tostring(rc) .. ' ' .. tostring(str))
        end
    end
    c.ON_DISCONNECT = function(success, rc, str)
        if self.connected then
            self.log('Disconnected: ' .. tostring(rc) .. ' ' .. tostring(str))
        end
        self:_mark_down()
    end
    c.ON_MESSAGE = function(mid, topic, payload, qos, retain)
        self:_on_message(topic, payload, retain)
    end
    c.ON_PUBLISH = function(mid)
        local token = self.inflight[mid]
        self.inflight[mid] = nil
        if token then
            self:_send_all(self.core:on_delivered(token, self.clock()))
        end
    end
    return c
end

function Transport:_mark_down()
    if self.connected then
        self.connected = false
        self.core:on_disconnected(self.clock())
    end
    self.inflight = {}
end

function Transport:_on_connect()
    self.connected = true
    self.backoff   = BACKOFF_MIN
    self.log('Connected to ' .. self.s.host .. ':' .. tostring(self.s.port))
    self.client:subscribe(self.topics.cmd, 1)
    self.client:subscribe(self.topics.config, 1)
    self:_send_all(self.core:on_connected(self.clock()))
    -- Flush whatever was queued while offline.
    local q = self.queue
    self.queue = {}
    self:_send_all(q)
end

function Transport:_on_message(topic, payload, retain)
    local msg = self.json.decode(payload)
    local now = self.clock()
    if topic == self.topics.cmd then
        if retain then
            -- A retained command would run again on every reconnect. Refuse.
            self.log('Ignoring retained command on ' .. topic)
            return
        end
        self:_send_all(self.core:on_command(msg or {}, now))
    elseif topic == self.topics.config then
        if msg == nil then return end  -- empty payload clears the retained config
        self:_send_all(self.core:on_config(msg, now))
    end
end

function Transport:_publish(m)
    local topic = self.topics[m.channel]
    if not topic then return end
    local payload = self.json.encode(m.payload)
    local mid = self.client:publish(topic, payload, m.qos or 0, m.retain or false)
    if mid and m.token then
        self.inflight[mid] = m.token
    end
    return mid
end

function Transport:_send_all(msgs)
    for _, m in ipairs(msgs or {}) do
        if self.connected then
            self:_publish(m)
        elseif m.channel ~= 'stats' then
            -- Keep responses/status for when we are back; drop stale stats.
            table.insert(self.queue, m)
            if #self.queue > MAX_QUEUE then table.remove(self.queue, 1) end
        end
    end
end

function Transport:_try_connect(now)
    if now < self.next_try then return end
    if self.platform.network_up and not self.platform.network_up() then
        self.next_try = now + BACKOFF_MIN
        return
    end
    local ok, _, err
    -- A fresh client for every attempt. libmosquitto would otherwise resend
    -- QoS 1 messages that were in flight when the link dropped, after the
    -- new status on reconnect, and an old retained status would win.
    -- Everything that matters is regenerated on connect anyway.
    if self.client then self.client:destroy() end
    self.inflight = {}
    self.client = self:_client()
    ok, _, err = self.client:connect(self.s.host, tonumber(self.s.port) or 8883,
                                     tonumber(self.s.keepalive) or 60)
    if ok then
        -- TCP (and TLS) is up and CONNECT is on its way; give the broker time
        -- to answer before trying again.
        self.next_try = now + 10
    else
        self.log('Connect to ' .. tostring(self.s.host) .. ' failed: ' .. tostring(err)
                 .. ' (retry in ' .. self.backoff .. 's)')
        -- Some jitter so a mesh full of nodes does not reconnect in lock step.
        self.next_try = now + self.backoff + math.random(0, self.backoff)
        self.backoff  = math.min(self.backoff * 2, BACKOFF_MAX)
    end
end

function Transport:stop()
    self.running = false
end

function Transport:run()
    math.randomseed(os.time())
    while self.running do
        local now = self.clock()

        -- The sim platform can pull the plug to exercise rollback.
        if self.connected and self.platform.network_up and not self.platform.network_up() then
            self.log('Network down (platform), dropping connection')
            self.client:disconnect()
            self:_mark_down()
        end

        if not self.connected then
            self:_try_connect(now)
        end

        if self.client then
            local ok, _, err = self.client:loop(1000)
            if not ok then
                if self.connected then
                    self.log('Loop error: ' .. tostring(err))
                    self:_mark_down()
                    self.next_try = now + self.backoff
                end
                sleep(1)
            end
        else
            sleep(1)
        end

        if self.core:has_jobs() then
            self:_send_all(self.core:run_jobs(self.clock()))
        end
        self:_send_all(self.core:tick(self.clock(), self.connected))
    end
    if self.client and self.connected then
        -- Clean shutdown: say so ourselves, the broker only sends the Will on
        -- an unexpected drop.
        self.client:publish(self.topics.status,
            self.json.encode({ state = 'offline', id = self.id, reason = 'shutdown' }), 1, true)
        self.client:loop(500)
        self.client:disconnect()
    end
end

return Transport

-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdConfigStore: keep, swap and apply the node config, with rollback.

The config document arrives whole over MQTT (retained on {p}/{id}/config):
  { "version": 7, "settings": { ... } }

Files (one directory, so os.rename is atomic):
  current.json        the config in force
  previous.json       last known good
  staging.json        written first, never applied directly
  apply_pending.json  present only while a new config waits for confirmation
  apply_last.json     result of the last apply (reported in status)

Flow:
  1. Validate: version present, settings is an object.
  2. Same version as current: nothing to do.
     Same version as one that was rolled back: ignore it until the backend
     publishes a different version (the bad one stays retained on the broker,
     so without this the node would loop).
  3. staging <- doc; current -> previous (copy); staging -> current (rename).
  4. Write the pending marker (deadline + boot id), apply.
  5. The core commits once the transport gets a QoS 1 message to the broker
     after a grace period. Past the deadline, previous is restored and applied.
  A reboot while pending is recorded as interrupted_by_reboot and the node
  restores previous on start, since the new config never proved itself.

platform.apply_config(path) -> ok, err   and   platform.boot_id() -> string
--]]--

local util = require('mdUtil')

local Store = {}
Store.__index = Store

function Store.new(opts)
    local dir = opts.dir
    local self = setmetatable({
        json            = opts.json,
        platform        = opts.platform,
        log             = opts.log or function() end,
        clock           = opts.clock or os.time,
        current         = dir .. '/current.json',
        previous        = dir .. '/previous.json',
        staging         = dir .. '/staging.json',
        pending_file    = dir .. '/apply_pending.json',
        last_file       = dir .. '/apply_last.json',
        confirm_timeout = tonumber(opts.confirm_timeout) or 120,
        confirm_grace   = tonumber(opts.confirm_grace) or 20,
    }, Store)
    os.execute("mkdir -p '" .. dir .. "'")
    self.pending = self:_load(self.pending_file)
    self.last    = self:_load(self.last_file)
    return self
end

function Store:_load(path)
    local s = util.read(path)
    return s and self.json.decode(s) or nil
end

function Store:_save(path, tbl)
    if tbl == nil then os.remove(path) return true end
    return util.write_atomic(path, self.json.encode(tbl))
end

function Store:_set_last(tbl)
    self.last = tbl
    self:_save(self.last_file, tbl)
end

function Store:_apply(path)
    local ok, res, err = pcall(self.platform.apply_config, path)
    if not ok then return false, tostring(res) end
    if res == false then return false, err or 'apply_failed' end
    return true
end

-- == reading ==

function Store:current_doc()
    return self:_load(self.current)
end

function Store:current_version()
    local d = self:current_doc()
    return d and d.version ~= nil and tostring(d.version) or nil
end

function Store:is_pending()
    return self.pending ~= nil
end

function Store:validate(doc)
    if type(doc) ~= 'table' then return false, 'not_json' end
    if doc.version == nil then return false, 'no_version' end
    if type(doc.settings) ~= 'table' then return false, 'no_settings' end
    return true
end

-- == start-up ==

function Store:recover(now)
    if not self.pending then return nil end
    if self.pending.boot_id == self.platform.boot_id() then
        return nil -- agent restarted, node did not: keep waiting
    end
    local p = self.pending
    self.log('Pending config ' .. tostring(p.version) .. ' was interrupted by a reboot, restoring previous')
    if util.exists(self.previous) then
        util.copy_atomic(self.previous, self.current)
        self:_apply(self.current)
    end
    self.pending = nil
    self:_save(self.pending_file, nil)
    self:_set_last({ version = p.prev_version, failed_version = p.version,
                     result = 'interrupted_by_reboot', ts = now })
    return self.last
end

-- == apply ==

-- Returns a result; result.status is one of
--   up_to_date | ignored | busy | pending | rolled_back | error
function Store:handle_config(doc, now)
    local valid, verr = self:validate(doc)
    if not valid then return { status = 'error', result = 'invalid_config', error = verr } end
    local version = tostring(doc.version)

    if self.pending then return { status = 'busy', version = self.pending.version } end

    local cur = self:current_version()
    if version == cur then return { status = 'up_to_date', version = cur } end

    if self.last and self.last.failed_version == version then
        return { status = 'ignored', version = version, reason = 'previously_rolled_back' }
    end

    local wok, werr = util.write_atomic(self.staging, self.json.encode(doc))
    if not wok then return { status = 'error', result = 'cannot_stage', error = tostring(werr) } end

    if util.exists(self.current) then
        local cok, cerr = util.copy_atomic(self.current, self.previous)
        if not cok then
            os.remove(self.staging)
            return { status = 'error', result = 'cannot_save_previous', error = tostring(cerr) }
        end
    end
    local rok, rerr = os.rename(self.staging, self.current)
    if not rok then return { status = 'error', result = 'cannot_swap', error = tostring(rerr) } end

    self.pending = {
        version      = version,
        prev_version = cur,
        started      = now,
        deadline     = now + self.confirm_timeout,
        boot_id      = self.platform.boot_id(),
    }
    self:_save(self.pending_file, self.pending)

    self.log('Applying config ' .. version .. ' (was ' .. tostring(cur) .. ')')
    local aok, aerr = self:_apply(self.current)
    self.pending.applied_at = self.clock()   -- grace counts from the end of the apply
    self:_save(self.pending_file, self.pending)

    if not aok then return self:rollback(now, 'apply_failed: ' .. tostring(aerr)) end
    return { status = 'pending', version = version, prev_version = cur, deadline = self.pending.deadline }
end

function Store:confirm_ready(now)
    return self.pending ~= nil and self.pending.applied_at ~= nil
        and now >= self.pending.applied_at + self.confirm_grace
end

function Store:commit(now)
    if not self.pending then return nil end
    local p = self.pending
    self.pending = nil
    self:_save(self.pending_file, nil)
    self:_set_last({ version = p.version, prev_version = p.prev_version, result = 'committed', ts = now })
    self.log('Config ' .. p.version .. ' committed')
    return { status = 'committed', result = 'committed', version = p.version }
end

function Store:check_timeout(now)
    if self.pending and now >= self.pending.deadline then
        return self:rollback(now, 'confirm_timeout')
    end
    return nil
end

function Store:rollback(now, reason)
    local p = self.pending or {}
    self.log('Rolling back config ' .. tostring(p.version) .. ': ' .. tostring(reason))
    local res = { status = 'rolled_back', result = 'rolled_back', reason = reason,
                  failed_version = p.version, version = p.prev_version }
    if util.exists(self.previous) then
        local cok, cerr = util.copy_atomic(self.previous, self.current)
        local aok, aerr = cok, cerr
        if cok then aok, aerr = self:_apply(self.current) end
        if not aok then res.status = 'error'; res.result = 'rollback_failed'; res.error = tostring(aerr) end
    else
        -- First config ever: nothing to go back to.
        os.remove(self.current)
        res.result = 'rolled_back_to_nothing'
    end
    self.pending = nil
    self:_save(self.pending_file, nil)
    self:_set_last({ version = res.version, failed_version = res.failed_version,
                     result = res.result, reason = reason, ts = now })
    return res
end

function Store:summary()
    local s = { config_version = self:current_version() }
    if self.pending then
        s.apply = { state = 'confirming', version = self.pending.version, deadline = self.pending.deadline }
    elseif self.last then
        s.apply = { state = self.last.result, version = self.last.version,
                    failed_version = self.last.failed_version, reason = self.last.reason, ts = self.last.ts }
    end
    return s
end

return Store

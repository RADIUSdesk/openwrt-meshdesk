-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
mdConfigStore: fetch, swap and apply a new node config, with rollback.

Files (all in the same directory so os.rename is atomic):
  current   /etc/MESHdesk/configs/current.json   the config in force (same file a.lua uses)
  previous  /etc/MESHdesk/configs/previous.json  last known good (same file a.lua falls back to)
  staging   /etc/MESHdesk/configs/staging.json   download target, never applied directly
  pending   /etc/MESHdesk/configs/apply_pending.json  present only while a new config waits for confirmation
  last      /etc/MESHdesk/configs/apply_last.json     result of the last apply, reported in status

Flow for a "config changed, version N" notice:
  1. Download into staging. Nothing in force has changed yet.
  2. Validate: must parse, success == true, config_settings present.
  3. If its version equals the version in force: drop it, report up_to_date.
  4. current -> previous (copy + rename), staging -> current (rename).
  5. Write the pending marker (with a deadline and the boot id), then apply.
  6. The core confirms (commit) once the transport has delivered a QoS 1
     message to the broker *after* a grace period. If the deadline passes
     first, previous is copied back over current and applied again.
  If the node reboots while a config is pending, the next start sees a
  different boot id and records the attempt as interrupted.

The platform object supplies the device-specific parts:
  platform.fetch_config(dest_path) -> ok, err
  platform.apply_config(path)      -> ok, err
  platform.boot_id()               -> string
--]]--

local util = require('mdUtil')

local Store = {}
Store.__index = Store

function Store.new(opts)
    local dir = opts.dir or '/etc/MESHdesk/configs'
    local self = setmetatable({
        json            = opts.json,
        platform        = opts.platform,
        log             = opts.log or function() end,
        clock           = opts.clock or os.time,
        current         = opts.current  or (dir .. '/current.json'),
        previous        = opts.previous or (dir .. '/previous.json'),
        staging         = opts.staging  or (dir .. '/staging.json'),
        pending_file    = opts.pending  or (dir .. '/apply_pending.json'),
        last_file       = opts.last     or (dir .. '/apply_last.json'),
        confirm_timeout = tonumber(opts.confirm_timeout) or 120,
        confirm_grace   = tonumber(opts.confirm_grace) or 20,
    }, Store)
    self.pending = self:_load(self.pending_file)
    self.last    = self:_load(self.last_file)
    return self
end

-- == helpers ==

function Store:_load(path)
    local s = util.read(path)
    if not s then return nil end
    return self.json.decode(s)
end

function Store:_save(path, tbl)
    if tbl == nil then
        os.remove(path)
        return true
    end
    return util.write_atomic(path, self.json.encode(tbl))
end

-- The version of a config document. The backend is expected to put an
-- explicit meta_data.config_version in the config (see design note). Until it
-- does we fall back to the md5 of the file, which changes whenever the
-- content changes.
function Store:version_of(cfg, path)
    if type(cfg) == 'table' and type(cfg.meta_data) == 'table' and cfg.meta_data.config_version ~= nil then
        return tostring(cfg.meta_data.config_version)
    end
    return path and util.md5(path) or nil
end

function Store:current_version()
    local s = util.read(self.current)
    if not s then return nil end
    return self:version_of(self.json.decode(s), self.current)
end

function Store:validate(cfg)
    if type(cfg) ~= 'table' then return false, 'not_json' end
    if cfg.success ~= true then
        return false, 'server_error' .. (cfg.error and (': ' .. tostring(cfg.error)) or '')
    end
    if type(cfg.config_settings) ~= 'table' then return false, 'no_config_settings' end
    return true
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

-- == public API ==

function Store:is_pending()
    return self.pending ~= nil
end

-- Call once at start-up.
function Store:recover(now)
    if not self.pending then return nil end
    local boot = self.platform.boot_id()
    if self.pending.boot_id ~= boot then
        -- We rebooted while waiting for confirmation. a.lua refetches the
        -- config at boot, so there is nothing to roll back here; just record it.
        self.log('Pending apply of ' .. tostring(self.pending.version) .. ' was interrupted by a reboot')
        self:_set_last({ version = self.pending.version, result = 'interrupted_by_reboot', ts = now,
                         cmd_id = self.pending.cmd_id })
        self.pending = nil
        self:_save(self.pending_file, nil)
        return self.last
    end
    return nil
end

-- Handle a "config changed" notice. version may be nil (just check).
-- Returns a result table; result.status is one of
--   up_to_date | pending | busy | error
function Store:handle_notice(version, now, cmd_id)
    if self.pending then
        return { status = 'busy', version = self.pending.version }
    end

    local cur = self:current_version()
    if version ~= nil and cur ~= nil and tostring(version) == cur then
        return { status = 'up_to_date', version = cur }
    end

    os.remove(self.staging)
    local ok, ferr = self.platform.fetch_config(self.staging)
    if not ok or not util.exists(self.staging) then
        os.remove(self.staging)
        return { status = 'error', error = 'fetch_failed' .. (ferr and (': ' .. tostring(ferr)) or '') }
    end

    local cfg = self.json.decode(util.read(self.staging) or '')
    local valid, verr = self:validate(cfg)
    if not valid then
        os.remove(self.staging)
        return { status = 'error', error = 'invalid_config: ' .. verr }
    end

    local new_version = self:version_of(cfg, self.staging)
    if cur ~= nil and new_version == cur then
        os.remove(self.staging)
        return { status = 'up_to_date', version = cur }
    end

    -- Swap. previous keeps the config that is in force right now.
    if util.exists(self.current) then
        local cok, cerr = util.copy_atomic(self.current, self.previous)
        if not cok then
            os.remove(self.staging)
            return { status = 'error', error = 'cannot_save_previous: ' .. tostring(cerr) }
        end
    end
    local rok, rerr = os.rename(self.staging, self.current)
    if not rok then
        return { status = 'error', error = 'cannot_swap: ' .. tostring(rerr) }
    end

    self.pending = {
        version      = new_version,
        prev_version = cur,
        requested    = version and tostring(version) or nil,
        cmd_id       = cmd_id,
        started      = now,
        deadline     = now + self.confirm_timeout,
        boot_id      = self.platform.boot_id(),
    }
    self:_save(self.pending_file, self.pending)

    self.log('Applying config ' .. tostring(new_version) .. ' (was ' .. tostring(cur) .. ')')
    local aok, aerr = self:_apply(self.current)
    -- Count the grace period from the end of the apply, which can take a while.
    self.pending.applied_at = self.clock()
    self:_save(self.pending_file, self.pending)

    if not aok then
        return self:rollback(now, 'apply_failed: ' .. tostring(aerr))
    end
    return { status = 'pending', version = new_version, prev_version = cur,
             deadline = self.pending.deadline }
end

-- True when a delivery confirmed at time `now` is late enough to count.
function Store:confirm_ready(now)
    return self.pending ~= nil and self.pending.applied_at ~= nil
        and now >= self.pending.applied_at + self.confirm_grace
end

-- The transport proved it can reach the broker after the apply: keep it.
function Store:commit(now)
    if not self.pending then return nil end
    local p = self.pending
    self.pending = nil
    self:_save(self.pending_file, nil)
    self:_set_last({ version = p.version, prev_version = p.prev_version, result = 'committed',
                     ts = now, cmd_id = p.cmd_id })
    self.log('Config ' .. tostring(p.version) .. ' committed')
    return self.last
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
    local result = { status = 'rolled_back', result = 'rolled_back', reason = reason,
                     failed_version = p.version, version = p.prev_version, ts = now,
                     cmd_id = p.cmd_id }
    if util.exists(self.previous) then
        local cok, cerr = util.copy_atomic(self.previous, self.current)
        if cok then
            local aok, aerr = self:_apply(self.current)
            if not aok then
                result.status = 'error'
                result.result = 'rollback_apply_failed'
                result.error  = aerr
            end
        else
            result.status = 'error'
            result.result = 'rollback_copy_failed'
            result.error  = cerr
        end
    else
        result.status = 'error'
        result.result = 'no_previous_config'
    end
    self.pending = nil
    self:_save(self.pending_file, nil)
    self:_set_last({ version = result.version, failed_version = result.failed_version,
                     result = result.result, reason = reason, ts = now, cmd_id = p.cmd_id })
    return result
end

-- Small summary for the status message.
function Store:summary()
    local s = { config_version = self:current_version() }
    if self.pending then
        s.apply = { state = 'confirming', version = self.pending.version,
                    deadline = self.pending.deadline }
    elseif self.last then
        s.apply = { state = self.last.result, version = self.last.version,
                    failed_version = self.last.failed_version, reason = self.last.reason,
                    ts = self.last.ts }
    end
    return s
end

return Store

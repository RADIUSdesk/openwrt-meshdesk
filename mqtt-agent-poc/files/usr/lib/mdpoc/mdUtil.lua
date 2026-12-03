-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
File helpers for the MQTT agent. Every write goes to a temporary file in the
same directory followed by os.rename(), so a power cut never leaves a half
written config or state file behind (rename is atomic on the same filesystem).
--]]--

local M = {}

function M.exists(path)
    local f = io.open(path, 'r')
    if f then f:close() return true end
    return false
end

function M.read(path)
    local f = io.open(path, 'r')
    if not f then return nil end
    local s = f:read('*a')
    f:close()
    return s
end

function M.write_atomic(path, content)
    local tmp = path .. '.tmp'
    local f, err = io.open(tmp, 'w')
    if not f then return false, err end
    f:write(content)
    f:flush()
    f:close()
    local ok, rerr = os.rename(tmp, path)
    if not ok then
        os.remove(tmp)
        return false, rerr
    end
    return true
end

function M.copy_atomic(src, dst)
    local s = M.read(src)
    if s == nil then return false, 'cannot read ' .. src end
    return M.write_atomic(dst, s)
end

-- Run a shell command and return its stdout (trailing newline removed).
function M.capture(cmd)
    local p = io.popen(cmd)
    if not p then return nil end
    local s = p:read('*a') or ''
    p:close()
    return (s:gsub('%s+$', ''))
end

function M.md5(path)
    local out = M.capture("md5sum '" .. path:gsub("'", "") .. "' 2>/dev/null")
    if out == nil or out == '' then return nil end
    return out:match('^(%x+)')
end

return M

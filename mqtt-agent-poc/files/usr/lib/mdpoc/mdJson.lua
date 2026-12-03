-- SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
--
-- SPDX-License-Identifier: GPL-3.0-or-later

--[[--
Small JSON shim for the MQTT agent.
On the node we use luci.jsonc (C, fast, already installed). On a development
host we fall back to lua-cjson so the agent and its tests can run without LuCI.
--]]--

local M = {}

local ok, jsonc = pcall(require, 'luci.jsonc')
if ok then
    M.encode = function(v) return jsonc.stringify(v) end
    M.decode = function(s)
        if type(s) ~= 'string' or s == '' then return nil end
        return jsonc.parse(s)
    end
    M.backend = 'luci.jsonc'
else
    local cjson = require('cjson.safe')
    M.encode = function(v) return cjson.encode(v) end
    M.decode = function(s)
        if type(s) ~= 'string' or s == '' then return nil end
        return cjson.decode(s)
    end
    M.backend = 'cjson'
end

return M

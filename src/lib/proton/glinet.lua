local json = require("cjson.safe")
local store = require("proton.store")
local client = require("proton.client")
local servers = require("proton.servers")
local profile = require("proton.profile")
local crypto = require("proton.crypto")
local M = {}

local function quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

function M.call(module, func, params)
    local path = os.tmpname() -- mkstemp: private 0600 file
    local ok, reply = pcall(function()
        local f = assert(io.open(path, "w"))
        assert(f:write(assert(json.encode({ module = module, func = func, params = params or {} }))))
        f:close()
        local root = os.getenv("PROTON_ROOT") or "/usr/lib/proton-openwrt"
        local pipe = assert(io.popen("lua " .. quote(root .. "/gl_rpc.lua") .. " < " .. quote(path), "r"))
        local text = pipe:read("*a")
        assert(pipe:close(), "local GL.iNet RPC helper failed")
        local value = assert(json.decode(text), "invalid GL.iNet RPC response")
        if value.error then
            error("GL.iNet " .. module .. "." .. func .. " failed: "
                .. tostring(value.error.code or value.error.message))
        end
        assert(value.result ~= nil, "missing GL.iNet RPC result")
        return value.result == json.null and {} or value.result
    end)
    os.remove(path)
    if not ok then error(reply, 0) end
    return reply
end

function M.tunnels()
    return M.call("vpn-client", "get_tunnel").tunnels or {}
end

local function configs(group_id)
    return assert(M.call("wg-client", "get_config_list", { group_id = group_id }).peers,
        "missing native WireGuard profile list")
end

local function config(p, group_id)
    assert(#crypto.unb64(p.keys.private_key) == 32 and #crypto.unb64(p.peer.public_key) == 32,
        "invalid WireGuard key")
    assert(type(p.peer.ip) == "string" and p.peer.ip:match("^%d+%.%d+%.%d+%.%d+$"), "invalid peer IP")
    return {
        group_id = group_id, name = "Proton " .. p.server,
        private_key = p.keys.private_key, address_v4 = "10.2.0.2/32",
        address_v6 = "", dns = "10.2.0.1", allowed_ips = "0.0.0.0/0",
        public_key = p.peer.public_key, end_point = p.peer.ip .. ":51820",
        persistent_keepalive = 25, presharedkey_enable = false,
    }
end

local function matches(peer, expected)
    for _, key in ipairs({ "name", "private_key", "address_v4", "dns", "allowed_ips",
        "public_key", "end_point", "persistent_keepalive" }) do
        if peer[key] ~= expected[key] then return false end
    end
    return true
end

function M.prepare(state)
    local selected = assert(store.read(state, "selected.json"), "select a server first")
    selected = servers.select(client.discover(state), selected.id)
    local p = profile.native(state, selected)
    local saved = store.read(state, "glinet.json") or { peers = {} }
    if not saved.group_id then
        -- Adopt our group if its record was lost (firmware upgrade, reinstall); profiles are only ever added.
        local function find()
            for _, group in ipairs(M.call("wg-client", "get_group_list").groups) do
                if group.group_name == "Proton CLI" then saved.group_id = group.group_id end
            end
        end
        find()
        if not saved.group_id then
            M.call("wg-client", "add_group", { group_name = "Proton CLI" })
            find()
        end
        assert(saved.group_id, "native group creation was not confirmed")
        store.write(state, "glinet.json", saved)
    end
    local expected = config(p, saved.group_id)
    local peers = configs(saved.group_id)
    local id = saved.peers[p.server]
    if id then
        for _, peer in ipairs(peers) do
            if peer.peer_id == id then
                assert(matches(peer, expected), "managed native profile was edited; refusing to overwrite it")
                return { server = p.server, group_id = saved.group_id, peer_id = id }
            end
        end
        error("managed native profile was removed; refusing to replace it silently")
    end
    local found
    for _, peer in ipairs(peers) do
        if matches(peer, expected) then found = peer.peer_id end
    end
    if not found then
        M.call("wg-client", "add_config", expected)
        for _, peer in ipairs(configs(saved.group_id)) do
            if matches(peer, expected) then found = peer.peer_id end
        end
    end
    assert(found, "native profile import was not confirmed")
    saved.peers[p.server] = found
    store.write(state, "glinet.json", saved)
    return { server = p.server, group_id = saved.group_id, peer_id = found }
end

-- Tunnel choice follows GL.iNet's own Start: an explicit ID wins; otherwise the sole enabled
-- WireGuard tunnel, else the only tunnel there is. Several candidates need a choice from the user.
local function tunnel(id)
    local tunnels = M.tunnels()
    local found
    for _, t in ipairs(tunnels) do
        if id and t.tunnel_id == id or not id and t.enabled and t.via.type == "wireguard" then
            assert(not found, "multiple WireGuard tunnels; specify the tunnel ID")
            found = t
        end
    end
    if not found and not id then
        assert(#tunnels <= 1, "multiple VPN tunnels; specify the tunnel ID")
        found = tunnels[1]
    end
    return found
end

local function existing_tunnel(id)
    return assert(tunnel(id), "no matching WireGuard tunnel; this command reuses an existing tunnel")
end

function M.connect(state, id)
    local original = store.read(state, "gl-restore.json")
    local wanted = id or original and original.tunnel_id
    local t = wanted and existing_tunnel(wanted) or tunnel()
    assert(not original or original.tunnel_id == t.tunnel_id,
        "restore the previous tunnel before managing another")
    local imported = M.prepare(state)
    local via = { type = "wireguard", configs = {
        { group_id = imported.group_id, id_list = { imported.peer_id } },
    } }
    if not t then
        -- No tunnel yet: create the default one, exactly as the native Start does.
        M.call("vpn-client", "add_tunnel", {
            from = { type = "default" }, to = { type = "default" }, via = via,
            name = "Tunnel 1", enabled = true,
        })
        local created = M.tunnels()
        assert(#created == 1, "native tunnel creation was not confirmed")
        t = created[1]
        store.write(state, "gl-restore.json", { tunnel_id = t.tunnel_id, enabled = false, via = via })
    else
        if not original then
            store.write(state, "gl-restore.json", {
                tunnel_id = t.tunnel_id, enabled = t.enabled,
                via = { type = t.via.type, configs = t.via.configs },
            })
        end
        M.call("vpn-client", "set_tunnel", { tunnel_id = t.tunnel_id, enabled = true, via = via })
    end
    imported.tunnel_id = t.tunnel_id
    imported.requested = true
    return imported
end

function M.restore(state)
    local original = assert(store.read(state, "gl-restore.json"), "no saved connection to restore")
    existing_tunnel(original.tunnel_id)
    M.call("vpn-client", "set_tunnel", original)
    store.delete(state, "gl-restore.json")
    return { tunnel_id = original.tunnel_id, restore_requested = true }
end

function M.disconnect(state)
    local original = assert(store.read(state, "gl-restore.json"), "no Proton-managed tunnel to disconnect")
    local saved = assert(store.read(state, "glinet.json"), "no managed Proton profiles")
    local t = existing_tunnel(original.tunnel_id)
    assert(#t.via.configs == 1 and t.via.configs[1].group_id == saved.group_id,
        "tunnel no longer uses the managed Proton group; refusing to disconnect another VPN")
    M.call("vpn-client", "set_tunnel", { tunnel_id = t.tunnel_id, enabled = false })
    return { tunnel_id = t.tunnel_id, disconnect_requested = true }
end

function M.status()
    return M.call("vpn-client", "get_status")
end

return M

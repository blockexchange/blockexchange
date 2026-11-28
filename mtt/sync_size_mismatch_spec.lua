local sync = blockexchange.sync
local part = sync.part

local playername = "singleplayer"
local username = "Testuser"

-- 19x10x19 nodes: 2x1x2 parts, the parts at the upper x/z edges are 3 nodes wide
local pos1 = {x=600, y=0, z=0}
local pos2 = vector.add(pos1, {x=18, y=9, z=18})

local function assert_equal(a, b, msg)
    if a ~= b then
        error((msg or "assertion failed") .. ": expected '" .. tostring(b) .. "' got '" .. tostring(a) .. "'", 2)
    end
end

-- uploads the area as remote part at the offset, regardless of the schema size
local function upload_part(await, token, schema_uid, offset, area_pos1, area_pos2)
    local data = blockexchange.serialize_part(area_pos1, area_pos2)
    local schemapart = await(blockexchange.create_schemapart(data, offset, schema_uid))
    local result, err = await(blockexchange.api.create_schemapart(token, schemapart))
    if err or not result then error("create_schemapart failed: " .. tostring(err), 0) end
end

local function get_remote_part(await, entry, offset)
    local schemapart, err = await(blockexchange.api.get_schemapart(entry.schema_uid, offset))
    if err or not schemapart then error("get_schemapart failed: " .. tostring(err), 0) end
    return part.from_schemapart(schemapart)
end

-- remote parts of older schematics exceed the schema size by one node at the upper edges
mtt.register("sync: remote parts exceeding the synced region", {
    timeout = 120,
    func = function(callback)
        Promise.async(function(await)
            sync.clear()

            local token, err = await(blockexchange.api.get_token(username, "default"))
            if err then error("get_token error: " .. tostring(err), 0) end
            local player_settings = blockexchange.get_player_settings(playername)
            player_settings.token = token
            blockexchange.set_player_settings(playername, player_settings)

            local _
            _, err = await(blockexchange.emerge(playername, pos1, vector.add(pos2, 1)))
            if err then error("emerge error: " .. tostring(err), 0) end

            core.set_node(pos1, { name = "default:stone" })
            blockexchange.flush_sync_changes()

            local result
            result, err = await(sync.upload(playername, pos1, pos2, "sync_size_test_" .. math.random(10000)))
            if err then error("upload error: " .. tostring(err), 0) end
            local entry = result.entry

            -- oversized remote parts (4 instead of 3 nodes at the upper z/x edges), built one node beyond the region
            local p_edge = vector.add(pos1, {x=2, y=0, z=18})
            local p_outside = vector.add(pos1, {x=2, y=0, z=19})
            local p_corner = vector.add(pos1, {x=18, y=0, z=18})
            core.set_node(p_edge, { name = "default:wood" })
            core.set_node(p_outside, { name = "default:mese" })
            core.set_node(p_corner, { name = "default:glass" })
            upload_part(await, token, entry.schema_uid, {x=0, y=0, z=16},
                vector.add(pos1, {x=0, y=0, z=16}), vector.add(pos1, {x=15, y=9, z=19}))
            upload_part(await, token, entry.schema_uid, {x=16, y=0, z=16},
                vector.add(pos1, {x=16, y=0, z=16}), vector.add(pos1, {x=19, y=9, z=19}))
            for _, pos in ipairs({ p_edge, p_outside, p_corner }) do
                core.set_node(pos, { name = "air" })
            end
            blockexchange.flush_sync_changes()
            for key in pairs(entry.dirty) do
                entry.dirty[key] = nil
            end

            -- pull: only the nodes inside the region are merged
            local stats
            stats, err = await(sync.pull(playername, entry, "abort"))
            if err then error("pull error: " .. tostring(err), 0) end
            assert_equal(stats.parts, 2, "pulled parts")
            assert_equal(core.get_node(p_edge).name, "default:wood", "pulled edge node")
            assert_equal(core.get_node(p_corner).name, "default:glass", "pulled corner node")
            assert_equal(core.get_node(p_outside).name, "air", "node outside the region")
            assert_equal(sync.count_dirty(entry), 0, "dirty parts after pull")

            -- dirty part without changes against the oversized baseline is skipped
            sync.mark_dirty(entry, p_corner)
            stats, err = await(sync.push(playername, entry))
            if err then error("push error: " .. tostring(err), 0) end
            assert_equal(stats.unchanged, 1, "unchanged oversized part")

            -- push: the oversized remote part is replaced with the clipped local part
            local p_local = vector.add(pos1, {x=3, y=1, z=17})
            core.set_node(p_local, { name = "default:cobble" })
            blockexchange.flush_sync_changes()
            assert(sync.is_dirty(entry, {x=0, y=0, z=16}), "part not marked dirty")
            stats, err = await(sync.push(playername, entry))
            if err then error("push error: " .. tostring(err), 0) end
            assert_equal(stats.parts, 1, "pushed parts")
            assert_equal(stats.created, 0, "created parts")
            assert_equal(stats.nodes, 1, "pushed nodes")
            assert_equal(sync.count_dirty(entry), 0, "dirty parts after push")

            local remote = get_remote_part(await, entry, {x=0, y=0, z=16})
            assert(vector.equals(remote.size, {x=16, y=10, z=3}), "remote part not clipped")
            assert_equal(remote.names[part.get_index(remote.size, {x=3, y=1, z=1})], "default:cobble", "pushed node")
            assert_equal(remote.names[part.get_index(remote.size, {x=2, y=0, z=2})], "default:wood", "kept edge node")

            -- the replaced part is patched again on the next push
            core.set_node(p_local, { name = "default:dirt" })
            blockexchange.flush_sync_changes()
            stats, err = await(sync.push(playername, entry))
            if err then error("push error: " .. tostring(err), 0) end
            assert_equal(stats.nodes, 1, "pushed nodes after replace")
            remote = get_remote_part(await, entry, {x=0, y=0, z=16})
            assert_equal(remote.names[part.get_index(remote.size, {x=3, y=1, z=1})], "default:dirt", "patched node")

            sync.remove(entry.id)
        end):next(function()
            callback()
        end):catch(function(e)
            error(e, 0)
        end)
    end
})

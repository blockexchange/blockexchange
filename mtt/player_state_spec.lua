local origin = {x=200, y=0, z=0}
local size = {x=10, y=10, z=10}

-- sets up a player with a known state
local function prepare_player(playername)
    local player = mtt.join_player(playername)
    player:set_pos(vector.add(origin, {x=1.5, y=2, z=-3.25}))
    player:set_look_horizontal(1.25)
    player:set_look_vertical(-0.5)
    local inv = player:get_inventory()
    inv:set_list("main", {})
    inv:set_stack("main", 1, "default:stone 99")
    inv:set_stack("main", 3, "default:pick_mese")
    inv:set_stack("craft", 2, "default:torch 5")
    inv:set_stack("craftresult", 1, "default:dirt")
    blockexchange.set_pos(1, playername, vector.add(origin, {x=1, y=2, z=3}))
    blockexchange.set_pos(2, playername, vector.add(origin, {x=500, y=0, z=0}))
    local meta = player:get_meta()
    meta:set_string("skybox:skybox", "dark")
    -- not within the limits of the server
    meta:set_string("bad key", "x")
    meta:set_string("big", string.rep("x", 8 * 1024 + 1))
    return player
end

local function check_state(state)
    assert(vector.equals(state.position, {x=1.5, y=2, z=-3.25}), "position: " .. dump(state.position))
    assert(state.yaw == 1.25, "yaw: " .. dump(state.yaw))
    assert(state.pitch == -0.5, "pitch: " .. dump(state.pitch))
    assert(state.inventory.main[1] == "default:stone 99", "main: " .. dump(state.inventory.main))
    assert(state.inventory.main[2] == "", "main: " .. dump(state.inventory.main))
    assert(state.inventory.main[3] == "default:pick_mese", "main: " .. dump(state.inventory.main))
    assert(#state.inventory.main == 32, "main size: " .. #state.inventory.main)
    assert(state.inventory.craft[2] == "default:torch 5", "craft: " .. dump(state.inventory.craft))
    assert(not state.inventory.craftresult, "computed list saved")
    assert(vector.equals(state.worldedit.pos1, {x=1, y=2, z=3}), "pos1: " .. dump(state.worldedit))
end

local function check_meta(state)
    assert(state.meta and state.meta["skybox:skybox"] == "dark", "meta: " .. dump(state.meta))
    assert(state.meta["bad key"] == nil, "invalid meta key saved")
    assert(state.meta["big"] == nil, "oversized meta value saved")
end

mtt.register("player state: get and apply", function(callback)
    local playername = "state_local"
    local player = prepare_player(playername)

    local state = blockexchange.get_player_state(player, origin, size)
    check_state(state)
    check_meta(state)
    -- far away from the schematic (margin: 10 + 64)
    assert(not state.worldedit.pos2, "marker outside the area saved: " .. dump(state.worldedit))

    -- without size: unlimited
    assert(blockexchange.get_player_state(player, origin).worldedit.pos2, "marker missing")

    -- clamped position
    player:set_pos(vector.add(origin, {x=-1000, y=5, z=1000}))
    local clamped = blockexchange.get_player_state(player, origin, size)
    assert(vector.equals(clamped.position, {x=-73, y=5, z=83}), "clamped: " .. dump(clamped.position))

    -- restore at another origin into a fresh player
    mtt.leave_player(playername)
    player = mtt.join_player(playername)
    local origin2 = {x=0, y=100, z=0}
    blockexchange.apply_player_state(player, state, origin2)
    local expected_pos = vector.add(origin2, {x=1.5, y=2, z=-3.25})
    assert(vector.equals(player:get_pos(), expected_pos), "pos: " .. dump(player:get_pos()))
    assert(player:get_look_horizontal() == 1.25)
    assert(player:get_look_vertical() == -0.5)
    local inv = player:get_inventory()
    assert(inv:get_stack("main", 1):to_string() == "default:stone 99")
    assert(inv:get_stack("main", 3):get_name() == "default:pick_mese")
    assert(inv:get_stack("craft", 2):to_string() == "default:torch 5")
    assert(vector.equals(blockexchange.get_pos(1, playername), vector.add(origin2, {x=1, y=2, z=3})))
    assert(player:get_meta():get_string("skybox:skybox") == "dark", "meta not restored")

    -- invalid or unknown parts are skipped
    local invalid = {
        position = "x", inventory = { unknown_list = {"default:dirt"}, main = 5 },
        meta = { ["bad key"] = "x", num = 5 }
    }
    blockexchange.apply_player_state(player, invalid, origin2)
    blockexchange.apply_player_state(player, "invalid", origin2)
    assert(inv:get_size("unknown_list") == 0)
    assert(inv:get_stack("main", 1):to_string() == "default:stone 99")
    assert(player:get_meta():get_string("bad key") == "")
    assert(player:get_meta():get_string("num") == "")
    blockexchange.apply_player_meta(player, "invalid")

    mtt.leave_player(playername)
    callback()
end)

mtt.register("player state: save to the server", {
    timeout = 120,
    func = function(callback)
        Promise.async(function(await)
            local info, err = await(blockexchange.api.get_info())
            if err then error("get_info error: " .. tostring(err), 0) end
            if (info.api_version_minor or 0) < 6 then
                print("[blockexchange] skipping the player state save test, api version 1.6 required")
                return
            end

            local uploader = "singleplayer"
            local token
            token, err = await(blockexchange.api.get_token("Testuser", "default"))
            if err then error("get_token error: " .. tostring(err), 0) end
            local player_settings = blockexchange.get_player_settings(uploader)
            player_settings.token = token
            blockexchange.set_player_settings(uploader, player_settings)

            local pos2 = vector.add(origin, vector.subtract(size, 1))
            local _
            _, err = await(blockexchange.emerge(uploader, origin, pos2))
            if err then error("emerge error: " .. tostring(err), 0) end
            local save_result
            save_result, err = await(blockexchange.save(uploader, origin, pos2, "player_state_" .. math.random(1000)))
            if err then error("save error: " .. tostring(err), 0) end
            local schema_uid = save_result.schema.uid

            local playername = "state_remote"
            prepare_player(playername)
            local tracker = blockexchange.track_player_state(playername, {
                schema_uid = schema_uid, token = token, origin = origin, size = size, interval = 3600
            })
            assert(blockexchange.get_player_state_tracker(playername) == tracker)

            local saved
            saved, err = await(tracker.save())
            if err then error("save state error: " .. tostring(err), 0) end
            assert(saved == true, "not saved")
            -- unchanged
            saved = await(tracker.save())
            assert(saved == false, "saved without changes")

            local state
            state, err = await(blockexchange.api.get_player_state(token, schema_uid))
            if err then error("get state error: " .. tostring(err), 0) end
            check_state(state)
            -- older servers drop the meta
            if (info.api_version_minor or 0) >= 7 then
                check_meta(state)
            end

            -- changed
            core.get_player_by_name(playername):get_inventory():set_stack("main", 2, "default:dirt 3")
            saved = await(tracker.save())
            assert(saved == true, "changes not saved")
            state = await(blockexchange.api.get_player_state(token, schema_uid))
            assert(state.inventory.main[2] == "default:dirt 3", "main: " .. dump(state.inventory.main))

            -- stopped on leave
            mtt.leave_player(playername)
            assert(not blockexchange.get_player_state_tracker(playername), "tracker still active")
        end):next(function()
            callback()
        end):catch(function(err)
            print(err)
            callback(err)
        end)
    end
})

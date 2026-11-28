local sync = blockexchange.sync
local sync_ui = blockexchange.sync_ui
local part = sync.part

local playername = "sync_ui_player"
local username = "Testuser"
local schemaname = "sync_ui_" .. math.random(10000)

-- 20x5x20 nodes: 2x1x2 parts
local pos1 = {x=400, y=0, z=0}
local pos2 = vector.add(pos1, {x=19, y=4, z=19})
local pos1_download = {x=400, y=0, z=100}
local pos2_download = vector.add(pos1_download, {x=19, y=4, z=19})

-- reads a node, loads the mapblock first: the fake player doesn't keep the blocks of the regions active,
-- nodes written with a voxelmanip read as "ignore" from an inactive block
local function get_node(pos)
    core.load_area(pos)
    return core.get_node(pos)
end

-- records the chat messages sent to the player
-- @return the list of messages and a restore function
local function capture_chat(name)
    local old_send = core.chat_send_player
    local messages = {}
    core.chat_send_player = function(to, msg)
        if to == name then
            table.insert(messages, msg)
        end
        return old_send(to, msg)
    end
    return messages, function()
        core.chat_send_player = old_send
    end
end

-- returns the number of messages containing the (plain) text
local function count_messages(messages, text)
    local count = 0
    for _, msg in ipairs(messages) do
        if msg:find(text, 1, true) then
            count = count + 1
        end
    end
    return count
end

-- replaces Promise.formspec with scripted responses
-- @param responses list of fields tables or functions(formspec) -> fields
-- @return the list of shown formspecs and a restore function
local function script_formspecs(responses)
    local old_formspec = Promise.formspec
    local shown = {}
    Promise.formspec = function(_, fs) -- luacheck: ignore 122
        table.insert(shown, fs)
        local response = table.remove(responses, 1)
        if type(response) == "function" then
            response = response(fs)
        end
        if not response then
            error("unexpected formspec #" .. #shown .. ": " .. fs, 0)
        end
        response.quit = "true"
        return Promise.after(0):next(function()
            return response
        end)
    end
    return shown, function(err)
        Promise.formspec = old_formspec -- luacheck: ignore 122
        if err then
            error(err, 0)
        end
        if #responses > 0 then
            error(#responses .. " scripted formspec responses left", 0)
        end
    end
end

-- returns a response function that checks the formspec for the given (unescaped) text
local function expect(text, fields)
    return function(fs)
        if not fs:find(core.formspec_escape(text), 1, true) then
            error("text '" .. text .. "' not found in formspec: " .. fs, 0)
        end
        return fields
    end
end

-- returns a response function that presses the "Status" button of the list row with the region id
local function press_status_of(id)
    return function(fs)
        local row = 0
        for label in fs:gmatch("label%[0%.5,[%d%.]+;([^%]]*)%]") do
            if label:match("^%x+  ") then
                row = row + 1
                if label:sub(1, #id) == id then
                    return { ["btn_status_" .. row] = "Status" }
                end
            end
        end
        error("region '" .. id .. "' not found in list: " .. fs, 0)
    end
end

-- simulates a change by another client: patches the given node of the remote part
local function remote_change(await, token, entry, pos, nodename)
    local offset = sync.get_part_offset(entry, pos)
    local schemapart, err = await(blockexchange.api.get_schemapart(entry.schema_uid, offset))
    if err or not schemapart then error("get_schemapart failed: " .. tostring(err), 0) end
    local remote = part.from_schemapart(schemapart)
    local changed = part.from_schemapart(schemapart)
    changed.names[part.get_index(changed.size, vector.subtract(pos, vector.add(entry.pos1, offset)))] = nodename
    local patch = await(blockexchange.create_schemapart(part.to_serialized(changed), offset, entry.schema_uid))
    local result
    result, err = await(blockexchange.api.patch_schemapart(token, patch, part.diff(remote, changed)))
    if err or not result then error("patch failed: " .. tostring(err), 0) end
end

mtt.register("sync ui: wizards, status page and pull dialog", {
    timeout = 300,
    func = function(callback)
        Promise.async(function(await)
            sync.clear()
            local player = mtt.join_player(playername)
            core.set_player_privs(playername, { interact = true, blockexchange = true })
            player:set_pos({x=0, y=0, z=0})

            local token, err = await(blockexchange.api.get_token(username, "default"))
            if err then error("get_token error: " .. tostring(err), 0) end
            local player_settings = blockexchange.get_player_settings(playername)
            player_settings.token = token
            blockexchange.set_player_settings(playername, player_settings)

            local _
            _, err = await(blockexchange.emerge(playername, pos1, pos2_download))
            if err then error("emerge error: " .. tostring(err), 0) end
            core.set_node(pos1, { name = "default:stone" })
            core.set_node(vector.add(pos1, {x=17, y=0, z=17}), { name = "default:dirt" })
            blockexchange.flush_sync_changes()

            blockexchange.set_pos(1, playername, pos1)
            blockexchange.set_pos(2, playername, pos2)

            -- escape cancels the wizard
            local _, restore = script_formspecs({ expect("Upload: Selection", {}) })
            local ctx
            ctx, err = await(sync_ui.show_upload(playername))
            restore(err)
            assert(ctx == nil, "wizard not canceled")

            -- invalid name stays on the step with an error
            _, restore = script_formspecs({
                expect("[ok] logged in as 'Testuser'", { btn_next = "Next" }),
                expect("Upload: Target", { schemaname = "invalid name!", btn_next = "Next" }),
                expect("the name can only contain", { btn_cancel = "Cancel" })
            })
            ctx, err = await(sync_ui.show_upload(playername))
            restore(err)
            assert(ctx == nil)

            -- upload as synced region (autosave disabled)
            _, restore = script_formspecs({
                { btn_next = "Next" },
                { schemaname = schemaname, btn_next = "Next" },
                expect("Upload: Options", { btn_toggle_autosave = "" }),
                { btn_next = "Next" },
                expect("autosave: off", { btn_next = "Upload" }),
                expect("Upload complete", { btn_close = "Close" })
            })
            ctx, err = await(sync_ui.show_upload(playername))
            restore(err and ("upload wizard error: " .. tostring(err)))
            local entry = ctx.entry
            assert(entry and sync.get_at(pos1) == entry, "no synced region after upload")
            assert(entry.schema_name == schemaname)
            assert(not entry.autosave, "autosave enabled")

            -- overlapping selection blocks the upload wizard
            _, restore = script_formspecs({
                expect("[x] overlaps synced region '" .. entry.id .. "'", { btn_next = "Next" }),
                expect("Upload: Selection", { btn_cancel = "Cancel" })
            })
            _, err = await(sync_ui.show_upload(playername))
            restore(err)

            -- status page: push a local change
            player:set_pos(vector.add(pos1, 1))
            core.set_node(vector.add(pos1, {x=1, y=0, z=0}), { name = "default:wood" })
            blockexchange.flush_sync_changes()
            _, restore = script_formspecs({
                expect("1 parts changed", { btn_push = "Push" }),
                expect("Pushed 1 changed nodes in 1 parts", { btn_close = "Close" })
            })
            _, err = await(sync_ui.show(playername))
            restore(err)
            assert(sync.count_dirty(entry) == 0, "dirty parts after push")

            -- download wizard into a synced read-only region
            player:set_pos({x=0, y=0, z=0})
            blockexchange.set_pos(1, playername, pos1_download)
            _, restore = script_formspecs({
                expect("Upload selection", { btn_download = "Download" }),
                expect("Download: Source", { source = username .. "/" .. schemaname, btn_next = "Next" }),
                expect("Target: " .. core.pos_to_string(pos1_download), { btn_next = "Next" }),
                expect("Pull remote changes automatically", { btn_next = "Next" }),
                expect("synced, read-only, auto-pull: on", { btn_next = "Download" }),
                expect("Download complete", { btn_close = "Close" })
            })
            ctx, err = await(sync_ui.show(playername))
            restore(err and ("download wizard error: " .. tostring(err)))
            local entry2 = ctx.entry
            assert(entry2 and sync.get_at(pos1_download) == entry2, "no synced region after download")
            assert(entry2.owner == username)
            assert(entry2.autopull == "safe", "auto-pull not enabled for the read-only download")
            local ok, msg = blockexchange.compare_area(pos1, pos2, pos1_download, pos2_download,
                { check_param1 = false })
            if not ok then error("downloaded area does not match: " .. msg, 0) end

            -- unknown schematic
            _, restore = script_formspecs({
                { source = username .. "/does_not_exist_" .. math.random(10000), btn_next = "Next" },
                expect("schematic not found", { btn_cancel = "Cancel" })
            })
            _, err = await(sync_ui.show_download(playername))
            restore(err)

            -- auto-pull off through the status page (the pull dialog is tested manually)
            player:set_pos(vector.add(pos1_download, 1))
            _, restore = script_formspecs({
                expect("Auto-pull:", { btn_autopull_off = "" }),
                expect("Auto-pull: off", { btn_close = "Close" })
            })
            _, err = await(sync_ui.show(playername))
            restore(err)
            assert(entry2.autopull == nil, "auto-pull not disabled")

            -- pull dialog with a conflict, keep mine
            local p_remote = vector.add(pos1_download, {x=0, y=1, z=0})
            local p_conflict = vector.add(pos1_download, {x=0, y=2, z=0})
            remote_change(await, token, entry, vector.add(pos1, {x=0, y=1, z=0}), "default:glass")
            remote_change(await, token, entry, vector.add(pos1, {x=0, y=2, z=0}), "default:glass")
            core.set_node(p_conflict, { name = "default:cobble" })
            blockexchange.flush_sync_changes()

            player:set_pos(vector.add(pos1_download, 1))
            _, restore = script_formspecs({
                expect("1 parts newer", { btn_pull = "Pull..." }),
                expect("1 parts with 1 conflicting nodes", { btn_policy_mine = "" }),
                { btn_apply = "Apply" },
                expect("1 conflicts resolved (mine)", { btn_close = "Close" })
            })
            _, err = await(sync_ui.show(playername))
            restore(err)
            assert(get_node(p_remote).name == "default:glass", "remote change not pulled")
            assert(get_node(p_conflict).name == "default:cobble", "local node not kept")
            assert(sync.is_dirty(entry2, {x=0, y=0, z=0}), "local change not dirty after pull")

            -- auto-pull: enable safe mode, check now
            _, restore = script_formspecs({
                { btn_autopull_safe = "" },
                expect("Check now", { btn_close = "Close" })
            })
            _, err = await(sync_ui.show(playername))
            restore(err)
            assert(entry2.autopull == "safe", "auto-pull not enabled")
            -- let the first background check (triggered by enabling) finish
            await(sync.autopull_check(entry2))

            local p_auto = vector.add(pos1_download, {x=0, y=3, z=0})
            remote_change(await, token, entry, vector.add(pos1, {x=0, y=3, z=0}), "default:glass")
            -- the result goes to the chat once (status page), without the auto-pull notification
            local messages, restore_chat = capture_chat(playername)
            _, restore = script_formspecs({
                expect("1 parts newer", { btn_check = "Check now" }),
                expect("Pulled 1 nodes in 1 parts", { btn_close = "Close" })
            })
            _, err = await(sync_ui.show(playername))
            restore_chat()
            restore(err)
            assert(get_node(p_auto).name == "default:glass", "remote change not auto-pulled")
            assert(#messages == 1 and count_messages(messages, "Pulled 1 nodes in 1 parts") == 1,
                "chat messages of check now: " .. dump(messages))

            -- auto-pull pauses on a conflict
            local p_auto_conflict = vector.add(pos1_download, {x=0, y=4, z=0})
            remote_change(await, token, entry, vector.add(pos1, {x=0, y=4, z=0}), "default:glass")
            core.set_node(p_auto_conflict, { name = "default:wood" })
            blockexchange.flush_sync_changes()
            messages, restore_chat = capture_chat(playername)
            _, restore = script_formspecs({
                { btn_check = "Check now" },
                expect("Auto-pull paused: 1 conflicting nodes in 1 parts", { btn_close = "Close" })
            })
            _, err = await(sync_ui.show(playername))
            restore_chat()
            restore(err)
            assert(#messages == 1 and count_messages(messages, "Auto-pull paused") == 1,
                "chat messages of check now with conflict: " .. dump(messages))
            assert(entry2.autopull_state == "conflict", "auto-pull not paused")
            assert(get_node(p_auto_conflict).name == "default:wood", "local node changed on conflict")

            -- mirror mode on a writable region needs a confirmation, resolves the conflict with the remote version
            _, restore = script_formspecs({
                function(fs)
                    expect("[autopull paused]")(fs)
                    return press_status_of(entry2.id)(fs)
                end,
                { btn_autopull_mirror = "" },
                expect("local changes to the same nodes are overwritten", { btn_mirror = "Enable" }),
                expect("Auto-pull: mirror", { btn_close = "Close" })
            })
            _, err = await(sync_ui.show_list(playername))
            restore(err)
            assert(entry2.autopull == "mirror" and entry2.autopull_state == nil, "mirror mode not enabled")
            -- the background worker may already be running the check, either way the player gets one notification
            messages, restore_chat = capture_chat(playername)
            local mirror_result = await(sync.autopull_check(entry2))
            restore_chat()
            assert(count_messages(messages, "Auto-pulled 1 changed nodes") == 1,
                "auto-pull notifications: " .. dump(messages))
            local mirror_node = get_node(p_auto_conflict).name
            assert(mirror_node == "default:glass", "conflict not resolved by mirror: " .. mirror_node ..
                " (check: " .. tostring(mirror_result and mirror_result.status) .. ")")

            local cmd = core.registered_chatcommands.bx_sync
            local success, text = cmd.func(playername, "autopull bogus " .. entry2.id)
            assert(not success and text:find("Usage", 1, true), "autopull usage")
            success = cmd.func(playername, "autopull off " .. entry2.id)
            assert(success and entry2.autopull == nil, "autopull command")

            -- region list and unlink through the status page
            player:set_pos({x=0, y=0, z=0})
            _, restore = script_formspecs({
                { btn_list = "Synced regions" },
                press_status_of(entry2.id),
                { btn_unlink = "Unlink..." },
                expect("Remove the sync information", { btn_unlink = "Unlink" })
            })
            _, err = await(sync_ui.show(playername))
            restore(err)
            assert(sync.get(entry2.id) == nil, "wrong region unlinked")
            assert(sync.get(entry.id), "upload region removed")
            assert(#sync.list() == 1, "region not unlinked")
            local unlinked_node = get_node(p_conflict).name
            assert(unlinked_node == "default:cobble", "build changed by unlink: " .. unlinked_node)

            -- chat command
            success, text = cmd.func(playername, "list")
            assert(success and text:find(entry.id, 1, true), "list command: " .. tostring(text))
            success = cmd.func(playername, "autosave on " .. entry.id)
            assert(success and entry.autosave, "autosave command")
            cmd.func(playername, "autosave off " .. entry.id)
            success, text = cmd.func(playername, "push")
            assert(not success and text:find("no synced region at your position", 1, true), "push without region")
            success, text = cmd.func(playername, "unknown")
            assert(not success and text:find("Usage", 1, true))

            mtt.leave_player(playername)
        end):next(function()
            callback()
        end):catch(function(e)
            print(e)
            callback(e)
        end)
    end
})

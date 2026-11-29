local sync = blockexchange.sync
local part = sync.part

local playername = "singleplayer"
local username = "Testuser"

-- 20x10x20 nodes: 2x1x2 parts
local pos1 = {x=300, y=0, z=0}
local pos2 = vector.add(pos1, {x=19, y=9, z=19})

-- simulates a change by another client: patches the given node of the remote part
local function remote_change(await, token, entry, offset, pos, nodename)
    local schemapart, err = await(blockexchange.api.get_schemapart(entry.schema_uid, offset))
    if err or not schemapart then error("get_schemapart failed: " .. tostring(err), 0) end

    local remote = part.from_schemapart(schemapart)
    local changed = part.from_schemapart(schemapart)
    local part_pos1 = vector.add(entry.pos1, offset)
    changed.names[part.get_index(changed.size, vector.subtract(pos, part_pos1))] = nodename

    local filter = part.diff(remote, changed)
    local patch = await(blockexchange.create_schemapart(part.to_serialized(changed), offset, entry.schema_uid))
    local result
    result, err = await(blockexchange.api.patch_schemapart(token, patch, filter))
    if err or not result then error("patch failed: " .. tostring(err), 0) end
end

local function set_local_node(entry, pos, nodename)
    core.set_node(pos, { name = nodename })
    blockexchange.flush_sync_changes()
    assert(sync.is_dirty(entry, sync.get_part_offset(entry, pos)), "part not marked dirty")
end

-- reads a node, loads the mapblock first (no player is near the region, the blocks can be unloaded)
local function get_node(pos)
    core.load_area(pos)
    return core.get_node(pos)
end

local function assert_equal(a, b, msg)
    if a ~= b then
        error((msg or "assertion failed") .. ": expected '" .. tostring(b) .. "' got '" .. tostring(a) .. "'", 2)
    end
end

local function check(await, entry)
    local result, err = await(sync.autopull_check(entry))
    if err then error("autopull_check error: " .. tostring(err), 0) end
    return result
end

local origin = {x=0, y=0, z=0}

mtt.register("sync: automatic pulls", {
    timeout = 180,
    func = function(callback)
        Promise.async(function(await)
            sync.clear()

            local token, err = await(blockexchange.api.get_token(username, "default"))
            if err then error("get_token error: " .. tostring(err), 0) end
            local player_settings = blockexchange.get_player_settings(playername)
            player_settings.token = token
            blockexchange.set_player_settings(playername, player_settings)

            local _
            _, err = await(blockexchange.emerge(playername, pos1, pos2))
            if err then error("emerge error: " .. tostring(err), 0) end
            core.set_node(pos1, { name = "default:stone" })
            blockexchange.flush_sync_changes()

            local result
            result, err = await(sync.upload(playername, pos1, pos2, "sync_autopull_" .. math.random(10000)))
            if err then error("upload error: " .. tostring(err), 0) end
            local entry = result.entry

            -- the background worker applies a remote change
            local p_worker = vector.add(pos1, {x=1, y=0, z=0})
            remote_change(await, token, entry, origin, p_worker, "default:glass")
            sync.set_autopull(entry, "safe")
            local waited = 0
            while get_node(p_worker).name ~= "default:glass" or sync.get_busy(entry) do
                if waited > 15 then error("worker did not pull the remote change", 0) end
                await(Promise.after(0.5))
                waited = waited + 0.5
            end
            -- pulled nodes are not tracked as local changes (no push back)
            blockexchange.flush_sync_changes()
            assert_equal(sync.count_dirty(entry), 0, "dirty parts after auto-pull")

            -- safe: non-conflicting remote and local changes are merged, the local change stays dirty
            sync.set_autopull(entry, nil)
            local p_remote = vector.add(pos1, {x=2, y=0, z=0})
            local p_local = vector.add(pos1, {x=3, y=0, z=0})
            remote_change(await, token, entry, origin, p_remote, "default:glass")
            set_local_node(entry, p_local, "default:cobble")
            sync.set_autopull(entry, "safe")
            result = check(await, entry)
            assert_equal(result.status, "applied", "status of merge")
            assert_equal(result.stats.remote_nodes, 1, "auto-pulled nodes")
            assert_equal(get_node(p_remote).name, "default:glass", "auto-pulled remote node")
            assert_equal(get_node(p_local).name, "default:cobble", "local node kept")
            assert(sync.is_dirty(entry, origin), "local change not dirty after auto-pull")

            -- own pushes are not pulled again: the pulled mtime catches up without changes
            await(sync.push(playername, entry))
            result = check(await, entry)
            assert_equal(result.status, "applied", "status after own push")
            assert_equal(result.stats.parts, 0, "written parts after own push")
            result = check(await, entry)
            assert_equal(result.status, "up_to_date", "status after catching up")

            -- safe: conflicts pause the auto-pull without changes
            sync.set_autopull(entry, nil)
            local p_conflict = vector.add(pos1, {x=4, y=0, z=0})
            remote_change(await, token, entry, origin, p_conflict, "default:glass")
            set_local_node(entry, p_conflict, "default:wood")
            sync.set_autopull(entry, "safe")
            result = check(await, entry)
            assert_equal(result.status, "paused", "status on conflict")
            assert_equal(result.analysis.conflicts, 1, "conflicts")
            assert_equal(entry.autopull_state, "conflict", "autopull state on conflict")
            assert_equal(get_node(p_conflict).name, "default:wood", "local node on conflict")
            assert(not sync.is_autopull_active(entry), "paused auto-pull still active")
            assert_equal(check(await, entry).status, "skipped", "status while paused")

            -- a manual pull resolves the conflict and resumes the auto-pull
            _, err = await(sync.pull(playername, entry, "theirs"))
            if err then error("pull error: " .. tostring(err), 0) end
            assert_equal(get_node(p_conflict).name, "default:glass", "conflict resolved with theirs")
            assert_equal(entry.autopull_state, nil, "autopull state after manual pull")
            assert(sync.is_autopull_active(entry), "auto-pull not resumed after manual pull")

            -- a push resolves the conflict with the local version and resumes the auto-pull
            sync.set_autopull(entry, nil)
            local p_conflict2 = vector.add(pos1, {x=5, y=0, z=0})
            remote_change(await, token, entry, origin, p_conflict2, "default:glass")
            set_local_node(entry, p_conflict2, "default:wood")
            sync.set_autopull(entry, "safe")
            assert_equal(check(await, entry).status, "paused", "status on second conflict")
            _, err = await(sync.push(playername, entry))
            if err then error("push error: " .. tostring(err), 0) end
            assert_equal(entry.autopull_state, nil, "autopull state after push")
            result = check(await, entry)
            assert_equal(result.status, "applied", "status after resolving push")
            assert_equal(result.stats.remote_nodes, 0, "remote nodes after resolving push")
            assert_equal(get_node(p_conflict2).name, "default:wood", "local node after resolving push")

            -- mirror: conflicts take the remote version
            sync.set_autopull(entry, nil)
            local p_mirror = vector.add(pos1, {x=6, y=0, z=0})
            remote_change(await, token, entry, origin, p_mirror, "default:glass")
            set_local_node(entry, p_mirror, "default:wood")
            sync.set_autopull(entry, "mirror")
            result = check(await, entry)
            assert_equal(result.status, "applied", "status in mirror mode")
            assert_equal(result.stats.conflicts, 1, "conflicts in mirror mode")
            assert_equal(get_node(p_mirror).name, "default:glass", "remote node in mirror mode")
            -- dirty tracking is per mapblock (the region is not aligned), only the merged part has to be clean
            assert(not sync.is_dirty(entry, origin), "merged part dirty in mirror mode")

            -- disabled: nothing is checked
            sync.set_autopull(entry, nil)
            assert_equal(check(await, entry).status, "skipped", "status when disabled")

            -- schema mtimes batch (api version 1.3)
            local supported = await(blockexchange.api.supports_schema_mtimes())
            if supported then
                local unknown_uid = "00000000-0000-0000-0000-000000000000"
                local mtimes
                mtimes, err = await(blockexchange.api.get_schema_mtimes({ entry.schema_uid, unknown_uid }))
                if err then error("get_schema_mtimes error: " .. tostring(err), 0) end
                local schema = await(blockexchange.api.get_schema_by_uid(entry.schema_uid))
                assert_equal(mtimes[entry.schema_uid], schema.mtime, "batch mtime")
                assert_equal(mtimes[unknown_uid], nil, "batch mtime of unknown schema")
            else
                core.log("warning", "[sync_autopull_spec] server without schema mtimes batch, live call not tested")
            end

            -- worker with (stubbed) batch polling: only entries with a newer schema mtime are checked
            local api = blockexchange.api
            local old_supports, old_get_mtimes = api.supports_schema_mtimes, api.get_schema_mtimes
            local batch_mtime
            local batch_calls = 0
            api.supports_schema_mtimes = function() return Promise.resolve(true) end
            api.get_schema_mtimes = function(uids)
                batch_calls = batch_calls + 1
                local stub_mtimes = {}
                for _, uid in ipairs(uids) do
                    stub_mtimes[uid] = batch_mtime
                end
                return Promise.resolve(stub_mtimes)
            end
            -- no pcall (yielding across it needs luajit): record the observations, restore the stubs, then assert
            local p_batch = vector.add(pos1, {x=7, y=0, z=0})
            remote_change(await, token, entry, origin, p_batch, "default:glass")

            -- batch reports no change: the remote change is not pulled
            batch_mtime = entry.pulled_mtime
            sync.set_autopull(entry, "safe")
            await(Promise.after(3))
            local calls_unchanged = batch_calls
            local node_unchanged = get_node(p_batch).name

            -- batch reports a change: the entry is checked and pulled
            batch_mtime = entry.pulled_mtime + 1
            sync.set_autopull(entry, "safe")
            local waited_batch = 0
            while (get_node(p_batch).name ~= "default:glass" or sync.get_busy(entry)) and waited_batch <= 15 do
                await(Promise.after(0.5))
                waited_batch = waited_batch + 0.5
            end
            sync.set_autopull(entry, nil)
            api.supports_schema_mtimes, api.get_schema_mtimes = old_supports, old_get_mtimes

            assert(calls_unchanged >= 1, "batch not polled")
            assert_equal(node_unchanged, "air", "pulled although the batch reported no change")
            assert_equal(get_node(p_batch).name, "default:glass", "not pulled after the batch reported a change")

            -- long polling (api version 1.5)
            supported = await(blockexchange.api.supports_schema_mtimes_wait())
            if supported then
                local schema = await(blockexchange.api.get_schema_by_uid(entry.schema_uid))
                local unknown_uid = "00000000-0000-0000-0000-000000000000"

                -- outdated known mtime: responds right away
                local t0 = core.get_us_time()
                local mtimes
                mtimes, err = await(blockexchange.api.wait_schema_mtimes({ [entry.schema_uid] = schema.mtime - 1 }, 10))
                if err then error("wait_schema_mtimes error: " .. tostring(err), 0) end
                assert_equal(mtimes[entry.schema_uid], schema.mtime, "long poll mtime")
                assert((core.get_us_time() - t0) < 5 * 1000000, "long poll with outdated mtime waited")

                -- up to date: responds after the wait time with the unchanged mtimes
                t0 = core.get_us_time()
                mtimes, err = await(blockexchange.api.wait_schema_mtimes({
                    [entry.schema_uid] = schema.mtime, [unknown_uid] = 0 }, 1))
                if err then error("wait_schema_mtimes error: " .. tostring(err), 0) end
                assert_equal(mtimes[entry.schema_uid], schema.mtime, "long poll mtime after timeout")
                assert_equal(mtimes[unknown_uid], nil, "long poll mtime of unknown schema")
                assert((core.get_us_time() - t0) >= 1000000, "long poll did not wait")

                -- worker: a remote change is pulled within seconds (the interval poll isn't due)
                sync.set_autopull_longpoll(true)
                sync.set_autopull(entry, "safe")
                -- let the first background check (triggered by enabling) finish
                await(sync.autopull_check(entry))
                local waited_poll = 0
                while not sync.is_autopull_longpolling(entry.schema_uid) and waited_poll <= 5 do
                    await(Promise.after(0.2))
                    waited_poll = waited_poll + 0.2
                end
                local longpolling = sync.is_autopull_longpolling(entry.schema_uid)
                local p_longpoll = vector.add(pos1, {x=8, y=0, z=0})
                local t_change = core.get_us_time()
                remote_change(await, token, entry, origin, p_longpoll, "default:glass")
                local waited_longpoll = 0
                while (get_node(p_longpoll).name ~= "default:glass" or sync.get_busy(entry))
                    and waited_longpoll <= 10 do
                    await(Promise.after(0.2))
                    waited_longpoll = waited_longpoll + 0.2
                end
                local pull_delay = (core.get_us_time() - t_change) / 1000000
                sync.set_autopull(entry, nil)
                sync.set_autopull_longpoll(false)

                assert(longpolling, "no long poll request for the synced schema")
                assert_equal(get_node(p_longpoll).name, "default:glass", "remote change not pulled by the long poll")
                core.log("action", "[sync_autopull_spec] long poll pulled the remote change after " ..
                    pull_delay .. " seconds")
            else
                core.log("warning", "[sync_autopull_spec] server without schema mtimes long polling, not tested")
            end

            sync.clear()
        end):next(function()
            callback()
        end):catch(function(e)
            -- errors thrown in a promise handler are swallowed, log them for the test output
            core.log("error", "[sync_autopull_spec] " .. tostring(e))
            error(e, 0)
        end)
    end
})

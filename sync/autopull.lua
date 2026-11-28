---------
-- automatic pulls of synced regions
--
-- entry.autopull:
--   nil       disabled
--   "safe"    remote changes are applied if they don't conflict with local changes, on conflicts the auto-pull
--             pauses (entry.autopull_state = "conflict") until a manual pull or push resolved them
--   "mirror"  remote changes are applied, nodes changed on both sides take the remote version
--
-- the worker checks at most one entry per second (round-robin) and every entry at most once per
-- blockexchange.autopull_interval seconds, the check itself is a single request if nothing changed remotely.

local sync = blockexchange.sync

local interval = tonumber(core.settings:get("blockexchange.autopull_interval")) or 60

local modes = { safe = true, mirror = true }

-- entry.id -> os.time() of the last check
local last_check = {}
-- entry.id -> { failures = <consecutive failures>, next_attempt = <os.time()> }
local backoff = {}
-- entry.id -> promise of the running check
local running = {}

local function get_label(entry)
	return "'" .. (entry.schema_name or entry.schema_uid) .. "' (" .. entry.id .. ")"
end

local function notify(entry, msg)
	if entry.playername and core.get_player_by_name(entry.playername) then
		core.chat_send_player(entry.playername, "[blockexchange] " .. msg)
	end
end

--- returns true if the mode is a valid auto-pull mode
function sync.is_autopull_mode(mode)
	return modes[mode] == true
end

--- returns true if the entry is currently pulled automatically (enabled and not paused)
function sync.is_autopull_active(entry)
	return modes[entry.autopull] == true and entry.state == "ok" and not entry.autopull_state
end

--- sets the auto-pull mode of the entry and resumes a paused auto-pull
-- @param entry the sync entry
-- @param mode "safe", "mirror" or nil to disable
function sync.set_autopull(entry, mode)
	assert(mode == nil or modes[mode], "invalid autopull mode: " .. tostring(mode))
	entry.autopull = mode
	entry.autopull_state = nil
	entry.autopull_info = nil
	last_check[entry.id] = nil
	backoff[entry.id] = nil
	sync.save()
end

local function pause(entry, state, info)
	entry.autopull_state = state
	entry.autopull_info = info
	sync.save()
	blockexchange.log("action", "auto-pull of sync entry " .. entry.id .. " paused: " .. info)
	notify(entry, "Auto-pull of " .. get_label(entry) .. " paused: " .. info ..
		", use '/bx_sync pull [mine|theirs] " .. entry.id .. "' to resolve")
end

-- returns true if the entry still exists and is pulled automatically
local function still_active(entry)
	return sync.get(entry.id) == entry and sync.is_autopull_active(entry)
end

local function check(entry)
	return Promise.async(function(await)
		local newer, err = await(blockexchange.api.count_next_schemapart_by_mtime(entry.schema_uid,
			entry.pulled_mtime))
		if err then
			error("error checking for remote changes: " .. err, 0)
		elseif not newer or newer == 0 then
			return { status = "up_to_date" }
		end

		local plan
		plan, err = await(sync.fetch(entry))
		if err then
			error(err, 0)
		end

		if not still_active(entry) then
			-- disabled or paused while fetching
			return { status = "skipped" }
		elseif sync.get_busy(entry) then
			-- a push or manual pull started meanwhile, retry on the next tick
			last_check[entry.id] = nil
			return { status = "skipped" }
		end

		local policy = "theirs"
		if entry.autopull == "safe" then
			local analysis = sync.analyze(plan)
			if analysis.conflicts > 0 then
				pause(entry, "conflict", analysis.conflicts .. " conflicting nodes in " ..
					analysis.conflict_parts .. " parts")
				return { status = "paused", analysis = analysis }
			end
			-- no conflicts: "mine" only applies to conflicts caused by edits after the analysis
			policy = "mine"
		end

		local stats
		stats, err = await(sync.apply(nil, plan, policy))
		if err then
			error(err, 0)
		end

		if stats.remote_nodes > 0 then
			blockexchange.log("action", "auto-pulled sync entry " .. entry.id .. ": " ..
				stats.remote_nodes .. " nodes in " .. stats.parts .. " parts")
			notify(entry, "Auto-pulled " .. stats.remote_nodes .. " changed nodes into " .. get_label(entry))
		end
		return { status = "applied", stats = stats }
	end)
end

--- checks the entry for remote changes and applies them according to its auto-pull mode
-- concurrent calls for the same entry return the running check
-- @param entry the sync entry
-- @return a promise resolving with { status = "up_to_date" | "applied" | "paused" | "skipped",
--  stats = <sync.apply() stats if applied>, analysis = <sync.analyze() result if paused> }
function sync.autopull_check(entry)
	if running[entry.id] then
		return running[entry.id]
	end
	if not sync.is_autopull_active(entry) then
		return Promise.resolve({ status = "skipped" })
	end

	last_check[entry.id] = os.time()
	local promise = check(entry):next(function(result)
		backoff[entry.id] = nil
		return result
	end, function(err)
		local failures = (backoff[entry.id] and backoff[entry.id].failures or 0) + 1
		-- 30s, 60s, 120s ... max 10 minutes
		local delay = math.min(30 * 2 ^ (failures - 1), 600)
		backoff[entry.id] = { failures = failures, next_attempt = os.time() + delay }
		blockexchange.log("error", "auto-pull failed for sync entry: " .. entry.id ..
			" reason: " .. tostring(err) .. ", retrying in at least " .. delay .. " seconds")
		return Promise.rejected(err)
	end)

	running[entry.id] = promise
	promise:finally(function()
		running[entry.id] = nil
	end)
	return promise
end

local function is_due(entry, now)
	if not sync.is_autopull_active(entry) or running[entry.id] or sync.get_busy(entry) then
		return false
	end
	local b = backoff[entry.id]
	if b and b.next_attempt > now then
		return false
	end
	local last = last_check[entry.id]
	return not last or now - last >= interval
end

local function worker()
	local now = os.time()
	for _, entry in ipairs(sync.list_sorted()) do
		if is_due(entry, now) then
			-- one check per tick, errors are logged and backed off in sync.autopull_check()
			sync.autopull_check(entry):catch(function() end)
			break
		end
	end
	core.after(1, worker)
end

core.after(1, worker)

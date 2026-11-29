---------
-- automatic pulls of synced regions
--
-- entry.autopull:
--   nil       disabled
--   "safe"    remote changes are applied if they don't conflict with local changes, on conflicts the auto-pull
--             pauses (entry.autopull_state = "conflict") until a manual pull or push resolved them
--   "mirror"  remote changes are applied, nodes changed on both sides take the remote version
--
-- polling: every entry is checked at most once per blockexchange.autopull_interval seconds.
-- with api version 1.3 and up the due entries are polled with a single request (schema mtimes batch),
-- only entries with remote changes are checked individually. older servers get one request per entry.
-- the individual checks run one per second.
--
-- long polling (api version 1.5 and up, blockexchange.autopull_longpoll): additionally a single request waits on
-- the server for changes of all the schemas with active auto-pull, entries with remote changes are checked right
-- away. the interval polling stays as fallback (errors, unsupported server, entries added while a request waits).

local sync = blockexchange.sync

local interval = tonumber(core.settings:get("blockexchange.autopull_interval")) or 60

local modes = { safe = true, mirror = true }

-- entry.id -> os.time() of the last check
local last_check = {}
-- entry.id -> { failures = <consecutive failures>, next_attempt = <os.time()> }
local backoff = {}
-- entry.id -> { promise = <promise of the running check>, quiet = <true to skip the chat notifications> }
local running = {}
-- entry.id -> { changed = <true if the poll found remote changes, false if not known> }, checked one per tick
local pending = {}
-- true while a poll round is running
local polling = false

local function get_label(entry)
	return "'" .. (entry.schema_name or entry.schema_uid) .. "' (" .. entry.id .. ")"
end

-- sends a chat message to the player of the entry, unless the caller of the check reports the result itself
local function notify(run, entry, msg)
	if not run.quiet and entry.playername and core.get_player_by_name(entry.playername) then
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
	pending[entry.id] = nil
	sync.save()
end

local function pause(run, entry, state, info)
	entry.autopull_state = state
	entry.autopull_info = info
	sync.save()
	blockexchange.log("action", "auto-pull of sync entry " .. entry.id .. " paused: " .. info)
	notify(run, entry, "Auto-pull of " .. get_label(entry) .. " paused: " .. info ..
		", use '/bx_sync pull [mine|theirs] " .. entry.id .. "' to resolve")
end

-- returns true if the entry still exists and is pulled automatically
local function still_active(entry)
	return sync.get(entry.id) == entry and sync.is_autopull_active(entry)
end

local function check(run, entry, changed)
	return Promise.async(function(await)
		local err
		if not changed then
			local newer
			newer, err = await(blockexchange.api.count_next_schemapart_by_mtime(entry.schema_uid,
				entry.pulled_mtime))
			if err then
				error("error checking for remote changes: " .. err, 0)
			elseif not newer or newer == 0 then
				return { status = "up_to_date" }
			end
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
				pause(run, entry, "conflict", analysis.conflicts .. " conflicting nodes in " ..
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
			notify(run, entry, "Auto-pulled " .. stats.remote_nodes .. " changed nodes into " .. get_label(entry))
		end
		return { status = "applied", stats = stats }
	end)
end

--- checks the entry for remote changes and applies them according to its auto-pull mode
-- concurrent calls for the same entry return the running check
-- @param entry the sync entry
-- @param[opt] opts table with the optional fields:
--  changed (true if the remote schema is known to be newer, skips the request to count the changes)
--  quiet (true if the caller reports the result itself: no chat notification to the player of the entry,
--   also applies to an already running check)
-- @return a promise resolving with { status = "up_to_date" | "applied" | "paused" | "skipped",
--  stats = <sync.apply() stats if applied>, analysis = <sync.analyze() result if paused> }
function sync.autopull_check(entry, opts)
	opts = opts or {}
	local run = running[entry.id]
	if run then
		run.quiet = run.quiet or opts.quiet == true
		return run.promise
	end
	if not sync.is_autopull_active(entry) then
		return Promise.resolve({ status = "skipped" })
	end

	last_check[entry.id] = os.time()
	pending[entry.id] = nil
	run = { quiet = opts.quiet == true }
	local promise = check(run, entry, opts.changed):next(function(result)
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

	run.promise = promise
	running[entry.id] = run
	promise:finally(function()
		running[entry.id] = nil
	end)
	return promise
end

local function is_idle(entry)
	return sync.is_autopull_active(entry) and not running[entry.id] and not sync.get_busy(entry)
end

local function is_due(entry, now)
	if not is_idle(entry) or pending[entry.id] then
		return false
	end
	local b = backoff[entry.id]
	if b and b.next_attempt > now then
		return false
	end
	local last = last_check[entry.id]
	return not last or now - last >= interval
end

-- polls the mtimes of the entries with as few requests as possible, entries with remote changes
-- (or an unknown schema, the individual check reports the error) are queued for an individual check
local function poll_batch(entries)
	return Promise.async(function(await)
		local max = blockexchange.api.max_schema_mtimes
		local uids, seen = {}, {}
		for _, entry in ipairs(entries) do
			if not seen[entry.schema_uid] then
				seen[entry.schema_uid] = true
				table.insert(uids, entry.schema_uid)
			end
		end

		local mtimes = {}
		for i = 1, #uids, max do
			local result, err = await(blockexchange.api.get_schema_mtimes({ unpack(uids, i, math.min(#uids, i + max - 1)) }))
			if err then
				error(err, 0)
			end
			for uid, mtime in pairs(result) do
				mtimes[uid] = mtime
			end
		end

		for _, entry in ipairs(entries) do
			local mtime = mtimes[entry.schema_uid]
			if not mtime or mtime > entry.pulled_mtime then
				pending[entry.id] = { changed = mtime ~= nil }
			end
		end
	end)
end

-- starts a poll round for the due entries
local function poll(now)
	local due = {}
	for _, entry in ipairs(sync.list_sorted()) do
		if is_due(entry, now) then
			table.insert(due, entry)
			last_check[entry.id] = now
		end
	end
	if #due == 0 then
		return
	end

	polling = true
	blockexchange.api.supports_schema_mtimes():next(function(supported)
		if supported then
			return poll_batch(due)
		end
		-- older server: one request per entry
		for _, entry in ipairs(due) do
			pending[entry.id] = { changed = false }
		end
	end):catch(function(err)
		-- the entries are polled again after the interval
		blockexchange.log("error", "auto-pull poll failed for " .. #due .. " sync entries: " .. tostring(err))
	end):finally(function()
		polling = false
	end)
end

-- runs the check of one pending entry
local function check_pending()
	for _, entry in ipairs(sync.list_sorted()) do
		local p = pending[entry.id]
		if p and is_idle(entry) then
			-- errors are logged and backed off in sync.autopull_check()
			sync.autopull_check(entry, { changed = p.changed }):catch(function() end)
			return
		end
	end
	-- drop entries that are gone, disabled or paused meanwhile
	for id in pairs(pending) do
		local entry = sync.get(id)
		if not entry or not sync.is_autopull_active(entry) then
			pending[id] = nil
		end
	end
end

-- max seconds a long poll request waits on the server
local longpoll_wait = 25

local longpoll = {
	enabled = core.settings:get_bool("blockexchange.autopull_longpoll", true),
	-- incremented for every request and on disable: responses of older requests are ignored
	generation = 0,
	-- uid set of the running request, nil if none
	uids = nil,
	-- uid -> last schema mtime reported by the server
	seen = {},
	-- consecutive failures
	failures = 0,
	-- os.time() before which no request is started (backoff, unsupported server)
	next_attempt = 0
}

-- returns the schemas with active auto-pull: uid -> lowest pulled_mtime of their entries
local function get_longpoll_uids()
	local uids = {}
	for _, entry in ipairs(sync.list_sorted()) do
		if sync.is_autopull_active(entry) then
			local mtime = uids[entry.schema_uid]
			uids[entry.schema_uid] = mtime and math.min(mtime, entry.pulled_mtime) or entry.pulled_mtime
		end
	end
	return uids
end

-- queues the entries of the changed schemas for an individual check, returns true if a schema changed
local function on_longpoll_result(known, mtimes)
	local changed = false
	for uid, known_mtime in pairs(known) do
		local mtime = mtimes[uid]
		longpoll.seen[uid] = mtime or 0
		if (mtime or 0) ~= known_mtime then
			changed = true
			for _, entry in ipairs(sync.list_sorted()) do
				if entry.schema_uid == uid and sync.is_autopull_active(entry) and not pending[entry.id] and
					(not mtime or mtime > entry.pulled_mtime) then
					-- unknown (deleted) schema: the individual check reports the error
					pending[entry.id] = { changed = mtime ~= nil }
				end
			end
		end
	end
	return changed
end

-- starts a long poll request unless a running one covers all the schemas with active auto-pull
local function longpoll_tick(now)
	if not longpoll.enabled or longpoll.next_attempt > now then
		return
	end

	local uids = get_longpoll_uids()
	local count, covered = 0, true
	for uid in pairs(uids) do
		count = count + 1
		if not (longpoll.uids and longpoll.uids[uid]) then
			covered = false
		end
	end
	if count == 0 or covered then
		return
	end
	if count > blockexchange.api.max_schema_mtimes then
		-- too many schemas for a single request, interval polling only
		longpoll.next_attempt = now + 300
		return
	end

	-- the mtimes reported last, the pulled mtime for new schemas (changes since the last pull respond right away)
	local known = {}
	for uid, pulled_mtime in pairs(uids) do
		known[uid] = longpoll.seen[uid] or pulled_mtime
	end

	-- a running request with fewer schemas is replaced, its response is ignored
	longpoll.generation = longpoll.generation + 1
	local generation = longpoll.generation
	longpoll.uids = uids
	local start = core.get_us_time()

	blockexchange.api.supports_schema_mtimes_wait():next(function(supported)
		if supported then
			return blockexchange.api.wait_schema_mtimes(known, longpoll_wait)
		end
		return false
	end):next(function(mtimes)
		if generation ~= longpoll.generation then
			return
		end
		longpoll.uids = nil
		if not mtimes then
			-- unsupported server, checked again after the cached version check expired
			longpoll.next_attempt = os.time() + 300
			return
		end
		longpoll.failures = 0
		if on_longpoll_result(known, mtimes) then
			check_pending()
		elseif core.get_us_time() - start < longpoll_wait / 2 * 1000000 then
			-- no change and no wait: the server didn't hold the request (too many waiters or shutdown)
			longpoll.next_attempt = os.time() + 10
		end
	end):catch(function(err)
		if generation ~= longpoll.generation then
			return
		end
		longpoll.uids = nil
		longpoll.failures = longpoll.failures + 1
		-- 1s, 2s, 4s ... max 60s, with jitter
		local delay = math.min(2 ^ (longpoll.failures - 1), 60) + math.random(0, 2)
		longpoll.next_attempt = os.time() + delay
		blockexchange.log("error", "auto-pull long poll failed: " .. tostring(err) ..
			", retrying in " .. delay .. " seconds")
	end)
end

--- enables or disables the long polling of the auto-pull (default: setting blockexchange.autopull_longpoll)
-- a running request is abandoned (its response is ignored)
function sync.set_autopull_longpoll(enabled)
	longpoll.enabled = enabled == true
	longpoll.generation = longpoll.generation + 1
	longpoll.uids = nil
	longpoll.failures = 0
	longpoll.next_attempt = 0
end

--- returns true if a long poll request is running for the schema
function sync.is_autopull_longpolling(schema_uid)
	return longpoll.uids ~= nil and longpoll.uids[schema_uid] ~= nil
end

local function worker()
	check_pending()
	local now = os.time()
	if not polling then
		poll(now)
	end
	longpoll_tick(now)
	core.after(1, worker)
end

core.after(1, worker)

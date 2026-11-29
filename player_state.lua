---------
-- player state: position, look direction, hotbar slot, inventory and area markers of a player,
-- relative to a schematic origin. Saved periodically to the server and restored on the next provisioning
-- (the "Edit Online" client of the server starts with a fresh world every time, see provision.lua)
--
-- state structure (json):
-- {
--   "position": { "x": 1.5, "y": 2, "z": 3 },          (optional, relative to the origin)
--   "yaw": 1.57, "pitch": -0.2,                          (radians)
--   "wield_index": 1,                                    (1-based hotbar slot)
--   "inventory": { "main": ["default:stone 99", ""] },   (item strings, "" for empty slots)
--   "worldedit": { "pos1": {...}, "pos2": {...} },       (optional, area markers relative to the origin)
--   "meta": { "skybox:skybox": "dark" }                  (optional, player meta of other mods, api version 1.7)
-- }

-- computed lists, not restorable
local excluded_lists = {
	craftpreview = true,
	craftresult = true
}

-- limits of the server
local max_lists = 16
local max_list_size = 256
local list_name_pattern = "^[a-z0-9_]+$"
-- extra room around the schematic for positions, in addition to the largest schematic dimension
local position_margin = 64
local max_meta_keys = 64
local max_meta_key_length = 64
local max_meta_value = 8 * 1024
local meta_key_pattern = "^[%w_:%.%-]+$"

local function is_meta_key(key)
	return type(key) == "string" and #key <= max_meta_key_length and key:match(meta_key_pattern) ~= nil
end

local function round(v, factor)
	return math.floor(v * factor + 0.5) / factor
end

local function clamp(v, min, max)
	return math.min(math.max(v, min), max)
end

local function round_pos(pos)
	return { x = round(pos.x, 100), y = round(pos.y, 100), z = round(pos.z, 100) }
end

-- box of the allowed positions (relative to the origin) for a schematic of the given size, nil: unlimited
local function position_bounds(size)
	if not size then
		return
	end
	local margin = math.max(size.x, size.y, size.z) + position_margin - 1
	return vector.new(-margin, -margin, -margin), vector.add(size, margin)
end

local function is_inside(pos, min, max)
	return not min or (
		pos.x >= min.x and pos.y >= min.y and pos.z >= min.z and
		pos.x <= max.x and pos.y <= max.y and pos.z <= max.z
	)
end

--- returns the current state of the player
-- @param player the player object
-- @param origin the schematic origin, positions are relative to it
-- @param[opt] size the schematic size: the position is clamped to the area around it, markers outside are left out
-- @return the state as table (see the structure above)
function blockexchange.get_player_state(player, origin, size)
	local playername = player:get_player_name()
	local min, max = position_bounds(size)

	local pos = vector.subtract(player:get_pos(), origin)
	if min then
		pos = vector.new(clamp(pos.x, min.x, max.x), clamp(pos.y, min.y, max.y), clamp(pos.z, min.z, max.z))
	end

	local state = {
		position = round_pos(pos),
		yaw = clamp(round(player:get_look_horizontal(), 1000), -2 * math.pi, 2 * math.pi),
		pitch = clamp(round(player:get_look_vertical(), 1000), -math.pi, math.pi),
		wield_index = player:get_wield_index(),
		inventory = {}
	}

	local list_count = 0
	local names = {}
	for name in pairs(player:get_inventory():get_lists()) do
		table.insert(names, name)
	end
	table.sort(names)
	local inv = player:get_inventory()
	for _, name in ipairs(names) do
		local size_ = inv:get_size(name)
		if not excluded_lists[name] and name:match(list_name_pattern) and #name <= 32 and
			size_ > 0 and size_ <= max_list_size and list_count < max_lists then

			local items = {}
			for i, stack in ipairs(inv:get_list(name)) do
				items[i] = stack:to_string()
			end
			state.inventory[name] = items
			list_count = list_count + 1
		end
	end

	if list_count == 0 then
		-- an empty table would be written as json array
		state.inventory = nil
	end

	local markers = {}
	for index, key in ipairs({ "pos1", "pos2" }) do
		local marker = blockexchange.get_pos(index, playername)
		if marker then
			marker = vector.subtract(marker, origin)
			if is_inside(marker, min, max) then
				markers[key] = round_pos(marker)
			end
		end
	end
	if next(markers) then
		state.worldedit = markers
	end

	-- player meta of other mods (settings like "skybox:skybox"), within the limits of the server
	local fields = player:get_meta():to_table().fields
	local keys = {}
	for key, value in pairs(fields) do
		if is_meta_key(key) and #value <= max_meta_value then
			table.insert(keys, key)
		end
	end
	table.sort(keys)
	if #keys > 0 then
		state.meta = {}
		for i = 1, math.min(#keys, max_meta_keys) do
			state.meta[keys[i]] = fields[keys[i]]
		end
	end

	return state
end

--- restores saved player meta, invalid entries are skipped
-- @param player the player object
-- @param meta table with key -> string value (the "meta" part of the state)
function blockexchange.apply_player_meta(player, meta)
	if type(meta) ~= "table" then
		return
	end
	local player_meta = player:get_meta()
	for key, value in pairs(meta) do
		if is_meta_key(key) and type(value) == "string" then
			player_meta:set_string(key, value)
		end
	end
end

local function is_pos(v)
	return type(v) == "table" and type(v.x) == "number" and type(v.y) == "number" and type(v.z) == "number"
end

--- restores a saved state, invalid or unknown parts are skipped
-- @param player the player object
-- @param state the saved state (see blockexchange.get_player_state)
-- @param origin the schematic origin, positions are relative to it
function blockexchange.apply_player_state(player, state, origin)
	if type(state) ~= "table" then
		return
	end
	local playername = player:get_player_name()

	blockexchange.apply_player_meta(player, state.meta)

	if is_pos(state.position) then
		player:set_pos(vector.add(origin, state.position))
		if type(state.yaw) == "number" then
			player:set_look_horizontal(state.yaw)
		end
		if type(state.pitch) == "number" then
			player:set_look_vertical(state.pitch)
		end
	end

	if type(state.wield_index) == "number" and state.wield_index > 0 and player.set_wield_index then
		player:set_wield_index(state.wield_index)
	end

	if type(state.inventory) == "table" then
		local inv = player:get_inventory()
		for name, items in pairs(state.inventory) do
			local size = type(name) == "string" and not excluded_lists[name] and inv:get_size(name) or 0
			-- only existing lists, the size is defined by the game
			if size > 0 and type(items) == "table" then
				local list = {}
				for i = 1, size do
					local item = items[i]
					list[i] = type(item) == "string" and ItemStack(item) or ItemStack("")
				end
				inv:set_list(name, list)
			end
		end
	end

	if type(state.worldedit) == "table" then
		for index, key in ipairs({ "pos1", "pos2" }) do
			if is_pos(state.worldedit[key]) then
				blockexchange.set_pos(index, playername, vector.add(origin, state.worldedit[key]))
			end
		end
	end
end

-- playername -> active tracker
local trackers = {}

-- default interval between the change checks in seconds
local default_interval = tonumber(core.settings:get("blockexchange.player_state_interval")) or 20

--- saves the state of the player to the server periodically if it changed
-- @param playername the player to track
-- @param opts table with schema_uid, token (owner of the schema), origin, size (optional, see get_player_state)
--  and interval (optional, seconds)
-- @return the tracker with save(force) (a promise resolving with true if saved) and stop()
function blockexchange.track_player_state(playername, opts)
	if trackers[playername] then
		trackers[playername]:stop()
	end

	local interval = opts.interval or default_interval
	local tracker = {}
	-- last saved state (json), saves are skipped if unchanged
	local last_saved
	-- running save request
	local pending
	local stopped = false

	function tracker.save(force)
		if pending then
			-- one request at a time
			return pending
		end
		local player = core.get_player_by_name(playername)
		if not player then
			return Promise.resolve(false)
		end
		local state = blockexchange.get_player_state(player, opts.origin, opts.size)
		local json = core.write_json(state)
		if not force and json == last_saved then
			return Promise.resolve(false)
		end

		pending = blockexchange.api.set_player_state(opts.token, opts.schema_uid, state):next(function()
			last_saved = json
			return true
		end):finally(function()
			pending = nil
		end)
		return pending
	end

	function tracker.stop()
		stopped = true
		if trackers[playername] == tracker then
			trackers[playername] = nil
		end
	end

	local function loop()
		if stopped then
			return
		end
		tracker.save():catch(function(err)
			blockexchange.log("warning", "saving the player state of '" .. playername .. "' failed: " .. tostring(err))
		end):finally(function()
			core.after(interval, loop)
		end)
	end
	core.after(interval, loop)

	trackers[playername] = tracker
	return tracker
end

--- returns the active tracker of the player, nil if the state isn't tracked
function blockexchange.get_player_state_tracker(playername)
	return trackers[playername]
end

-- last chance to save, the request may not complete if the game exits right away
local function save_and_stop(playername)
	local tracker = trackers[playername]
	if tracker then
		tracker.stop()
		tracker.save():catch(function(err)
			blockexchange.log("warning", "saving the player state of '" .. playername .. "' failed: " .. tostring(err))
		end)
	end
end

core.register_on_leaveplayer(function(player)
	save_and_stop(player:get_player_name())
end)

core.register_on_shutdown(function()
	for playername in pairs(trackers) do
		save_and_stop(playername)
	end
end)

core.register_chatcommand("bx_save_state", {
	description = "Saves the position, inventory and player meta now, restored on the next start of the online editor",
	func = function(name)
		local tracker = trackers[name]
		if not tracker then
			return false, "the player state isn't tracked in this world"
		end
		tracker.save(true):next(function()
			core.chat_send_player(name, "[blockexchange] position and inventory saved")
		end):catch(function(err)
			core.chat_send_player(name, "[blockexchange] saving failed: " .. tostring(err))
		end)
		return true
	end
})

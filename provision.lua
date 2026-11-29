---------
-- schematic provisioning
-- downloads the schematic configured in "<worldpath>/bx_provision.json"
-- on the first player join
--
-- file structure:
-- {
--   "schema_uid": "a681b2e3-f44a-47e5-b862-5c4714709040",
--   "position": { "x": 0, "y": 0, "z": 0 },
--   "username": "myuser",          (optional, login with an access token)
--   "access_token": "abcdef",      (optional, login with an access token)
--   "token": "<jwt>",              (optional, raw jwt token)
--   "mode": "emerge",              (optional, "emerge" (default) or "mapgen")
--   "save_player_state": true,     (optional, saves the position, inventory and player meta to the server periodically,
--                                    needs authentication and the "emerge" mode, see player_state.lua)
--   "player": { ... }              (optional, player state restored after the provisioning)
-- }
--
-- modes:
-- * "emerge": places the whole schematic on the first player join, emerging each chunk right before placing it
-- * "mapgen": places the schematic chunk by chunk while the map generates (read-only, see provision_mapgen.lua),
--   the position has to be aligned to the mapgen chunks
--
-- "emerge" mode registers the area as synced region with safe auto-pull (remote changes are merged automatically
-- as long as they don't conflict with local changes), read-only without authentication.
-- if authentication is provided the schematic is placed in read/write mode:
-- the player gets logged in and the synced region gets autosave enabled

-- resolves the jwt token from the auth options, returns nil if no authentication is configured
local function resolve_token(await, opts)
	if opts.token then
		return opts.token
	elseif opts.username and opts.access_token then
		local token, err = await(blockexchange.api.get_token(opts.username, opts.access_token))
		if err then
			error("login failed: " .. err, 0)
		end
		return token
	end
end

--- downloads the schematic, emerges the target area chunk by chunk before placing it
-- @param playername the player to use for the job
-- @param schema_uid the uid of the remote schematic
-- @param origin the lower position to place the schematic at
-- @param[opt] opts authentication options: token (raw jwt) or username and access_token,
--  if provided the player gets logged in and the synced region gets autosave enabled (read/write mode)
-- @return a promise that resolves with { total_parts = number, sync_id = string, schema = table }
function blockexchange.provision(playername, schema_uid, origin, opts)
	opts = opts or {}
	-- list of {pos1, pos2} of placed schemaparts in download order
	local placed_parts = {}

	return Promise.async(function(await)
		local schema, err = await(blockexchange.api.get_schema_by_uid(schema_uid))
		if err then
			error("error fetching schema: " .. err, 0)
		elseif not schema then
			error("schema not found: '" .. schema_uid .. "'", 0)
		end

		-- authentication (optional)
		local claims
		local token = resolve_token(await, opts)
		if token then
			local valid
			valid, err = await(blockexchange.api.get_claims(token))
			if err then
				error("token check failed: " .. err, 0)
			elseif not valid then
				error("invalid or expired token", 0)
			end

			claims = blockexchange.parse_token(token)
			if claims.user_uid ~= schema.user_uid then
				error("user '" .. claims.username .. "' is not the owner of schema '" .. schema_uid .. "'", 0)
			end

			-- log the player in
			local player_settings = blockexchange.get_player_settings(playername)
			player_settings.token = token
			blockexchange.set_player_settings(playername, player_settings)
		end

		local pos2 = blockexchange.get_schema_pos2(origin, schema)

		-- downloaded schemaparts, stored as baseline in read/write mode
		local raw_parts = {}
		local _
		_, err = await(blockexchange.load_by_uid(playername, origin, schema_uid, {
			-- generate each chunk right before placing it, mapgen would overwrite the placed parts otherwise
			emerge = true,
			on_schemapart = function(part_pos1, part_pos2)
				table.insert(placed_parts, { part_pos1, part_pos2 })
			end,
			on_schemapart_raw = function(schemapart)
				table.insert(raw_parts, schemapart)
			end
		}))
		if err then
			error("load error: " .. err, 0)
		end

		-- replace previously synced regions and register the new one (read/write if authenticated)
		for _, entry in ipairs(blockexchange.sync.get_in_area(origin, pos2)) do
			blockexchange.sync.remove(entry.id)
		end
		local entry = blockexchange.sync.create({
			schema = schema,
			owner = claims and claims.username,
			pos1 = origin,
			pos2 = pos2,
			playername = playername,
			autosave = claims ~= nil,
			-- keep up with remote changes (auto-pull needs the http api)
			autopull = blockexchange.is_online and "safe" or nil,
			-- schema fetched before the download, changes during the download get pulled later
			pulled_mtime = schema.mtime
		})
		for _, schemapart in ipairs(raw_parts) do
			blockexchange.sync.set_baseline(entry, schemapart)
		end

		return {
			total_parts = #placed_parts,
			sync_id = entry.id,
			schema = schema
		}
	end)
end

-- configuration file

local config_path = core.get_worldpath() .. "/bx_provision.json"
local file = io.open(config_path, "r")
if not file then
	return
end
local config = core.parse_json(file:read("*a"))
file:close()

if type(config) ~= "table" or type(config.schema_uid) ~= "string" or config.schema_uid == "" then
	error("[blockexchange] invalid config in '" .. config_path .. "': schema_uid missing", 0)
end

local position = config.position
if type(position) ~= "table" or
	type(position.x) ~= "number" or type(position.y) ~= "number" or type(position.z) ~= "number" then
	error("[blockexchange] invalid config in '" .. config_path .. "': position missing", 0)
end

for _, key in ipairs({ "username", "access_token", "token" }) do
	if config[key] ~= nil and type(config[key]) ~= "string" then
		error("[blockexchange] invalid config in '" .. config_path .. "': " .. key .. " has to be a string", 0)
	end
end
if (config.username == nil) ~= (config.access_token == nil) then
	error("[blockexchange] invalid config in '" .. config_path .. "': username and access_token are both required", 0)
end

if config.save_player_state ~= nil and type(config.save_player_state) ~= "boolean" then
	error("[blockexchange] invalid config in '" .. config_path .. "': save_player_state has to be a boolean", 0)
end
-- a broken saved state must not prevent the provisioning
local player_state = config.player
if player_state ~= nil and type(player_state) ~= "table" then
	blockexchange.log("warning", "ignoring the invalid player state in '" .. config_path .. "'")
	player_state = nil
end

local mode = config.mode or "emerge"
if mode ~= "emerge" and mode ~= "mapgen" then
	error("[blockexchange] invalid config in '" .. config_path .. "': mode has to be \"emerge\" or \"mapgen\"", 0)
end

local schema_uid = config.schema_uid
local auth_opts = {
	token = config.token,
	username = config.username,
	access_token = config.access_token
}
local origin = vector.round(vector.new(position.x, position.y, position.z))

if mode == "mapgen" then
	if config.token or config.username or config.save_player_state then
		error("[blockexchange] invalid config in '" .. config_path .. "': the mapgen mode is read-only, " ..
			"remove the authentication options and save_player_state", 0)
	end

	local provisioner, err = blockexchange.provision_mapgen(schema_uid, origin)
	if not provisioner then
		error("[blockexchange] invalid config in '" .. config_path .. "': " .. err, 0)
	end

	core.after(0, function()
		provisioner:start():next(function()
			return provisioner:prefetch()
		end):next(function(count)
			blockexchange.log("action", "mapgen provisioning of schematic '" .. schema_uid ..
				"' ready, downloaded " .. count .. " chunks")
		end):catch(function(e)
			blockexchange.log("error", "mapgen provisioning of schematic '" .. schema_uid .. "' failed: " .. tostring(e))
		end)
	end)
	return
end
local storage_key = "provisioned_schematic"
-- provisioning state: uid and position, re-provision if one of them changes
local storage_value = schema_uid .. "@" .. core.pos_to_string(origin)
local in_progress = false

local function schema_size(schema)
	return { x = schema.size_x, y = schema.size_y, z = schema.size_z }
end

-- saves the player state periodically (read/write mode with save_player_state only)
local function track_player_state(playername, schema)
	local token = blockexchange.get_player_settings(playername).token
	if not config.save_player_state or not token then
		return
	end
	blockexchange.track_player_state(playername, {
		schema_uid = schema_uid,
		token = token,
		origin = origin,
		size = schema_size(schema)
	})
end

local function is_provisioned()
	return blockexchange.mod_storage:get_string(storage_key) == storage_value
end

-- restores the saved player meta ahead of all other join callbacks on a fresh provisioning:
-- mods read their settings (like "skybox:skybox") on join, the rest of the state follows after the provisioning
if player_state and player_state.meta then
	local meta_restored = false
	table.insert(core.registered_on_joinplayers, 1, function(player)
		if meta_restored or is_provisioned() then
			return
		end
		meta_restored = true
		blockexchange.apply_player_meta(player, player_state.meta)
	end)
end

core.register_on_joinplayer(function(player)
	local playername = player:get_player_name()
	if in_progress then
		return
	end
	if is_provisioned() then
		-- already provisioned (persistent world): keep the current state, only track it
		if config.save_player_state then
			blockexchange.api.get_schema_by_uid(schema_uid):next(function(schema)
				if schema and core.get_player_by_name(playername) then
					track_player_state(playername, schema)
				end
			end):catch(function(e)
				blockexchange.log("warning", "player state not tracked, fetching the schema failed: " .. tostring(e))
			end)
		end
		return
	end

	in_progress = true
	blockexchange.provision(playername, schema_uid, origin, auth_opts):next(function(result)
		blockexchange.mod_storage:set_string(storage_key, storage_value)
		blockexchange.log("action", "provisioned schematic '" .. schema_uid .. "' with " .. result.total_parts .. " parts")
		core.chat_send_player(playername, "[blockexchange] provisioned schematic with " .. result.total_parts .. " parts")

		local p = core.get_player_by_name(playername)
		if p then
			-- restore the saved state first, the tracking would overwrite it with the spawn position otherwise
			blockexchange.apply_player_state(p, player_state, origin)
			track_player_state(playername, result.schema)
		end
	end):catch(function(e)
		blockexchange.log("error", "provisioning of schematic '" .. schema_uid .. "' failed: " .. tostring(e))
		core.chat_send_player(playername, "[blockexchange] provisioning failed: " .. tostring(e))
	end):finally(function()
		in_progress = false
	end)
end)

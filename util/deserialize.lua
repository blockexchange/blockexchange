---------
-- deserialization functions

local string_byte, math_floor, hash_node_position = string.byte, math.floor, core.hash_node_position
local table_insert = table.insert

local placeholder_id = core.get_content_id("placeholder:placeholder")

-- local nodename->id cache
local local_nodename_to_id_mapping = {} -- name -> id
local next_unknown_nodeid = -1
local unknown_nodes_id_to_name_mapping = {}

-- deserialization callbacks
local deserialization_callbacks = {} -- nodeid -> fn()
function blockexchange.register_node_deserialize_callback(node_id, fn)
	deserialization_callbacks[node_id] = fn
end

-- lbm lookup: nodeid -> list of lbm definitions
-- used to trigger the lbm actions on freshly placed nodes (the engine doesn't run them on voxelmanip writes)
local lbms_by_node_id = {}

core.register_on_mods_loaded(function()
	for _, lbm in ipairs(core.registered_lbms) do
		local nodenames = lbm.nodenames
		if type(nodenames) == "string" then
			nodenames = { nodenames }
		end

		local node_ids = {} -- set of matching node ids
		for _, nodename in ipairs(nodenames or {}) do
			if nodename:sub(1, 6) == "group:" then
				local group = nodename:sub(7)
				for name in pairs(core.registered_nodes) do
					if core.get_item_group(name, group) > 0 then
						node_ids[core.get_content_id(name)] = true
					end
				end
			elseif core.registered_nodes[nodename] then
				node_ids[core.get_content_id(nodename)] = true
			end
		end

		for node_id in pairs(node_ids) do
			local list = lbms_by_node_id[node_id]
			if not list then
				list = {}
				lbms_by_node_id[node_id] = list
			end
			table_insert(list, lbm)
		end
	end
end)

--- writes the nodes of a schemapart into the data arrays of a voxelmanip
-- the returned function has to be called after the voxelmanip is written to the map
-- (it places the metadata, placeholders and node timers, runs the deserialization callbacks
-- and triggers the lbm actions of the placed nodes)
-- @param area the VoxelArea of the voxelmanip
-- @param node_data the node id array of the voxelmanip (get_data())
-- @param node_param1 the param1 array of the voxelmanip (get_light_data())
-- @param node_param2 the param2 array of the voxelmanip (get_param2_data())
-- @param pos1 the start pos
-- @param pos2 the end pos
-- @param data the nodeid/param1/param2 data
-- @param metadata the schemapart metadata
-- @return the function to call after writing the voxelmanip
-- @return a table with the placed node names as keys
function blockexchange.deserialize_part_into(area, node_data, node_param1, node_param2, pos1, pos2, data, metadata)

	local callbacks = {} -- list of {pos, node_id}
	local lbm_targets = {} -- list of {pos, node_id}

	local mapblock = {
		node_ids = {},
		param1 = {},
		param2 = {}
	}
	local data_length = math_floor(#data / 4)
	for i=1,data_length do
		-- 1, 3, 5 ... 8191
		local node_id_offset = (i * 2) - 1
		local node_id = (string_byte(data, node_id_offset) * 256) +
		string_byte(data, node_id_offset+1) - 32768

		local param1 = string_byte(data, (data_length * 2) + i)
		local param2 = string_byte(data, (data_length * 3) + i)

		table_insert(mapblock.node_ids, node_id)
		table_insert(mapblock.param1, param1)
		table_insert(mapblock.param2, param2)
	end

	local foreign_nodeid_to_name_mapping = {} -- id -> name
	for k, v in pairs(metadata.node_mapping) do
		foreign_nodeid_to_name_mapping[v] = k
	end

	local node_names = {}

	for i, node_id in ipairs(mapblock.node_ids) do
		local node_name = foreign_nodeid_to_name_mapping[node_id]
		node_names[node_name] = true

		local local_node_id = local_nodename_to_id_mapping[node_name]
		if not local_node_id then
			if core.registered_nodes[node_name] then
				-- node is locally available
				local_node_id = core.get_content_id(node_name)
			else
				-- node is not available here, give out negative nodeids
				local_node_id = next_unknown_nodeid
				unknown_nodes_id_to_name_mapping[local_node_id] = node_name
				next_unknown_nodeid = next_unknown_nodeid - 1
			end
			local_nodename_to_id_mapping[node_name] = local_node_id

		end

		mapblock.node_ids[i] = local_node_id
	end

	local placeholder_pos_hashes = {}

	local j = 1
	for x=pos1.x,pos2.x do
	for y=pos1.y,pos2.y do
	for z=pos1.z,pos2.z do
		local i = area:index(x,y,z)
		local node_id = mapblock.node_ids[j]
		if node_id < 0 then
			-- unknown node, set placeholder
			node_data[i] = placeholder_id
			-- mark node for later
			local hash = hash_node_position({x=x, y=y, z=z})
			placeholder_pos_hashes[hash] = node_id
		else
			-- known node
			node_data[i] = node_id
			if deserialization_callbacks[node_id] then
				-- register callback for this node
				local pos = { x=x, y=y, z=z }
				table.insert(callbacks, { pos=pos, node_id=node_id })
			end
			if lbms_by_node_id[node_id] then
				-- register lbm trigger for this node
				table.insert(lbm_targets, { pos={ x=x, y=y, z=z }, node_id=node_id })
			end
		end

		-- place param1 and param2 regardless of known/unknown node
		node_param1[i] = mapblock.param1[j]
		node_param2[i] = mapblock.param2[j]
		j = j + 1
	end
	end
	end

	local function finish()
		-- deserialize metadata
		if metadata.metadata and metadata.metadata.meta then
			for pos_str, md in pairs(metadata.metadata.meta) do
				local relative_pos = core.string_to_pos(pos_str)
				local absolute_pos = vector.add(pos1, relative_pos)
				local hash = core.hash_node_position(absolute_pos)
				local unknown_node_id = placeholder_pos_hashes[hash]
				if unknown_node_id then
					-- extract node name
					local node_name = unknown_nodes_id_to_name_mapping[unknown_node_id]
					-- populate proper placeholder node with metadata
					placeholder.populate(absolute_pos, {name=node_name}, md)
					-- remove from placeholder hashes
					placeholder_pos_hashes[hash] = nil
				else
					-- plain metadata of a known node
					core.get_meta(absolute_pos):from_table(md)
				end
			end
		end

		-- go over all non-replaced unknown nodes
		for hash, nodeid in pairs(placeholder_pos_hashes) do
			local node_name = unknown_nodes_id_to_name_mapping[nodeid]
			local pos = core.get_position_from_hash(hash)
			placeholder.populate(pos, {name=node_name})
		end

		-- deserialize node timers
		if metadata.metadata and metadata.metadata.timers then
			for pos_str, timer_data in pairs(metadata.metadata.timers) do
				local relative_pos = core.string_to_pos(pos_str)
				local absolute_pos = vector.add(pos1, relative_pos)
				core.get_node_timer(absolute_pos):set(timer_data.timeout, timer_data.elapsed)
			end
		end

		-- run deserialization callbacks
		for _, cb in ipairs(callbacks) do
			local fn = deserialization_callbacks[cb.node_id]
			if type(fn) == "function" then
				fn(cb.pos)
			end
		end

		-- trigger the lbm actions, grouped by lbm
		local lbm_positions = {} -- lbm -> list of pos
		local lbm_order = {}
		for _, target in ipairs(lbm_targets) do
			for _, lbm in ipairs(lbms_by_node_id[target.node_id]) do
				local list = lbm_positions[lbm]
				if not list then
					list = {}
					lbm_positions[lbm] = list
					table_insert(lbm_order, lbm)
				end
				table_insert(list, target.pos)
			end
		end
		for _, lbm in ipairs(lbm_order) do
			local positions = lbm_positions[lbm]
			if type(lbm.bulk_action) == "function" then
				lbm.bulk_action(positions, 0)
			elseif type(lbm.action) == "function" then
				for _, pos in ipairs(positions) do
					-- fetch the node freshly, previous actions may have changed it
					lbm.action(pos, core.get_node(pos), 0)
				end
			end
		end
	end

	return finish, node_names
end

--- place the meta and metadata to the world at the given positions
-- @param pos1 the start pos
-- @param pos2 the end pos
-- @param data the nodeid/param1/param2 data
-- @param metadata the schemapart metadata
-- @param update_light update the lighting (default: true)
-- @return a table with the placed node names as keys
function blockexchange.deserialize_part(pos1, pos2, data, metadata, update_light)
	local manip = core.get_voxel_manip()
	local e1, e2 = manip:read_from_map(pos1, pos2)
	local area = VoxelArea:new({MinEdge=e1, MaxEdge=e2})

	local node_data = manip:get_data()
	local node_param1 = manip:get_light_data()
	local node_param2 = manip:get_param2_data()

	local finish, node_names = blockexchange.deserialize_part_into(area, node_data, node_param1, node_param2,
		pos1, pos2, data, metadata)

	manip:set_data(node_data)
	manip:set_light_data(node_param1)
	manip:set_param2_data(node_param2)
	manip:write_to_map(update_light)

	finish()
	return node_names
end

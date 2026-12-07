-- lbm actions are triggered on schematic placement

core.register_node("blockexchange:lbm_test_node", { groups = { not_in_creative_inventory = 1 } })
core.register_node("blockexchange:lbm_test_group_node", { groups = { bx_lbm_test = 1, not_in_creative_inventory = 1 } })

local action_calls = {} -- list of { pos, node }
core.register_lbm({
    label = "blockexchange lbm test",
    name = "blockexchange:lbm_test",
    nodenames = { "blockexchange:lbm_test_node" },
    run_at_every_load = false,
    action = function(pos, node)
        table.insert(action_calls, { pos = pos, node = node })
    end
})

local bulk_calls = {} -- list of pos lists
core.register_lbm({
    label = "blockexchange lbm group test",
    name = "blockexchange:lbm_group_test",
    nodenames = "group:bx_lbm_test",
    run_at_every_load = true,
    bulk_action = function(pos_list)
        table.insert(bulk_calls, pos_list)
    end
})

-- 2x2x2, away from the other test areas: the leftover test nodes would end up in their schematics
local pos1 = {x=700,y=0,z=0}
local pos2 = vector.add(pos1, 1)

mtt.emerge_area(pos1, pos2)

mtt.register("lbm actions on placement", Promise.asyncify(function(await)
    -- start with a clean area
    for x=pos1.x,pos2.x do
    for y=pos1.y,pos2.y do
    for z=pos1.z,pos2.z do
        core.set_node({x=x,y=y,z=z}, {name="air"})
    end
    end
    end

    local data = blockexchange.serialize_part(pos1, pos2)

    -- index 1 = pos1, index 2 = pos1 + z
    local node_id = core.get_content_id("blockexchange:lbm_test_node")
    local group_node_id = core.get_content_id("blockexchange:lbm_test_group_node")
    data.node_ids[1] = node_id
    data.node_ids[2] = group_node_id
    data.node_mapping["blockexchange:lbm_test_node"] = node_id
    data.node_mapping["blockexchange:lbm_test_group_node"] = group_node_id

    local compressed_data = await(blockexchange.compress_data(data))
    local compressed_metadata = await(blockexchange.compress_metadata(data))
    local data2 = core.decompress(compressed_data, "deflate")
    local metadata2 = core.parse_json(core.decompress(compressed_metadata, "deflate"))

    action_calls = {}
    bulk_calls = {}
    blockexchange.deserialize_part(pos1, pos2, data2, metadata2)

    assert(#action_calls == 1, "action called once")
    assert(vector.equals(action_calls[1].pos, pos1), "action pos")
    assert(action_calls[1].node.name == "blockexchange:lbm_test_node", "action node")

    assert(#bulk_calls == 1, "bulk_action called once")
    assert(#bulk_calls[1] == 1, "bulk_action with one pos")
    assert(vector.equals(bulk_calls[1][1], vector.add(pos1, {x=0,y=0,z=1})), "bulk_action pos")
end))

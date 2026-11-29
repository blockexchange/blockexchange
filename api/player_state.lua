---------
-- player state api calls (position and inventory in the "Edit Online" client of the server)

local http, url = ...

--- stores the player state of the user in the schematic, replaces the previous one
-- @param token the token in string format (owner of the schema or admin)
-- @param schema_uid the uid of the schematic
-- @param state the player state (see blockexchange.get_player_state)
-- @return a promise resolving with true
function blockexchange.api.set_player_state(token, schema_uid, state)
  return Promise.http(http, url .. "/api/schema/" .. schema_uid .. "/wasm/state", {
    method = "PUT",
    data = state,
    headers = {
      "Authorization: " .. token
    }
  }):next(function(res)
    if res.code == 200 then
      return true
    end
    -- error responses of the server: { "message": "..." }
    return res.json():next(function(body)
      local msg = "unexpected http code: " .. res.code
      if type(body) == "table" and type(body.message) == "string" then
        msg = msg .. " (" .. body.message .. ")"
      end
      return Promise.rejected(msg)
    end)
  end)
end

--- returns the stored player state of the user in the schematic
-- @param token the token in string format (owner of the schema or admin)
-- @param schema_uid the uid of the schematic
-- @return a promise resolving with the state, nil if there is none
function blockexchange.api.get_player_state(token, schema_uid)
  return Promise.json(http, url .. "/api/schema/" .. schema_uid .. "/wasm/state", {
    headers = {
      "Authorization: " .. token
    }
  }):next(function(res)
    return res and res.state
  end)
end

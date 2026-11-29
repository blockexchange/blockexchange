---------
-- schema api calls

local http, url = ...

--- creates a new schema
-- @param token the token in string format
-- @param create_schema the new schema as table
-- @return a promise with the result
function blockexchange.api.create_schema(token, create_schema)
  return Promise.json(http, url .. "/api/schema", {
    method = "POST",
    data = create_schema,
    headers = {
      "Authorization: " .. token
    }
  })
end

--- updates the stats of an existing schema
-- @param token the token in string format
-- @param schema_uid the schema_uid to update
-- @return a promise with the result
function blockexchange.api.update_schema_stats(token, schema_uid)
  return Promise.http(http, url .. "/api/schema/" .. schema_uid .. "/update", {
    method = "POST",
    data = { done = true },
    timeout = 120,
    headers = {
      "Authorization: " .. token
    }
  }):next(function(res)
    if res.code == 200 or res.code == 204 then
      return true
    else
      return Promise.rejected("unexpected http code: " .. res.code)
    end
  end)
end

--- returns the mtimes of multiple schemas (the mtime of the latest schemapart change)
-- needs api version 1.3 (see blockexchange.api.supports_schema_mtimes)
-- @param uids list of schema uids, at most blockexchange.api.max_schema_mtimes
-- @return a promise resolving with a table uid -> mtime, unknown uids are missing
blockexchange.api.max_schema_mtimes = 1000
function blockexchange.api.get_schema_mtimes(uids)
  assert(#uids > 0 and #uids <= blockexchange.api.max_schema_mtimes, "invalid number of uids: " .. #uids)
  return Promise.json(http, url .. "/api/schema/mtimes", {
    method = "POST",
    data = uids
  }):next(function(mtimes)
    return mtimes or {}
  end)
end

--- waits for a change of the schema mtimes (long polling)
-- needs api version 1.5 (see blockexchange.api.supports_schema_mtimes_wait)
-- the server responds right away if a known mtime is outdated, otherwise on the next change of one of the
-- schemas or after the wait time (with the unchanged mtimes)
-- @param known table uid -> mtime known by the client (0 for an unknown schema),
--  at most blockexchange.api.max_schema_mtimes uids
-- @param wait the max time to wait in seconds (the server caps it at 30)
-- @return a promise resolving with a table uid -> mtime, unknown uids are missing
function blockexchange.api.wait_schema_mtimes(known, wait)
  return Promise.json(http, url .. "/api/schema/mtimes?wait=" .. wait, {
    method = "POST",
    data = known,
    -- the request is held by the server for up to the wait time
    timeout = wait + 15
  }):next(function(mtimes)
    return mtimes or {}
  end)
end

--- search for a schema by uid
-- @param schema_uid the schema_uid
-- @return a promise with the result
function blockexchange.api.get_schema_by_uid(schema_uid, download)
  local schema_url = url .. "/api/schema/" .. schema_uid
  if download then
    -- increment download counter
    schema_url = schema_url .. "?download=true"
  end

  return Promise.json(http, schema_url)
end

--- searches complete schemas
-- @param query search fields, for example: user_name, schema_name, schema_uid, user_uid, limit
-- @return a promise with the list of results: { schema = {...}, username = "...", mods = {...} }
function blockexchange.api.search_schemas(query)
  local data = table.copy(query)
  data.complete = true
  return Promise.json(http, url .. "/api/search/schema", {
    method = "POST",
    data = data
  }):next(function(result)
    return result or {}
  end)
end

--- search for a schema by username and schemaname
-- @param user_name the username
-- @param schema_name the name of the schema
-- @param download true/false to count as additional download in the stats
-- @return a promise with the result
function blockexchange.api.get_schema_by_name(user_name, schema_name, download)
  return Promise.async(function(await)
    local search_result, err = await(Promise.json(http, url .. "/api/search/schema", {
      method = "POST",
      data = {
        user_name = user_name,
        schema_name = schema_name,
        complete = true
      }
    }))

    if err then
      error("search failed: " .. err, 0)
    end

    if not search_result or #search_result == 0 then
      -- no results, resolve with nil-promise
      return nil
    else
      -- download schematic
      return await(blockexchange.api.get_schema_by_uid(search_result[1].schema.uid, download))
    end
  end)
end

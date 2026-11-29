---------
-- info api calls

local http, url = ...

--- returns the blockexchange info data (version, etc)
-- @return a promise with the result (fields: api_version_major, api_version_minor, name, owner)
function blockexchange.api.get_info()
  return Promise.json(http, url .. "/api/info")
end


-- returns a cached (5 minutes) function that checks for api version 1.<minor> and up
-- errors resolve with false (the feature is not used)
local function supports_minor_version(minor, feature)
  return Promise.cache(300, function()
    return blockexchange.api.get_info():next(function(info)
      return info.api_version_major == 1 and (info.api_version_minor or 0) >= minor
    end):catch(function(err)
      core.log("warning", "[blockexchange] api version check failed, not using " .. feature .. ": " .. dump(err))
      return false
    end)
  end)
end

--- checks if the server supports schemapart chunks with 5x5x5 parts (api version 1.2 and up)
-- @return a promise resolving with true or false (sequential download)
blockexchange.api.supports_chunks = supports_minor_version(2, "chunked downloads")

--- checks if the server supports the schema mtimes batch (api version 1.3 and up)
-- @return a promise resolving with true or false (one request per schema)
blockexchange.api.supports_schema_mtimes = supports_minor_version(3, "the schema mtimes batch")

--- checks if the server supports long polling of the schema mtimes (api version 1.5 and up)
-- @return a promise resolving with true or false (interval polling only)
blockexchange.api.supports_schema_mtimes_wait = supports_minor_version(5, "schema mtimes long polling")

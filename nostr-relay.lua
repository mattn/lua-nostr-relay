local copas = require 'copas'
local socket = require 'socket'
local url = require 'socket.url'
local cjson = require 'cjson'
local pgsql = require 'pgsql'
local handshake = require 'websocket.handshake'
local sync = require 'websocket.sync'
local schnorr = require 'nostr_schnorr'
local log = require 'log'

log.usecolor = false

-- Load secrets from environment variables
local database_url = os.getenv('DATABASE_URL') or error('Environment variable DATABASE_URL is required')

-- NIP-13: minimum proof of work (leading zero bits of the event id), 0 disables it.
local min_pow_difficulty = math.floor(tonumber(os.getenv('MIN_POW_DIFFICULTY') or '') or 0)

-- Add a libpq connection parameter unless the URL already sets it.
local function add_conninfo_param(key, value)
    if database_url:find(key .. '=', 1, true) then
        return
    end
    if database_url:find('^postgres') then
        database_url = database_url .. (database_url:find('?', 1, true) and '&' or '?') .. key .. '=' .. value
    else
        database_url = database_url .. ' ' .. key .. '=' .. value
    end
end

-- A connection attempt blocks the whole copas loop, so bound it, and let TCP
-- keepalives detect a peer that went away while a query is waiting.
add_conninfo_param('connect_timeout', '3')
add_conninfo_param('keepalives', '1')
add_conninfo_param('keepalives_idle', '30')
add_conninfo_param('keepalives_interval', '10')
add_conninfo_param('keepalives_count', '3')

-- The server aborts statements running longer than this, and the relay gives
-- up waiting for a reply a little later (e.g. when the server is frozen).
local statement_timeout = '10s'
local query_timeout = 15

-- Connect to PostgreSQL. pgsql.connectdb returns a connection object even
-- when connecting fails, so the status has to be checked explicitly.
local function connect()
    local c = pgsql.connectdb(database_url)
    if c and c:status() == pgsql.CONNECTION_OK then
        c:exec("SET statement_timeout = '" .. statement_timeout .. "'")
        return c
    end
    log.warn(string.format('Failed to connect to PostgreSQL: %s', c and c:errorMessage() or 'unknown error'))
    return nil
end

-- PostgreSQL may still be starting up, so wait for it with a backoff.
log.info('Connecting to PostgreSQL...')
local con = connect()
local delay = 1
while not con do
    socket.sleep(delay)
    delay = math.min(delay * 2, 5)
    con = connect()
end
log.info('PostgreSQL connected.')

-- Ensure connection is active, reconnect if needed. Returns false when the
-- database is unreachable so the caller can report the error to the client.
-- While it is down, reconnecting is attempted at most once every few seconds
-- so that requests don't each stall the loop on a connection attempt.
local reconnect_interval = 5
local last_failed_reconnect = nil
local function ensure_connection()
    if con and con:status() == pgsql.CONNECTION_OK then
        return true
    end
    if last_failed_reconnect and socket.gettime() - last_failed_reconnect < reconnect_interval then
        return false
    end
    log.warn('Reconnecting to PostgreSQL...')
    con = connect()
    if not con then
        last_failed_reconnect = socket.gettime()
        return false
    end
    last_failed_reconnect = nil
    log.info('PostgreSQL reconnected.')
    return true
end

-- Send a statement without blocking the copas loop and wait for its result
-- until the deadline. On timeout the connection is dropped, since it may still
-- be busy with the statement, and the next call reconnects.
local function query_with_deadline(deadline, sql, ...)
    if not con:sendQueryParams(sql, ...) then
        return nil
    end
    local res
    while true do
        if not con:consumeInput() then
            return nil
        end
        if not con:isBusy() then
            local r = con:getResult()
            if r == nil then
                return res
            end
            res = r
        elseif socket.gettime() > deadline then
            con:finish()
            con = nil
            return nil, 'query timed out'
        else
            copas.sleep(0.01)
        end
    end
end

-- Queries yield to other clients while they wait, so the single connection is
-- handed to one statement at a time.
local con_in_use = false

-- Run a parameterized statement and return its result only if it succeeded,
-- otherwise nil and an error message. libpq only notices a dropped connection
-- (e.g. a PostgreSQL restart) when a query fails on it, so such a query is
-- retried once on a fresh connection.
local function exec_params_locked(deadline, sql, ...)
    for attempt = 1, 2 do
        if not ensure_connection() then
            return nil, 'no connection to the database'
        end
        local res, timeout_err = query_with_deadline(deadline, sql, ...)
        if timeout_err then
            log.warn('Gave up waiting for PostgreSQL, dropping the connection')
            return nil, timeout_err
        end
        local status = res and res:status()
        if status == pgsql.PGRES_TUPLES_OK or status == pgsql.PGRES_COMMAND_OK then
            return res
        end
        local errmsg = res and res:errorMessage() or con:errorMessage()
        if attempt == 2 or con:status() == pgsql.CONNECTION_OK then
            return nil, errmsg
        end
        log.warn(string.format('Lost connection to PostgreSQL: %s', errmsg or 'unknown error'))
    end
end

local function exec_params(sql, ...)
    local deadline = socket.gettime() + query_timeout
    while con_in_use do
        if socket.gettime() > deadline then
            return nil, 'database is busy'
        end
        copas.sleep(0.01)
    end
    con_in_use = true
    local ok, res, errmsg = pcall(exec_params_locked, deadline, sql, ...)
    con_in_use = false
    if not ok then
        return nil, res
    end
    return res, errmsg
end

-- Prepare schema
log.info('Preparing database schema...')
local schema = con:exec([[
CREATE OR REPLACE FUNCTION tags_to_tagvalues(jsonb) RETURNS text[]
    AS 'SELECT array_agg(t->>1) FROM (SELECT jsonb_array_elements($1) AS t)s WHERE length(t->>0) = 1;'
    LANGUAGE SQL
    IMMUTABLE
    RETURNS NULL ON NULL INPUT;

CREATE TABLE IF NOT EXISTS event (
  id text NOT NULL,
  pubkey text NOT NULL,
  created_at integer NOT NULL,
  kind integer NOT NULL,
  tags jsonb NOT NULL,
  content text NOT NULL,
  sig text NOT NULL,
  tagvalues text[] GENERATED ALWAYS AS (tags_to_tagvalues(tags)) STORED
);

CREATE UNIQUE INDEX IF NOT EXISTS ididx ON event USING btree (id text_pattern_ops);
CREATE INDEX IF NOT EXISTS pubkeyprefix ON event USING btree (pubkey text_pattern_ops);
CREATE INDEX IF NOT EXISTS timeidx ON event (created_at DESC);
CREATE INDEX IF NOT EXISTS kindidx ON event (kind);
CREATE INDEX IF NOT EXISTS kindtimeidx ON event(kind,created_at DESC);
CREATE INDEX IF NOT EXISTS arbitrarytagvalues ON event USING gin (tagvalues);

-- NIP-50: accelerate substring search (ILIKE '%...%') on content. A pg_trgm
-- trigram GIN index avoids a sequential scan even with a leading wildcard.
-- Terms shorter than 3 characters produce no trigrams and still fall back to
-- a scan.
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE INDEX IF NOT EXISTS contenttrgmidx ON event USING gin (content gin_trgm_ops);
]])
if not schema or schema:status() ~= pgsql.PGRES_COMMAND_OK then
    error('Failed to prepare database schema: ' .. (schema and schema:errorMessage() or con:errorMessage() or 'unknown error'))
end
log.info('Database schema prepared.')

----------------------------------------------------------------
-- JSON encoder
----------------------------------------------------------------
local function to_json(value)
    -- NIP-01 canonical escaping: only '"', '\\' and control characters
    -- are escaped; everything else (including '/' and UTF-8) is emitted raw.
    local escapes = {
        ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
        ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
    }
    local function escape_str(s)
        local result = s:gsub('[%c"\\]', function(c)
            if c == '\127' then return c end
            return escapes[c] or string.format('\\u%04x', c:byte())
        end)
        return '"' .. result .. '"'
    end

    local function serialize(t)
        local tp = type(t)
        if tp == 'string' then
            return escape_str(t)
        elseif tp == 'number' then
            -- Integers must not carry a decimal point or exponent ("1.0" on
            -- Lua 5.3+ when cjson decodes them as floats, "1e+15" on 5.2).
            if t == math.floor(t) and math.abs(t) < 2^53 then
                return string.format('%d', t)
            end
            return tostring(t)
        elseif tp == 'boolean' then
            return tostring(t)
        elseif tp == 'nil' then
            return 'null'
        elseif tp == 'table' then
            local is_array = true
            local max_idx = 0
            for k,_ in pairs(t) do
                if type(k) ~= 'number' or k < 1 or math.floor(k) ~= k then
                    is_array = false
                else
                    max_idx = math.max(max_idx, k)
                end
            end
            if is_array then
                for i=1,max_idx do
                    if t[i] == nil then
                        is_array = false
                        break
                    end
                end
            end

            local parts = {}
            if is_array then
                for i=1,max_idx do
                    parts[#parts+1] = serialize(t[i])
                end
                return '[' .. table.concat(parts, ',') .. ']'
            else
                for k,v in pairs(t) do
                    local key = type(k)=='string' and escape_str(k) or serialize(k)
                    parts[#parts+1] = key .. ':' .. serialize(v)
                end
                return '{' .. table.concat(parts, ',') .. '}'
            end
        else
            log.error(string.format('JSON serialization failed for type: %s', tp))
            error('invalid value: ' .. tp)
        end
    end
    return serialize(value)
end

----------------------------------------------------------------
-- Subscribers table
----------------------------------------------------------------
local subscribers = {}
local client_auth = {}

----------------------------------------------------------------
-- NIP-50 search
----------------------------------------------------------------
-- Split a search string into whitespace separated words. An event matches
-- when every word occurs in its content, which is also how the live
-- broadcast path below matches, so stored and streamed results agree.
local function search_words(search)
    if type(search) ~= 'string' then return nil end
    local words = {}
    for word in search:gmatch('%S+') do
        words[#words+1] = word
    end
    if #words == 0 then return nil end
    return words
end

-- Escape the LIKE wildcards so a search for '%' cannot match everything.
local function escape_like(word)
    return (word:gsub('[\\%%_]', '\\%0'))
end

----------------------------------------------------------------
-- SQL builder for REQ filter
----------------------------------------------------------------
-- NIP-40: SQL condition that is true for events whose expiration has
-- passed. `$%d` is the current unix time. The @> check lets events without
-- an expiration tag skip the subquery.
local EXPIRED_SQL = [==[(tags @> '[["expiration"]]' AND EXISTS (SELECT 1 FROM jsonb_array_elements(tags) tag WHERE tag->>0 = 'expiration' AND CASE WHEN tag->>1 ~ '^[0-9]{1,18}$' THEN (tag->>1)::bigint END <= $%d))]==]

local function build_filter_query(filters, count_only, authenticated_pubkeys)
    local where = {}
    local params = {}
    local idx = 1

    -- NIP-40: never return expired events
    table.insert(where, 'NOT ' .. string.format(EXPIRED_SQL, idx))
    params[#params+1] = os.time()
    idx = idx + 1

    -- ids
    if filters['ids'] then
        local list = {}
        for _, id in ipairs(filters['ids']) do
            list[#list+1] = string.format('$%d', idx)
            params[#params+1] = id
            idx = idx + 1
        end
        table.insert(where, 'id = ANY(ARRAY[' .. table.concat(list, ',') .. ']::text[])')
    end

    -- authors
    if filters['authors'] then
        local list = {}
        for _, a in ipairs(filters['authors']) do
            list[#list+1] = string.format('$%d', idx)
            params[#params+1] = a
            idx = idx + 1
        end
        local authors = 'ARRAY[' .. table.concat(list, ',') .. ']::text[]'
        table.insert(where, "(pubkey = ANY(" .. authors .. ") OR EXISTS (SELECT 1 FROM jsonb_array_elements(tags) tag WHERE tag->>0 = 'delegation' AND tag->>1 = ANY(" .. authors .. ')))')
    end

    -- kinds
    if filters['kinds'] then
        local list = {}
        for _, k in ipairs(filters['kinds']) do
            list[#list+1] = string.format('$%d', idx)
            params[#params+1] = k
            idx = idx + 1
        end
        table.insert(where, 'kind = ANY(ARRAY[' .. table.concat(list, ',') .. ']::integer[])')
    end

    -- since
    if filters['since'] then
        table.insert(where, 'created_at >= $' .. idx)
        params[#params+1] = filters['since']
        idx = idx + 1
    end

    -- until
    if filters['until'] then
        table.insert(where, 'created_at <= $' .. idx)
        params[#params+1] = filters['until']
        idx = idx + 1
    end

    -- search (NIP-50)
    for _, word in ipairs(search_words(filters['search']) or {}) do
        table.insert(where, 'content ILIKE $' .. idx)
        params[#params+1] = '%' .. escape_like(word) .. '%'
        idx = idx + 1
    end

    local auth_placeholders = {}
    for pubkey in pairs(authenticated_pubkeys or {}) do
        auth_placeholders[#auth_placeholders+1] = string.format('$%d', idx)
        params[#params+1] = pubkey
        idx = idx + 1
    end
    if #auth_placeholders == 0 then
        table.insert(where, 'kind <> 1059')
    else
        table.insert(where, "(kind <> 1059 OR EXISTS (SELECT 1 FROM jsonb_array_elements(tags) tag WHERE tag->>0 = 'p' AND tag->>1 = ANY(ARRAY[" .. table.concat(auth_placeholders, ',') .. ']::text[])))')
    end

    -- tag filters (#e, #p, etc.): tagvalues && ARRAY[...] narrows via the GIN
    -- index, the EXISTS clause checks the tag name so that #e and #p cannot
    -- match each other's values.
    for key, values in pairs(filters) do
        if type(key) == 'string' and key:sub(1, 1) == '#' and type(values) == 'table' then
            local narrow = {}
            local exact = {}
            for _, v in ipairs(values) do
                narrow[#narrow+1] = string.format('$%d', idx)
                params[#params+1] = v
                idx = idx + 1
            end
            local name_placeholder = string.format('$%d', idx)
            params[#params+1] = key:sub(2)
            idx = idx + 1
            for _, v in ipairs(values) do
                exact[#exact+1] = string.format('$%d', idx)
                params[#params+1] = v
                idx = idx + 1
            end
            table.insert(where, '(tagvalues && ARRAY[' .. table.concat(narrow, ',') ..
                ']::text[] AND EXISTS (SELECT 1 FROM jsonb_array_elements(tags) tag WHERE tag->>0 = ' ..
                name_placeholder .. ' AND tag->>1 = ANY(ARRAY[' .. table.concat(exact, ',') .. ']::text[])))')
        end
    end

    local sql
    if count_only then
        sql = 'SELECT id FROM event'
    else
        sql = 'SELECT id, pubkey, created_at, kind, tags, content, sig FROM event'
    end
    if #where > 0 then
        sql = sql .. ' WHERE ' .. table.concat(where, ' AND ')
    end
    if not count_only then
        sql = sql .. ' ORDER BY created_at DESC'

        if filters['limit'] then
            sql = sql .. ' LIMIT ' .. tonumber(filters['limit'])
        else
            sql = sql .. ' LIMIT 500'
        end
    end

    return sql, params
end

----------------------------------------------------------------
-- Event type classification
----------------------------------------------------------------
local function is_deletion(kind)
    return kind == 5
end

local function is_ephemeral(kind)
    return kind >= 20000 and kind < 30000
end

local function is_replaceable(kind)
    return kind == 0 or kind == 3 or (kind >= 10000 and kind < 20000)
end

local function is_parameterized_replaceable(kind)
    return kind >= 30000 and kind < 40000
end

local function get_d_tag(tags)
    for _, tag in ipairs(tags) do
        if tag[1] == 'd' and tag[2] then
            return tag[2]
        end
    end
    return ''
end

-- NIP-40: the expiration timestamp of an event, or nil when it has none.
-- Malformed values are ignored.
local function get_expiration(tags)
    for _, tag in ipairs(tags or {}) do
        if type(tag) == 'table' and tag[1] == 'expiration' then
            if type(tag[2]) == 'string' and tag[2]:match('^%d+$') and #tag[2] <= 18 then
                return tonumber(tag[2])
            end
            return nil
        end
    end
    return nil
end

----------------------------------------------------------------
-- SHA-256 (pure Lua, used to hash NIP-26 delegation tokens)
----------------------------------------------------------------
local band, bor, bxor, bnot, rshift, lshift
if bit32 then
    -- Lua 5.2
    band, bor, bxor, bnot = bit32.band, bit32.bor, bit32.bxor, bit32.bnot
    rshift, lshift = bit32.rshift, bit32.lshift
else
    -- Lua 5.3+ has native bitwise operators
    local make = assert(load([[
        return function(a, b) return a & b end,
               function(a, b) return a | b end,
               function(a, b) return a ~ b end,
               function(a) return ~a & 0xffffffff end,
               function(a, n) return a >> n end,
               function(a, n) return (a << n) & 0xffffffff end
    ]]))
    band, bor, bxor, bnot, rshift, lshift = make()
end

local function rrotate(x, n)
    return bor(rshift(x, n), lshift(x, 32 - n))
end

local SHA256_K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function sha256(msg)
    local h1, h2, h3, h4 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
    local h5, h6, h7, h8 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19

    -- Pad message: append 0x80, zeros, then 64-bit big-endian bit length
    local len = #msg
    msg = msg .. '\128' .. string.rep('\0', (55 - len) % 64)
    local bits = len * 8
    local lenbytes = ''
    for _ = 1, 8 do
        lenbytes = string.char(bits % 256) .. lenbytes
        bits = math.floor(bits / 256)
    end
    msg = msg .. lenbytes

    for chunk = 1, #msg, 64 do
        local w = {}
        for i = 0, 15 do
            local b1, b2, b3, b4 = msg:byte(chunk + i * 4, chunk + i * 4 + 3)
            w[i + 1] = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
        end
        for i = 17, 64 do
            local s0 = bxor(bxor(rrotate(w[i - 15], 7), rrotate(w[i - 15], 18)), rshift(w[i - 15], 3))
            local s1 = bxor(bxor(rrotate(w[i - 2], 17), rrotate(w[i - 2], 19)), rshift(w[i - 2], 10))
            w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % 0x100000000
        end

        local a, b, c, d, e, f, g, h = h1, h2, h3, h4, h5, h6, h7, h8
        for i = 1, 64 do
            local s1 = bxor(bxor(rrotate(e, 6), rrotate(e, 11)), rrotate(e, 25))
            local ch = bxor(band(e, f), band(bnot(e), g))
            local temp1 = (h + s1 + ch + SHA256_K[i] + w[i]) % 0x100000000
            local s0 = bxor(bxor(rrotate(a, 2), rrotate(a, 13)), rrotate(a, 22))
            local maj = bxor(bxor(band(a, b), band(a, c)), band(b, c))
            local temp2 = (s0 + maj) % 0x100000000
            h = g
            g = f
            f = e
            e = (d + temp1) % 0x100000000
            d = c
            c = b
            b = a
            a = (temp1 + temp2) % 0x100000000
        end

        h1 = (h1 + a) % 0x100000000
        h2 = (h2 + b) % 0x100000000
        h3 = (h3 + c) % 0x100000000
        h4 = (h4 + d) % 0x100000000
        h5 = (h5 + e) % 0x100000000
        h6 = (h6 + f) % 0x100000000
        h7 = (h7 + g) % 0x100000000
        h8 = (h8 + h) % 0x100000000
    end

    return string.format('%08x%08x%08x%08x%08x%08x%08x%08x', h1, h2, h3, h4, h5, h6, h7, h8)
end

----------------------------------------------------------------
-- NIP-13: Proof of work
----------------------------------------------------------------
-- Count the leading zero bits of a hex-encoded event id. Uses only
-- comparisons on nibble values so it works on Lua 5.2 and 5.3+ alike.
local function count_leading_zero_bits(hex)
    local count = 0
    for i = 1, #hex do
        local nibble = tonumber(hex:sub(i, i), 16)
        if not nibble then
            break
        end
        if nibble == 0 then
            count = count + 4
        else
            if nibble <= 1 then
                count = count + 3
            elseif nibble <= 3 then
                count = count + 2
            elseif nibble <= 7 then
                count = count + 1
            end
            break
        end
    end
    return count
end

----------------------------------------------------------------
-- NIP-26: Delegated event signing
----------------------------------------------------------------
local function validate_delegation_conditions(event, conditions)
    local kind_present = false
    local kind_allowed = false
    local created_at_valid = true

    for condition in conditions:gmatch('[^&]+') do
        if condition:sub(1, 5) == 'kind=' then
            kind_present = true
            local allowed_kind = tonumber(condition:sub(6), 10)
            if not allowed_kind then
                return false
            elseif tonumber(event['kind']) == allowed_kind then
                kind_allowed = true
            end
        elseif condition:sub(1, 11) == 'created_at<' then
            local max_time = tonumber(condition:sub(12), 10)
            if not max_time then
                return false
            elseif tonumber(event['created_at']) >= max_time then
                created_at_valid = false
            end
        elseif condition:sub(1, 11) == 'created_at>' then
            local min_time = tonumber(condition:sub(12), 10)
            if not min_time then
                return false
            elseif tonumber(event['created_at']) <= min_time then
                created_at_valid = false
            end
        else
            return false
        end
    end

    return (kind_allowed or not kind_present) and created_at_valid
end

local function delegated_by(event, pubkey)
    for _, tag in ipairs(event['tags'] or {}) do
        if type(tag) == 'table' and tag[1] == 'delegation' and tag[2] == pubkey then
            return true
        end
    end
    return false
end

local function validate_delegation(event)
    local delegation_tag = nil
    for _, tag in ipairs(event['tags']) do
        if type(tag) == 'table' and tag[1] == 'delegation' and #tag >= 4 then
            delegation_tag = tag
            break
        end
    end

    if not delegation_tag then
        return true -- No delegation tag, accept as usual
    end

    if #delegation_tag ~= 4 then
        return false
    end

    local delegator_pubkey = delegation_tag[2]
    local conditions = delegation_tag[3]
    local signature = delegation_tag[4]

    if type(delegator_pubkey) ~= 'string' or type(conditions) ~= 'string' or type(signature) ~= 'string' then
        return false
    end
    if delegator_pubkey == '' or conditions == '' or signature == '' then
        return false
    end
    if #delegator_pubkey ~= 64 or not delegator_pubkey:match('^%x+$') then
        return false
    end

    if not validate_delegation_conditions(event, conditions) then
        return false
    end

    -- The delegation token is a schnorr signature by the delegator over
    -- sha256('nostr:delegation:<delegatee pubkey>:<conditions>')
    local token = string.format('nostr:delegation:%s:%s', event['pubkey'], conditions)
    return schnorr.verify(signature, sha256(token), delegator_pubkey)
end

----------------------------------------------------------------
-- Handle replaceable events
----------------------------------------------------------------
local function handle_replaceable_event(event)
    local kind = tonumber(event['kind'])

    if is_deletion(kind) then
        return true -- Don't store deletion events
    end

    if is_ephemeral(kind) then
        return true -- Don't store ephemeral events
    end

    if is_replaceable(kind) then
        exec_params([[
            DELETE FROM event WHERE pubkey = $1 AND kind = $2 AND created_at < $3
        ]], event['pubkey'], event['kind'], event['created_at'])
    elseif is_parameterized_replaceable(kind) then
        local d_tag = get_d_tag(event['tags'])
        exec_params([[
            DELETE FROM event WHERE pubkey = $1 AND kind = $2 AND $3 = ANY(tagvalues) AND created_at < $4
        ]], event['pubkey'], event['kind'], d_tag, event['created_at'])
    end

    return false -- Store the event
end

----------------------------------------------------------------
-- Broadcast EVENT to all subscribers that match filters
----------------------------------------------------------------
-- Whether a single filter matches the event.
local function filter_matches(filters, event)
    if filters['ids'] then
        local ok = false
        for _,id in ipairs(filters['ids']) do
            if event['id'] == id then ok = true break end
        end
        if not ok then return false end
    end

    if filters['kinds'] then
        local ok = false
        for _,k in ipairs(filters['kinds']) do
            if event['kind'] == k then ok = true break end
        end
        if not ok then return false end
    end

    if filters['authors'] then
        local ok = false
        for _,a in ipairs(filters['authors']) do
            if event['pubkey'] == a or delegated_by(event, a) then ok = true break end
        end
        if not ok then return false end
    end

    if filters['since'] and event['created_at'] < filters['since'] then return false end
    if filters['until'] and event['created_at'] > filters['until'] then return false end

    local words = search_words(filters['search'])
    if words then
        local content = (event['content'] or ''):lower()
        for _, word in ipairs(words) do
            if not content:find(word:lower(), 1, true) then return false end
        end
    end

    -- tag filters (#e, #p, etc.), matching what build_filter_query asks
    -- the database for, so a subscription answers the same before and
    -- after EOSE.
    for key, values in pairs(filters) do
        if type(key) == 'string' and key:sub(1, 1) == '#' and type(values) == 'table' then
            local name = key:sub(2)
            local found = false
            for _, tag in ipairs(event['tags'] or {}) do
                if tag[1] == name then
                    for _, v in ipairs(values) do
                        if tag[2] == v then found = true break end
                    end
                end
                if found then break end
            end
            if not found then return false end
        end
    end

    return true
end

local function broadcast_event(event)
    log.info('Broadcasting EVENT ID: %s, Kind: %d', event['id'], event['kind'])
    for ws, subs in pairs(subscribers) do
        for sub_id, info in pairs(subs) do
            -- NIP-01: the filters of a subscription are OR'd
            local matched = false
            for _, filters in ipairs(info['filters'] or {}) do
                if filter_matches(filters, event) then matched = true break end
            end
            if not matched then goto continue end

            if event['kind'] == 1059 then
                local auth = client_auth[ws] or {}
                local recipient = false
                for _, tag in ipairs(event['tags'] or {}) do
                    if tag[1] == 'p' and auth[tag[2]] then recipient = true break end
                end
                if not recipient then goto continue end
            end

            log.debug('Sending EVENT %s to subscriber %s', event['id'], sub_id)
            ws:send(to_json({'EVENT', sub_id, event}))

            ::continue::
        end
    end
end

----------------------------------------------------------------
-- Main relay handler
----------------------------------------------------------------
local function random_challenge()
    local file = assert(io.open('/dev/urandom', 'rb'))
    local bytes = assert(file:read(32))
    file:close()
    return (bytes:gsub('.', function(c) return string.format('%02x', string.byte(c)) end))
end

local function handle_websocket(ws, client_ip, relay_url)
    client_ip = client_ip or '-'
    subscribers[ws] = {}
    client_auth[ws] = {}
    local challenge = random_challenge()
    log.info(string.format('[%s] Client connected', client_ip))
    ws:send(cjson.encode({'AUTH', challenge}))

    while true do
        local message = ws:receive()
        if not message then
            subscribers[ws] = nil
            client_auth[ws] = nil
            log.info(string.format('[%s] Client disconnected', client_ip))
            return
        end

        log.debug(string.format('[%s] Received raw message: %s', client_ip, message))

        if message == '' or message:match('^%s*$') then
            goto continue
        end

        local ok, payload = pcall(cjson.decode, message)
        if not ok then 
            log.warn(string.format('Failed to decode JSON from message: %s', payload))
            goto continue 
        end
        if type(payload) ~= 'table' then
            log.warn(string.format('[%s] Ignoring non-array JSON message', client_ip))
            goto continue
        end

        local method = payload[1]

        ------------------------------------------------------------
        -- EVENT
        ------------------------------------------------------------
        if method == 'EVENT' then
            local ev = payload[2]
            if type(ev) ~= 'table' then
                goto continue
            end

            -- NIP-01: the event id must be the sha256 of the serialized event.
            local serialized_ok, serialized = pcall(to_json, {0, ev['pubkey'], ev['created_at'], ev['kind'], ev['tags'], ev['content']})
            if not serialized_ok or sha256(serialized) ~= ev['id'] then
                log.warn(string.format('Rejected event %s: id does not match', tostring(ev['id'])))
                ws:send(cjson.encode({'OK', ev['id'] or '', false, 'invalid: event id does not match'}))
                goto continue
            end

            if not schnorr.verify(ev['sig'], ev['id'], ev['pubkey']) then
                log.error(string.format('Invalid event signature %s', ev['sig']))
                ws:send(cjson.encode({'NOTICE', 'Invalid event signature'}))
                goto continue
            end

            -- NIP-26: Reject events with an invalid delegation tag
            if not validate_delegation(ev) then
                log.warn(string.format('Rejected event %s with invalid delegation (NIP-26)', ev['id']))
                ws:send(cjson.encode({'OK', ev['id'], false, 'invalid: delegation verification failed'}))
                goto continue
            end

            -- NIP-13: enforce proof of work when a minimum difficulty is required.
            if min_pow_difficulty > 0 then
                local difficulty = count_leading_zero_bits(tostring(ev['id']))
                if difficulty < min_pow_difficulty then
                    log.warn(string.format('Rejected event %s with insufficient proof of work (NIP-13)', ev['id']))
                    ws:send(cjson.encode({'OK', ev['id'], false,
                        string.format('pow: difficulty %d is less than %d', difficulty, min_pow_difficulty)}))
                    goto continue
                end
            end

            -- NIP-70: protected events require authentication as the author.
            for _, tag in ipairs(ev['tags']) do
                if tag[1] == '-' and not client_auth[ws][ev['pubkey']] then
                    log.warn(string.format('Rejected protected event %s (NIP-70)', ev['id']))
                    ws:send(cjson.encode({'OK', ev['id'], false, 'auth-required: this event may only be published by its author'}))
                    goto continue
                end
            end

            -- NIP-40: an event that has already expired is not accepted.
            local expiration = get_expiration(ev['tags'])
            if expiration and expiration <= os.time() then
                log.warn(string.format('Rejected expired event %s (NIP-40)', ev['id']))
                ws:send(cjson.encode({'OK', ev['id'], false, 'invalid: event has expired'}))
                goto continue
            end

            local kind = tonumber(ev['kind'])
            if kind == 5 then
                -- Handle deletion event (kind 5)
                for _, tag in ipairs(ev['tags']) do
                    if tag[1] == 'e' and tag[2] then
                        local res = exec_params([[
                            SELECT kind, pubkey, tags FROM event WHERE id = $1
                        ]], tag[2])
                        if not res then
                            log.error('Failed to delete event')
                            ws:send(cjson.encode({'OK', ev['id'], false, 'Failed  to delete event'}))
                            goto continue
                        end
                        -- The e tag may point at an event this relay never stored.
                        local row = res:ntuples() > 0 and res[1] or nil
                        if row and tonumber(row.kind) == 1059 then
                            -- NIP-59: only a recipient may delete a gift wrap.
                            -- Anyone else is skipped silently, exactly like an
                            -- unknown id, so the reply does not reveal that it exists.
                            local recipient = false
                            for _, t in ipairs(cjson.decode(row.tags) or {}) do
                                if t[1] == 'p' and t[2] == ev['pubkey'] then recipient = true break end
                            end
                            if recipient then
                                exec_params([[
                                    DELETE FROM event WHERE id = $1
                                ]], tag[2])
                            end
                        elseif row then
                            local stored_tags = cjson.decode(row.tags)
                            if row.pubkey == ev['pubkey'] or delegated_by({tags = stored_tags}, ev['pubkey']) then
                                exec_params([[
                                    DELETE FROM event WHERE id = $1
                                ]], tag[2])
                            end
                        end
                    elseif tag[1] == 'a' and type(tag[2]) == 'string' then
                        -- NIP-09: an a tag deletes every version of the
                        -- replaceable/addressable event up to the deletion's
                        -- created_at, and only the author may delete it.
                        local a_kind, a_pubkey, a_d = tag[2]:match('^(%d+):(%x+):?(.*)$')
                        a_kind = tonumber(a_kind)
                        if a_kind and a_pubkey == ev['pubkey'] then
                            if is_parameterized_replaceable(a_kind) then
                                exec_params([[
                                    DELETE FROM event WHERE kind = $1 AND pubkey = $2 AND created_at <= $3
                                    AND COALESCE((SELECT t->>1 FROM jsonb_array_elements(tags) t WHERE t->>0 = 'd' LIMIT 1), '') = $4
                                ]], a_kind, a_pubkey, ev['created_at'], a_d)
                            elseif is_replaceable(a_kind) then
                                exec_params([[
                                    DELETE FROM event WHERE kind = $1 AND pubkey = $2 AND created_at <= $3
                                ]], a_kind, a_pubkey, ev['created_at'])
                            end
                        end
                    end
                end
            end

            local skip_storage = handle_replaceable_event(ev)

            local result = true
            if not skip_storage then
                result = exec_params([[
                    INSERT INTO event (id, pubkey, created_at, kind, tags, content, sig)
                    VALUES ($1,$2,$3,$4,$5::jsonb,$6,$7)
                    ON CONFLICT (id) DO NOTHING
                ]],
                    ev['id'], ev['pubkey'], ev['created_at'], ev['kind'],
                    to_json(ev['tags']), ev['content'], ev['sig']
                )
            end

            if result then
                ws:send(cjson.encode({'OK', ev['id'], true, ''}))
                broadcast_event(ev)
            else
                log.error(string.format('Failed to store EVENT %s', ev['id']))
                ws:send(cjson.encode({'OK', ev['id'], false, 'failed to insert record'}))
            end

        ------------------------------------------------------------
        -- REQ
        ------------------------------------------------------------
        elseif method == 'REQ' then
            local sub_id = payload[2]
            local filters = {}
            for i = 3, #payload do
                if type(payload[i]) ~= 'table' then
                    ws:send(cjson.encode({'CLOSED', sub_id, 'error: invalid filter'}))
                    goto continue
                end
                filters[#filters+1] = payload[i]
            end

            subscribers[ws][sub_id] = { ['filters'] = filters }

            -- NIP-01: the filters are OR'd and each limit applies to its own
            -- filter, so query them one by one and merge the results.
            local seen = {}
            local events = {}
            for _, filter in ipairs(filters) do
                local sql, params = build_filter_query(filter, false, client_auth[ws])
                local res, errmsg = exec_params(sql, table.unpack(params))
                if not res then
                    log.error(string.format('Failed to query records: %s', errmsg or 'unknown error'))
                    ws:send(cjson.encode({'NOTICE', 'Failed to query records'}))
                    ws:send(cjson.encode({'CLOSED', sub_id, 'Failed to query records'}))
                    goto continue
                end

                for tuple,_ in res:tuples() do
                    if not seen[tuple.id] then
                        seen[tuple.id] = true
                        events[#events+1] = {
                            ['id'] = tuple.id,
                            ['kind'] = tonumber(tuple.kind),
                            ['pubkey'] = tuple.pubkey,
                            ['created_at'] = tonumber(tuple.created_at),
                            ['content'] = tuple.content,
                            ['tags'] = cjson.decode(tuple.tags),
                            ['sig'] = tuple.sig,
                        }
                    end
                end
            end

            table.sort(events, function(a, b) return a['created_at'] > b['created_at'] end)
            for _, ev in ipairs(events) do
                ws:send(to_json({'EVENT', sub_id, ev}))
            end

            ws:send(cjson.encode({'EOSE', sub_id}))

        ------------------------------------------------------------
        -- COUNT
        ------------------------------------------------------------
        elseif method == 'COUNT' then
            local query_id = payload[2]
            local seen = {}
            local count = 0

            if not query_id or #payload < 3 then
                ws:send(cjson.encode({'CLOSED', query_id or '', 'error: invalid COUNT request'}))
                goto continue
            end

            for i = 3, #payload do
                local filter = payload[i]
                if type(filter) ~= 'table' then
                    ws:send(cjson.encode({'CLOSED', query_id, 'error: invalid filter'}))
                    goto continue
                end
                local sql, params = build_filter_query(filter, true, client_auth[ws])
                local res, errmsg = exec_params(sql, table.unpack(params))
                if not res then
                    log.error(string.format('Failed to count records: %s', errmsg or 'unknown error'))
                    ws:send(cjson.encode({'CLOSED', query_id, 'error: could not count records'}))
                    goto continue
                end
                for tuple,_ in res:tuples() do
                    if not seen[tuple.id] then
                        seen[tuple.id] = true
                        count = count + 1
                    end
                end
            end
            ws:send(cjson.encode({'COUNT', query_id, {count = count}}))

        ------------------------------------------------------------
        -- AUTH
        ------------------------------------------------------------
        elseif method == 'AUTH' then
            local ev = payload[2]
            local id = type(ev) == 'table' and (ev['id'] or '') or ''
            local function reject(reason)
                ws:send(cjson.encode({'OK', id, false, 'invalid: ' .. reason}))
            end
            if type(ev) ~= 'table' or ev['kind'] ~= 22242 then
                reject('authentication event must be kind 22242')
                goto continue
            end
            if type(ev['created_at']) ~= 'number' or math.abs(os.time() - ev['created_at']) > 600 then
                reject('authentication event timestamp is out of range')
                goto continue
            end
            local challenge_matches, relay_matches = false, false
            for _, tag in ipairs(ev['tags'] or {}) do
                if tag[1] == 'challenge' and tag[2] == challenge then challenge_matches = true end
                if tag[1] == 'relay' then
                    local actual = tostring(tag[2] or ''):lower():gsub('/+$', '')
                    local expected = tostring(relay_url or ''):lower():gsub('/+$', '')
                    if actual == expected then relay_matches = true end
                end
            end
            if not challenge_matches then reject('authentication challenge does not match') goto continue end
            if not relay_matches then reject('authentication relay does not match') goto continue end
            local serialized = to_json({0, ev['pubkey'], ev['created_at'], ev['kind'], ev['tags'], ev['content']})
            if sha256(serialized) ~= ev['id'] or not schnorr.verify(ev['sig'], ev['id'], ev['pubkey']) then
                reject('authentication signature verification failed')
                goto continue
            end
            client_auth[ws][ev['pubkey']] = true
            ws:send(cjson.encode({'OK', id, true, ''}))

        ------------------------------------------------------------
        -- CLOSE
        ------------------------------------------------------------
        elseif method == 'CLOSE' then
            local sub_id = payload[2]
            if subscribers[ws] then
                subscribers[ws][sub_id] = nil
            end
        end

        ::continue::
    end
end

local function write_http_response(conn, status, headers, body)
    local response = 'HTTP/1.1 ' .. status .. '\r\n'
    for k, v in pairs(headers) do
        response = response .. k .. ': ' .. v .. '\r\n'
    end
    response = response .. 'Content-Length: ' .. (#body or 0) .. '\r\n'
    response = response .. 'Connection: close\r\n'
    response = response .. '\r\n'
    response = response .. (body or '')
    conn:send(response)
end

local function handle_nip11(conn, _)
    log.info('Handling NIP-11 (Relay Information Document) request.')
    local relay_countries = {}
    for country in (os.getenv('RELAY_COUNTRIES') or 'JP'):gmatch('[^,%s]+') do
        relay_countries[#relay_countries + 1] = country
    end
    local relay_info = {
        name = os.getenv('RELAY_NAME') or 'Lua Nostr Relay',
        description = os.getenv('RELAY_DESCRIPTION') or 'A simple Nostr relay powered by Copas/LuaSocket.',
        pubkey = os.getenv('RELAY_PUBKEY') or '',
        contact = os.getenv('RELAY_CONTACT') or '',
        icon = os.getenv('RELAY_ICON') or '',
        supported_nips = {1, 4, 9, 11, 13, 17, 26, 40, 42, 45, 50, 59, 66, 70, 78},
        limitation = {
            min_pow_difficulty = min_pow_difficulty
        },
        relay_countries = relay_countries,
        software = 'lua-nostr-relay',
        version = '0.0.1'
    }
    local relay_url = os.getenv('RELAY_URL')
    if relay_url and relay_url ~= '' then
        relay_info['url'] = relay_url
    end
    local relay_icon = os.getenv('RELAY_ICON')
    if relay_icon and relay_icon ~= '' then
        relay_info['icon'] = relay_icon
    end
    local body = cjson.encode(relay_info)
    local headers = {
        ['Accept'] = 'application/nostr+json',
        ['Access-Control-Allow-Origin'] = '*',
        ['Access-Control-Allow-Headers'] = 'Content-Type, Accept',
        ['Access-Control-Allow-Methods'] = 'GET'
    }
    write_http_response(conn, '200 OK', headers, body)
end

local MIME_TYPES = {
    ['html'] = 'text/html',
    ['css']  = 'text/css',
    ['js']   = 'application/javascript',
    ['json'] = 'application/json',
    ['png']  = 'image/png',
    ['jpg']  = 'image/jpeg',
    ['jpeg'] = 'image/jpeg',
    ['gif']  = 'image/gif',
    ['svg']  = 'image/svg+xml',
    ['ico']  = 'image/x-icon',
}

local function normalize_path(path)
  path = url.unescape(path)
  path = path:gsub('\\', '/')
  path = path:gsub('/+', '/')
  path = path:gsub('/%./', '/')
  while path:find('/%.%./') do
    path = path:gsub('/[^/]+/%.%./', '/')
  end
  path = path:gsub('^%.%./', '')
  path = path:gsub('^/%.%./', '/')
  return path
end


----------------------------------------------------------------
-- handle static files
----------------------------------------------------------------
local function handle_static_file(conn, path)
    log.info(string.format('Serving static file for path: %s', path))
    local filename = path
    if filename == '/' then
        filename = '/index.html'
    end
    local file_path = 'public' .. filename
    local f = io.open(file_path, 'rb')
    if not f then
        log.warn(string.format('404 Not Found for static file: %s', file_path))
        write_http_response(conn, '404 Not Found', {['Content-Type'] = 'text/plain'}, '404 Not Found')
        return
    end

    local content = f:read('*all')
    f:close()

    local ext = string.match(filename, '%.([^%.]+)$')
    local content_type = MIME_TYPES[ext] or 'application/octet-stream'
    log.debug(string.format('Static file found and served: %s (Type: %s)', file_path, content_type))
    write_http_response(conn, '200 OK', {['Content-Type'] = content_type}, content)
end

----------------------------------------------------------------
-- read HTTP headers
----------------------------------------------------------------
local function read_headers(sock)
    local headers = {}
    local line, err = sock:receive('*l')
    if not line or err then
        log.debug(string.format('Failed to receive initial HTTP line: %s', err))
        return nil, nil
    end

    while true do
        local header_line, err2 = sock:receive('*l')
        if not header_line then
            log.debug(string.format('Failed to receive HTTP header line: %s', err2))
            return nil, nil
        end

        if header_line:match('^%s*$') then
            break
        end

        local key, value = header_line:match('^(.-):%s*(.*)$')
        if key and value then
            local lower_key = key:lower()
            if lower_key:match('^sec%-websocket%-') then
                headers[lower_key] = value
            else
                headers[lower_key] = value:lower()
            end
        end
    end

    return headers, line
end

----------------------------------------------------------------
-- Extract the real client IP from proxy headers (e.g. Cloudflare Tunnel /
-- reverse proxy). Falls back to the peer address, or "-" when unknown.
local function extract_forwarded_ip(headers, peer_name)
    for _, name in ipairs({'cf-connecting-ip', 'x-forwarded-for', 'x-real-ip'}) do
        local value = headers and headers[name]
        if value and value ~= '' then
            -- X-Forwarded-For may be a comma separated list; take the first entry.
            return (value:match('^%s*([^,]+)') or value):gsub('%s+$', '')
        end
    end
    return peer_name or '-'
end

-- handle HTTP connection. called per clients
----------------------------------------------------------------
local function handle_connection(sock)
    local peer_name = tostring(sock:getpeername())
    log.info(string.format('New incoming connection from %s', peer_name))

    local conn = copas.wrap(sock)
    local headers, request_line = read_headers(conn)
    if not headers then
        log.warn(string.format('Connection %s closed early (no headers).', peer_name))
        sock:close()
        return
    end

    local client_ip = extract_forwarded_ip(headers, peer_name)

    local is_websocket = headers['upgrade'] == 'websocket' and headers['connection'] == 'upgrade'
    if is_websocket then
        local upgrade_request = request_line .. '\r\n'
        for k, v in pairs(headers) do
            upgrade_request = upgrade_request .. k .. ': ' .. v .. '\r\n'
        end
        upgrade_request = upgrade_request .. '\r\n'

        local response, protocol = handshake.accept_upgrade(upgrade_request, {})
        if not response then
            log.error(string.format('WebSocket handshake failed for %s: %s', peer_name, protocol or 'Bad Request'))
            conn:send(protocol or 'HTTP/1.1 400 Bad Request\r\n\r\n')
            return
        end
        conn:send(response)

        local ws = {}
        ws.state = 'OPEN'
        ws.is_server = true
        ws.sock_send = function(_, ...)
            return conn:send(...)
        end
        ws.sock_receive = function(_, ...)
            return conn:receive(...)
        end
        ws.sock_close = function(_)
            log.debug(string.format('Closing underlying socket for %s.', peer_name))
        end
        ws = sync.extend(ws)
        local relay_url = os.getenv('RELAY_URL')
        if not relay_url or relay_url == '' then
            local scheme = headers['x-forwarded-proto'] == 'http' and 'ws' or 'wss'
            relay_url = scheme .. '://' .. (headers['x-forwarded-host'] or headers['host'] or '')
        end
        handle_websocket(ws, client_ip, relay_url)
    elseif headers['accept'] == 'application/nostr+json' then
        log.info(string.format('Connection %s handling NIP-11.', peer_name))
        handle_nip11(conn, headers)
    else
        local _, path = request_line:match('^(%S+)%s+(%S+)')
        handle_static_file(conn, normalize_path(path))
    end
end

local server = socket.bind('0.0.0.0', 8080)
log.info('Nostr Relay listening on 0.0.0.0:8080. Starting Copas loop.')
copas.addserver(server, handle_connection)
copas.loop()

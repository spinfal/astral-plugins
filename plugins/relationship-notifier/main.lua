local t = astral.i18n.t

local SNAPSHOT_PREFIX = "snapshot:"
local HISTORY_KEY = "history"
local HISTORY_LIMIT = 50
local SELF_ACTION_MS = 30000
local SAVE_DELAY_MS = 2000
local GROUP_DM = 3
-- A category that loses most of what we knew at once is more likely a partial READY than real removals.
local SUSPICIOUS_MINIMUM = 5
local SUSPICIOUS_SHARE = 0.5
local REFRESH_RETRY_MS = 2000
local REFRESH_ATTEMPTS = 60
local REFRESH_THROTTLE_MS = 120000
local SETTLE_MS = 5000

-- Discord's numeric relationship types, as they arrive on the gateway.
local RELATIONSHIP_TYPES = { [1] = "friend", [2] = "blocked", [3] = "incoming", [4] = "outgoing" }

local Kind = {
	Friend = "friend",
	Cancelled = "cancelled",
	Declined = "declined",
	Guild = "guild",
	Group = "group",
}

local KIND_SETTING = {
	[Kind.Friend] = "friends",
	[Kind.Cancelled] = "requests",
	[Kind.Declined] = "requests",
	[Kind.Guild] = "guilds",
	[Kind.Group] = "groups",
}

local KIND_TEXT = {
	[Kind.Friend] = { "FRIEND_REMOVED_TITLE", "FRIEND_REMOVED" },
	[Kind.Cancelled] = { "REQUEST_CANCELLED_TITLE", "REQUEST_CANCELLED" },
	[Kind.Declined] = { "REQUEST_DECLINED_TITLE", "REQUEST_DECLINED" },
	[Kind.Guild] = { "GUILD_REMOVED_TITLE", "GUILD_REMOVED" },
	[Kind.Group] = { "GROUP_REMOVED_TITLE", "GROUP_REMOVED" },
}

local notify_section = astral.settings.section(t("NOTIFY_ME"))
notify_section:switch("friends", t("SHOW_FRIENDS"), true)
notify_section:switch("requests", t("SHOW_REQUESTS"), true)
notify_section:switch("guilds", t("SHOW_GUILDS"), true)
notify_section:switch("groups", t("SHOW_GROUPS"), true)

local delivery_section = astral.settings.section(t("DELIVERY"))
delivery_section:switch("offline", t("OFFLINE"), true, t("OFFLINE_SUBTITLE"))
delivery_section:switch("system", t("SYSTEM_NOTIFICATIONS"), true, t("SYSTEM_NOTIFICATIONS_SUBTITLE"))

-- What we know right now: id -> { name, type } for relationships, id -> name for servers and groups.
local state = { friends = {}, guilds = {}, groups = {} }
local me
local in_background = false
local self_actions = {}
-- Groups already reported, so a CHANNEL_DELETE after CHANNEL_RECIPIENT_REMOVE isn't reported twice.
local reported_groups = {}
-- What live events changed since the last load: id -> { at, value } (`false` for removed). The
-- comparison doesn't report removals these already reported, and changes newer than the
-- relationships request win over its older answer.
local live = { friends = {}, guilds = {} }
local save_timer

local function setting(key, fallback)
	local value = astral.settings.get(key, fallback)
	if value == nil then
		return fallback
	end
	return value
end

local function user_name(user)
	if type(user) != "table" then
		return nil
	end
	local name = user.global_name or user.username
	return (type(name) == "string" and name != "") and name or nil
end

local function cached_user_name(id)
	return user_name(astral.discord.user(id))
end

local function relationship_type(value)
	if type(value) == "number" then
		return RELATIONSHIP_TYPES[value]
	end
	return type(value) == "string" and value or nil
end

local function group_name(channel, users)
	if type(channel.name) == "string" and channel.name != "" then
		return channel.name
	end
	local names = {}
	for _, recipient in ipairs(channel.recipients or {}) do
		local name = user_name(recipient) or (users and user_name(users[recipient]))
		if not name and type(recipient) == "string" then
			name = cached_user_name(recipient)
		end
		if name then
			names[#names + 1] = name
		end
	end
	for _, id in ipairs(channel.recipient_ids or {}) do
		local name = (users and user_name(users[id])) or cached_user_name(id)
		if name then
			names[#names + 1] = name
		end
	end
	return #names > 0 and table.concat(names, ", ") or nil
end

-- Persisting -----------------------------------------------------------------

local function snapshot()
	local friends = {}
	for id, entry in pairs(state.friends) do
		if entry.type == "friend" or entry.type == "incoming" or entry.type == "outgoing" then
			friends[id] = { name = entry.name, type = entry.type }
		end
	end
	return { friends = friends, guilds = state.guilds, groups = state.groups }
end

-- Snapshots are kept per account, so switching accounts compares like with like.
local loaded_for

-- Nothing is saved until this account's snapshot has been loaded and compared, so an early event
-- can't overwrite it with a half-empty one.
local function snapshot_key()
	return loaded_for and (SNAPSHOT_PREFIX .. loaded_for) or nil
end

local function save_now()
	save_timer = nil
	local key = snapshot_key()
	if key then
		astral.storage.set(key, snapshot())
	end
end

local function save_soon()
	if save_timer then
		astral.time.cancel(save_timer)
	end
	save_timer = astral.time.after(SAVE_DELAY_MS, save_now)
end

local function history()
	local stored = astral.storage.get(HISTORY_KEY)
	return type(stored) == "table" and stored or {}
end

local function remember(entry)
	local list = history()
	table.insert(list, 1, entry)
	while #list > HISTORY_LIMIT do
		table.remove(list)
	end
	astral.storage.set(HISTORY_KEY, list)
end

-- Self-initiated removals ----------------------------------------------------

local function mark_self(id)
	if id then
		self_actions[id] = astral.time.now_ms() + SELF_ACTION_MS
	end
end

local function by_self(id)
	local until_ms = self_actions[id]
	if not until_ms then
		return false
	end
	if until_ms < astral.time.now_ms() then
		self_actions[id] = nil
		return false
	end
	return true
end

local SELF_ROUTES = {
	-- unfriending, cancelling or declining a request, and blocking (PUT with type 2)
	{ method = "DELETE", path = "^/api/v%d+/users/@me/relationships/([^/]+)$" },
	{ method = "PUT", path = "^/api/v%d+/users/@me/relationships/([^/]+)$" },
	-- leaving a server, or deleting one you own
	{ method = "DELETE", path = "^/api/v%d+/users/@me/guilds/([^/]+)$" },
	{ method = "POST", path = "^/api/v%d+/guilds/([^/]+)/delete$" },
	{ method = "DELETE", path = "^/api/v%d+/guilds/([^/]+)$" },
	-- leaving or closing a group DM
	{ method = "DELETE", path = "^/api/v%d+/channels/([^/]+)$" },
}

for _, route in ipairs(SELF_ROUTES) do
	astral.net.intercept({
		method = route.method,
		path = route.path,
		request = function(request)
			mark_self(tostring(request.path or ""):match(route.path))
			return nil
		end,
	})
end

-- Reporting ------------------------------------------------------------------

local function report(kind, id, name, offline)
	if not setting(KIND_SETTING[kind], true) then
		return
	end
	local keys = KIND_TEXT[kind]
	local fallback = (kind == Kind.Guild and t("UNKNOWN_SERVER"))
		or (kind == Kind.Group and t("UNKNOWN_GROUP"))
		or t("UNKNOWN_USER")
	local title = t(keys[1])
	local body = t(keys[2], { name = name or fallback })
	if offline then
		body = body .. " " .. t("OFFLINE_SUFFIX")
	end
	remember({ kind = kind, id = id, name = name, at = astral.time.now_ms(), offline = offline or nil })
	if in_background and setting("system", true) then
		astral.ui.notify(title, body)
	else
		astral.toasts.show({ title = title, content = body, duration = 8000 })
	end
end

local function removal_kind(relationship)
	if relationship == "friend" then
		return Kind.Friend
	elseif relationship == "incoming" then
		return Kind.Cancelled
	elseif relationship == "outgoing" then
		return Kind.Declined
	end
	return nil
end

-- Building state ---------------------------------------------------------------
--
-- astral copies every subscribed gateway event into this plugin's 8 MB Lua heap before calling it,
-- outside any error handling, so an event bigger than that heap aborts Discord. READY and
-- GUILD_CREATE carry whole servers, so they're never subscribed to. Servers come from Discord's
-- cache instead, and relationships from the same REST call Discord's own client makes.

local function named(value)
	return type(value) == "string" and value or nil
end

local function note_live(category, id, value)
	live[category][id] = { at = astral.time.now_ms(), value = value or false }
end

local function cached_guilds()
	local list = astral.discord.guilds()
	if type(list) != "table" or #list == 0 then
		return nil
	end
	local guilds = {}
	for _, guild in ipairs(list) do
		if type(guild) == "table" and guild.id then
			guilds[guild.id] = named(guild.name) or true
		end
	end
	return guilds
end

local function parse_relationships(body)
	local list = astral.json.decode(body or "")
	if type(list) != "table" then
		return nil
	end
	local friends = {}
	for _, relationship in ipairs(list) do
		local id = type(relationship) == "table"
			and (relationship.id or (type(relationship.user) == "table" and relationship.user.id))
		local kind = id and relationship_type(relationship.type)
		-- Blocked users are never tracked: skip them before the name lookups.
		if kind and kind != "blocked" then
			friends[id] = {
				type = kind,
				name = user_name(relationship.user) or named(relationship.nickname) or cached_user_name(id),
			}
		end
	end
	return friends
end

-- The ids in `previous` that `now` no longer has; nothing when most vanished at once, which looks
-- like missing data rather than real removals.
local function vanished(category, previous, now)
	if type(previous) != "table" or type(now) != "table" then
		return {}
	end
	local total, gone = 0, {}
	for id, value in pairs(previous) do
		total += 1
		if now[id] == nil then
			gone[#gone + 1] = { id = id, value = value }
		end
	end
	if total >= SUSPICIOUS_MINIMUM and #gone > total * SUSPICIOUS_SHARE then
		astral.log($"Skipping the {category} check: {#gone} of {total} missing looks like partial data")
		return {}
	end
	return gone
end

-- Whether a live event already covers this id: a removal it reported, or any change newer than
-- the request, whose answer is then out of date for that id.
local function covered(category, id, since)
	local change = live[category][id]
	return change != nil and (change.value == false or change.at >= since)
end

local function diff(previous, seen, since)
	if type(previous) != "table" then
		return
	end
	for _, gone in ipairs(vanished("friends", previous.friends, seen.friends)) do
		local kind = type(gone.value) == "table" and removal_kind(gone.value.type)
		if kind and not by_self(gone.id) and not covered("friends", gone.id, since) then
			report(kind, gone.id, named(gone.value.name), true)
		end
	end
	for _, gone in ipairs(vanished("servers", previous.guilds, seen.guilds)) do
		if not by_self(gone.id) and not covered("guilds", gone.id, since) then
			report(Kind.Guild, gone.id, named(gone.value), true)
		end
	end
end

-- Live changes made after the request went out are newer than its answer.
local function with_live(category, fetched, since)
	if not fetched then
		return nil
	end
	for id, change in pairs(live[category]) do
		if change.at >= since then
			fetched[id] = change.value or nil
		end
	end
	return fetched
end

local last_refresh = 0
local refreshing = false

local function apply(account, seen, since)
	if account != loaded_for then
		-- A different account, or the first load: compare against what was saved for this account.
		local key = SNAPSHOT_PREFIX .. account
		local previous = astral.storage.get(key)
		-- Start from what was saved, so a category that failed to load keeps its old contents.
		local saved = type(previous) == "table" and previous or {}
		state = { friends = saved.friends or {}, guilds = saved.guilds or {}, groups = saved.groups or {} }
		if loaded_for then
			self_actions = {}
		end
		loaded_for = account
		me = account
		if setting("offline", true) then
			diff(previous, seen, since)
		end
	elseif setting("offline", true) then
		-- Already running: anything the live events missed, such as while suspended.
		diff(snapshot(), seen, since)
	end
	state.friends = with_live("friends", seen.friends, since) or state.friends
	state.guilds = with_live("guilds", seen.guilds, since) or state.guilds
	live = { friends = {}, guilds = {} }
	last_refresh = astral.time.now_ms()
	save_soon()
end

local function refresh(attempt)
	attempt = attempt or 1
	local function retry()
		if attempt < REFRESH_ATTEMPTS then
			astral.time.after(REFRESH_RETRY_MS, || -> refresh(attempt + 1))
			return true
		end
		return false
	end
	local account = astral.discord.me()
	-- An empty server list usually means Discord hasn't connected yet, but after every retry it
	-- means an account in no servers.
	local out_of_retries = attempt >= REFRESH_ATTEMPTS
	if not account or (not cached_guilds() and not out_of_retries) then
		retry()
		return
	end
	if refreshing then
		return
	end
	refreshing = true
	local since = astral.time.now_ms()
	-- astral.discord.request reuses Discord's own last request, so it fails until Discord has
	-- called its API. Succeeding also means Discord is online; READY lands within a few seconds,
	-- and only then does the server cache stop being yesterday's copy from disk.
	astral.discord.request({ method = "GET", path = "/users/@me/relationships" }, function(response)
		local parsed, friends = pcall(parse_relationships, response.ok and response.body or nil)
		friends = parsed and friends or nil
		if not friends then
			astral.log("Couldn't load relationships yet:", response.status, response.error)
			if retry() then
				refreshing = false
				return
			end
		end
		astral.time.after(SETTLE_MS, function()
			refreshing = false
			local guilds = cached_guilds() or (out_of_retries and {} or nil)
			if account != astral.discord.me() or not guilds then
				return
			end
			apply(account, { friends = friends, guilds = guilds }, since)
		end)
	end)
end

-- Live events ----------------------------------------------------------------

local function on_relationship_change(data)
	local id = data.id or data.user_id or (type(data.user) == "table" and data.user.id)
	local kind = relationship_type(data.type)
	if not id or not kind then
		return
	end
	local existing = state.friends[id]
	state.friends[id] = {
		type = kind,
		name = user_name(data.user) or data.nickname or (existing and existing.name) or cached_user_name(id),
	}
	note_live("friends", id, state.friends[id])
	save_soon()
end

local function on_relationship_remove(data)
	local id = data.id or data.user_id or (type(data.user) == "table" and data.user.id)
	if not id then
		return
	end
	local existing = state.friends[id]
	-- The event's own type first: what we stored may be older than a change we missed.
	local previous = relationship_type(data.type)
		or astral.discord.relationship(id)
		or (existing and existing.type)
	local name = (existing and existing.name) or user_name(data.user) or cached_user_name(id)
	state.friends[id] = nil
	note_live("friends", id, nil)
	save_soon()
	if by_self(id) then
		return
	end
	local kind = removal_kind(previous)
	if kind then
		report(kind, id, name, false)
	end
end

local function on_guild_delete(data)
	-- `unavailable` means an outage, not a removal.
	if not data.id or data.unavailable then
		return
	end
	local known = state.guilds[data.id]
	local cached = astral.discord.guild(data.id)
	local name = named(known) or (cached and cached.name)
	state.guilds[data.id] = nil
	note_live("guilds", data.id, nil)
	save_soon()
	if not by_self(data.id) and (known or cached) then
		report(Kind.Guild, data.id, name, false)
	end
end

local function on_channel_upsert(data)
	if data.id and data.type == GROUP_DM then
		reported_groups[data.id] = nil
		state.groups[data.id] = group_name(data) or named(state.groups[data.id]) or true
		save_soon()
	end
end

-- `certain` means the event itself says it was a group DM, even one READY never told us about.
local function removed_from_group(id, certain, name)
	local known = state.groups[id]
	if reported_groups[id] or (known == nil and not certain) then
		return
	end
	reported_groups[id] = true
	state.groups[id] = nil
	save_soon()
	if not by_self(id) then
		report(Kind.Group, id, named(known) or name, false)
	end
end

local HANDLERS = {
	RELATIONSHIP_ADD = on_relationship_change,
	RELATIONSHIP_UPDATE = on_relationship_change,
	RELATIONSHIP_REMOVE = on_relationship_remove,
	GUILD_DELETE = on_guild_delete,
	CHANNEL_CREATE = on_channel_upsert,
	CHANNEL_UPDATE = on_channel_upsert,
	CHANNEL_DELETE = function(data)
		if data.id and (data.type == GROUP_DM or state.groups[data.id] != nil) then
			removed_from_group(data.id, data.type == GROUP_DM, group_name(data))
		end
	end,
	CHANNEL_RECIPIENT_REMOVE = function(data)
		local user = type(data.user) == "table" and data.user.id or data.user_id
		if data.channel_id and user and user == (me or astral.discord.me()) then
			removed_from_group(data.channel_id, true, nil)
		end
	end,
}

local event_types = {}
for name in pairs(HANDLERS) do
	event_types[#event_types + 1] = name
end
table.sort(event_types)

astral.events.on(astral.Event.Gateway, function(event)
	local handler = HANDLERS[event.type]
	if not handler or type(event.data) != "table" then
		return nil
	end
	local current = astral.discord.me()
	if loaded_for and current and current != loaded_for then
		-- Another account signed in: these events aren't about the loaded one. Load the new one.
		refresh()
		return nil
	end
	handler(event.data)
	return nil
end, event_types)

astral.events.on(astral.Event.AppBackground, function()
	in_background = true
	if save_timer then
		astral.time.cancel(save_timer)
		save_now()
	end
end)

astral.events.on(astral.Event.AppForeground, function()
	in_background = false
	if astral.time.now_ms() - last_refresh >= REFRESH_THROTTLE_MS then
		refresh()
	end
end)

astral.time.after(REFRESH_RETRY_MS, refresh)

-- History sheet --------------------------------------------------------------

local function history_items()
	local entries = history()
	local items = { { type = astral.SheetItemType.Text, text = t("HISTORY_SUBTITLE") } }
	if #entries == 0 then
		items[#items + 1] = { type = astral.SheetItemType.Text, text = t("HISTORY_EMPTY") }
		return items, false
	end
	for _, entry in ipairs(entries) do
		local keys = KIND_TEXT[entry.kind]
		if keys then
			local fallback = (entry.kind == Kind.Guild and t("UNKNOWN_SERVER"))
				or (entry.kind == Kind.Group and t("UNKNOWN_GROUP"))
				or t("UNKNOWN_USER")
			local line = t(keys[2], { name = entry.name or fallback })
			if entry.offline then
				line = line .. " " .. t("OFFLINE_SUFFIX")
			end
			items[#items + 1] = { type = astral.SheetItemType.Heading, text = t(keys[1]) }
			items[#items + 1] = {
				type = astral.SheetItemType.Text,
				text = line .. "\n" .. astral.time.iso(entry.at, { local_time = true }),
			}
		end
	end
	return items, true
end

local function open_history()
	local items, any = history_items()
	local buttons = { { label = t("CLOSE"), action = "close" } }
	if any then
		table.insert(buttons, 1, { label = t("CLEAR"), action = "clear", style = astral.ButtonStyle.Danger })
	end
	items[#items + 1] = { type = astral.SheetItemType.Buttons, buttons = buttons }
	local sheet
	sheet = astral.ui.sheet({ title = t("HISTORY"), items = items, expanded = true }, function(action)
		if action == "clear" then
			astral.storage.set(HISTORY_KEY, {})
			sheet:close()
		elseif action == "close" then
			sheet:close()
		end
	end)
end

astral.settings.button("history", t("HISTORY"), open_history, { subtitle = t("HISTORY_SUBTITLE") })

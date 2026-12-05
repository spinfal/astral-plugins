local values = {}
local action, action_options
local mounted
local toasts = {}
local requests = {}
local puts = {}
local renders = {}
local raw = {}
local render_size = 1000
local preview_size = 500
local mount_error
local VOIDS = "https://api.voids.top/fakequote"
local HOSTED = "https://cdn.voids.top/quotes/abc.png?"
local downloads = {}
local download_ok = true
local VOIDS_PNG = "\137PNG" .. string.rep("v", 60000)
local voids_calls = {}
local voids_ok = true
local voids_waiting
local updates = 0
local fetches = {}
local fetch_fails = false
local MENTIONED = {
	{ id = "333", username = "carol", global_name = "Carol" },
	{ id = "u1", username = "alice", global_name = "Alice" },
}
-- What Discord's API returns for a message in the test cache: the same message, plus its mentions.
function around_copy(key)
	local message = raw[key]
	if not message then
		return {}
	end
	return { { id = message.id, content = message.content, author = message.author, mentions = MENTIONED } }
end
local timers = {}
local dismissed = 0
-- Runs timers, and the timers those schedule, until none are left.
local function flush_timers()
	for _round = 1, 10 do
		local pending = timers
		timers = {}
		for _, fn in ipairs(pending) do
			fn()
		end
	end
end
local request_responses = {}
local put_ok = true

astral = {
	log = function() end,
	ImageItemType = { Rect = "rect", Circle = "circle", Text = "text" },
	FontWeight = { Regular = "regular", Semibold = "semibold", Bold = "bold" },
	ButtonStyle = { Primary = "primary", Secondary = "secondary", Danger = "danger" },
	i18n = { t = |key| -> key },
	settings = {
		get = function(key, fallback)
			if values[key] == nil then
				return fallback
			end
			return values[key]
		end,
		option = |value, title| -> { value = value, title = title },
		section = function()
			return { switch = function() end, choice = function() end }
		end,
	},
	time = {
		iso = || -> "2026-12-04 18:30",
		after = function(_, fn)
			timers[#timers + 1] = fn
			return #timers
		end,
	},
	snowflake = { timestamp = || -> 0 },
	json = {
		decode = |text| -> text:find("^around:") and around_copy(text:sub(8)) or ({
			attachments = { attachments = { { id = "0", upload_url = "https://upload.example/x", upload_filename = "up/quote.png" } } },
			-- `?around=` answers with a list: the message itself when it exists.
			message_list = { { id = "m2", content = "fetched text", author = { id = "u2", username = "zed" } } },
			neighbour_list = { { id = "m1", content = "a different message", author = { id = "u2", username = "zed" } } },
		})[text],
		array = || -> {},
		-- Hands the table through, so tests can read what would have been sent.
		encode = |value| -> value,
	},
	-- A marker naming the input size, padded to real base64 length (4 bytes per 3).
	base64 = {
		encode = function(text)
			local marker = "b64:" .. #text .. ";"
			return marker .. string.rep("A", math.max(0, (#text + 2) // 3 * 4 - #marker))
		end,
		decode = |text| -> text == "voids-image" and VOIDS_PNG or nil,
	},
	image = {
		-- Half the font size per byte: easy to reason about in wrapping tests.
		measure = |text, size| -> #text * size * 0.5,
		render = function(spec)
			renders[#renders + 1] = spec
			return string.rep("x", spec.scale == 2 and render_size or preview_size)
		end,
	},
	discord = {
		raw_message = |channel, id| -> raw[channel .. ":" .. id],
		-- Permissions Quote Card doesn't ask for: using these again fails the tests.
		channel_guild = function()
			error("Quote Card doesn't have discord.guilds")
		end,
		guild = function()
			error("Quote Card doesn't have discord.guilds")
		end,
		user = function()
			error("Quote Card doesn't have discord.users")
		end,
		member = |guild, user| -> guild == "g1" and ({ u1 = { nick = "Nick" }, u2 = { avatar = "serverhash" } })[user] or nil,
		request = function(options, callback)
			local channel, id = options.path:match("^/channels/(%w+)/messages%?around=(%w+)&limit=1$")
			if channel and #request_responses == 0 and not fetch_fails then
				-- Discord's copy of a cached message, which also names the people it mentions.
				fetches[#fetches + 1] = options
				callback({ ok = true, body = "around:" .. channel .. ":" .. id })
				return
			end
			if channel and fetch_fails then
				fetches[#fetches + 1] = options
				callback({ ok = false, status = 500, body = "" })
				return
			end
			requests[#requests + 1] = options
			local response = table.remove(request_responses, 1) or { ok = true, body = "" }
			callback(response)
		end,
	},
	net = {
		request = function(options, callback)
			if options.url == VOIDS then
				voids_calls[#voids_calls + 1] = options
				local reply = || -> callback(voids_ok and { ok = true, status = 201, json = { success = true, url = HOSTED } } or { ok = false, status = 502 })
				if voids_waiting == false then
					reply()
				else
					voids_waiting = reply
				end
				return
			end
			if options.url == HOSTED then
				downloads[#downloads + 1] = options
				callback(download_ok and { ok = true, status = 200, body_base64 = "voids-image" } or { ok = false, status = 404 })
				return
			end
			puts[#puts + 1] = options
			callback({ ok = put_ok, status = put_ok and 200 or 500 })
		end,
	},
	ui = {
		message_action = function(_, fn, options)
			action, action_options = fn, options
		end,
		mount = function(render, state, actions)
			if mount_error then
				error(mount_error)
			end
			local view = { closed = false }
			view.close = function()
				view.closed = true
			end
			view.update = function(changes)
				if view.closed then
					error("astral.ui.sheet_update: that sheet is not open")
				end
				for key, value in pairs(changes or {}) do
					state[key] = value
				end
				updates += 1
			end
			mounted = { render = render, state = state, actions = actions, view = view }
			return view
		end,
		dismiss = function()
			dismissed += 1
		end,
		toast = function(_, content)
			toasts[#toasts + 1] = content
		end,
		build = {
			-- Discord's native sheets, which astral uses whenever it can, don't draw web items, so a
			-- preview in one would simply be missing. The plugin must never build one.
			web = function()
				error("web items vanish from Discord's native sheets")
			end,
			image = |url, fields| -> {
				type = "image",
				url = url,
				width = fields and fields.width,
				height = fields and fields.height,
				fit = fields and fields.fit,
			},
			text = |text| -> { type = "text", text = text },
			heading = |text| -> { type = "heading", text = text },
			buttons = |entries| -> { type = "buttons", buttons = entries },
		},
	},
}
dofile(arg[1])

-- The card-layout tests below use the Dark style with server and date shown.
values.style, values.date = "dark", true

local function node(channel, id, content)
	return {
		channel_id = channel,
		-- astral passes the server of the long-pressed message along, no permission needed.
		guild_id = channel == "c1" and "g1" or nil,
		message_id = id,
		message = || -> content and { content = content } or nil,
	}
end

-- Previews are the card drawn at half size; this scales one back so layout checks read full-size numbers.
local SCALED = { "x", "y", "w", "h", "r", "radius", "size", "width", "border_width" }
local function full(spec)
	if spec.width != 320 and spec.width != 480 then
		return spec
	end
	local copy = { width = spec.width * 2, height = spec.height * 2, scale = spec.scale, background = spec.background, items = {} }
	for index, item in ipairs(spec.items) do
		local scaled = {}
		for key, value in pairs(item) do
			scaled[key] = value
		end
		for _, key in ipairs(SCALED) do
			if type(scaled[key]) == "number" then
				scaled[key] *= 2
			end
		end
		-- Undo the extra room previews give text lines.
		if scaled.type == "text" and type(scaled.width) == "number" then
			local original = scaled.width / 1.08
			if scaled.align == "center" then
				scaled.x += (scaled.width - original) / 2
			end
			scaled.width = original
		end
		copy.items[index] = scaled
	end
	return copy
end

-- The first sheet item of a type; item lists may hold `false` for skipped items.
local function find_item(spec, kind)
	for index = 1, #spec.items do
		if spec.items[index] and spec.items[index].type == kind then
			return spec.items[index]
		end
	end
	return nil
end

local function texts(spec)
	local found = {}
	for _, item in ipairs(spec.items) do
		if item.type == "text" then
			found[#found + 1] = item.text
		end
	end
	return found
end

local function sheet()
	return mounted.render(mounted.state, mounted.view)
end

-- Like astral's own mount: run the handler, then redraw, which fails on a closed sheet. Timers the
-- handler scheduled run afterwards.
local function press(name, argument)
	local changes = mounted.actions[name](mounted.state, "", argument, mounted.view)
	mounted.view.update(changes)
	flush_timers()
end

-- Only messages with text get the action.
assert(action_options.icon == "res://ic_mana_quote")
-- The sheet opens over Discord's long-press menu, which stays properly open underneath, and the
-- user closes the menu themselves afterwards. Any other way leaves the menu stuck "open" while
-- invisible: it swallows the next long-press and pops back up after switching channels.
assert(action_options.keep_menu == true)
assert(action_options.when(node("c1", "m1", "hello")))
assert(not action_options.when(node("c1", "m1", "   ")))
assert(not action_options.when(node("c1", "m1", nil)))

-- A cached message: markup is cleaned up and the server nickname is used.
raw["c1:m1"] = {
	id = "m1",
	content = "**Hey** <@333>\n`code` ||secret||\n> quoted <:blob:123>",
	author = { id = "u1", username = "alice", global_name = "Alice" },
}
action(node("c1", "m1", "x"))
local first = full(renders[#renders])
assert(renders[#renders].width == 320 and renders[#renders].scale == 1, "previews are drawn at half size")
assert(first.width == 640 and first.background == 0xFF1E1F22)
local drawn = texts(first)
assert(drawn[1] == "“")
assert(drawn[2] == "Hey @Carol", drawn[2])
assert(drawn[3] == "code ▒▒▒", "spoilers stay hidden: " .. drawn[3])
assert(drawn[4] == "quoted :blob:", drawn[4])
assert(drawn[#drawn - 2] == "N", "avatar initial from the nickname")
assert(drawn[#drawn - 1] == "Nick")
assert(drawn[#drawn] == "@alice · 2026-12-04")

-- The gradient runs from the style's first colour to its last.
local rects = {}
for _, item in ipairs(first.items) do
	if item.type == "rect" then
		rects[#rects + 1] = item
	end
end
assert(#rects == 48 and rects[1].color == 0xFF1E1F22 and rects[48].color == 0xFF313338)
assert(rects[1].h == first.height)

-- The preview sheet shows the rendered PNG and every style.
local spec = sheet()
assert(spec.items[1].type == "image" and spec.items[1].url:find("data:image/png;base64,b64:500;", 1, true) == 1)
-- An image item without a width gets a narrow box from Discord's image view and is cropped to a
-- strip of colour, so previews always say how wide they are and to fit the whole card.
assert(spec.items[1].width == 340 and spec.items[1].fit == "contain")
assert(spec.items[1].height == math.floor(340 * first.height / first.width))
-- Text drawn at half size runs a little wider, so preview lines get room to spare instead of an
-- ellipsis.
local preview_text
for _, item in ipairs(renders[#renders].items) do
	if item.type == "text" and item.width and item.text != "“" then
		preview_text = item
		break
	end
end
assert(math.abs(preview_text.width - 544 * 0.5 * 1.08) < 0.01, preview_text.width)
local styles = find_item(spec, "buttons").buttons
assert(#styles == 5 and styles[1].action == "style:classic" and styles[1].style == "secondary")
assert(styles[2].action == "style:dark" and styles[2].style == "primary")

-- Switching style re-renders once and caches it.
local count = #renders
press("style", "sunset")
assert(mounted.state.style == "sunset")
sheet()
assert(#renders == count + 1 and renders[#renders].background == 0xFFF97316)
sheet()
assert(#renders == count + 1, "cached")
press("style", "nonsense")
assert(mounted.state.style == "sunset")

-- Sending: reserve, upload, post.
request_responses = { { ok = true, body = "attachments" }, { ok = true } }
press("send")
assert(mounted.view.closed)
assert(dismissed == 0, "astral.ui.dismiss closes Discord's menu behind its back and leaves it stuck")
assert(requests[1].method == "POST" and requests[1].path == "/channels/c1/attachments")
assert(requests[1].body.files[1].file_size == 1000 and requests[1].body.files[1].filename == "quote.png")
assert(puts[1].method == "PUT" and puts[1].url == "https://upload.example/x" and puts[1].body_base64:find("^b64:1000;"))
assert(requests[2].path == "/channels/c1/messages")
assert(requests[2].body.attachments[1].uploaded_filename == "up/quote.png")
assert(requests[2].body.message_reference == nil)
assert(toasts[#toasts] == "SENT")

-- Cancel closes only the sheet, leaving Discord's menu to the user.
action(node("c1", "m1", "x"))
press("cancel")
assert(mounted.view.closed and dismissed == 0)

-- As a silent reply when asked.
values.reply = true
requests = {}
action(node("c1", "m1", "x"))
request_responses = { { ok = true, body = "attachments" }, { ok = true } }
press("send")
assert(requests[2].body.message_reference.message_id == "m1")
assert(requests[2].body.allowed_mentions.replied_user == false)
assert(requests[2].body.flags == nil, "only the author isn't pinged, the message itself isn't silent")
values.reply = nil

-- A failed upload stops before posting.
requests = {}
put_ok = false
action(node("c1", "m1", "x"))
request_responses = { { ok = true, body = "attachments" } }
press("send")
assert(#requests == 1 and toasts[#toasts] == "FAILED")
put_ok = true

-- A failed reservation also says so.
requests = {}
action(node("c1", "m1", "x"))
request_responses = { { ok = false, status = 403, body = "" } }
press("send")
assert(#requests == 1 and toasts[#toasts] == "FAILED")

-- The date can be hidden, and the default style comes from settings.
values.date, values.style = false, "light"
action(node("c1", "m1", "x"))
local light = full(renders[#renders])
drawn = texts(light)
assert(light.background == 0xFFFFFFFF and drawn[#drawn] == "@alice")
values.date, values.style = true, "dark"

-- Uncached messages are fetched.
requests = {}
request_responses = { { ok = true, body = "message_list" } }
action(node("c9", "m2", "x"))
-- User accounts can't fetch one message by id ("Only bots can use this endpoint"), so it asks for
-- the messages around it.
assert(requests[1].method == "GET" and requests[1].path == "/channels/c9/messages?around=m2&limit=1")
drawn = texts(renders[#renders])
assert(drawn[2] == "fetched text" and drawn[#drawn - 1] == "zed" and drawn[#drawn] == "2026-12-04")

-- A message that can't be loaded, or has nothing to quote, gets a toast.
request_responses = { { ok = false, status = 404, body = "" } }
action(node("c9", "missing", "x"))
assert(toasts[#toasts] == "LOAD_FAILED")
request_responses = { { ok = true, body = "neighbour_list" } }
action(node("c9", "m2", "x"))
assert(toasts[#toasts] == "LOAD_FAILED", "the message nearest to a deleted one isn't quoted instead")
raw["c1:empty"] = { id = "empty", content = "||  ||", author = { id = "u1", username = "alice" } }
action(node("c1", "empty", "x"))
assert(toasts[#toasts] == "NOTHING_TO_QUOTE")

-- Timestamps show as dates, and one too large to be a date stays as written instead of erroring.
raw["c1:ts"] = { id = "ts", content = "at <t:1700000000:R> and <t:99999999999999999999>", author = { id = "u1", username = "alice" } }
action(node("c1", "ts", "x"))
local stamped = table.concat(texts(full(renders[#renders])), " ")
assert(stamped:find("2026-12-04 18:30", 1, true) and stamped:find("<t:99999999999999999999>", 1, true), stamped)

-- Long text wraps inside the card, and very long text is cut with an ellipsis.
raw["c1:long"] = { id = "long", content = string.rep("word ", 400), author = { id = "u1", username = "alice" } }
action(node("c1", "long", "x"))
drawn = texts(renders[#renders])
local body_lines = #drawn - 4
assert(body_lines == 12, body_lines)
for index = 2, 13 do
	assert(#drawn[index] * 24 * 0.5 <= 544, drawn[index])
end
assert(drawn[13]:sub(-3) == "…")

-- A single word wider than a line is split.
raw["c1:wide"] = { id = "wide", content = string.rep("a", 60), author = { id = "u1", username = "alice" } }
action(node("c1", "wide", "x"))
drawn = texts(renders[#renders])
assert(#drawn[2] == 32 and #drawn[3] == 28, #drawn[2])

-- Sending renders at 2x; too large for an upload falls back to 1x.
render_size = 2 * 1024 * 1024
action(node("c1", "m1", "x"))
count = #renders
requests, puts = {}, {}
request_responses = { { ok = true, body = "attachments" }, { ok = true } }
press("send")
assert(#renders == count + 2 and renders[#renders].scale == 1 and puts[1].body_base64:find("^b64:500;"))
render_size = 1000

-- astral refuses sheets over 256 KiB: a preview too big to embed becomes a note, and Send still works.
preview_size = 200 * 1024
action(node("c1", "m1", "x"))
spec = sheet()
assert(spec.items[1].type == "text" and spec.items[1].text == "PREVIEW_UNAVAILABLE")
assert(not spec.footer[1].buttons[2].disabled)
local total = 0
for _, item in ipairs(spec.items) do
	if item then
		total += #(item.url or item.text or "")
	end
end
assert(total < 256 * 1024)
preview_size = 500

-- A sheet astral won't open is a toast, not an error that stops the plugin.
mount_error = "astral.ui.sheet: the sheet exceeds 256 KiB"
action(node("c1", "m1", "x"))
assert(toasts[#toasts] == "SHEET_FAILED")
mount_error = nil

-- Older clients without image.measure still wrap, using an estimate.
local real_measure = astral.image.measure
astral.image.measure = nil
raw["c1:old"] = { id = "old", content = string.rep("word ", 30), author = { id = "u1", username = "alice" } }
action(node("c1", "old", "x"))
drawn = texts(renders[#renders])
assert(#drawn > 5 and drawn[2]:find("^word"), #drawn)
for index = 2, #drawn - 3 do
	assert((utf8.len(drawn[index]) or 0) * 28 * 0.59 <= 544, drawn[index])
end
astral.image.measure = real_measure

-- Classic is the default: avatar panel left, the quote centred right, no server or date.
values.style, values.date, values.service = nil, nil, false
action(node("c1", "m1", "x"))
local classic = full(renders[#renders])
assert(classic.width == 960 and classic.height == 504 and classic.background == 0xFF000000)
assert(classic.items[1].type == "rect" and classic.items[1].w == 504 and classic.items[1].color != 0xFF000000)
assert(classic.items[2].text == "N" and classic.items[2].align == "center" and classic.items[2].width == 504)
local fades = 0
for _, item in ipairs(classic.items) do
	if item.type == "rect" and item.x >= 280 then
		fades += 1
		assert(item.color >> 24 > 0 and item.color & 0xFFFFFF == 0, "black with rising opacity")
	end
end
assert(fades == 40)
local right = {}
for _, item in ipairs(classic.items) do
	if item.type == "text" and item.x == 500 then
		assert(item.align == "center" and item.width == 420)
		right[#right + 1] = item
	end
end
assert(right[1].text == "Hey @Carol" and right[3].text == "quoted :blob:")
assert(right[#right - 1].text == "- Nick" and right[#right - 1].weight == "bold")
assert(right[#right].text == "@alice")
local top = right[1].y
local bottom = right[#right].y + 20
assert(math.abs(top - (504 - bottom)) <= 26, "the text block sits in the middle")
assert(mounted.state.style == "classic" and find_item(sheet(), "buttons").buttons[1].style == "primary")

-- Server and date can be added to the classic card too.
values.date = true
action(node("c1", "m1", "x"))
local with_details = full(renders[#renders])
assert(with_details.items[#with_details.items].text == "2026-12-04")
values.date = nil

-- Long quotes get fewer, smaller lines and an ellipsis, staying inside the card.
action(node("c1", "long", "x"))
local long = full(renders[#renders])
local lines = {}
for _, item in ipairs(long.items) do
	if item.type == "text" and item.x == 500 and item.size == 22 then
		lines[#lines + 1] = item
	end
end
assert(#lines >= 3 and lines[#lines].text:sub(-3) == "…")
assert(lines[1].y >= 56 - 1, lines[1].y)

-- Classic with the service on (the default): Voids draws it, with the real profile picture.
values.style, values.date, values.service, values.color = nil, nil, nil, nil
voids_calls, voids_waiting, updates = {}, nil, 0
count = #renders
action(node("c1", "m1", "x"))
assert(#voids_calls == 1 and voids_calls[1].method == "POST" and voids_calls[1].headers["content-type"] == "application/json")
local sent_body = voids_calls[1].body
assert(sent_body.text == "Hey @Carol\ncode ▒▒▒\nquoted :blob:")
assert(sent_body.display_name == "Nick" and sent_body.username == "alice")
assert(sent_body.avatar == "https://cdn.discordapp.com/embed/avatars/0.png", sent_body.avatar)
assert(sent_body.color == true and sent_body.watermark == "")
spec = sheet()
assert(spec.items[1].type == "text" and spec.items[1].text == "LOADING")
assert(spec.footer[1].buttons[2].disabled, "nothing to send yet")
voids_waiting()
assert(updates == 1, "the sheet redraws when the image arrives")
spec = sheet()
-- The preview is Voids' hosted image, drawn natively: no size limit to fit under.
assert(spec.items[1].type == "image" and spec.items[1].url == HOSTED)
assert(spec.items[1].width == 340 and spec.items[1].fit == "contain")
assert(spec.items[1].height == math.floor(340 * 630 / 1200))
assert(not spec.footer[1].buttons[2].disabled)
requests, puts = {}, {}
request_responses = { { ok = true, body = "attachments" }, { ok = true } }
press("send")
assert(#renders == count, "Voids made the image; nothing drawn here")
assert(#downloads == 1 and downloads[1].url == HOSTED, "Send downloads the hosted image")
assert(requests[1].body.files[1].file_size == 60004 and puts[1].body_base64:find("^b64:60004;"))
assert(toasts[#toasts] == "SENT")

-- A hosted image that can't be downloaded is a toast, and nothing is uploaded.
download_ok = false
action(node("c1", "m1", "x"))
voids_waiting()
requests, puts = {}, {}
press("send")
assert(#requests == 0 and #puts == 0 and toasts[#toasts] == "FAILED")
download_ok = true

-- The profile picture: the account's by default (server avatars can be blank, even fully
-- transparent), the server one only when asked for, and Discord's default when there is none.
voids_waiting = false
raw["c1:own"] = { id = "own", content = "hi", author = { id = "u1", username = "alice", avatar = "userhash" } }
action(node("c1", "own", "x"))
assert(voids_calls[#voids_calls].body.avatar == "https://cdn.discordapp.com/avatars/u1/userhash.png?size=512")
raw["c1:server"] = { id = "server", content = "hi", author = { id = "u2", username = "bea", avatar = "userhash" } }
action(node("c1", "server", "x"))
assert(voids_calls[#voids_calls].body.avatar == "https://cdn.discordapp.com/avatars/u2/userhash.png?size=512")
values.server_avatar = true
action(node("c1", "server", "x"))
assert(voids_calls[#voids_calls].body.avatar == "https://cdn.discordapp.com/guilds/g1/users/u2/avatars/serverhash.png?size=512")
action(node("c1", "own", "x"))
assert(voids_calls[#voids_calls].body.avatar == "https://cdn.discordapp.com/avatars/u1/userhash.png?size=512", "no server avatar, so the account's")
values.server_avatar = nil
values.color = false
action(node("c1", "own", "x"))
assert(voids_calls[#voids_calls].body.color == false)
values.color = nil

-- When Voids fails, the offline classic card stands in, with a note, and can still be sent.
voids_ok = false
count = #renders
action(node("c1", "m1", "x"))
spec = sheet()
assert(spec.items[1].type == "image" and spec.items[1].url:find("^data:image/png") and spec.items[2].text == "SERVICE_FAILED")
assert(#renders == count + 1 and full(renders[#renders]).width == 960, "the offline classic card")
requests, puts = {}, {}
request_responses = { { ok = true, body = "attachments" }, { ok = true } }
press("send")
assert(renders[#renders].scale == 2 and puts[1].body_base64:find("^b64:1000;"))
voids_ok = true

-- With the service off nothing is sent to it.
values.service = false
local calls = #voids_calls
action(node("c1", "m1", "x"))
assert(#voids_calls == calls and sheet().items[1].type == "image" and sheet().items[1].url:find("^data:image/png"))
values.service = nil

-- Opening on another style asks Voids only once Classic is picked.
values.style = "dark"
action(node("c1", "m1", "x"))
assert(#voids_calls == calls)
press("style", "classic")
assert(#voids_calls == calls + 1 and sheet().items[1].url == HOSTED)
press("style", "dark")
press("style", "classic")
assert(#voids_calls == calls + 1, "asked once per sheet")
values.style = nil

-- Mentions get their names from Discord's copy of the message, and server nicknames still apply.
-- A message without mentions is read from the phone alone.
values.style, values.service = "dark", nil
fetches = {}
raw["c1:plain"] = { id = "plain", content = "no mentions here", author = { id = "u1", username = "alice" } }
action(node("c1", "plain", "x"))
assert(#fetches == 0, "no mentions, no request")
raw["c1:both"] = { id = "both", content = "<@333> and <@u1>", author = { id = "u2", username = "bea" } }
action(node("c1", "both", "x"))
assert(#fetches == 1 and texts(full(renders[#renders]))[2] == "@Carol and @Nick", texts(full(renders[#renders]))[2])
-- If that request fails, the cached message is still quoted, with a stand-in name.
fetch_fails = true
action(node("c1", "both", "x"))
assert(texts(full(renders[#renders]))[2] == "@user and @user")
fetch_fails = false
values.style = nil

print("quote-card ok")

local t = astral.i18n.t

local WIDTH = 640
local PADDING = 48
local MAX_LINES = 12
local DEFAULT_STYLE = "classic"
-- The classic layout: a fixed 1.9:1 card, avatar panel on the left, text box on the right.
local PORTRAIT_WIDTH = 960
local PORTRAIT_HEIGHT = 504
local PORTRAIT_PANEL = 504
local PORTRAIT_FADE_FROM = 280
local PORTRAIT_FADE_BANDS = 40
local PORTRAIT_TEXT_X = 500
local PORTRAIT_TEXT_WIDTH = 420
local PORTRAIT_MARGIN = 56
local MAX_CHARS = 1200
local AVATAR = 48
local BANDS = 48
local MAX_UPLOAD = 1024 * 1024
local FILE_NAME = "quote.png"
-- Room for the rest of the sheet under astral's 256 KiB limit.
local PREVIEW_LIMIT = 200 * 1024
-- How wide the preview is in the sheet, in points: inside the sheet's margins on any iPhone.
local PREVIEW_WIDTH = 340
-- Text drawn small runs a little wider than at full size, so preview lines get this much more room.
local PREVIEW_TEXT_ROOM = 1.08
-- Classic cards come from the Voids "Make it a Quote" API, which draws them with the real avatar and
-- hosts the result. A hosted link previews natively in the sheet: a card with a real photo is often
-- over 300 KB, more than a sheet can carry inline.
local VOIDS_URL = "https://api.voids.top/fakequote"
local VOIDS_TIMEOUT_MS = 20000
local VOIDS_WIDTH, VOIDS_HEIGHT = 1200, 630
local CDN = "https://cdn.discordapp.com"

local STYLES = {
	-- Avatar panel on the left fading into black, the quote centred on the right.
	classic = { layout = "portrait", from = 0xFF000000, to = 0xFF000000, text = 0xFFFFFFFF, dim = 0xFF8E9297, mark = 0 },
	dark = { from = 0xFF1E1F22, to = 0xFF313338, text = 0xFFF2F3F5, dim = 0xFFB5BAC1, mark = 0x33FFFFFF },
	light = { from = 0xFFFFFFFF, to = 0xFFE3E5E8, text = 0xFF060607, dim = 0xFF4E5058, mark = 0x1F000000 },
	blurple = { from = 0xFF5865F2, to = 0xFF3C45A5, text = 0xFFFFFFFF, dim = 0xFFDEE0FC, mark = 0x40FFFFFF },
	sunset = { from = 0xFFF97316, to = 0xFFDB2777, text = 0xFFFFFFFF, dim = 0xFFFFE4E6, mark = 0x40FFFFFF },
}
local STYLE_ORDER = { "classic", "dark", "light", "blurple", "sunset" }
local STYLE_LABEL = { classic = "STYLE_CLASSIC", dark = "STYLE_DARK", light = "STYLE_LIGHT", blurple = "STYLE_BLURPLE", sunset = "STYLE_SUNSET" }
local AVATAR_COLORS = { 0xFF5865F2, 0xFF57F287, 0xFFFEE75C, 0xFFEB459E, 0xFFED4245, 0xFF3BA55C, 0xFFFAA61A, 0xFF9B59B6 }

local section = astral.settings.section(t("QUOTE_CARD"))
local style_options = {}
for _, key in ipairs(STYLE_ORDER) do
	style_options[#style_options + 1] = astral.settings.option(key, t(STYLE_LABEL[key]))
end
section:choice("style", t("DEFAULT_STYLE"), style_options, DEFAULT_STYLE)
section:switch("date", t("SHOW_DATE"), false, t("NOT_ON_SERVICE_CARDS"))
section:switch("reply", t("REPLY"), false, t("REPLY_SUBTITLE"))
section:switch("service", t("USE_SERVICE"), true, t("USE_SERVICE_SUBTITLE"))
section:switch("color", t("COLOR_AVATAR"), true)
section:switch("server_avatar", t("SERVER_AVATAR"), false, t("SERVER_AVATAR_SUBTITLE"))

local function setting(key, fallback)
	local value = astral.settings.get(key, fallback)
	if value == nil then
		return fallback
	end
	return value
end

-- Text ------------------------------------------------------------------------

local function display_name(user, guild_id)
	if type(user) != "table" then
		return nil
	end
	local member = guild_id and user.id and astral.discord.member(guild_id, user.id)
	local nick = type(member) == "table" and member.nick
	if type(nick) == "string" and nick != "" then
		return nick
	end
	return user.global_name or user.username
end

-- Names for the people a message mentions, from Discord's copy of it (the phone's cached copy
-- doesn't list them). Server nicknames still win.
local function mention_names(message, guild_id)
	local names = {}
	for _, user in ipairs(type(message.mentions) == "table" and message.mentions or {}) do
		if type(user) == "table" and user.id then
			names[user.id] = display_name(user, guild_id)
		end
	end
	return names
end

local SPOILER = "▒▒▒"
-- Discord's timestamps are whole seconds; anything past year 9999 isn't a date.
local LATEST_TIMESTAMP = 253402300799

-- A `<t:seconds>` tag as a date, or nil to keep the tag as written when it can't be one.
local function timestamp_text(seconds)
	local value = math.tointeger(tonumber(seconds))
	if not value or value > LATEST_TIMESTAMP then
		return nil
	end
	return astral.time.iso(value * 1000, { local_time = true })
end

-- Turns Discord's markup into plain text a picture can show.
local function plain_text(content, names)
	local text = tostring(content or "")
	text = text:gsub("<@!?([%w]+)>", |id| -> "@" .. (names[id] or "user"))
	text = text:gsub("<@&%d+>", "@role")
	text = text:gsub("<#%d+>", "#channel")
	text = text:gsub("<a?(:[%w_]+:)%d+>", "%1")
	text = text:gsub("<t:(%d+)[^>]*>", timestamp_text)
	-- A spoiler is hidden in Discord, so it stays hidden on a card others will see.
	text = text:gsub("||(.-)||", |inner| -> inner:find("%S") and SPOILER or "")
	text = text:gsub("```[%w_+-]*\n?", "")
	for _, marker in ipairs({ "%*%*", "__", "~~", "`" }) do
		text = text:gsub(marker, "")
	end
	text = text:gsub("\n[#>-]+ ", "\n"):gsub("^[#>-]+ ", "")
	text = text:gsub("\n\n\n+", "\n\n")
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function utf8_chars(word)
	local chars = {}
	for _, code in utf8.codes(word) do
		chars[#chars + 1] = utf8.char(code)
	end
	return chars
end

-- astral.image.measure arrived in API 0.1.32; older clients get a slightly generous estimate.
local ESTIMATE = { regular = 0.56, semibold = 0.59, bold = 0.62 }

local function measure(text, size, weight)
	if astral.image.measure then
		return astral.image.measure(text, size, weight)
	end
	return (utf8.len(text) or #text) * size * (ESTIMATE[weight] or ESTIMATE.semibold)
end

local function fits(text, size, width)
	return measure(text, size, astral.FontWeight.Semibold) <= width
end

-- Breaks text into lines no wider than `width`, splitting words only when one is wider than a line.
-- Stops measuring as soon as the card is full, so long messages stay cheap.
local function wrap(text, size, width, max_lines)
	max_lines = max_lines or MAX_LINES
	local lines = {}
	local truncated = false
	local function push(line)
		if #lines >= max_lines then
			truncated = truncated or line != ""
			return false
		end
		lines[#lines + 1] = line
		return true
	end
	for paragraph in (text .. "\n"):gmatch("(.-)\n") do
		local line = ""
		for word in paragraph:gmatch("%S+") do
			local candidate = line == "" and word or (line .. " " .. word)
			if fits(candidate, size, width) then
				line = candidate
			else
				if line != "" and not push(line) then
					break
				end
				line = ""
				if fits(word, size, width) then
					line = word
				else
					for _, char in ipairs(utf8_chars(word)) do
						if fits(line .. char, size, width) then
							line ..= char
						else
							if not push(line) then
								break
							end
							line = char
						end
					end
				end
			end
			if truncated then
				break
			end
		end
		if truncated or not push(line) then
			truncated = true
			break
		end
	end
	while #lines > 0 and lines[#lines] == "" do
		table.remove(lines)
	end
	if truncated and #lines > 0 then
		local last = lines[#lines]
		while last != "" and not fits(last .. "…", size, width) do
			last = last:sub(1, utf8.offset(last, -1) - 1)
		end
		lines[#lines] = last .. "…"
	end
	return lines
end

local function text_size(text)
	local length = utf8.len(text) or #text
	if length < 80 then
		return 34
	elseif length < 200 then
		return 28
	end
	return 24
end

-- Drawing ---------------------------------------------------------------------

local function channel_of(color, shift)
	return (color >> shift) & 0xFF
end

local function blend(from, to, amount)
	local result = 0
	for _, shift in ipairs({ 24, 16, 8, 0 }) do
		local a, b = channel_of(from, shift), channel_of(to, shift)
		result |= (math.floor(a + (b - a) * amount + 0.5) & 0xFF) << shift
	end
	return result
end

local function avatar_color(id)
	local sum = 0
	for index = 1, #tostring(id) do
		sum = (sum * 31 + tostring(id):byte(index)) % 1000003
	end
	return AVATAR_COLORS[sum % #AVATAR_COLORS + 1]
end

local function initial(name)
	local first = utf8_chars(name)[1] or "?"
	return first:upper()
end

local function portrait_text_size(text)
	local length = utf8.len(text) or #text
	if length < 40 then
		return 40
	elseif length < 100 then
		return 32
	elseif length < 200 then
		return 26
	end
	return 22
end

-- Text centred in the box from `x` that is `width` wide. The renderer centres with its own measure,
-- which is exact even where astral.image.measure is missing.
local function centred_text(x, y, width, text, size, weight, color)
	return {
		type = astral.ImageItemType.Text,
		x = x,
		y = y,
		width = width,
		align = "center",
		text = text,
		size = size,
		weight = weight,
		color = color,
	}
end

local function portrait_spec(quote, style)
	local width, height = PORTRAIT_WIDTH, PORTRAIT_HEIGHT
	local items = {}

	-- Stand-in for the avatar, which astral's renderer can't draw: the author's colour and initial.
	local color = avatar_color(quote.author_id)
	items[#items + 1] = { type = astral.ImageItemType.Rect, x = 0, y = 0, w = PORTRAIT_PANEL, h = height, color = color }
	local letter_size = 220
	items[#items + 1] = centred_text(
		0,
		height / 2 - letter_size * 0.6,
		PORTRAIT_PANEL,
		initial(quote.name),
		letter_size,
		astral.FontWeight.Bold,
		0xE6FFFFFF
	)
	-- Fade the panel into black with bands of rising opacity.
	local fade_width = PORTRAIT_PANEL + 24 - PORTRAIT_FADE_FROM
	local band = fade_width / PORTRAIT_FADE_BANDS
	for index = 0, PORTRAIT_FADE_BANDS - 1 do
		local alpha = math.floor(255 * ((index + 1) / PORTRAIT_FADE_BANDS) ^ 1.6 + 0.5)
		items[#items + 1] = {
			type = astral.ImageItemType.Rect,
			x = PORTRAIT_FADE_FROM + index * band,
			y = 0,
			w = band + 1,
			h = height,
			color = (alpha << 24) | (style.from & 0xFFFFFF),
		}
	end

	-- The quote, then "- Name", "@username" and any details, centred as one block.
	local size = portrait_text_size(quote.text)
	local line_height = math.floor(size * 1.3)
	local details = {}
	if setting("date", false) and quote.date then
		details[#details + 1] = quote.date
	end
	local footer = 22 + 34 + (quote.username and 26 or 0) + (#details > 0 and 22 or 0)
	local max_lines = math.max(1, math.floor((height - PORTRAIT_MARGIN * 2 - footer) / line_height))
	local lines = wrap(quote.text, size, PORTRAIT_TEXT_WIDTH, max_lines)
	local y = math.floor((height - (#lines * line_height + footer)) / 2)
	for _, line in ipairs(lines) do
		items[#items + 1] = centred_text(PORTRAIT_TEXT_X, y, PORTRAIT_TEXT_WIDTH, line, size, astral.FontWeight.Regular, style.text)
		y += line_height
	end
	y += 22
	items[#items + 1] = centred_text(PORTRAIT_TEXT_X, y, PORTRAIT_TEXT_WIDTH, "- " .. quote.name, 26, astral.FontWeight.Bold, style.text)
	y += 34
	if quote.username then
		items[#items + 1] = centred_text(PORTRAIT_TEXT_X, y, PORTRAIT_TEXT_WIDTH, "@" .. quote.username, 20, astral.FontWeight.Regular, style.dim)
		y += 26
	end
	if #details > 0 then
		items[#items + 1] = centred_text(PORTRAIT_TEXT_X, y, PORTRAIT_TEXT_WIDTH, table.concat(details, " · "), 15, astral.FontWeight.Regular, style.dim)
	end

	return { width = width, height = height, scale = 2, background = style.from, items = items }
end

local function card_spec(quote, style_key)
	local style = STYLES[style_key] or STYLES[DEFAULT_STYLE]
	if style.layout == "portrait" then
		return portrait_spec(quote, style)
	end
	local inner = WIDTH - PADDING * 2
	local size = text_size(quote.text)
	local line_height = math.floor(size * 1.35)
	local lines = wrap(quote.text, size, inner)

	local items = {}
	local y = PADDING + 40
	local text_items = {}
	for _, line in ipairs(lines) do
		text_items[#text_items + 1] = {
			type = astral.ImageItemType.Text,
			x = PADDING,
			y = y,
			text = line,
			size = size,
			weight = astral.FontWeight.Semibold,
			color = style.text,
			width = inner,
		}
		y += line_height
	end
	y += 28
	local author_y = y
	local height = author_y + AVATAR + PADDING

	-- A diagonal-looking gradient from vertical bands.
	local band = WIDTH / BANDS
	for index = 0, BANDS - 1 do
		items[#items + 1] = {
			type = astral.ImageItemType.Rect,
			x = index * band,
			y = 0,
			w = band + 1,
			h = height,
			color = blend(style.from, style.to, index / (BANDS - 1)),
		}
	end
	items[#items + 1] = {
		type = astral.ImageItemType.Text,
		x = PADDING - 6,
		y = PADDING - 34,
		text = "“",
		size = 96,
		weight = astral.FontWeight.Bold,
		color = style.mark,
	}
	for _, item in ipairs(text_items) do
		items[#items + 1] = item
	end

	local center = PADDING + AVATAR / 2
	local letter = initial(quote.name)
	items[#items + 1] = {
		type = astral.ImageItemType.Circle,
		x = center,
		y = author_y + AVATAR / 2,
		r = AVATAR / 2,
		color = avatar_color(quote.author_id),
	}
	items[#items + 1] = {
		type = astral.ImageItemType.Text,
		x = center - measure(letter, 22, astral.FontWeight.Bold) / 2,
		y = author_y + 10,
		text = letter,
		size = 22,
		weight = astral.FontWeight.Bold,
		color = 0xFFFFFFFF,
	}
	local text_x = PADDING + AVATAR + 16
	items[#items + 1] = {
		type = astral.ImageItemType.Text,
		x = text_x,
		y = author_y + 2,
		text = quote.name,
		size = 20,
		weight = astral.FontWeight.Bold,
		color = style.text,
		width = WIDTH - text_x - PADDING,
	}
	local details = {}
	if quote.username and quote.username != quote.name then
		details[#details + 1] = "@" .. quote.username
	end
	if setting("date", false) and quote.date then
		details[#details + 1] = quote.date
	end
	if #details > 0 then
		items[#items + 1] = {
			type = astral.ImageItemType.Text,
			x = text_x,
			y = author_y + 28,
			text = table.concat(details, " · "),
			size = 15,
			weight = astral.FontWeight.Regular,
			color = style.dim,
			width = WIDTH - text_x - PADDING,
		}
	end

	return { width = WIDTH, height = height, scale = 2, background = style.from, items = items }
end

-- The image that gets sent: 2x, or 1x when 2x is too big to upload.
local function render(quote, style_key)
	local spec = card_spec(quote, style_key)
	local png = astral.image.render(spec)
	if png and #png > MAX_UPLOAD then
		spec.scale = 1
		png = astral.image.render(spec)
	end
	if not png or #png > MAX_UPLOAD then
		return nil, spec
	end
	return png, spec
end

-- The image shown in the sheet: 1x, about a quarter of the bytes, since astral refuses sheets over
-- 256 KiB and the PNG travels inside it as base64.
local PREVIEW_FACTORS = { 0.5, 0.35 }
local SCALED_FIELDS = { "x", "y", "w", "h", "r", "radius", "size", "width", "border_width" }

-- The same card drawn `factor` times as big.
local function shrunk(spec, factor)
	local copy = { width = spec.width * factor, height = spec.height * factor, scale = 1, background = spec.background, items = {} }
	for index, item in ipairs(spec.items) do
		local scaled = {}
		for key, value in pairs(item) do
			scaled[key] = value
		end
		for _, key in ipairs(SCALED_FIELDS) do
			if type(scaled[key]) == "number" then
				scaled[key] *= factor
			end
		end
		if scaled.type == astral.ImageItemType.Text and type(scaled.width) == "number" then
			local extra = scaled.width * (PREVIEW_TEXT_ROOM - 1)
			if scaled.align == "center" then
				scaled.x -= extra / 2
			end
			scaled.width += extra
		end
		copy.items[index] = scaled
	end
	return copy
end

-- astral's PNGs compress poorly (a full Classic card is ~220 KB even at 1x), so the preview is a
-- smaller drawing of the same card.
local function render_preview(quote, style_key)
	local spec = card_spec(quote, style_key)
	local png
	for _, factor in ipairs(PREVIEW_FACTORS) do
		png = astral.image.render(shrunk(spec, factor))
		if png and #png * 4 / 3 <= PREVIEW_LIMIT then
			break
		end
	end
	return png, spec
end

-- Reading the message ----------------------------------------------------------

-- The account's profile picture, or with the setting on the per-server one first (those can be
-- blank, even fully transparent), and Discord's default when there is none.
local function avatar_url(author, guild_id)
	local member = setting("server_avatar", false) and guild_id and author.id and astral.discord.member(guild_id, author.id)
	if type(member) == "table" and type(member.avatar) == "string" and member.avatar != "" then
		return $"{CDN}/guilds/{guild_id}/users/{author.id}/avatars/{member.avatar}.png?size=512"
	end
	if type(author.avatar) == "string" and author.avatar != "" then
		return $"{CDN}/avatars/{author.id}/{author.avatar}.png?size=512"
	end
	local number = math.tointeger(tonumber(author.id)) or 0
	return $"{CDN}/embed/avatars/{(number >> 22) % 6}.png"
end

local function quote_from(message, channel_id, guild_id)
	if type(message) != "table" or type(message.author) != "table" then
		return nil
	end
	local text = plain_text(message.content, mention_names(message, guild_id))
	if text == "" then
		return nil
	end
	-- Far more than twelve lines can hold; the rest is never measured.
	local cut = utf8.offset(text, MAX_CHARS + 1)
	if cut then
		text = text:sub(1, cut - 1)
	end
	local id = message.id
	return {
		text = text,
		name = display_name(message.author, guild_id) or message.author.username or "?",
		username = message.author.username,
		author_id = message.author.id or "0",
		avatar = avatar_url(message.author, guild_id),
		date = id and astral.time.iso(astral.snowflake.timestamp(id), { local_time = true }):sub(1, 10) or nil,
		channel_id = channel_id,
		message_id = id,
	}
end

-- A user mention in the text, which needs Discord's copy of the message for the name.
local MENTION = "<@!?[%w]+>"

local function load_message(channel_id, message_id, done)
	local cached = astral.discord.raw_message(channel_id, message_id)
	if type(cached) != "table" or type(cached.content) != "string" then
		cached = nil
	elseif not cached.content:find(MENTION) then
		return done(cached)
	end
	-- User accounts can't fetch a single message by id ("Only bots can use this endpoint"), so ask
	-- for the messages around it and keep it only if it's really the one.
	astral.discord.request(
		{ method = "GET", path = $"/channels/{channel_id}/messages?around={message_id}&limit=1" },
		function(response)
			local list = response.ok and astral.json.decode(response.body or "")
			local message = type(list) == "table" and list[1]
			-- Without Discord's copy, the cached one still makes a card, with stand-in names.
			done(type(message) == "table" and message.id == message_id and message or cached)
		end
	)
end

-- Sending ----------------------------------------------------------------------

local function fail(step, detail)
	astral.log($"Quote card failed to {step}:", detail)
	astral.ui.toast(t("QUOTE_CARD"), t("FAILED"))
end

local function post(quote, slot)
	local body = {
		content = "",
		attachments = { { id = "0", filename = FILE_NAME, uploaded_filename = slot.upload_filename } },
	}
	if setting("reply", false) then
		body.message_reference = { channel_id = quote.channel_id, message_id = quote.message_id, fail_if_not_exists = false }
		body.allowed_mentions = { replied_user = false, parse = astral.json.array() }
	end
	astral.discord.request(
		{ method = "POST", path = $"/channels/{quote.channel_id}/messages", body = body },
		function(response)
			if not response.ok then
				return fail("post the message", response.status)
			end
			astral.ui.toast(t("QUOTE_CARD"), t("SENT"))
		end
	)
end

local function send(quote, png)
	astral.ui.toast(t("QUOTE_CARD"), t("SENDING"))
	astral.discord.request({
		method = "POST",
		path = $"/channels/{quote.channel_id}/attachments",
		body = { files = { { id = "0", filename = FILE_NAME, file_size = #png, is_clip = false } } },
	}, function(response)
		local slots = response.ok and astral.json.decode(response.body or "")
		local slot = type(slots) == "table" and type(slots.attachments) == "table" and slots.attachments[1]
		if type(slot) != "table" or type(slot.upload_url) != "string" then
			return fail("reserve an upload", response.status)
		end
		astral.net.request({
			method = "PUT",
			url = slot.upload_url,
			headers = { ["content-type"] = "application/octet-stream" },
			body_base64 = astral.base64.encode(png),
			timeout_ms = 30000,
		}, function(put)
			if not put or not put.ok then
				return fail("upload the image", put and put.status)
			end
			post(quote, slot)
		end)
	end)
end

-- The Voids API ----------------------------------------------------------------

-- Asks Voids for the classic card. `done(url)` gets the hosted image's https link, or nil.
local function fetch_voids(quote, done)
	local body = astral.json.encode({
		text = quote.text,
		avatar = quote.avatar,
		username = quote.username or quote.name,
		display_name = quote.name,
		color = setting("color", true),
		watermark = "",
	})
	astral.net.request({
		method = "POST",
		url = VOIDS_URL,
		headers = { ["content-type"] = "application/json" },
		body = body,
		timeout_ms = VOIDS_TIMEOUT_MS,
	}, function(response)
		local reply = response and response.ok and (response.json or astral.json.decode(response.body or ""))
		local url = type(reply) == "table" and reply.url
		if type(url) != "string" or not url:find("^https://") then
			astral.log("Voids didn't return a quote image:", response and response.status, response and response.error)
			return done(nil)
		end
		done(url)
	end)
end

-- Downloads the hosted card for sending. `done(png)` gets the bytes, or nil.
local function download(url, done)
	astral.net.request({ url = url, timeout_ms = VOIDS_TIMEOUT_MS }, function(response)
		local png = response and response.ok and response.body_base64 and astral.base64.decode(response.body_base64)
		if not png or png:sub(2, 4) != "PNG" or #png > MAX_UPLOAD then
			astral.log("Couldn't download the quote image:", response and response.status, response and response.error)
			return done(nil)
		end
		done(png)
	end)
end

-- The preview sheet ------------------------------------------------------------

-- Discord's native sheets, which astral uses whenever it can, don't draw web items, so a preview is
-- an image item with the PNG embedded. Nothing when it's too big for astral's 256 KiB sheet limit.
local function embedded(png)
	local url = "data:image/png;base64," .. astral.base64.encode(png)
	return #url <= PREVIEW_LIMIT and url or nil
end

-- astral's mount redraws the sheet after every action handler returns, and redrawing a closed sheet
-- is an error that stops the plugin. So a handler closes the sheet on the next tick instead.
-- Discord's long-press menu under it (`keep_menu`) is left for the user to close: closing it from
-- here (astral's dismiss call) only hides it, and Discord then treats it as open until it pops back up.
local function close_later(sheet)
	astral.time.after(0, function()
		pcall(sheet.close)
	end)
end

local function open_preview(quote)
	local initial_style = setting("style", DEFAULT_STYLE)
	local use_service = setting("service", true)
	local cache = {}
	-- The Voids image for classic: nil before asking, "loading", false when it failed, or a table.
	local remote
	local view

	-- What to show and send for a style: { url, width, height, hosted }, "loading", or nil. `url`
	-- is the preview (nil when too big to show), and `hosted` marks a Voids image to send as is.
	local function drawn(style_key)
		if style_key == "classic" and use_service and remote != false then
			return remote or "loading"
		end
		if cache[style_key] == nil then
			local png, spec = render_preview(quote, style_key)
			cache[style_key] = png and { url = embedded(png), width = spec.width, height = spec.height } or false
		end
		return cache[style_key] or nil
	end

	local function ask_voids()
		if remote != nil or not use_service then
			return
		end
		remote = "loading"
		fetch_voids(quote, function(url)
			remote = url and { url = url, width = VOIDS_WIDTH, height = VOIDS_HEIGHT, hosted = true } or false
			if view then
				-- The sheet may have been closed meanwhile.
				pcall(view.update, {})
			end
		end)
	end

	local function preview_item(card)
		if card == "loading" then
			return astral.ui.build.text(t("LOADING"))
		elseif not card then
			return astral.ui.build.text(t("RENDER_FAILED"))
		elseif not card.url then
			return astral.ui.build.text(t("PREVIEW_UNAVAILABLE"))
		end
		-- Without a width, Discord's image view picks a narrow box and crops the card to a strip.
		return astral.ui.build.image(card.url, {
			width = PREVIEW_WIDTH,
			height = math.floor(PREVIEW_WIDTH * card.height / card.width),
			fit = "contain",
		})
	end

	if initial_style == "classic" then
		ask_voids()
	end
	if initial_style != "classic" or not use_service then
		if not drawn(initial_style) then
			astral.ui.toast(t("QUOTE_CARD"), t("RENDER_FAILED"))
			return
		end
	end

	local opened, result = pcall(astral.ui.mount, function(state)
		local card = drawn(state.style)
		local style_buttons = {}
		for _, key in ipairs(STYLE_ORDER) do
			style_buttons[#style_buttons + 1] = {
				label = t(STYLE_LABEL[key]),
				action = "style:" .. key,
				style = key == state.style and astral.ButtonStyle.Primary or astral.ButtonStyle.Secondary,
			}
		end
		return {
			title = t("QUOTE_CARD"),
			expanded = true,
			items = {
				preview_item(card),
				state.style == "classic" and use_service and remote == false and astral.ui.build.text(t("SERVICE_FAILED")),
				astral.ui.build.heading(t("STYLE")),
				astral.ui.build.buttons(style_buttons),
			},
			footer = {
				astral.ui.build.buttons({
					{ label = t("CANCEL"), action = "cancel", style = astral.ButtonStyle.Secondary },
					{ label = t("SEND"), action = "send", style = astral.ButtonStyle.Primary, disabled = type(card) != "table" },
				}),
			},
		}
	end, { style = initial_style }, {
		style = function(_, _, key)
			if STYLES[key] then
				if key == "classic" then
					ask_voids()
				end
				return { style = key }
			end
			return nil
		end,
		cancel = function(_, _, _, sheet)
			close_later(sheet)
			return nil
		end,
		send = function(state, _, _, sheet)
			local card = drawn(state.style)
			if type(card) != "table" then
				return nil
			end
			close_later(sheet)
			if card.hosted then
				-- Voids already made the final image.
				download(card.url, function(png)
					if png then
						send(quote, png)
					else
						astral.ui.toast(t("QUOTE_CARD"), t("FAILED"))
					end
				end)
				return nil
			end
			-- The other styles are drawn again at full size.
			local png = render(quote, state.style)
			if png then
				send(quote, png)
			else
				astral.ui.toast(t("QUOTE_CARD"), t("RENDER_FAILED"))
			end
			return nil
		end,
	})
	if opened then
		view = result
	else
		astral.log("Quote card sheet failed to open:", result)
		astral.ui.toast(t("QUOTE_CARD"), t("SHEET_FAILED"))
	end
end

local function has_text(node)
	local message = node:message()
	return type(message) == "table" and type(message.content) == "string" and message.content:find("%S") != nil
end

astral.ui.message_action(t("MAKE_QUOTE"), function(node)
	local channel_id, message_id, guild_id = node.channel_id, node.message_id, node.guild_id
	load_message(channel_id, message_id, function(message)
		if type(message) != "table" or type(message.author) != "table" then
			astral.ui.toast(t("QUOTE_CARD"), t("LOAD_FAILED"))
			return
		end
		local quote = quote_from(message, channel_id, guild_id)
		if not quote then
			astral.ui.toast(t("QUOTE_CARD"), t("NOTHING_TO_QUOTE"))
			return
		end
		open_preview(quote)
	end)
end, { icon = "res://ic_mana_quote", when = has_text, keep_menu = true })

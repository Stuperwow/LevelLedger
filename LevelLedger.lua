-- LevelLedger
-- A per-level ledger for each character: how long each level took (from the game's own /played
-- timer, so it's exact and survives logouts), XP gained and XP per hour, kills, quests, deaths, and
-- gold earned and spent broken down by where it came from - plus the same numbers per zone and per
-- play session. /ledger opens it.

local ADDON_NAME = ...
local db, char, me
local IsSecret = issecretvalue or function() return false end

local function Print(msg) print("|cffe6c35cLevelLedger|r: " .. msg) end

------------------------------------------------------------------------
-- Formatting
------------------------------------------------------------------------

local function MyName()
	local first, surname = UnitName("player")
	if type(surname) == "string" and surname ~= "" then return first .. " " .. surname end
	return first
end

-- Coloured letters (chat) or plain (shared to other players)
local function Money(c, signed, plain)
	c = math.floor(c or 0)
	local neg = c < 0
	c = math.abs(c)
	local g, s, cp = math.floor(c / 10000), math.floor((c % 10000) / 100), c % 100
	local parts = {}
	local G, S, C = "|cffffd700g|r", "|cffc7c7cfs|r", "|cffeda55fc|r"
	if plain then G, S, C = "g", "s", "c" end
	if g > 0 then parts[#parts + 1] = g .. G end
	if s > 0 then parts[#parts + 1] = s .. S end
	if cp > 0 or #parts == 0 then parts[#parts + 1] = cp .. C end
	local txt = table.concat(parts, " ")
	if signed and not plain then return (neg and "|cffff6060-|r" or "|cff60ff60+|r") .. txt end
	return (neg and "-" or "") .. txt
end

-- Coin icons, like the bags and AutoBiographer (used in the window)
local GOLD_ICON = "|TInterface\\MoneyFrame\\UI-GoldIcon:12:12:2:0|t"
local SILVER_ICON = "|TInterface\\MoneyFrame\\UI-SilverIcon:12:12:2:0|t"
local COPPER_ICON = "|TInterface\\MoneyFrame\\UI-CopperIcon:12:12:2:0|t"
local function Coins(c, signed)
	if db and db.opt and db.opt.icons == false then return Money(c, signed) end
	c = math.floor(c or 0)
	local neg = c < 0
	c = math.abs(c)
	local g, s, cp = math.floor(c / 10000), math.floor((c % 10000) / 100), c % 100
	local showCopper = not (db and db.opt and db.opt.copper == false) or (g == 0 and s == 0)
	local parts = {}
	if g > 0 then parts[#parts + 1] = g .. GOLD_ICON end
	if s > 0 then parts[#parts + 1] = s .. SILVER_ICON end
	if showCopper and (cp > 0 or #parts == 0) then parts[#parts + 1] = cp .. COPPER_ICON end
	if #parts == 0 then parts[1] = "0" .. COPPER_ICON end
	local txt = table.concat(parts, " ")
	if neg then txt = "|cffff6060-|r" .. txt end
	return txt
end

local function Dur(sec)
	sec = math.floor(sec or 0)
	if sec <= 0 then return "-" end
	local d, h, m = math.floor(sec / 86400), math.floor((sec % 86400) / 3600), math.floor((sec % 3600) / 60)
	if d > 0 then return ("%dd %dh %dm"):format(d, h, m) end
	if h > 0 then return ("%dh %dm"):format(h, m) end
	return ("%dm"):format(math.max(1, m))
end

local function Num(n)
	n = math.floor(n or 0)
	local s = tostring(n)
	while true do
		local r, k = s:gsub("^(-?%d+)(%d%d%d)", "%1,%2")
		s = r
		if k == 0 then break end
	end
	return s
end

local function Rate(amount, sec)
	if not sec or sec < 60 then return nil end
	return amount / sec * 3600
end
local function PerHour(amount, sec)
	local r = Rate(amount, sec)
	return r and Num(r) or "-"
end

local function Strip(s) return (s:gsub("|T.-|t", ""):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")) end

------------------------------------------------------------------------
-- Gold sources: what was open when your money changed
------------------------------------------------------------------------

local GAIN_LABEL = {
	loot = "Looted", quest = "Quest rewards", vendor = "Sold to vendors", mail = "Mail & AH sales",
	trade = "Trades", ah = "Auction House", other = "Other income",
}
local SPEND_LABEL = {
	vendor = "Bought from vendors", repair = "Repairs", trainer = "Training", flight = "Flights",
	ah = "AH deposits & bids", mail = "Postage & COD", trade = "Trades", quest = "Quests", other = "Other spending",
}
local SOURCE_LABEL = {
	loot = "Looting", quest = "Quests", vendor = "Vendors", mail = "Mail", trade = "Trades", ah = "Auction House",
	repair = "Repairs", trainer = "Training", flight = "Flights", other = "Other",
}

local open = {}          -- windows open right now: open.vendor = true...
local recent = {}        -- short-lived: recent.quest = GetTime() of last turn-in
local function Recent(k, secs) return recent[k] and GetTime() - recent[k] < (secs or 2) end

local WINDOWS = { "mail", "ah", "trade", "trainer", "flight", "vendor", "loot" }

local function MoneySource(delta)
	if delta < 0 and Recent("repair", 2) then recent.repair = nil return "repair" end
	if open.quest or Recent("quest", 2) then return "quest" end
	-- A window that's open right now wins over one that just closed.
	for _, k in ipairs(WINDOWS) do if open[k] then return k end end
	local best, bestAt
	for _, k in ipairs(WINDOWS) do
		if Recent(k, 2) and (not bestAt or recent[k] > bestAt) then best, bestAt = k, recent[k] end
	end
	return best or "other"
end

------------------------------------------------------------------------
-- Data
------------------------------------------------------------------------

local session            -- the current session record
local lastXP, lastMax, lastLevel, lastMoney
local playedSync         -- { levelTime = server seconds at this level, at = GetTime() when we got it }
local pendingQuestXP = 0 -- quest XP announced by QUEST_TURNED_IN, waiting for the XP update
local pendingKillXP = 0  -- kill XP from the combat XP message, waiting for the XP update
local knownLevel         -- from PLAYER_LEVEL_UP, in case UnitLevel lags behind for a moment
local creatingFromDing = false

local function CurLevel() return lastLevel or UnitLevel("player") end

local function LevelRec(level)
	local L = char.levels[level]
	if not L then
		L = { started = time(), xp = 0, xpQuest = 0, xpKill = 0, kills = 0, quests = 0, deaths = 0,
			gained = 0, spent = 0, gain = {}, spend = {}, played = 0, tracked = 0, zones = {} }
		-- A level we didn't see start is only partly recorded (XP and gold; time is exact).
		if not creatingFromDing then L.partial = true end
		char.levels[level] = L
	end
	L.zones = L.zones or {}
	return L
end

local function ZoneName()
	local z = GetRealZoneText and GetRealZoneText()
	if not z or z == "" or IsSecret(z) then z = GetZoneText and GetZoneText() end
	if not z or z == "" or IsSecret(z) then z = "Unknown" end
	return z
end

local function ZoneRec(L, zone)
	zone = zone or ZoneName()
	local Z = L.zones[zone]
	if not Z then
		Z = { time = 0, xp = 0, kills = 0, quests = 0, deaths = 0, gained = 0, spent = 0 }
		L.zones[zone] = Z
	end
	return Z
end

-- Logged-in time, credited to the current level and zone as it passes.
local accrueAt, accrueLevel, accrueZone
local function Accrue()
	if not char or not accrueAt then return end
	local now = GetTime()
	local dt = now - accrueAt
	accrueAt = now
	if dt <= 0 or dt > 3600 then return end
	local L = LevelRec(accrueLevel or CurLevel())
	L.tracked = (L.tracked or 0) + dt
	local Z = ZoneRec(L, accrueZone)
	Z.time = Z.time + dt
end

-- Seconds played at the current level: the server's number plus what's passed since.
local function PlayedAtLevel()
	local L = char.levels[CurLevel()]
	if playedSync then return playedSync.levelTime + (GetTime() - playedSync.at) end
	return L and L.played or 0
end

local function SaveCurrentPlayed()
	local L = char.levels[CurLevel()]
	if L and playedSync then L.played = math.max(L.played or 0, PlayedAtLevel()) end
end

------------------------------------------------------------------------
-- Quietly asking the game for /played
------------------------------------------------------------------------

local quietPlayed = 0
local function HookPlayedDisplay()
	local function wrap(tbl, key)
		local orig = tbl and tbl[key]
		if type(orig) ~= "function" then return end
		tbl[key] = function(...)
			if quietPlayed > 0 then quietPlayed = quietPlayed - 1 return end
			return orig(...)
		end
	end
	wrap(ChatFrameUtil, "DisplayTimePlayed")
	wrap(_G, "ChatFrame_DisplayTimePlayed")
end

local function AskPlayed()
	if not RequestTimePlayed then return end
	quietPlayed = quietPlayed + 1
	RequestTimePlayed()
	C_Timer.After(10, function() if quietPlayed > 0 then quietPlayed = quietPlayed - 1 end end)
end

------------------------------------------------------------------------
-- Tracking
------------------------------------------------------------------------

local RefreshWindow -- forward

local function OnMoney()
	local now = GetMoney()
	if lastMoney == nil then lastMoney = now return end
	local delta = now - lastMoney
	lastMoney = now
	if delta == 0 then return end
	local L = LevelRec(CurLevel())
	local Z = ZoneRec(L)
	local src = MoneySource(delta)
	if delta > 0 then
		L.gained = L.gained + delta
		L.gain[src] = (L.gain[src] or 0) + delta
		Z.gained = Z.gained + delta
		session.gained = session.gained + delta
	else
		L.spent = L.spent - delta
		L.spend[src] = (L.spend[src] or 0) - delta
		Z.spent = Z.spent - delta
		session.spent = session.spent - delta
	end
	if RefreshWindow then RefreshWindow() end
end

local function AddXP(L, amount, quest, kill)
	L.xp = L.xp + amount
	L.xpQuest = L.xpQuest + quest
	L.xpKill = L.xpKill + kill
	local Z = ZoneRec(L)
	Z.xp = Z.xp + amount
end

local function OnXP()
	local xp, max, level = UnitXP("player"), UnitXPMax("player"), UnitLevel("player")
	if knownLevel and knownLevel > level then level = knownLevel end
	if lastXP == nil then lastXP, lastMax, lastLevel = xp, max, level return end
	-- XP never goes down except on a ding, even if the level number hasn't caught up yet
	if level == lastLevel and xp < lastXP then level = lastLevel + 1 end
	local gained
	if level > lastLevel then
		-- Dinged: finish the old level, start the new one.
		local toFinish = math.max(0, lastMax - lastXP)
		local old = LevelRec(lastLevel)
		local q = math.min(pendingQuestXP, toFinish)
		local k = math.min(pendingKillXP, toFinish - q)
		AddXP(old, toFinish, q, k)
		pendingQuestXP, pendingKillXP = pendingQuestXP - q, pendingKillXP - k
		gained = toFinish + xp
		creatingFromDing = true
		if lastLevel + 1 < level then -- several levels at once (rare)
			for l = lastLevel + 1, level - 1 do LevelRec(l).ended = time() end
		end
		local new = LevelRec(level)
		creatingFromDing = false
		local q2 = math.min(pendingQuestXP, xp)
		local k2 = math.min(pendingKillXP, xp - q2)
		AddXP(new, xp, q2, k2)
	elseif level == lastLevel then
		gained = xp - lastXP
		if gained < 0 then gained = 0 end
		local L = LevelRec(level)
		local q = math.min(pendingQuestXP, gained)
		local k = math.min(pendingKillXP, gained - q)
		AddXP(L, gained, q, k)
	else
		gained = 0
	end
	pendingQuestXP, pendingKillXP = 0, 0
	session.xp = session.xp + (gained or 0)
	lastXP, lastMax, lastLevel = xp, max, level
	if RefreshWindow then RefreshWindow() end
end

local function OnLevelUp(newLevel)
	-- Close the old level with the server's final time, then ask for the new level's.
	Accrue()
	accrueLevel = newLevel
	knownLevel = newLevel
	local oldLevel = newLevel - 1
	local old = char.levels[oldLevel]
	if old then
		if playedSync then old.played = math.max(old.played or 0, playedSync.levelTime + (GetTime() - playedSync.at)) end
		old.ended = time()
		old.complete = true
		-- Wait a moment so the XP that finished the level has been counted.
		if db.opt.dingChat ~= false then
			C_Timer.After(1, function()
				Print(("level %d took %s played, %s XP, gold %s."):format(oldLevel, Dur(old.played), Num(old.xp),
					Money(old.gained - old.spent, true)))
			end)
		end
	end
	creatingFromDing = true
	LevelRec(newLevel)
	creatingFromDing = false
	playedSync = { levelTime = 0, at = GetTime() }
	session.levelsGained = (session.levelsGained or 0) + 1
	C_Timer.After(3, AskPlayed)
end

------------------------------------------------------------------------
-- Reputation
------------------------------------------------------------------------

local REP_GAP = 300 -- gains closer together than this count as one stretch of "earning" time
local lastRepGain = {} -- [faction] = GetTime() of the last gain (this session)

local function RepRec(L, f)
	L.rep = L.rep or {}
	local R = L.rep[f]
	if not R then
		R = { gained = 0, lost = 0, active = 0, zones = {} }
		L.rep[f] = R
	end
	return R
end

-- Turn the game's own "Reputation with %s increased by %d." strings into patterns, so this
-- works whatever language the client is in. Bonus versions are tried first.
local repPatterns
local function BuildRepPatterns()
	repPatterns = {}
	local function add(fmt, sign)
		if type(fmt) ~= "string" then return end
		local p = fmt:gsub("%%%d%$s", "\1"):gsub("%%%d%$d", "\2"):gsub("%%%.%df", "\4"):gsub("%%s", "\1"):gsub("%%d", "\2")
		p = p:gsub("([%(%)%.%+%-%*%?%[%]%^%$%%])", "%%%1")
		p = "^" .. p:gsub("\1", "(.+)"):gsub("\2", "(%%d+)"):gsub("\4", "[%%d%%.]+")
		repPatterns[#repPatterns + 1] = { p, sign }
	end
	add(FACTION_STANDING_INCREASED_DOUBLE_BONUS, 1)
	add(FACTION_STANDING_INCREASED_ACH_BONUS, 1)
	add(FACTION_STANDING_INCREASED_BONUS, 1)
	add(FACTION_STANDING_INCREASED, 1)
	add(FACTION_STANDING_DECREASED, -1)
	-- English fallbacks
	repPatterns[#repPatterns + 1] = { "^Reputation with (.+) increased by (%d+)", 1 }
	repPatterns[#repPatterns + 1] = { "^Reputation with (.+) decreased by (%d+)", -1 }
end

local function ParseRep(msg)
	if not repPatterns then BuildRepPatterns() end
	for _, pp in ipairs(repPatterns) do
		local f, n = msg:match(pp[1])
		if f and tonumber(n) then return f, tonumber(n) * pp[2] end
	end
end

-- Current standing of every faction you can see in the reputation panel.
local function ScanFactions()
	if not char then return end
	char.repInfo = char.repInfo or {}
	local function store(name, reaction, cur, max, isHeader)
		if not name or isHeader or IsSecret(name) then return end
		char.repInfo[name] = { reaction = reaction, cur = cur, max = max, at = time() }
	end
	if C_Reputation and C_Reputation.GetNumFactions and C_Reputation.GetFactionDataByIndex then
		local ok, n = pcall(C_Reputation.GetNumFactions)
		for i = 1, (ok and n or 0) do
			local okD, d = pcall(C_Reputation.GetFactionDataByIndex, i)
			if okD and d and d.name then
				local lo, hi = d.currentReactionThreshold or 0, d.nextReactionThreshold or 0
				local hasRep = d.isHeaderWithRep or not d.isHeader
				store(d.name, d.reaction, (d.currentStanding or 0) - lo, hi - lo, not hasRep)
			end
		end
	elseif GetNumFactions and GetFactionInfo then
		for i = 1, GetNumFactions() do
			local name, _, standingID, barMin, barMax, barValue, _, _, isHeader, _, hasRep = GetFactionInfo(i)
			store(name, standingID, (barValue or 0) - (barMin or 0), (barMax or 0) - (barMin or 0), isHeader and not hasRep)
		end
	end
end

local function StandingLabel(reaction)
	local label = reaction and _G["FACTION_STANDING_LABEL" .. reaction]
	if not label then return "?" end
	local col = FACTION_BAR_COLORS and FACTION_BAR_COLORS[reaction]
	if col then return ("|cff%02x%02x%02x%s|r"):format(col.r * 255, col.g * 255, col.b * 255, label) end
	return label
end

local scanPending
local function OnRepMessage(msg)
	if type(msg) ~= "string" or IsSecret(msg) then return end
	local f, n = ParseRep(msg)
	if not f then return end
	local L = LevelRec(CurLevel())
	local R = RepRec(L, f)
	local now = GetTime()
	local prev = lastRepGain[f]
	session.rep = session.rep or {}
	local S = session.rep[f] or { amount = 0, active = 0 }
	session.rep[f] = S
	if n > 0 then
		R.gained = R.gained + n
		-- Time between gains counts as time spent earning this faction's rep.
		if prev and now - prev <= REP_GAP then R.active = R.active + (now - prev); S.active = S.active + (now - prev) end
		lastRepGain[f] = now
	else
		R.lost = R.lost - n
	end
	S.amount = S.amount + n
	local z = ZoneName()
	R.zones[z] = (R.zones[z] or 0) + n
	if not scanPending then
		scanPending = true
		C_Timer.After(1, function() scanPending = false; ScanFactions(); if RefreshWindow then RefreshWindow() end end)
	end
end

local function TopRep(t, n, key)
	local list = {}
	for f, v in pairs(t or {}) do
		local amt = type(v) == "table" and (v[key or "amount"] or 0) or v
		if amt ~= 0 then list[#list + 1] = { f, amt, type(v) == "table" and v or nil } end
	end
	table.sort(list, function(a, b) return a[2] > b[2] end)
	local out = {}
	for i = 1, math.min(n, #list) do out[i] = list[i] end
	return out, #list
end

------------------------------------------------------------------------
-- Building the table rows for each view
------------------------------------------------------------------------

-- Column: { key, label, weight, kind, tip }   kind: text | dur | num | money | net | pct
local MONEY_TIP_GAIN = "All increases in your money while at these levels: loot, quests, sales, mail, trades."
local MONEY_TIP_LOST = "All decreases in your money: purchases, repairs, training, flights, postage, trades."
local MONEY_TIP_NET = "Money gained minus money lost - not your wallet balance."
local VIEWS = {
	{ key = "levels", label = "Levels", cols = {
		{ "level", "Level", 0.75, "text", "The level these numbers were recorded at.\n|cffffd200*|r partial recording (installed partway through the level - its time is exact, XP and gold count from install).\n|cffffd200+|r the level you're on now." },
		{ "played", "Played", 1.1, "dur", "Time played at this level, from the game's /played timer." },
		{ "xp", "XP Gained", 1.0, "num", "All XP earned at this level. Hover a row for the quest / kill split." },
		{ "xph", "XP/hour", 0.9, "num", "XP divided by time played at this level. On partial levels it uses only the time since install." },
		{ "gained", "Money Gained", 1.35, "money", MONEY_TIP_GAIN },
		{ "spent", "Money Lost", 1.35, "money", MONEY_TIP_LOST },
		{ "net", "Money Net", 1.35, "net", MONEY_TIP_NET },
		{ "kills", "Kills", 0.65, "num", "Kills that gave XP." },
		{ "quests", "Quests", 0.65, "num", "Quests turned in." },
		{ "deaths", "Deaths", 0.65, "num", "Times you died." },
	} },
	{ key = "zones", label = "Zones", cols = {
		{ "zone", "Zone", 1.6, "text", "Where you were. Covers everything recorded since version 1.1 of LevelLedger." },
		{ "time", "Time", 1.0, "dur", "Logged-in time spent in this zone." },
		{ "xp", "XP Gained", 1.0, "num", "XP earned in this zone." },
		{ "xph", "XP/hour", 0.9, "num", "XP divided by time spent in this zone." },
		{ "gained", "Money Gained", 1.3, "money", MONEY_TIP_GAIN },
		{ "spent", "Money Lost", 1.3, "money", MONEY_TIP_LOST },
		{ "net", "Money Net", 1.3, "net", MONEY_TIP_NET },
		{ "kills", "Kills", 0.6, "num", "Kills that gave XP." },
		{ "quests", "Quests", 0.6, "num", "Quests turned in." },
		{ "deaths", "Deaths", 0.6, "num", "Times you died." },
	} },
	{ key = "sessions", label = "Sessions", cols = {
		{ "date", "Date", 1.2, "text", "When the session started. A /reload or relog within 5 minutes continues the same session." },
		{ "length", "Length", 0.9, "dur", "How long you were logged in." },
		{ "xp", "XP Gained", 0.95, "num", "XP earned this session." },
		{ "xph", "XP/hour", 0.85, "num", "XP divided by session length." },
		{ "gained", "Money Gained", 1.25, "money", MONEY_TIP_GAIN },
		{ "spent", "Money Lost", 1.25, "money", MONEY_TIP_LOST },
		{ "net", "Money Net", 1.25, "net", MONEY_TIP_NET },
		{ "kills", "Kills", 0.55, "num", "Kills that gave XP (tracked since version 1.1)." },
		{ "quests", "Quests", 0.6, "num", "Quests turned in." },
		{ "levels", "Levels", 0.75, "text", "The level you started at, and where you ended." },
	} },
	{ key = "rep", label = "Reputation", cols = {
		{ "faction", "Faction", 1.7, "text", "Every faction you gained (or lost) reputation with in the selected levels." },
		{ "standing", "Standing", 0.9, "text", "Where you stand now (as of the last time this character logged in or gained rep)." },
		{ "progress", "Progress", 1.1, "text", "Rep into the current standing, out of what the standing needs." },
		{ "rep", "Rep Gained", 0.9, "num", "Reputation gained minus any lost, in the selected levels. Hover a row for the split by zone." },
		{ "reph", "Rep/hour", 0.85, "num", "Rep gained divided by the time you spent earning it: the time between gains that came less than 5 minutes apart. So breaks, travel and AFK don't drag the rate down." },
		{ "active", "Time Earning", 0.95, "durdash", "Time spent earning this faction's rep (gains less than 5 minutes apart)." },
		{ "nextIn", "Next Standing", 1.0, "eta", "Roughly how long until the next standing at your Rep/hour pace." },
	} },
	{ key = "sources", label = "Gold sources", cols = {
		{ "source", "Source", 1.5, "text", "Where the money came from or went, judged by what window was open when it changed." },
		{ "gained", "Money Gained", 1.4, "money", "Money that came in from this source." },
		{ "gainPct", "% of Gained", 0.9, "pct", "Share of all money gained in the selected levels." },
		{ "spent", "Money Lost", 1.4, "money", "Money that went out to this source." },
		{ "spentPct", "% of Lost", 0.9, "pct", "Share of all money lost in the selected levels." },
		{ "net", "Money Net", 1.4, "net", "Gained minus lost for this source." },
	} },
}
local VIEW_BY_KEY = {}
for _, v in ipairs(VIEWS) do VIEW_BY_KEY[v.key] = v end

local function UI() return db.ui end

-- Levels the current filter covers, given the character's recorded levels.
local function LevelRange(c)
	local lo, hi
	for l in pairs(c.levels) do
		lo = (not lo or l < lo) and l or lo
		hi = (not hi or l > hi) and l or hi
	end
	if not lo then return nil end
	local f = UI().filter
	if f == "current" then return hi, hi
	elseif f == "last5" then return math.max(lo, hi - 4), hi
	elseif f == "last10" then return math.max(lo, hi - 9), hi
	elseif f == "custom" then
		local a, b = UI().minL or lo, UI().maxL or hi
		if a > b then a, b = b, a end
		return a, b
	end
	return lo, hi
end

local function IsCurrent(c, l) return c == char and l == CurLevel() end

local function LevelPlayed(c, l, L)
	if IsCurrent(c, l) then return PlayedAtLevel() end
	return L.played or 0
end

-- Time to divide XP by: full /played for levels we saw start; tracked time for partial ones.
local function RateTime(c, l, L)
	if L.partial then return L.tracked end
	local p = LevelPlayed(c, l, L)
	return p > 0 and p or L.tracked
end

local function LevelsIn(c, lo, hi)
	local list = {}
	for l, L in pairs(c.levels) do if l >= lo and l <= hi then list[#list + 1] = l end end
	return list
end

local function BuildRows(c, viewKey)
	local rows = {}
	local lo, hi = LevelRange(c)
	if not lo then return rows, nil, nil end
	if viewKey == "levels" then
		for _, l in ipairs(LevelsIn(c, lo, hi)) do
			local L = c.levels[l]
			local played = LevelPlayed(c, l, L)
			local cur = IsCurrent(c, l)
			local mark = (L.partial and "*" or "") .. (cur and "+" or "")
			rows[#rows + 1] = {
				level = l, levelText = l .. mark, played = played, xp = L.xp, xph = Rate(L.xp, RateTime(c, l, L)),
				gained = L.gained, spent = L.spent, net = L.gained - L.spent, kills = L.kills or 0,
				quests = L.quests or 0, deaths = L.deaths or 0, rateTime = RateTime(c, l, L),
				search = ("level %d %s"):format(l, mark), L = L, cur = cur,
			}
		end
	elseif viewKey == "zones" then
		local agg = {}
		for _, l in ipairs(LevelsIn(c, lo, hi)) do
			for zone, Z in pairs(c.levels[l].zones or {}) do
				local a = agg[zone]
				if not a then
					a = { zone = zone, time = 0, xp = 0, gained = 0, spent = 0, kills = 0, quests = 0, deaths = 0, levels = {} }
					agg[zone] = a
				end
				a.time = a.time + (Z.time or 0); a.xp = a.xp + (Z.xp or 0)
				a.gained = a.gained + (Z.gained or 0); a.spent = a.spent + (Z.spent or 0)
				a.kills = a.kills + (Z.kills or 0); a.quests = a.quests + (Z.quests or 0); a.deaths = a.deaths + (Z.deaths or 0)
				a.levels[#a.levels + 1] = l
			end
		end
		for zone, a in pairs(agg) do
			a.net = a.gained - a.spent
			a.xph = Rate(a.xp, a.time)
			a.rateTime = a.time
			a.search = zone:lower()
			table.sort(a.levels)
			rows[#rows + 1] = a
		end
	elseif viewKey == "sessions" then
		local list = {}
		for _, s in ipairs(c.sessions or {}) do list[#list + 1] = s end
		if c == char and session then
			list[#list + 1] = { start = session.start, length = GetTime() - session.startAt, xp = session.xp, gained = session.gained,
				spent = session.spent, kills = session.kills, quests = session.quests, levelStart = session.levelStart,
				levelsGained = session.levelsGained, now = true }
		end
		for _, s in ipairs(list) do
			local lS = s.levelStart or 0
			local lE = lS + (s.levelsGained or 0)
			if lE >= lo and lS <= hi then
				local d = s.now and "Now" or date("%b %d  %I:%M %p", s.start or 0)
				rows[#rows + 1] = {
					date = d, dateSort = s.start or 0, length = s.length or 0, xp = s.xp or 0, xph = Rate(s.xp or 0, s.length),
					gained = s.gained or 0, spent = s.spent or 0, net = (s.gained or 0) - (s.spent or 0), kills = s.kills or 0,
					quests = s.quests or 0, levels = lE ~= lS and (lS .. " - " .. lE) or tostring(lS), levelsSort = lS + (s.levelsGained or 0) / 100,
					rateTime = s.length or 0, search = (d .. " level " .. lS .. " " .. lE):lower(), s = s, now = s.now,
				}
			end
		end
	elseif viewKey == "rep" then
		local agg = {}
		for _, l in ipairs(LevelsIn(c, lo, hi)) do
			for f, R in pairs(c.levels[l].rep or {}) do
				local a = agg[f]
				if not a then
					a = { faction = f, gainedOnly = 0, lost = 0, active = 0, zones = {}, levels = {} }
					agg[f] = a
				end
				a.gainedOnly = a.gainedOnly + (R.gained or 0)
				a.lost = a.lost + (R.lost or 0)
				a.active = a.active + (R.active or 0)
				for z, v in pairs(R.zones or {}) do a.zones[z] = (a.zones[z] or 0) + v end
				a.levels[#a.levels + 1] = l
			end
		end
		for f, a in pairs(agg) do
			a.rep = a.gainedOnly - a.lost
			a.reph = Rate(a.gainedOnly, a.active)
			local info = c.repInfo and c.repInfo[f]
			if info then
				a.standing = StandingLabel(info.reaction)
				a.standingSort = (info.reaction or 0) * 100 + ((info.max or 0) > 0 and info.cur / info.max or 0)
				if (info.max or 0) > 0 then
					a.progress = ("%s / %s"):format(Num(info.cur), Num(info.max))
					a.progressSort = info.cur / info.max
					local left = info.max - info.cur
					a.nextIn = (a.reph and a.reph > 0 and left > 0) and left / a.reph * 3600 or nil
				else
					a.progress, a.progressSort, a.nextIn = "|cff888888max|r", 2, -1
				end
			else
				a.standing, a.standingSort, a.progress, a.progressSort = "|cff888888?|r", -1, "|cff888888-|r", -1
			end
			a.search = f:lower()
			table.sort(a.levels)
			rows[#rows + 1] = a
		end
	elseif viewKey == "sources" then
		local agg, totG, totS = {}, 0, 0
		for _, l in ipairs(LevelsIn(c, lo, hi)) do
			local L = c.levels[l]
			for k, v in pairs(L.gain or {}) do agg[k] = agg[k] or { g = 0, s = 0 }; agg[k].g = agg[k].g + v; totG = totG + v end
			for k, v in pairs(L.spend or {}) do agg[k] = agg[k] or { g = 0, s = 0 }; agg[k].s = agg[k].s + v; totS = totS + v end
		end
		for k, a in pairs(agg) do
			local label = SOURCE_LABEL[k] or k
			rows[#rows + 1] = {
				source = label, gained = a.g, spent = a.s, net = a.g - a.s,
				gainPct = totG > 0 and a.g / totG * 100 or 0, spentPct = totS > 0 and a.s / totS * 100 or 0,
				search = label:lower(), key = k,
			}
		end
	end
	return rows, lo, hi
end

local SORT_ALIAS = { level = "level", levelText = "level", date = "dateSort", levels = "levelsSort", standing = "standingSort", progress = "progressSort" }

local function SortRows(rows, viewKey)
	local st = UI().sort[viewKey]
	local key = SORT_ALIAS[st.col] or st.col
	local desc = st.dir == "desc"
	table.sort(rows, function(a, b)
		local x, y = a[key], b[key]
		if type(x) == "string" or type(y) == "string" then
			x, y = tostring(x or ""):lower(), tostring(y or ""):lower()
		else
			x, y = x or -1, y or -1
		end
		if x == y then return false end
		if desc then return x > y end
		return x < y
	end)
end

local function CellText(col, row)
	local key, kind = col[1], col[4]
	local v = row[key]
	if key == "level" then return row.levelText end
	if kind == "text" then return tostring(v or "") end
	if kind == "durdash" then return (v or 0) > 0 and Dur(v) or "|cff888888-|r" end
	if kind == "dur" then
		if (v or 0) <= 0 then return "|cff888888Unknown|r" end
		return Dur(v)
	end
	if kind == "num" then
		if v == nil then return "|cff888888-|r" end
		return Num(v)
	end
	if kind == "money" or kind == "net" then return Coins(v or 0) end
	if kind == "pct" then return ("%.0f%%"):format(v or 0) end
	if kind == "eta" then
		if v == -1 then return "|cff888888Maxed|r" end
		if not v or v <= 0 then return "|cff888888-|r" end
		return "~" .. Dur(v)
	end
	return tostring(v)
end

------------------------------------------------------------------------
-- Window
------------------------------------------------------------------------

local win
local rowPool, headers, totalCells = {}, {}, {}
local detailLevel, viewChar
local ROW_H = 22
local LEFT, RIGHT_PAD = 18, 32

local function ViewChar()
	local c = db.chars[viewChar]
	if not c then viewChar = me; c = char end
	return c
end

local function CharList()
	local list = {}
	for name in pairs(db.chars) do list[#list + 1] = name end
	table.sort(list, function(a, b) return a == me or (b ~= me and a < b) end)
	return list
end

local function Button(parent, text, w, fn)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(w, 24)
	b:SetText(text)
	if b.SetNormalFontObject then
		b:SetNormalFontObject("GameFontNormalSmall")
		b:SetHighlightFontObject("GameFontHighlightSmall")
	end
	b:SetScript("OnClick", fn)
	return b
end

local function Tip(frame, title, body)
	frame:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:SetText(title, 1, 0.82, 0)
		if body then GameTooltip:AddLine(body, 1, 1, 1, true) end
		GameTooltip:Show()
	end)
	frame:SetScript("OnLeave", GameTooltip_Hide)
end

local function ColOffsets(view)
	local total = 0
	for _, c in ipairs(view.cols) do total = total + c[3] end
	local width = math.max(200, win:GetWidth() - LEFT - RIGHT_PAD)
	local offs, x = {}, 0
	for i, c in ipairs(view.cols) do
		offs[i] = x
		x = x + c[3] / total * width
	end
	offs[#view.cols + 1] = width
	return offs, width
end

local function LayoutCells(cells, view, offs, rowFrame)
	for i, col in ipairs(view.cols) do
		local fs = cells[i]
		fs:ClearAllPoints()
		fs:SetPoint("LEFT", rowFrame, "LEFT", offs[i] + 6, 0)
		fs:SetWidth(offs[i + 1] - offs[i] - 12)
		fs:SetJustifyH(i == 1 and (view.key == "levels" and "CENTER" or "LEFT") or "RIGHT")
		fs:Show()
	end
	for i = #view.cols + 1, #cells do cells[i]:Hide() end
end

local function MakeCells(frame, n, font)
	frame.cells = frame.cells or {}
	for i = #frame.cells + 1, n do
		local fs = frame:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
		fs:SetWordWrap(false)
		frame.cells[i] = fs
	end
	return frame.cells
end

local function Breakdown(L)
	local out = {}
	local function part(t, labels, color)
		local list = {}
		for k, v in pairs(t or {}) do if v > 0 then list[#list + 1] = { k, v } end end
		table.sort(list, function(a, b) return a[2] > b[2] end)
		for _, e in ipairs(list) do out[#out + 1] = ("   %s%s|r  %s"):format(color, labels[e[1]] or e[1], Coins(e[2])) end
		if #list == 0 then out[#out + 1] = "   |cff888888none|r" end
	end
	out[#out + 1] = "|cffffd200Earned|r"
	part(L.gain, GAIN_LABEL, "|cffa0ffa0")
	out[#out + 1] = "|cffffd200Spent|r"
	part(L.spend, SPEND_LABEL, "|cffffa0a0")
	return table.concat(out, "\n")
end

local function TopZones(L, n)
	local list = {}
	for z, Z in pairs(L.zones or {}) do list[#list + 1] = { z, Z.time or 0, Z.xp or 0 } end
	table.sort(list, function(a, b) return a[2] > b[2] end)
	local out = {}
	for i = 1, math.min(n, #list) do out[#out + 1] = ("   %s  |cff888888%s, %s XP|r"):format(list[i][1], Dur(list[i][2]), Num(list[i][3])) end
	return out
end

local function RowTooltip(self)
	local row, view = self.data, VIEW_BY_KEY[UI().view]
	if not row then return end
	GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
	if view.key == "levels" then
		local L = row.L
		GameTooltip:SetText(("Level %d%s"):format(row.level, row.cur and "  (in progress)" or ""), 1, 0.82, 0)
		local other = math.max(0, L.xp - L.xpQuest - L.xpKill)
		GameTooltip:AddDoubleLine("Quest XP", Num(L.xpQuest), 1, 1, 1, 1, 1, 1)
		GameTooltip:AddDoubleLine("Kill XP", Num(L.xpKill), 1, 1, 1, 1, 1, 1)
		if other > 0 then GameTooltip:AddDoubleLine("Other XP", Num(other), 1, 1, 1, 1, 1, 1) end
		if L.partial then GameTooltip:AddLine("Partial: XP and gold count from when LevelLedger was installed.", 0.7, 0.7, 0.7, true) end
		local z = TopZones(L, 3)
		if #z > 0 then GameTooltip:AddLine(" "); GameTooltip:AddLine("Most time in", 1, 0.82, 0); for _, s in ipairs(z) do GameTooltip:AddLine(s, 1, 1, 1) end end
		GameTooltip:AddLine(" ")
		local reps, nRep = TopRep(L.rep, 4, "gained")
		if #reps > 0 then
			GameTooltip:AddLine(" "); GameTooltip:AddLine("Reputation", 1, 0.82, 0)
			for _, e in ipairs(reps) do GameTooltip:AddDoubleLine(e[1], "+" .. Num(e[2]), 1, 1, 1, 0.5, 1, 0.5) end
			if nRep > 4 then GameTooltip:AddLine(("...and %d more"):format(nRep - 4), 0.6, 0.6, 0.6) end
		end
		GameTooltip:AddLine(" ")
		GameTooltip:AddLine("Click for the full breakdown.", 0.5, 0.8, 1)
	elseif view.key == "zones" then
		GameTooltip:SetText(row.zone, 1, 0.82, 0)
		local lv = row.levels
		GameTooltip:AddLine(("Visited at level%s %s"):format(#lv > 1 and "s" or "", #lv > 1 and (lv[1] .. " - " .. lv[#lv]) or tostring(lv[1])), 1, 1, 1)
	elseif view.key == "sessions" then
		local s = row.s
		GameTooltip:SetText(row.now and "This session" or date("%A %b %d, %Y", s.start or 0), 1, 0.82, 0)
		GameTooltip:AddDoubleLine("Started", date("%I:%M %p", s.start or 0), 1, 1, 1, 1, 1, 1)
		if not row.now then GameTooltip:AddDoubleLine("Ended", date("%I:%M %p", (s.start or 0) + (s.length or 0)), 1, 1, 1, 1, 1, 1) end
		if (s.levelsGained or 0) > 0 then GameTooltip:AddDoubleLine("Levels gained", s.levelsGained, 1, 1, 1, 1, 1, 1) end
		local reps = TopRep(s.rep, 6)
		if #reps > 0 then
			GameTooltip:AddLine(" "); GameTooltip:AddLine("Reputation", 1, 0.82, 0)
			for _, e in ipairs(reps) do
				local rate = e[3] and Rate(e[2], e[3].active)
				GameTooltip:AddDoubleLine(e[1], ("%s%s"):format((e[2] > 0 and "+" or "") .. Num(e[2]), rate and ("  (" .. Num(rate) .. "/hr)") or ""), 1, 1, 1, 0.5, 1, 0.5)
			end
		end
	elseif view.key == "rep" then
		GameTooltip:SetText(row.faction, 1, 0.82, 0)
		GameTooltip:AddDoubleLine("Gained", "+" .. Num(row.gainedOnly), 1, 1, 1, 0.5, 1, 0.5)
		if row.lost > 0 then GameTooltip:AddDoubleLine("Lost", "-" .. Num(row.lost), 1, 1, 1, 1, 0.5, 0.5) end
		local lv = row.levels
		GameTooltip:AddLine(("Earned at level%s %s"):format(#lv > 1 and "s" or "", #lv > 1 and (lv[1] .. " - " .. lv[#lv]) or tostring(lv[1])), 0.8, 0.8, 0.8)
		local zs = TopRep(row.zones, 5)
		if #zs > 0 then
			GameTooltip:AddLine(" "); GameTooltip:AddLine("By zone", 1, 0.82, 0)
			for _, e in ipairs(zs) do GameTooltip:AddDoubleLine(e[1], Num(e[2]), 1, 1, 1, 1, 1, 1) end
		end
	else
		GameTooltip:SetText(row.source, 1, 0.82, 0)
		local k = row.key
		if GAIN_LABEL[k] and row.gained > 0 then GameTooltip:AddDoubleLine(GAIN_LABEL[k], Strip(Coins(row.gained)), 0.6, 1, 0.6, 1, 1, 1) end
		if SPEND_LABEL[k] and row.spent > 0 then GameTooltip:AddDoubleLine(SPEND_LABEL[k], Strip(Coins(row.spent)), 1, 0.6, 0.6, 1, 1, 1) end
	end
	GameTooltip:Show()
end

local function GetRow(i)
	local r = rowPool[i]
	if r then return r end
	r = CreateFrame("Button", nil, win.child)
	r:SetHeight(ROW_H)
	r.bg = r:CreateTexture(nil, "BACKGROUND")
	r.bg:SetAllPoints()
	r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
	MakeCells(r, 11)
	r:SetScript("OnClick", function(self)
		if UI().view == "levels" and self.data then
			detailLevel = (detailLevel == self.data.level) and nil or self.data.level
			RefreshWindow()
		end
	end)
	r:SetScript("OnEnter", RowTooltip)
	r:SetScript("OnLeave", GameTooltip_Hide)
	rowPool[i] = r
	return r
end

local function UpdateHeader(c)
	if viewChar == me then
		local xp, max, level = UnitXP("player"), UnitXPMax("player"), UnitLevel("player")
		local stime = GetTime() - session.startAt
		local rate = stime >= 60 and session.xp / stime * 3600 or 0
		local toLevel = (rate > 0 and max > 0) and Dur((max - xp) / rate * 3600) or "-"
		win.live:SetText(("|cffffd200Now|r   Level |cffffffff%d|r  %s / %s XP (%d%%)   This level |cffffffff%s|r played   in |cffffffff%s|r\n"
			.. "|cffffd200Session|r   |cffffffff%s|r   XP |cffffffff%s|r (|cffffffff%s|r/hr)   Next level in ~|cffffffff%s|r   Gold %s   Kills |cffffffff%d|r")
			:format(level, Num(xp), Num(max), max > 0 and math.floor(xp / max * 100) or 0, Dur(PlayedAtLevel()), ZoneName(),
				Dur(stime), Num(session.xp), Num(rate), toLevel, Coins(session.gained - session.spent), session.kills or 0)
			.. "\n" .. (function()
				local reps, n = TopRep(session.rep, 3)
				if #reps == 0 then return "|cffffd200Rep|r   |cff888888no reputation gained yet this session|r" end
				local parts = {}
				for _, e in ipairs(reps) do
					local r = e[3] and Rate(math.max(0, e[2]), e[3].active)
					parts[#parts + 1] = ("%s |cff80ff80%s%s|r%s"):format(e[1], e[2] > 0 and "+" or "", Num(e[2]), r and (" (" .. Num(r) .. "/hr)") or "")
				end
				return "|cffffd200Rep|r   " .. table.concat(parts, "   ") .. (n > 3 and ("   |cff888888+%d more|r"):format(n - 3) or "")
			end)())
	else
		local hi = 0
		for l in pairs(c.levels) do if l > hi then hi = l end end
		win.live:SetText(("|cffffd200Viewing|r %s   Level |cffffffff%d|r   %s\nLast seen %s   Total /played |cffffffff%s|r"):format(viewChar, hi,
			c.class and ("|cff888888" .. c.class:sub(1, 1) .. c.class:sub(2):lower() .. "|r") or "",
			c.lastSeen and date("%b %d, %Y %I:%M %p", c.lastSeen) or "?", c.totalPlayed and Dur(c.totalPlayed) or "?"))
	end
end

local function UpdateDetail(c)
	local L = detailLevel and UI().view == "levels" and c.levels[detailLevel]
	if not L then win.detailBox:Hide() return end
	local played = LevelPlayed(c, detailLevel, L)
	local other = math.max(0, L.xp - L.xpQuest - L.xpKill)
	local lines = {
		("|cffffd200Level %d|r   %s played%s"):format(detailLevel, Dur(played),
			L.partial and "  |cff888888(partial)|r" or (L.complete and "" or "  |cff888888(in progress)|r")),
		("Started %s%s"):format(date("%b %d %I:%M %p", L.started or 0), L.ended and ("\nFinished " .. date("%b %d %I:%M %p", L.ended)) or ""),
		("XP: quests |cffffffff%s|r (%d turned in), kills |cffffffff%s|r (%d kills), other |cffffffff%s|r.  Deaths: %d")
			:format(Num(L.xpQuest), L.quests or 0, Num(L.xpKill), L.kills or 0, Num(other), L.deaths or 0),
		"", Breakdown(L),
	}
	local z = TopZones(L, 5)
	if #z > 0 then lines[#lines + 1] = "|cffffd200Zones|r"; for _, s in ipairs(z) do lines[#lines + 1] = s end end
	local reps = TopRep(L.rep, 6, "gained")
	if #reps > 0 then
		lines[#lines + 1] = "|cffffd200Reputation|r"
		for _, e in ipairs(reps) do lines[#lines + 1] = ("   %s  |cff80ff80+%s|r"):format(e[1], Num(e[2])) end
	end
	win.detail:SetText(table.concat(lines, "\n"))
	win.detailBox:SetHeight(math.min(win.scroll:GetHeight(), win.detail:GetStringHeight() + 34))
	win.detailBox:Show()
end

RefreshWindow = function()
	if not win or not win:IsShown() then return end
	local c = ViewChar()
	local view = VIEW_BY_KEY[UI().view] or VIEWS[1]
	local offs, width = ColOffsets(view)

	UIDropDownMenu_SetText(win.viewDD, view.label)
	local FILTER_LABEL = { all = "All levels", current = "Current level", last5 = "Last 5 levels", last10 = "Last 10 levels", custom = "Custom range" }
	UIDropDownMenu_SetText(win.levelDD, FILTER_LABEL[UI().filter] or "All levels")
	UIDropDownMenu_SetText(win.charDD, viewChar == me and (viewChar .. " (you)") or viewChar)
	win.custom:SetShown(UI().filter == "custom")

	UpdateHeader(c)

	-- Column headers
	local st = UI().sort[view.key]
	for i, col in ipairs(view.cols) do
		local h = headers[i]
		if not h then
			h = Button(win, "", 80, nil)
			h.arrow = h:CreateTexture(nil, "OVERLAY")
			h.arrow:SetSize(12, 12)
			h.arrow:SetPoint("RIGHT", -4, 0)
			headers[i] = h
		end
		h:ClearAllPoints()
		h:SetPoint("TOPLEFT", win, "TOPLEFT", LEFT + offs[i], -142)
		h:SetSize(offs[i + 1] - offs[i] - 2, 24)
		h:SetText(col[2])
		h:SetScript("OnClick", function()
			if st.col == col[1] then st.dir = (st.dir == "desc") and "asc" or "desc"
			else st.col = col[1]; st.dir = (col[4] == "text" and col[1] ~= "level" and col[1] ~= "date") and "asc" or "desc" end
			RefreshWindow()
		end)
		Tip(h, col[2], col[5] .. "\n\n|cff80c0ffClick to sort.|r")
		if st.col == col[1] then
			h.arrow:SetTexture(st.dir == "asc" and "Interface\\Buttons\\UI-ScrollBar-ScrollUpButton-Up" or "Interface\\Buttons\\UI-ScrollBar-ScrollDownButton-Up")
			h.arrow:Show()
		else
			h.arrow:Hide()
		end
		h:Show()
	end
	for i = #view.cols + 1, #headers do headers[i]:Hide() end

	-- Rows
	local all, lo, hi = BuildRows(c, view.key)
	local search = strtrim(win.search:GetText() or ""):lower()
	local shown = {}
	for _, r in ipairs(all) do
		if search == "" or (r.search or ""):find(search, 1, true) then shown[#shown + 1] = r end
	end
	SortRows(shown, view.key)
	win.child:SetWidth(width)
	for i, data in ipairs(shown) do
		local r = GetRow(i)
		r.data = data
		r:ClearAllPoints()
		r:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
		r:SetWidth(width)
		local selected = view.key == "levels" and data.level == detailLevel
		if selected then r.bg:SetColorTexture(0.45, 0.32, 0.12, 0.45)
		elseif data.cur or data.now then r.bg:SetColorTexture(0.2, 0.45, 0.2, 0.22)
		else r.bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.03 or 0.07) end
		LayoutCells(r.cells, view, offs, r)
		for ci, col in ipairs(view.cols) do r.cells[ci]:SetText(CellText(col, data)) end
		r:Show()
	end
	for i = #shown + 1, #rowPool do rowPool[i]:Hide() end
	win.child:SetHeight(math.max(1, #shown * ROW_H))

	-- Totals
	local tot = {}
	local rateTime = 0
	for _, r in ipairs(shown) do
		for _, col in ipairs(view.cols) do
			local k = col[1]
			if (col[4] == "num" or col[4] == "money" or col[4] == "net" or col[4] == "dur" or col[4] == "durdash") and type(r[k]) == "number" then tot[k] = (tot[k] or 0) + r[k] end
		end
		if r.xp and r.xph then rateTime = rateTime + (r.rateTime or 0) end
	end
	if tot.xp then
		local rx = 0
		for _, r in ipairs(shown) do if r.xph then rx = rx + r.xp end end
		tot.xph = Rate(rx, rateTime)
	end
	if view.key == "rep" then
		local g = 0
		for _, r in ipairs(shown) do if r.reph then g = g + (r.gainedOnly or 0) end end
		tot.reph = Rate(g, tot.active)
	end
	MakeCells(win.totals, 11, "GameFontNormalSmall")
	LayoutCells(win.totals.cells, view, offs, win.totals)
	for ci, col in ipairs(view.cols) do
		local t
		if ci == 1 then t = "Total"
		elseif col[4] == "pct" then t = #shown > 0 and "100%" or ""
		elseif col[4] == "eta" then t = ""
		elseif col[4] == "text" then t = ""
		elseif tot[col[1]] == nil and col[1] ~= "xph" and col[1] ~= "reph" then t = (col[4] == "money" or col[4] == "net") and Coins(0) or (col[4] == "dur" and "|cff888888Unknown|r" or "0")
		else t = CellText(col, tot) end
		win.totals.cells[ci]:SetText(t)
	end
	win.totals.cells[1]:SetJustifyH("LEFT")

	-- Scope, footer, empty
	if lo then
		win.scope:SetText((lo == hi and "Statistics recorded at level %d" or "Statistics recorded at levels %d - %d"):format(lo, hi)
			.. ("   |cff888888%s|r"):format(viewChar))
	else
		win.scope:SetText("Nothing recorded yet for " .. viewChar)
	end
	local foot = ("%d of %d rows"):format(#shown, #all)
	if view.key == "levels" then foot = foot .. "   |   * Partial recording   + In progress" end
	if view.key == "zones" then foot = foot .. "   |   Zones are tracked from LevelLedger 1.1 on" end
	if view.key == "rep" then foot = foot .. "   |   Rep/hour counts only time spent earning it   |   Tracked from LevelLedger 1.2 on" end
	win.footer:SetText(foot)
	win.empty:SetShown(#shown == 0)
	win.empty:SetText(#all == 0 and (view.key == "sessions" and "No sessions recorded in these levels yet."
		or view.key == "rep" and "No reputation gains recorded in these levels yet - they're tracked from LevelLedger 1.2 on."
		or "Nothing recorded yet - go earn some XP or gold!")
		or "No rows match your search.")

	UpdateDetail(c)
end

------------------------------------------------------------------------
-- Share (post a summary to chat) and options menus
------------------------------------------------------------------------

local function LevelSummary(c, l)
	local L = c.levels[l]
	if not L then return nil end
	local played = LevelPlayed(c, l, L)
	return ("[LevelLedger] %s level %d%s: %s played, %s XP (%s XP/hr), %d kills, %d quests, earned %s, spent %s, net %s."):format(
		viewChar, l, IsCurrent(c, l) and " so far" or "", Dur(played), Num(L.xp), PerHour(L.xp, RateTime(c, l, L)),
		L.kills or 0, L.quests or 0, Money(L.gained, false, true), Money(L.spent, false, true), Money(L.gained - L.spent, false, true))
end

local function SessionSummary()
	local stime = GetTime() - session.startAt
	return ("[LevelLedger] This session: %s, %s XP (%s XP/hr), %d kills, %d quests, %d level%s gained, net gold %s."):format(
		Dur(stime), Num(session.xp), PerHour(session.xp, stime), session.kills or 0, session.quests or 0,
		session.levelsGained or 0, (session.levelsGained or 0) == 1 and "" or "s", Money(session.gained - session.spent, false, true))
end

local function SendTo(channel, text)
	if not text then return end
	if channel == "BOX" then
		local open = (ChatFrameUtil and ChatFrameUtil.OpenChat) or ChatFrame_OpenChat
		if open then open(text) end
		return
	end
	local send = (C_ChatInfo and C_ChatInfo.SendChatMessage) or SendChatMessage
	local ok = send and pcall(send, text, channel)
	if not ok then Print("couldn't send to that channel right now.") end
end

local menuFrame
local function ShowMenu(anchor, build)
	if not menuFrame then menuFrame = CreateFrame("Frame", "LevelLedgerMenu", UIParent, "UIDropDownMenuTemplate") end
	UIDropDownMenu_Initialize(menuFrame, function(_, level)
		for _, item in ipairs(build()) do
			local info = UIDropDownMenu_CreateInfo()
			for k, v in pairs(item) do info[k] = v end
			UIDropDownMenu_AddButton(info, level)
		end
	end, "MENU")
	ToggleDropDownMenu(1, nil, menuFrame, anchor, 0, 0)
end

local function ShareMenu()
	local c = ViewChar()
	local l = detailLevel or (viewChar == me and CurLevel()) or nil
	if not l then
		for lv in pairs(c.levels) do if not l or lv > l then l = lv end end
	end
	local items = {}
	local function channels(getText)
		local list = {}
		if IsInGroup and IsInGroup() then list[#list + 1] = { "Party", "PARTY" } end
		if IsInRaid and IsInRaid() then list[#list + 1] = { "Raid", "RAID" } end
		if IsInGuild and IsInGuild() then list[#list + 1] = { "Guild", "GUILD" } end
		list[#list + 1] = { "Put in chat box", "BOX" }
		for _, ch in ipairs(list) do
			items[#items + 1] = { text = "   " .. ch[1], notCheckable = true, func = function() SendTo(ch[2], getText()) end }
		end
	end
	if l then
		items[#items + 1] = { text = ("Level %d summary"):format(l), isTitle = true, notCheckable = true }
		channels(function() return LevelSummary(c, l) end)
	end
	if viewChar == me then
		items[#items + 1] = { text = "This session", isTitle = true, notCheckable = true }
		channels(SessionSummary)
	end
	items[#items + 1] = { text = "Tip: click a level row first to share that level.", isTitle = true, notCheckable = true }
	return items
end

StaticPopupDialogs["LEVELLEDGER_FORGET"] = {
	text = "Forget all LevelLedger data for %s? This can't be undone.",
	button1 = YES or "Yes", button2 = NO or "No",
	OnAccept = function(_, name)
		if name == me then
			char.levels, char.sessions = {}, {}
			LevelRec(CurLevel())
		else
			db.chars[name] = nil
			viewChar = me
		end
		detailLevel = nil
		RefreshWindow()
	end,
	timeout = 0, whileDead = true, hideOnEscape = true,
}

local function OptionsMenu()
	local o = db.opt
	local function toggle(text, key, tip)
		return { text = text, isNotRadio = true, keepShownOnClick = true, checked = o[key] ~= false,
			tooltipTitle = text, tooltipText = tip, tooltipOnButton = tip and true or nil,
			func = function() o[key] = (o[key] == false); RefreshWindow() end }
	end
	return {
		{ text = "LevelLedger options", isTitle = true, notCheckable = true },
		toggle("Level-up summary in chat", "dingChat", "Print how long the level took when you ding."),
		toggle("Coin icons", "icons", "Show gold, silver and copper as coin icons instead of letters."),
		toggle("Show copper", "copper", "Show copper amounts next to gold and silver."),
		{ text = "Reset window size and position", notCheckable = true, func = function()
			db.ui.w, db.ui.h, db.ui.pos = nil, nil, nil
			win:ClearAllPoints(); win:SetPoint("CENTER"); win:SetSize(980, 600); RefreshWindow()
		end },
		{ text = "Re-sync /played now", notCheckable = true, func = function() AskPlayed() end },
		{ text = ("|cffff8080Forget %s...|r"):format(viewChar), notCheckable = true, func = function()
			local d = StaticPopup_Show("LEVELLEDGER_FORGET", viewChar)
			if d then d.data = viewChar end
		end },
	}
end

------------------------------------------------------------------------
-- Building the window
------------------------------------------------------------------------

local function Dropdown(width, init)
	local dd = CreateFrame("Frame", nil, win, "UIDropDownMenuTemplate")
	UIDropDownMenu_SetWidth(dd, width)
	UIDropDownMenu_Initialize(dd, init)
	return dd
end

local function AddChoice(text, checked, fn)
	local info = UIDropDownMenu_CreateInfo()
	info.text = text
	info.checked = checked
	info.func = function() fn(); CloseDropDownMenus(); RefreshWindow() end
	UIDropDownMenu_AddButton(info)
end

local function CreateWindow()
	win = CreateFrame("Frame", "LevelLedgerFrame", UIParent, "BasicFrameTemplateWithInset")
	win:SetSize(UI().w or 980, UI().h or 600)
	local p = UI().pos
	if p then win:SetPoint(p[1], UIParent, p[2], p[3], p[4]) else win:SetPoint("CENTER") end
	win:SetFrameStrata("HIGH")
	win:SetClampedToScreen(true)
	win:SetMovable(true)
	win:SetResizable(true)
	if win.SetResizeBounds then win:SetResizeBounds(820, 420, 1800, 1300) elseif win.SetMinResize then win:SetMinResize(820, 420) end
	win:EnableMouse(true)
	win:RegisterForDrag("LeftButton")
	win:SetScript("OnDragStart", win.StartMoving)
	win:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local a, _, b, x, y = self:GetPoint()
		UI().pos = { a, b, x, y }
	end)
	if win.TitleText then win.TitleText:SetText("LevelLedger") end
	tinsert(UISpecialFrames, "LevelLedgerFrame")

	-- Background, like AutoBiographer's dark page
	local bg = win:CreateTexture(nil, "BACKGROUND", nil, 1)
	bg:SetPoint("TOPLEFT", 4, -24)
	bg:SetPoint("BOTTOMRIGHT", -4, 4)
	bg:SetTexture("Interface\\DialogFrame\\UI-DialogBox-Background-Dark", "REPEAT", "REPEAT")
	if bg.SetHorizTile then bg:SetHorizTile(true); bg:SetVertTile(true) end
	bg:SetAlpha(0.85)

	-- Toolbar: search, view, levels, custom range ... character, share, options
	win.search = CreateFrame("EditBox", nil, win, "InputBoxTemplate")
	win.search:SetSize(170, 20)
	win.search:SetPoint("TOPLEFT", 26, -34)
	win.search:SetAutoFocus(false)
	win.search.hint = win.search:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	win.search.hint:SetPoint("LEFT", 2, 0)
	win.search.hint:SetText("Search...")
	win.search:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	win.search:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
	win.search:SetScript("OnTextChanged", function(self)
		self.hint:SetShown(self:GetText() == "")
		RefreshWindow()
	end)

	win.viewDD = Dropdown(110, function()
		for _, v in ipairs(VIEWS) do AddChoice(v.label, UI().view == v.key, function() UI().view = v.key; if v.key ~= "levels" then detailLevel = nil end end) end
	end)
	win.viewDD:SetPoint("LEFT", win.search, "RIGHT", -4, -2)

	win.levelDD = Dropdown(110, function()
		for _, f in ipairs({ { "All levels", "all" }, { "Current level", "current" }, { "Last 5 levels", "last5" }, { "Last 10 levels", "last10" }, { "Custom range", "custom" } }) do
			AddChoice(f[1], UI().filter == f[2], function() UI().filter = f[2] end)
		end
	end)
	win.levelDD:SetPoint("LEFT", win.viewDD, "RIGHT", -28, 0)

	win.custom = CreateFrame("Frame", nil, win)
	win.custom:SetSize(150, 24)
	win.custom:SetPoint("LEFT", win.levelDD, "RIGHT", -6, 2)
	local prev
	for i, key in ipairs({ "minL", "maxL" }) do
		local lab = win.custom:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		lab:SetText(i == 1 and "Levels" or "to")
		if prev then lab:SetPoint("LEFT", prev, "RIGHT", 8, 0) else lab:SetPoint("LEFT", 0, 0) end
		local box = CreateFrame("EditBox", nil, win.custom, "InputBoxTemplate")
		box:SetSize(30, 20)
		box:SetPoint("LEFT", lab, "RIGHT", 8, 0)
		box:SetAutoFocus(false)
		box:SetNumeric(true)
		box:SetMaxLetters(3)
		box:SetScript("OnShow", function(self) if UI()[key] then self:SetNumber(UI()[key]) end end)
		box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
		box:SetScript("OnEditFocusLost", function(self)
			local n = tonumber(self:GetText())
			UI()[key] = n
			RefreshWindow()
		end)
		prev = box
	end
	win.custom:Hide()

	win.options = Button(win, "Options", 80, function(self) ShowMenu(self, OptionsMenu) end)
	win.options:SetPoint("TOPRIGHT", -14, -32)
	win.share = Button(win, "Share", 70, function(self) ShowMenu(self, ShareMenu) end)
	win.share:SetPoint("RIGHT", win.options, "LEFT", -4, 0)
	Tip(win.share, "Share", "Post a level or session summary to party, guild, or your chat box.")

	win.charDD = Dropdown(150, function()
		for _, name in ipairs(CharList()) do
			AddChoice(name == me and (name .. " (you)") or name, name == viewChar, function() viewChar = name; detailLevel = nil end)
		end
	end)
	win.charDD:SetPoint("RIGHT", win.share, "LEFT", 12, -2)

	-- Scope line and live panel
	win.scope = win:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	win.scope:SetPoint("TOPLEFT", LEFT, -62)
	win.scope:SetJustifyH("LEFT")

	local live = CreateFrame("Frame", nil, win)
	live:SetPoint("TOPLEFT", LEFT, -78)
	live:SetPoint("RIGHT", -RIGHT_PAD + 14, 0)
	live:SetHeight(56)
	local lbg = live:CreateTexture(nil, "BACKGROUND")
	lbg:SetAllPoints()
	lbg:SetColorTexture(0, 0, 0, 0.35)
	local lline = live:CreateTexture(nil, "BORDER")
	lline:SetPoint("BOTTOMLEFT"); lline:SetPoint("BOTTOMRIGHT"); lline:SetHeight(1)
	lline:SetColorTexture(0.6, 0.5, 0.3, 0.4)
	win.live = live:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	win.live:SetPoint("LEFT", 10, 0)
	win.live:SetPoint("RIGHT", -10, 0)
	win.live:SetJustifyH("LEFT")
	win.live:SetSpacing(3)

	-- Table
	local sf = CreateFrame("ScrollFrame", "LevelLedgerScroll", win, "UIPanelScrollFrameTemplate")
	sf:SetPoint("TOPLEFT", LEFT, -170)
	sf:SetPoint("BOTTOMRIGHT", -RIGHT_PAD, 80)
	win.scroll = sf
	win.child = CreateFrame("Frame", nil, sf)
	win.child:SetSize(600, 1)
	sf:SetScrollChild(win.child)
	win.empty = sf:CreateFontString(nil, "OVERLAY", "GameFontDisable")
	win.empty:SetPoint("CENTER")

	-- Totals panel pinned under the table
	win.totals = CreateFrame("Frame", nil, win)
	win.totals:SetPoint("BOTTOMLEFT", LEFT, 46)
	win.totals:SetPoint("BOTTOMRIGHT", -RIGHT_PAD, 46)
	win.totals:SetHeight(28)
	local tbg = win.totals:CreateTexture(nil, "BACKGROUND")
	tbg:SetAllPoints()
	tbg:SetColorTexture(1, 1, 1, 0.06)
	local tline = win.totals:CreateTexture(nil, "BORDER")
	tline:SetPoint("TOPLEFT"); tline:SetPoint("TOPRIGHT"); tline:SetHeight(1)
	tline:SetColorTexture(0.6, 0.5, 0.3, 0.5)
	win.totals:EnableMouse(true)
	Tip(win.totals, "Totals", "Totals of the rows shown (after search and level filter). XP/hour is the combined rate, not the sum of the rates.")

	win.footer = win:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	win.footer:SetPoint("BOTTOMLEFT", LEFT, 20)
	win.footer:SetJustifyH("LEFT")

	win.refresh = Button(win, "Refresh", 80, function() RefreshWindow() end)
	win.refresh:SetPoint("BOTTOMRIGHT", -26, 14)
	win.clear = Button(win, "Clear filters", 96, function()
		win.search:SetText("")
		UI().filter = "all"
		detailLevel = nil
		RefreshWindow()
	end)
	win.clear:SetPoint("RIGHT", win.refresh, "LEFT", -6, 0)

	-- Resize grip
	local grip = CreateFrame("Button", nil, win)
	grip:SetSize(16, 16)
	grip:SetPoint("BOTTOMRIGHT", -4, 4)
	grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
	grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
	grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
	grip:SetScript("OnMouseDown", function() win:StartSizing("BOTTOMRIGHT") end)
	grip:SetScript("OnMouseUp", function()
		win:StopMovingOrSizing()
		UI().w, UI().h = math.floor(win:GetWidth()), math.floor(win:GetHeight())
		local a, _, b, x, y = win:GetPoint()
		UI().pos = { a, b, x, y }
		RefreshWindow()
	end)
	local pending
	win:SetScript("OnSizeChanged", function()
		if pending then return end
		pending = true
		C_Timer.After(0.05, function() pending = false; RefreshWindow() end)
	end)

	-- Level detail panel (click a level row)
	local box = CreateFrame("Frame", nil, win, "BackdropTemplate")
	box:SetPoint("TOPRIGHT", sf, "TOPRIGHT", -4, -2)
	box:SetSize(340, 300)
	box:SetFrameLevel(sf:GetFrameLevel() + 20)
	if box.SetBackdrop then
		box:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
		box:SetBackdropColor(0.05, 0.05, 0.08, 0.97)
		box:SetBackdropBorderColor(0.8, 0.65, 0.25, 1)
	end
	box:EnableMouse(true)
	box:SetScript("OnMouseDown", function() detailLevel = nil; RefreshWindow() end)
	win.detail = box:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	win.detail:SetPoint("TOPLEFT", 12, -12)
	win.detail:SetWidth(316)
	win.detail:SetJustifyH("LEFT")
	win.detail:SetJustifyV("TOP")
	win.detail:SetSpacing(2)
	local hint = box:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	hint:SetPoint("BOTTOMRIGHT", -8, 6)
	hint:SetText("click to close")
	win.detailBox = box
	box:Hide()

	win:SetScript("OnShow", function() viewChar = viewChar or me; RefreshWindow() end)
	local acc = 0
	win:SetScript("OnUpdate", function(_, el) acc = acc + el; if acc > 5 then acc = 0; if viewChar == me then UpdateHeader(char) end end end)
	win:Hide()
end

------------------------------------------------------------------------
-- Events
------------------------------------------------------------------------

local ev = CreateFrame("Frame")
local function Listen(e, unit)
	if unit then
		if not pcall(ev.RegisterUnitEvent, ev, e, unit) then pcall(ev.RegisterEvent, ev, e) end
	else
		pcall(ev.RegisterEvent, ev, e)
	end
end
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGIN", "PLAYER_LOGOUT", "PLAYER_MONEY", "PLAYER_XP_UPDATE", "PLAYER_LEVEL_UP",
	"TIME_PLAYED_MSG", "QUEST_TURNED_IN", "CHAT_MSG_COMBAT_XP_GAIN", "PLAYER_DEAD", "ZONE_CHANGED_NEW_AREA", "PLAYER_ENTERING_WORLD",
	"MERCHANT_SHOW", "MERCHANT_CLOSED", "MAIL_SHOW", "MAIL_CLOSED", "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED",
	"TAXIMAP_OPENED", "TAXIMAP_CLOSED", "TRAINER_SHOW", "TRAINER_CLOSED", "TRADE_SHOW", "TRADE_CLOSED",
	"LOOT_OPENED", "LOOT_CLOSED", "QUEST_COMPLETE", "QUEST_FINISHED", "CHAT_MSG_MONEY",
	"CHAT_MSG_COMBAT_FACTION_CHANGE", "UPDATE_FACTION" }) do Listen(e) end

local OPEN_EVENTS = {
	MERCHANT_SHOW = { "vendor", true }, MERCHANT_CLOSED = { "vendor", false },
	MAIL_SHOW = { "mail", true }, MAIL_CLOSED = { "mail", false },
	AUCTION_HOUSE_SHOW = { "ah", true }, AUCTION_HOUSE_CLOSED = { "ah", false },
	TAXIMAP_OPENED = { "flight", true }, TAXIMAP_CLOSED = { "flight", false },
	TRAINER_SHOW = { "trainer", true }, TRAINER_CLOSED = { "trainer", false },
	TRADE_SHOW = { "trade", true }, TRADE_CLOSED = { "trade", false },
	LOOT_OPENED = { "loot", true }, LOOT_CLOSED = { "loot", false },
	QUEST_COMPLETE = { "quest", true }, QUEST_FINISHED = { "quest", false },
}

local function Migrate(c)
	-- 1.1: mark the level each character was on when LevelLedger was installed as partial.
	if c.v ~= 2 then
		local lo
		for l in pairs(c.levels or {}) do lo = (not lo or l < lo) and l or lo end
		if lo and c.levels[lo].partial == nil then c.levels[lo].partial = true end
		c.v = 2
	end
end

ev:SetScript("OnEvent", function(self, event, a1, a2, a3)
	if event == "ADDON_LOADED" then
		if a1 ~= ADDON_NAME then return end
		LevelLedgerDB = LevelLedgerDB or {}
		db = LevelLedgerDB
		db.chars = db.chars or {}
		db.opt = db.opt or {}
		db.ui = db.ui or {}
		db.ui.view = VIEW_BY_KEY[db.ui.view or ""] and db.ui.view or "levels"
		db.ui.filter = db.ui.filter or "all"
		db.ui.sort = db.ui.sort or {}
		local defaults = { levels = { "level", "desc" }, zones = { "time", "desc" }, sessions = { "date", "desc" }, sources = { "gained", "desc" }, rep = { "rep", "desc" } }
		for k, d in pairs(defaults) do db.ui.sort[k] = db.ui.sort[k] or { col = d[1], dir = d[2] } end
		for _, c in pairs(db.chars) do Migrate(c) end
		HookPlayedDisplay()
		return
	end
	if event == "PLAYER_LOGIN" then
		me = MyName()
		db.chars[me] = db.chars[me] or { levels = {}, sessions = {}, v = 2 }
		char = db.chars[me]
		char.levels = char.levels or {}
		char.sessions = char.sessions or {}
		char.class = select(2, UnitClass("player"))
		char.lastSeen = time()
		viewChar = me
		-- A /reload or a quick relog (under 5 minutes) continues the same session instead of starting a new one.
		local last = char.sessions[#char.sessions]
		if last and last.length and time() - ((last.start or 0) + last.length) < 300 then
			session = table.remove(char.sessions)
			session.startAt = GetTime() - session.length
		else
			session = { start = time(), startAt = GetTime(), xp = 0, gained = 0, spent = 0, quests = 0, kills = 0, levelStart = UnitLevel("player") }
		end
		session.kills = session.kills or 0
		lastMoney = GetMoney()
		lastXP, lastMax, lastLevel = UnitXP("player"), UnitXPMax("player"), UnitLevel("player")
		LevelRec(lastLevel)
		accrueAt, accrueLevel, accrueZone = GetTime(), lastLevel, ZoneName()
		C_Timer.After(4, AskPlayed)
		C_Timer.After(5, ScanFactions)
		-- Keep the saved time fresh in case the game closes unexpectedly
		C_Timer.NewTicker(30, function() Accrue(); SaveCurrentPlayed(); char.lastSeen = time() end)
		return
	end
	if not char then return end

	if event == "PLAYER_LOGOUT" then
		Accrue()
		SaveCurrentPlayed()
		char.lastSeen = time()
		session.length = GetTime() - session.startAt
		session.levelEnd = (session.levelStart or CurLevel()) + (session.levelsGained or 0)
		session.startAt = nil
		if session.length >= 60 then
			table.insert(char.sessions, session)
			while #char.sessions > 200 do table.remove(char.sessions, 1) end
		end
	elseif event == "ZONE_CHANGED_NEW_AREA" or event == "PLAYER_ENTERING_WORLD" then
		Accrue()
		accrueZone = ZoneName()
	elseif event == "TIME_PLAYED_MSG" then
		local total, atLevel = a1, a2
		if type(atLevel) == "number" and not IsSecret(atLevel) then
			playedSync = { levelTime = atLevel, at = GetTime() }
			char.totalPlayed = total
			SaveCurrentPlayed()
			if RefreshWindow then RefreshWindow() end
		end
	elseif event == "PLAYER_MONEY" then
		OnMoney()
	elseif event == "PLAYER_XP_UPDATE" then
		if a1 == nil or a1 == "player" then OnXP() end
	elseif event == "PLAYER_LEVEL_UP" then
		OnLevelUp(a1)
	elseif event == "QUEST_TURNED_IN" then
		local xpReward = tonumber(a2) or 0
		recent.quest = GetTime()
		pendingQuestXP = pendingQuestXP + xpReward
		local L = LevelRec(CurLevel())
		L.quests = (L.quests or 0) + 1
		local Z = ZoneRec(L); Z.quests = Z.quests + 1
		session.quests = (session.quests or 0) + 1
	elseif event == "CHAT_MSG_COMBAT_XP_GAIN" then
		local msg = a1
		if type(msg) == "string" and not IsSecret(msg) and msg:find("dies") then
			local n = tonumber(msg:match("(%d+) experience")) or 0
			pendingKillXP = pendingKillXP + n
			local L = LevelRec(CurLevel())
			L.kills = (L.kills or 0) + 1
			local Z = ZoneRec(L); Z.kills = Z.kills + 1
			session.kills = (session.kills or 0) + 1
		end
	elseif event == "CHAT_MSG_COMBAT_FACTION_CHANGE" then
		OnRepMessage(a1)
	elseif event == "UPDATE_FACTION" then
		if not scanPending then
			scanPending = true
			C_Timer.After(1, function() scanPending = false; ScanFactions() end)
		end
	elseif event == "CHAT_MSG_MONEY" then
		recent.loot = GetTime()
	elseif event == "PLAYER_DEAD" then
		local L = LevelRec(CurLevel())
		L.deaths = (L.deaths or 0) + 1
		local Z = ZoneRec(L); Z.deaths = Z.deaths + 1
		session.deaths = (session.deaths or 0) + 1
	elseif OPEN_EVENTS[event] then
		local k, isOpen = OPEN_EVENTS[event][1], OPEN_EVENTS[event][2]
		open[k] = isOpen or nil
		if not isOpen then recent[k] = GetTime() end -- money can land just after a window closes
	end
end)

-- Repairs: tag the money change as a repair rather than a vendor purchase.
if RepairAllItems then hooksecurefunc("RepairAllItems", function() recent.repair = GetTime() end) end

------------------------------------------------------------------------
-- Slash
------------------------------------------------------------------------

SLASH_LEVELLEDGER1 = "/ledger"
SLASH_LEVELLEDGER2 = "/levelledger"
SlashCmdList.LEVELLEDGER = function(msg)
	msg = strtrim(msg or ""):lower()
	if not char then return end
	local function OpenView(v)
		if not win then CreateWindow() end
		if v then db.ui.view = v end
		if not win:IsShown() then win:Show() else RefreshWindow() end
	end
	if msg == "" then
		if not win then CreateWindow() end
		win:SetShown(not win:IsShown())
	elseif msg == "zones" or msg == "sessions" or msg == "levels" or msg == "sources" or msg == "gold" or msg == "rep" or msg == "reputation" then
		OpenView((msg == "gold" and "sources") or (msg == "reputation" and "rep") or msg)
	elseif msg == "xp" then
		local stime = GetTime() - session.startAt
		local rate = stime >= 60 and session.xp / stime * 3600 or 0
		local xp, max = UnitXP("player"), UnitXPMax("player")
		Print(("this session: %s XP in %s (%s/hr). Next level in ~%s."):format(Num(session.xp), Dur(stime), Num(rate),
			rate > 0 and Dur((max - xp) / rate * 3600) or "-"))
	elseif msg == "level" then
		local l = CurLevel()
		local L = LevelRec(l)
		Print(("level %d so far: %s played, %s XP (%s/hr), earned %s, spent %s."):format(l,
			Dur(PlayedAtLevel()), Num(L.xp), PerHour(L.xp, RateTime(char, l, L)), Money(L.gained), Money(L.spent)))
	elseif msg == "played" then
		quietPlayed = 0
		if RequestTimePlayed then RequestTimePlayed() end
	else
		Print("/ledger - open the ledger   /ledger zones | sessions | rep | gold - open a view   /ledger xp - XP/hr this session   /ledger level - this level so far   /ledger played - resync with /played")
	end
end

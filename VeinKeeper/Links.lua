-- Linked spawn points: nearby spots that share one vein between them, so
-- a vein is never at both at once (it moves between them as they respawn).
-- WoW Forever documents neither which points are linked nor how many veins a
-- set of points holds, so this measures it from your own play.
--
-- Each time a spot's state is known (up: a visit that found a vein, or its
-- dot seen; empty: a visit that didn't, see Pool.lua), it is paired with
-- every nearby spot of the same respawn group whose state was known at
-- about the same time (LINK_WINDOW). A pair's counts of up / up, up / empty,
-- empty / up and empty / empty go in VeinKeeperDB.links["lo:hi"] (spot ids,
-- lower first), at most once per PAIR_GAP so one pass counts once.
--
-- Two spots are linked when they're up together far less often than their
-- own up rates predict: at least LINK_MIN_EXPECTED times expected and at most
-- an eighth of that seen.
--
-- That alone isn't enough. Two independent spots visited on a loop shorter
-- than their respawn can fall out of step, one up on every other pass and
-- the other on the passes between, and then they're never up together
-- either. What tells them apart is where a vein comes back: a shared vein
-- lands at a random point, so after you mine one of the pair it sometimes
-- comes back at that same spot first. Out-of-step spots never do: the other
-- one is always up first. So each pair also counts, for the first time
-- either is seen up after the latest mine of either, whether that was the
-- spot mined ("same") or the other ("other"), and a link needs some "same":
-- at least LINK_MIN_SAME, and at least a quarter of the "other" count (a
-- shared vein comes back where it was about 1 time in as many points as it
-- has, so pools of up to about 4 points).
--
-- Spots closer than LINK_MIN_YARDS aren't paired: they can be one vein saved
-- twice, where a visit to both finds it at only one.
--
-- Links are reported (/vk links, the pin tooltip, lines on zone maps) and
-- used for timers: a linked group shares one timer (LinkEvent in Spots.lua).
local _, ns = ...
local L = ns.L

local floor, abs, sqrt, min, max = math.floor, math.abs, math.sqrt, math.min, math.max

local LINK_YARDS = 80        -- furthest apart two linked spots are looked for
local LINK_MIN_YARDS = 30    -- closer: maybe one vein saved twice
local LINK_WINDOW = 180      -- seconds: two states this close are "at once"
local PAIR_GAP = 300         -- seconds before a pair counts again (> LINK_WINDOW)
local LINK_MIN_N = 8         -- checks of a pair before it can be linked
local LINK_TYPICAL = 100     -- checks a shared pair usually takes to show (simulated farm loops)
local LINK_MIN_EXPECTED = 6  -- up-together expected before "never" means anything
local LINK_MIN_SAME = 4      -- returns at the spot just mined, at least (see above)

local MULTITAP_SEC = 120     -- a "return" sooner than this is the vein just mined

local seen = setmetatable({}, { __mode = "k" }) -- spot -> { time, up } last known this session
local pairedAt = {}                              -- pair key -> time() last counted
local returnedAt = {}                            -- pair key -> time() a return was last counted
local linkOf                                     -- id -> { linked spots }; nil = stale
local linkPairs                                  -- { { spot, spot }, ... } linked pairs, built with linkOf
local Redraw                                     -- the world map lines (end of file)

local function Key(a, b)
	if a.id < b.id then return a.id .. ":" .. b.id, true end
	return b.id .. ":" .. a.id, false
end

local function SameGroup(a, b)
	for _, n in ipairs(ns:RespawnGroup(a.lastOre)) do
		if b.ores[n] then return true end
	end
	return false
end

-- A pair's counts: up / up, lo up / hi empty, lo empty / hi up, empty / empty,
-- then returns at the spot mined ("same") and at the other one.
local function Linked(c)
	local n = c[1] + c[2] + c[3] + c[4]
	if n < LINK_MIN_N then return false end
	local expected = (c[1] + c[2]) * (c[1] + c[3]) / n
	if not (expected >= LINK_MIN_EXPECTED and c[1] <= expected / 8) then return false end
	local same, other = c[5] or 0, c[6] or 0
	return same >= LINK_MIN_SAME and same * 4 >= other
end

local function Counts(key)
	local c = ns.db.links[key]
	if not c then
		c = { 0, 0, 0, 0, 0, 0 }
		ns.db.links[key] = c
	end
	return c
end

-- `spot` was up (or empty) at time t; `last` is when it was last mined
-- before t (nil: never).
ns:On("VK_STATE", function(spot, up, t, last)
	if not (spot.id and spot.wx) then return end
	for _, o in ipairs(ns:SpotsAround(spot.wx, spot.wy, spot.inst, LINK_YARDS)) do
		if o ~= spot and o.id and sqrt((o.wx - spot.wx) ^ 2 + (o.wy - spot.wy) ^ 2) >= LINK_MIN_YARDS
			and SameGroup(spot, o) then
			local key, spotLo = Key(spot, o)
			-- up / empty at about the same time
			-- (not across a layer swap: each layer has its own veins)
			local s = seen[o]
			if s and abs(t - s[1]) <= LINK_WINDOW and t - (pairedAt[key] or -PAIR_GAP) >= PAIR_GAP
				and not ns:SwappedSince(min(t, s[1])) then
				pairedAt[key] = t
				local lo, hi = up, s[2]
				if not spotLo then lo, hi = hi, lo end
				local c = Counts(key)
				local i = lo and (hi and 1 or 2) or (hi and 3 or 4)
				c[i] = c[i] + 1
				linkOf = nil
			end
			-- the first return of either since the latest mine of either
			local oLast = o.last and o.last < t and o.last or nil
			if up and last and oLast then
				local mined = max(last, oLast)
				if t - mined > MULTITAP_SEC and (returnedAt[key] or 0) < mined
					and not ns:SwappedSince(min(last, oLast)) then
					returnedAt[key] = t
					local c = Counts(key)
					local i = last >= oLast and 5 or 6
					c[i] = (c[i] or 0) + 1
					linkOf = nil
				end
			end
		end
	end
	seen[spot] = { t, up }
	if not linkOf then Redraw() end
end)

-- Spots can go (forgotten, merged): links to them go stale.
ns:On("VK_DATA", function() linkOf = nil end)

-- Forget counts for spots no longer saved.
ns:On("VK_LOADED", function()
	local present = {}
	for _, s in ipairs(ns.db.spots) do
		if s.id then present[s.id] = true end
	end
	for key in pairs(ns.db.links) do
		local a, b = key:match("^(%d+):(%d+)$")
		if not (a and present[tonumber(a)] and present[tonumber(b)]) then ns.db.links[key] = nil end
	end
end)

-- id -> the other spots linked with it, through any chain of linked pairs.
local function Links()
	if linkOf then return linkOf end
	local byId, parent = {}, {}
	for _, s in ipairs(ns.db.spots) do
		if s.id then byId[s.id] = s end
	end
	local function Root(a)
		while parent[a] ~= a do a = parent[a] end
		return a
	end
	linkPairs = {}
	for key, c in pairs(ns.db.links) do
		local a, b = key:match("^(%d+):(%d+)$")
		a, b = tonumber(a), tonumber(b)
		if byId[a] and byId[b] and Linked(c) then
			linkPairs[#linkPairs + 1] = { byId[a], byId[b] }
			parent[a], parent[b] = parent[a] or a, parent[b] or b
			local ra, rb = Root(a), Root(b)
			if ra ~= rb then parent[rb] = ra end
		end
	end
	local members = {}
	for id in pairs(parent) do
		local r = Root(id)
		members[r] = members[r] or {}
		table.insert(members[r], byId[id])
	end
	linkOf = {}
	for _, list in pairs(members) do
		table.sort(list, function(x, y) return x.id < y.id end)
		for _, s in ipairs(list) do linkOf[s.id] = list end
	end
	return linkOf
end

-- The spots linked with `spot` (itself included), or nil.
function ns:LinkedSpots(spot)
	return spot.id and Links()[spot.id] or nil
end

-- testing hook: a pair's counts and whether it's linked
function ns:LinkCounts(a, b)
	local c = self.db.links[(Key(a, b))]
	return c, c and Linked(c) or false
end

function ns:PrintLinks()
	local pairs_, checks = 0, 0
	for _, c in pairs(self.db.links) do
		pairs_ = pairs_ + 1
		checks = checks + c[1] + c[2] + c[3] + c[4]
	end
	local groups, listed = {}, {}
	for _, list in pairs(Links()) do
		if not listed[list] then
			listed[list] = true
			groups[#groups + 1] = list
		end
	end
	if #groups == 0 then
		return self:Print(L["no linked spawn points found yet (%d pairs of nearby spots watched, %d checks). A pair usually needs about %d checks."],
			pairs_, checks, LINK_TYPICAL)
	end
	table.sort(groups, function(a, b) return a[1].id < b[1].id end)
	self:Print(L["linked spawn points, nearby spots never up at the same time (%d pairs watched, %d checks):"],
		pairs_, checks)
	for _, list in ipairs(groups) do
		local first, span, n = list[1], 0, 0
		for i, a in ipairs(list) do
			for j = i + 1, #list do
				local b = list[j]
				span = max(span, sqrt((a.wx - b.wx) ^ 2 + (a.wy - b.wy) ^ 2))
				local c = self.db.links[(Key(a, b))]
				if c then n = n + c[1] + c[2] + c[3] + c[4] end
			end
		end
		local info = C_Map.GetMapInfo(first.map)
		print(("  %s, %s: %s"):format(self:NodeLabel(self:DisplayOre(first)), info and info.name or "?",
			L["%d spots within %d yd (%d checks)"]:format(#list, floor(span + 0.5), n)))
	end
end

---------------------------------------------------------------------------
-- World map, zone maps only: a ring around each linked spot, a bit wider than
-- its pin, and a line between each linked pair, all under the pins. Linked
-- spots are 30 - 80 yd apart, often only a pin or two apart on a zone map,
-- so the rings show the group where the pins hide the lines. Continent and
-- World maps are too small to tell them apart.
---------------------------------------------------------------------------
local provider = CreateFromMixins(MapCanvasDataProviderMixin)
local lines, nLines = {}, 0
local rings, nRings = {}, 0
local THICK = 2          -- line width, px at any zoom
local RING_PAD = 6       -- px the ring is wider than the pin at its largest
local R, G, B = 0.4, 0.8, 1

local function Thickness()
	local scale = ns:MapCanvasScale(provider:GetMap())
	for i = 1, nLines do lines[i]:SetThickness(THICK / scale) end
	-- pins grow to 1.3 x their size as you zoom in (WorldMap.lua)
	local size = (ns.db.settings.worldSize * 1.3 + RING_PAD) / scale
	for i = 1, nRings do rings[i]:SetSize(size, size) end
end

function provider:RemoveAllData()
	for i = 1, nLines do lines[i]:Hide() end
	for i = 1, nRings do rings[i]:Hide() end
	nLines, nRings = 0, 0
end

local MapType = Enum and Enum.UIMapType or {}
local CONTINENT = MapType.Continent or 2

local function Inside(x, y) return x >= 0 and x <= 1 and y >= 0 and y <= 1 end

function provider:RefreshAllData()
	self:RemoveAllData()
	local s = ns.db and ns.db.settings
	if not (s and s.worldPins and s.mapZone and s.mapLinks) then return end
	local map = self:GetMap()
	local mapID = map:GetMapID()
	local info = mapID and C_Map.GetMapInfo(mapID)
	if not mapID or mapID == 947 or (info and info.mapType and info.mapType <= CONTINENT) then return end
	local b = ns:Basis(mapID)
	if not b then return end
	Links()
	local layer, w, h
	local ringed = {}
	local function Ring(spot, x, y)
		if ringed[spot] or not Inside(x, y) then return end
		ringed[spot] = true
		nRings = nRings + 1
		local t = rings[nRings]
		if not t then
			t = layer:CreateTexture(nil, "ARTWORK")
			t:SetTexture(ns.RING)
			t:SetVertexColor(R, G, B, 0.9)
			rings[nRings] = t
		end
		t:ClearAllPoints()
		t:SetPoint("CENTER", layer, "TOPLEFT", x * w, -y * h)
		t:Show()
	end
	for _, pair in ipairs(linkPairs) do
		local p, q = pair[1], pair[2]
		if p.wx and q.wx and p.inst == b.inst and q.inst == b.inst and ns:IsShown(p) and ns:IsShown(q) then
			local x1, y1 = ns:WorldToMap(b, p.wx, p.wy)
			local x2, y2 = ns:WorldToMap(b, q.wx, q.wy)
			if Inside(x1, y1) or Inside(x2, y2) then
				if not layer then
					layer = ns:MapLineLayer(map)
					w, h = map:GetCanvas():GetSize()
					if not (w and w > 0 and h and h > 0) then return end
				end
				nLines = nLines + 1
				local l = lines[nLines]
				if not l then
					l = layer:CreateLine(nil, "ARTWORK")
					l:SetColorTexture(R, G, B, 0.8)
					lines[nLines] = l
				end
				l:SetStartPoint("TOPLEFT", layer, x1 * w, -y1 * h)
				l:SetEndPoint("TOPLEFT", layer, x2 * w, -y2 * h)
				l:Show()
				Ring(p, x1, y1)
				Ring(q, x2, y2)
			end
		end
	end
	Thickness()
end

function provider:OnMapChanged() self:RefreshAllData() end
function provider:OnCanvasScaleChanged() Thickness() end

-- the map redraws its providers when it opens, so only an open map needs it
Redraw = function()
	if provider:GetMap() and WorldMapFrame:IsShown() then provider:RefreshAllData() end
end

local function Attach()
	if provider:GetMap() or not (WorldMapFrame and WorldMapFrame.AddDataProvider) then return end
	WorldMapFrame:AddDataProvider(provider)
end

ns:On("PLAYER_LOGIN", Attach)
ns:On("ADDON_LOADED", function(name)
	if name == "Blizzard_WorldMap" then Attach() end
end)

-- after the VK_DATA handler above that marks links stale
ns:On("VK_DATA", function() Redraw() end)
-- the icon size changed: rings follow it
ns:On("VK_STYLE", function()
	if provider:GetMap() and WorldMapFrame:IsShown() then Thickness() end
end)

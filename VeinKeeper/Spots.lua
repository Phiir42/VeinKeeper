-- Spots: the saved veins, which ones are shown, respawn timing and recording.
--
-- A spot (VeinKeeperDB.spots[i]):
--   id             a number no other spot has had (VeinKeeperDB.nextId), so
--                  data about a spot can outlive its index (see Links.lua)
--   map, x, y      zone map ID and 0-1 position (used for waypoints)
--   wx, wy, inst   world position in yards and continent (nil when unavailable)
--   ores           node name -> times mined there (0 = only seen on the minimap).
--                  Empty for an unknown vein: a Find Minerals dot whose name
--                  the game hid, saved until you mine it (see RecordSeenAt)
--   lastOre        the node name the pin shows (nil for an unknown vein)
--   first, last    time() first saved / last mined (last is nil if never mined)
--   seenAt         time() its Find Minerals dot was last hovered
--   imported       time() it came from another player's export (see Share.lua)
--   visits, taps   separate visits / total mining casts
--   minGap         shortest time between two visits: an upper bound on respawn
--   rs             this spot's latest respawn samples in seconds, oldest first
--                  (see SpotRespawn)
--   emptyAt        time() it was last found empty since it was last mined: a
--                  lower bound on respawn (see Sample)
--   gx, gy, gN     the average of where you stood to mine, over gN visits
--   hx, hy, hErr   the Find Minerals hover estimate and yards it may be off
--                  (x, y combines the two, weighted by accuracy: see Settle)
local _, ns = ...
local L = ns.L

local MERGE_YARDS = 15   -- spots closer than this are the same spawn point
local MULTITAP_SEC = 120 -- without node GUIDs: re-mining within this window is the same visit
local OTHER_NODE_SEC = 120 -- another node GUID mined here this soon is a neighbouring
                           -- vein; later it may be this vein respawned (a new GUID)
local AT_SPOT_YARDS = 40 -- "standing at the spot" for /vk next
local SEEN_REACH = 60    -- most two hovers of the same vein can be apart (zoomed out)
local STAND_YARDS = 4    -- how far from a vein you typically stand to mine it
-- Two positions are the same vein when closer than GATE_K times their
-- combined error (never under GATE_MIN, never over SEEN_REACH), so
-- neighbouring veins stay apart once their positions are known well.
local GATE_K, GATE_MIN = 2, 5
local floor, sqrt, min, max, time = math.floor, math.sqrt, math.min, math.max, time

---------------------------------------------------------------------------
-- Mining skill (for dimming spots you can't mine yet)
---------------------------------------------------------------------------
local skillRank = 0

local function FindRank(skillName)
	for i = 1, GetNumSkillLines() do
		local name, isHeader, _, rank = GetSkillLineInfo(i)
		if not isHeader and name == skillName then return rank or 0 end
	end
end

-- Collapsed headers hide their skills. Expanding them (and collapsing them
-- again) is only done on the occasions Mining can appear or rise: login,
-- spellbook changes, and after mining. Every other SKILL_LINES_CHANGED (weapon
-- skill-ups fire it constantly) only reads the visible lines.
local function ScanSkill(expand)
	if not GetNumSkillLines then return end
	local skillName = ns:SpellName(2575) or "Mining"
	local rank = FindRank(skillName)
	if not rank and not expand then return end
	if not rank and ExpandSkillHeader and CollapseSkillHeader then
		local collapsed = {}
		for i = GetNumSkillLines(), 1, -1 do -- bottom up: expanding shifts later indices
			local _, isHeader, isExpanded = GetSkillLineInfo(i)
			if isHeader and not isExpanded then
				collapsed[#collapsed + 1] = i
				ExpandSkillHeader(i)
			end
		end
		rank = FindRank(skillName)
		for k = #collapsed, 1, -1 do CollapseSkillHeader(collapsed[k]) end
	end
	rank = rank or 0
	if rank ~= skillRank then
		skillRank = rank
		if ns.db then ns:Restyle() end
	end
end
local function FullScan() ScanSkill(true) end
ns:On("PLAYER_LOGIN", FullScan)
ns:On("SPELLS_CHANGED", FullScan) -- learning Mining (not a combat event)
ns:On("SKILL_LINES_CHANGED", function() ScanSkill(false) end)

function ns:SkillRank() return skillRank end

-- An unknown vein: seen on the minimap with its name hidden, not mined yet.
local function Unknown(spot) return next(spot.ores) == nil end
function ns:IsUnknown(spot) return Unknown(spot) end

function ns:MinSkill(spot)
	local m
	for name in pairs(spot.ores) do
		local s = self:NodeInfo(name).skill or 0
		if not m or s < m then m = s end
	end
	return m or 0
end

function ns:CanMine(spot)
	return not self.db.settings.skillDim or skillRank == 0 or self:MinSkill(spot) <= skillRank
end

---------------------------------------------------------------------------
-- Ignore list and ore filter. The filter groups nodes by the ore they drop,
-- so "Thorium Ore" covers small, rich, ooze and Hakkari veins.
---------------------------------------------------------------------------
function ns:OreKey(name)
	local n = self.NODES[name]
	return n and n.item or name
end

function ns:OreLabel(key)
	if type(key) ~= "number" then return key end
	local name = C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(key)
	if not name and GetItemInfo then name = GetItemInfo(key) end
	if name then return name end
	-- item not cached yet: name it after the lowest-skill node that drops it
	local best, bestSkill
	for n, info in pairs(self.NODES) do
		if info.item == key and (not bestSkill or info.skill < bestSkill) then best, bestSkill = n, info.skill end
	end
	return best or tostring(key)
end

-- Ores you have spots for, lowest skill first: { { key =, label = }, ... }
function ns:FilterChoices()
	local seen, list = {}, {}
	for _, s in ipairs(self.db.spots) do
		for name in pairs(s.ores) do
			local key = self:OreKey(name)
			if not seen[key] and not self.db.ignore[name] then
				seen[key] = true
				list[#list + 1] = { key = key, label = self:OreLabel(key), skill = self:NodeInfo(name).skill or 0 }
			end
		end
	end
	table.sort(list, function(a, b)
		if a.skill ~= b.skill then return a.skill < b.skill end
		return a.label < b.label
	end)
	return list
end

local function Passes(name)
	if ns.db.ignore[name] then return false end
	local only = ns.db.settings.only
	return not only or ns:OreKey(name) == only
end

-- Hidden when no ore seen at the spot passes the ignore list and filter.
function ns:IsShown(spot)
	if not self.db.settings.only and not next(self.db.ignore) then return true end
	-- an unknown vein could be any ore: shown unless one ore is picked
	if Unknown(spot) then return not self.db.settings.only end
	for name in pairs(spot.ores) do
		if Passes(name) then return true end
	end
	return false
end

-- The ore a pin shows: the last one mined, unless it's filtered out.
function ns:DisplayOre(spot)
	if Passes(spot.lastOre) then return spot.lastOre end
	for name in pairs(spot.ores) do
		if Passes(name) then return name end
	end
	return spot.lastOre
end

-- Case-insensitive lookup of a node name the user typed.
function ns:ResolveNodeName(text)
	local lower = text:lower()
	for name in pairs(self.NODES) do
		if name:lower() == lower then return name end
	end
	for _, s in ipairs(self.db.spots) do
		for name in pairs(s.ores) do
			if name:lower() == lower then return name end
		end
	end
	for name in pairs(self.db.ignore) do
		if name:lower() == lower then return name end
	end
	-- a name as this client shows it, learned when mining
	for shown, name in pairs(self.db.names) do
		if shown == text or shown:lower() == lower then return name end
	end
end

---------------------------------------------------------------------------
-- Layer swaps. Each layer has its own copy of every vein, so after a swap
-- (the game moving you, or a swap you asked for, as with the LayerSwap
-- addon) the vein you just mined can be up again where you stand. That says
-- nothing about how fast it respawns, and mining it isn't a neighbouring
-- vein. VeinKeeperDB.swapAt is when you last may have changed layer: the
-- game's SHARD_TRANSFER, joining or leaving a group (a layer move follows
-- within SWAP_SETTLE seconds, if at all: the whole window counts), and
-- logging in. Over-counting only drops a respawn sample; missing one learns
-- a far too short respawn.
---------------------------------------------------------------------------
local SWAP_SETTLE = 90

local function SwappedSince(t)
	local s = ns.db.swapAt
	return t ~= nil and s ~= nil and s >= t -- time() is whole seconds: the same one may be after
end

-- Did you (maybe) change layer after time t?
function ns:SwappedSince(t) return SwappedSince(t) end

-- You may have changed layer at time `t` (default now).
function ns:LayerSwapped(t)
	self.db.swapAt = max(self.db.swapAt or 0, t or time())
end

ns:On("SHARD_TRANSFER", function() ns:LayerSwapped() end)
ns:On("GROUP_JOINED", function() ns:LayerSwapped(time() + SWAP_SETTLE) end)
ns:On("GROUP_LEFT", function() ns:LayerSwapped(time() + SWAP_SETTLE) end)
ns:On("PLAYER_ENTERING_WORLD", function(isLogin)
	if isLogin then ns:LayerSwapped() end
end)

---------------------------------------------------------------------------
-- Respawn timing
---------------------------------------------------------------------------
-- Linked spots (Links.lua) share one vein, so the timer belongs to the
-- group: what happened last at any of them says where the vein is. That's
-- the transitive group, as /vk links shows it (a real pool of 3 has ends too
-- far apart to pair directly); Links.lua's bar keeps false pairs rare.
--
-- The latest event at another spot linked with this one: its time, the
-- spot, and "mined" or "seen" (its dot). nil when the spot has no links, so
-- unlinked spots time exactly as on their own.
local function LinkEvent(spot)
	local linked = ns.LinkedSpots and ns:LinkedSpots(spot)
	if not linked then return end
	local t, at, kind
	for _, s in ipairs(linked) do
		if s ~= spot then
			if s.last and (not t or s.last > t) then t, at, kind = s.last, s, "mined" end
			if s.seenAt and (not t or s.seenAt > t) then t, at, kind = s.seenAt, s, "seen" end
		end
	end
	return t, at, kind
end
function ns:LinkEvent(spot) return LinkEvent(spot) end

-- Its dot was seen on the minimap since it was last mined, and since
-- anything happened at a linked spot (a later mine or sighting there means
-- the vein moved on).
local function SeenUp(spot)
	if spot.seenAt == nil or (spot.last and spot.seenAt <= spot.last) then return false end
	local t = LinkEvent(spot)
	return not t or spot.seenAt > t
end
function ns:SeenUp(spot) return SeenUp(spot) end

-- Learned respawn times. Nothing tells an addon when a vein respawns, but
-- two things show it was back by some time after it was mined: mining it
-- again, and first seeing its dot on the minimap. Each is an upper bound;
-- the last RESPAWN_KEEP per ore are kept (VeinKeeperDB.respawn[ore]), and
-- the estimate is their lower quartile: near the true time, not the
-- occasional hours-later return. Until RESPAWN_MIN_N are in, the
-- "Respawn until learned" setting is used.
--
-- Vein types that share spawn points (Tin and Silver, Mithril and
-- Truesilver...) share the point's timer, so their samples are pooled: the
-- estimate for one comes from all the types in its group. Two types are in
-- one group once they've been seen together at SHARED_MIN spots; a single
-- spot can be two neighbouring veins saved as one.
local RESPAWN_KEEP, RESPAWN_MIN_N = 24, 3
local RESPAWN_MAX_SEC = 6 * 3600 -- longer gaps say nothing useful
local SHARED_MIN = 2
local respawnCache, respawnN = {}, {} -- ore -> seconds or false / samples behind it
local groupOf -- node name -> the sorted names in its group (only grouped ones); nil = stale

local function Groups()
	if groupOf then return groupOf end
	local parent, together = {}, {}
	local function Root(a)
		while parent[a] ~= a do a = parent[a] end
		return a
	end
	for _, s in ipairs(ns.db.spots) do
		local names = {}
		for name in pairs(s.ores) do names[#names + 1] = name end
		if #names > 1 then
			table.sort(names)
			for i = 1, #names - 1 do
				for j = i + 1, #names do
					local a, b = names[i], names[j]
					local key = a .. "\n" .. b
					together[key] = (together[key] or 0) + 1
					if together[key] == SHARED_MIN then
						parent[a], parent[b] = parent[a] or a, parent[b] or b
						local ra, rb = Root(a), Root(b)
						if ra ~= rb then parent[rb] = ra end
					end
				end
			end
		end
	end
	local members = {}
	for name in pairs(parent) do
		local r = Root(name)
		members[r] = members[r] or {}
		table.insert(members[r], name)
	end
	groupOf = {}
	for _, list in pairs(members) do
		table.sort(list)
		for _, name in ipairs(list) do groupOf[name] = list end
	end
	return groupOf
end

-- The vein types whose samples count for `ore`: its group, or just itself.
function ns:RespawnGroup(ore)
	return Groups()[ore] or { ore }
end

-- New spots or ores can join groups: work them out again when next needed.
ns:On("VK_DATA", function()
	groupOf = nil
	wipe(respawnCache)
end)

local function Learn(ore, sec)
	if sec <= MULTITAP_SEC or sec > RESPAWN_MAX_SEC then return end
	local list = ns.db.respawn[ore]
	if not list then
		list = {}
		ns.db.respawn[ore] = list
	end
	list[#list + 1] = floor(sec)
	if #list > RESPAWN_KEEP then table.remove(list, 1) end
	wipe(respawnCache) -- every type in its group
end

-- Per-spot samples: the last SPOT_KEEP kept on the spot (spot.rs), so an
-- old fast return (a neighbouring vein taken for this one) ages out.
local SPOT_KEEP = 6
local spotEst = setmetatable({}, { __mode = "k" }) -- spot -> its own estimate, cached

local function AddSpotSample(spot, sec)
	local list = spot.rs
	if not list then
		list = {}
		spot.rs = list
	end
	list[#list + 1] = floor(sec)
	while #list > SPOT_KEEP do table.remove(list, 1) end
	spotEst[spot] = nil
end

-- The lower quartile of a spot's own samples (the same rule as an ore's), or
-- nil without any.
local function SpotOwn(spot)
	local est = spotEst[spot]
	if est == nil then
		est = false
		if spot.rs and #spot.rs > 0 then
			local sorted = {}
			for i, v in ipairs(spot.rs) do sorted[i] = v end
			table.sort(sorted)
			est = sorted[max(1, floor(#sorted / 4 + 0.5))]
		end
		spotEst[spot] = est
	end
	return est or nil
end

-- The spot's vein is back at `now`: a sample of how long `ore` took. On its
-- own that's an upper bound. If the spot was found empty since it was mined
-- (emptyAt), the respawn lies between the two, and the sample is the middle
-- of that bracket. That is never more than the upper bound alone, so a
-- wrong "empty" (someone else mined it, or it just wasn't looked at) can
-- only make a sample less tight, never longer. The sample counts for the
-- ore (and its group) and for the spot's own timer.
--
-- A linked spot mined after this one restarted the group's timer, so the
-- sample runs from that mine instead. Only when this spot was found empty
-- after it, though: otherwise its vein may have been up all along, and the
-- sample would come out short.
--
-- No sample across a layer swap: the vein up now is another layer's copy,
-- not the one mined. Returns the sample and whether it was bracketed, or nil.
local function Sample(spot, ore, now)
	local empty = spot.emptyAt
	spot.emptyAt = nil
	local from -- the latest mine at a linked spot, if after this one's
	local linked = ns.LinkedSpots and ns:LinkedSpots(spot)
	if linked then
		for _, s in ipairs(linked) do
			if s ~= spot and s.last and s.last < now and (not from or s.last > from) then from = s.last end
		end
		if from and spot.last and from <= spot.last then from = nil end
	end
	if SwappedSince(from or spot.last) then return end
	local lo
	if from then
		if not (empty and empty > from + MULTITAP_SEC and empty < now) then return end
		lo = empty - from
	else
		-- seen up since its mine: that sighting was the sample
		if not spot.last or (spot.seenAt and spot.seenAt > spot.last) then return end
		from = spot.last
		if empty and empty > from + MULTITAP_SEC and empty < now then lo = empty - from end
	end
	local hi = now - from
	if hi > RESPAWN_MAX_SEC then return end
	local sec = lo and floor((lo + hi) / 2) or hi
	if sec <= MULTITAP_SEC then return end
	Learn(ore, sec)
	AddSpotSample(spot, sec)
	return sec, lo ~= nil
end

-- Clear a spot's own respawn timing (its samples, fastest return and any
-- "found empty"), and take its samples out of its ores' too: for a spot
-- whose timer learned from something wrong, such as the vein's copy on
-- another layer before 1.2.25. Samples carry no date, so which ones are
-- wrong can't be told afterwards: you choose the spot. Its timer goes back to
-- its ore's. Returns whether it had any.
function ns:ResetSpotRespawn(spot)
	local any = spot.rs ~= nil or spot.minGap ~= nil
	-- the lists its samples went to: its ores' and their groups'
	local lists, seen = {}, {}
	for ore in pairs(spot.ores) do
		for _, name in ipairs(self:RespawnGroup(ore)) do
			if not seen[name] and self.db.respawn[name] then
				seen[name] = true
				lists[#lists + 1] = self.db.respawn[name]
			end
		end
	end
	-- one sample of the same length per sample (the newest: it's likelier this spot's)
	for _, v in ipairs(spot.rs or {}) do
		local done = false
		for _, list in ipairs(lists) do
			for i = #list, 1, -1 do
				if list[i] == v then
					table.remove(list, i)
					done = true
					break
				end
			end
			if done then break end
		end
	end
	spot.rs, spot.minGap, spot.emptyAt = nil, nil, nil
	spotEst[spot] = nil
	wipe(respawnCache)
	if any then self:Restyle() end
	return any
end

-- Seconds a vein of this ore takes to respawn, and how many samples back it
-- (0: the setting).
function ns:Respawn(ore)
	if not ore then return self.db.settings.readyMin * 60, 0 end -- an unknown vein
	local est = respawnCache[ore]
	if est == nil then
		local pooled = {}
		for _, name in ipairs(self:RespawnGroup(ore)) do
			for _, v in ipairs(self.db.respawn[name] or {}) do pooled[#pooled + 1] = v end
		end
		est = false
		if #pooled >= RESPAWN_MIN_N then
			table.sort(pooled)
			est = pooled[max(1, floor(#pooled / 4 + 0.5))]
		end
		respawnCache[ore], respawnN[ore] = est, #pooled
	end
	if est then return est, respawnN[ore] end
	return self.db.settings.readyMin * 60, 0
end

-- Samples so far for `ore`'s group, learned or not.
function ns:RespawnSamples(ore)
	self:Respawn(ore)
	return respawnN[ore] or 0
end

-- This spot's respawn: its ore's, or sooner if its own samples say it comes
-- back faster. Never later: every sample is an upper bound set by when you
-- happened to come back, so a spot whose returns are late mostly says
-- something about your route (or a shared spawn pool), not about the spot.
-- Also returns how many of the spot's own samples it rests on (0: the ore's).
local function SpotRespawn(spot)
	local sec = ns:Respawn(spot.lastOre)
	local own = SpotOwn(spot)
	if own and own < sec then return own, #spot.rs end
	return sec, 0
end

function ns:SpotRespawn(spot) return SpotRespawn(spot) end

-- Seconds until the spot is likely back (<= 0: likely up now). A vein seen
-- on the minimap since it was last mined counts as up. A linked spot can't
-- be back sooner than one respawn after the last mine or sighting at any of
-- its group: a sighting elsewhere means the vein is there, and it comes
-- back here at the earliest one respawn after someone mines it.
function ns:Wait(spot)
	if SeenUp(spot) then return 0 end
	local from = spot.last
	local t = LinkEvent(spot)
	if t and (not from or t > from) then from = t end
	if not from then return 0 end -- never mined: imported
	return SpotRespawn(spot) - (time() - from)
end

-- Spots found empty this session (by /vk next or a farm route): skipped for
-- one respawn timer from then.
local checked = setmetatable({}, { __mode = "k" }) -- spot -> time() found empty

function ns:MarkEmpty(spot)
	checked[spot] = time()
	self:FoundEmpty(spot)
end

-- No vein at the spot at time `t` (default now): saved as a lower bound for
-- the next sample, if it was mined and hasn't been seen up since. The latest
-- such time is the tightest.
function ns:FoundEmpty(spot, t)
	t = t or time()
	if SeenUp(spot) then return end
	if spot.last then
		if t - spot.last <= MULTITAP_SEC then return end
	elseif not LinkEvent(spot) then
		return -- never mined and not linked: brackets nothing
	end
	spot.emptyAt = max(spot.emptyAt or 0, t)
end

-- Wait, counting a spot found empty as mined then.
function ns:WaitChecked(spot)
	local wait = self:Wait(spot)
	local t = checked[spot]
	if t then wait = max(wait, SpotRespawn(spot) - (time() - t)) end
	return wait
end

-- r, g, b, ready. Red right after mining, fading to yellow, then green;
-- blue for a spot only ever seen on the minimap.
function ns:Freshness(spot)
	local wait = self:Wait(spot)
	if wait <= 0 then
		if not spot.last then return 0.35, 0.7, 1, true end
		return 0.2, 1, 0.2, true
	end
	local t = 1 - wait / SpotRespawn(spot)
	return 1, 0.25 + 0.65 * t, 0.15, false
end

---------------------------------------------------------------------------
-- Recording
---------------------------------------------------------------------------
-- Spatial index: spots with a world position, in CELL-yard squares per
-- continent, so finding the spots near a point looks at the 3 x 3 cells
-- around it instead of every saved spot. Kept up to date as spots are added
-- (NewSpot), moved (Settle) and removed (RemoveSpots, Forget); rebuilt if the
-- saved list changed some other way (its length no longer matches).
--
-- seq numbers spots in saved order (new spots go on the end and removals
-- keep the rest in order), so neighbours come back in the order a loop over
-- the saved list would visit them: merges that move a spot as they go give
-- the same result as a loop over the whole list.
---------------------------------------------------------------------------
local CELL = 80 -- yd; more than SEEN_REACH, the furthest any lookup reaches
local cells = {}   -- cell key -> { [spot] = true }
local cellOf = {}  -- spot -> its cell key, or false when it has no world position
local noWorld = {} -- [spot] = true for spots without a world position
local seq = {}     -- spot -> place in saved order
local nextSeq, indexed = 0, 0

local function Key(inst, cx, cy)
	return ((inst or 0) * 4096 + cx + 2048) * 4096 + cy + 2048
end

local function CellKey(s)
	if s.wx then return Key(s.inst, floor(s.wx / CELL), floor(s.wy / CELL)) end
	return false
end

local function Index(s)
	local k = CellKey(s)
	if k then
		local c = cells[k]
		if not c then
			c = {}
			cells[k] = c
		end
		c[s] = true
	else
		noWorld[s] = true
	end
	cellOf[s] = k
	if not seq[s] then
		nextSeq = nextSeq + 1
		seq[s] = nextSeq
	end
	indexed = indexed + 1
end

local function Unindex(s, keepSeq)
	local k = cellOf[s]
	if k == nil then return end
	if k then
		local c = cells[k]
		c[s] = nil
		if not next(c) then cells[k] = nil end
	else
		noWorld[s] = nil
	end
	cellOf[s] = nil
	if not keepSeq then seq[s] = nil end
	indexed = indexed - 1
end

-- After a spot's position changed.
local function Moved(s)
	local k = cellOf[s]
	if k ~= nil and k ~= CellKey(s) then
		Unindex(s, true)
		Index(s)
	end
end

local function Rebuild()
	wipe(cells) wipe(cellOf) wipe(noWorld) wipe(seq)
	nextSeq, indexed = 0, 0
	for _, s in ipairs(ns.db.spots) do Index(s) end
end

local function Fresh()
	if indexed ~= #ns.db.spots then Rebuild() end
end

local function BySeq(a, b) return seq[a] < seq[b] end

-- Spots with a world position on continent `inst` within CELL yards of wx,
-- wy (and some a little further), in saved order if `ordered`.
local function Near(wx, wy, inst, ordered)
	Fresh()
	local cx, cy, list = floor(wx / CELL), floor(wy / CELL), {}
	for i = -1, 1 do
		for j = -1, 1 do
			local c = cells[Key(inst, cx + i, cy + j)]
			if c then
				for s in pairs(c) do list[#list + 1] = s end
			end
		end
	end
	if ordered and #list > 1 then table.sort(list, BySeq) end
	return list
end

-- Shown spots within r yards of a world position, for other files (a full
-- scan when r is beyond the index's reach).
-- Every spot (shown or not) with a world position on continent `inst`
-- within r <= CELL yards of wx, wy.
function ns:SpotsAround(wx, wy, inst, r)
	local out = {}
	for _, s in ipairs(Near(wx, wy, inst)) do
		if s.inst == inst and (s.wx - wx) ^ 2 + (s.wy - wy) ^ 2 <= r * r then out[#out + 1] = s end
	end
	return out
end

function ns:SpotsNear(wx, wy, inst, r)
	local out = {}
	local function Try(s)
		if s.wx and s.inst == inst and self:IsShown(s) then
			local dx, dy = s.wx - wx, s.wy - wy
			if dx * dx + dy * dy < r * r then out[#out + 1] = s end
		end
	end
	if r <= CELL then
		for _, s in ipairs(Near(wx, wy, inst)) do Try(s) end
	else
		for _, s in ipairs(self.db.spots) do Try(s) end
	end
	return out
end

---------------------------------------------------------------------------
-- The saved spot a position belongs to, if any. Within MERGE_YARDS any ore
-- matches, so shared spawn points (Tin/Silver, Mithril/Truesilver) become one
-- spot. Up to `reach` yards, only spots that have this ore and pass `accept`:
-- hovered positions are rough, so they get a wider net.
local function Closest(wx, wy, inst, mapID, x, y, name, reach, accept, skip)
	local best, bestD = nil, max(MERGE_YARDS, reach or 0)
	-- the nearest wins; between equally near ones, the first saved
	local function Try(s, d)
		if (d < bestD or (best and d == bestD and seq[s] < seq[best])) and not (skip and skip(s, d))
			and (d < MERGE_YARDS or (s.ores[name] and (not accept or accept(s)))) then
			best, bestD = s, d
		end
	end
	-- no world coords: assume a small (1000 yd) zone, so distinct veins
	-- aren't merged; the worst case is a duplicate pin
	local function TryMap(s)
		local dx, dy = (s.x - x) * 1000, (s.y - y) * 1000
		Try(s, sqrt(dx * dx + dy * dy))
	end
	if wx then
		for _, s in ipairs(Near(wx, wy, inst)) do
			local dx, dy = s.wx - wx, s.wy - wy
			Try(s, sqrt(dx * dx + dy * dy))
		end
		for s in pairs(noWorld) do
			if s.map == mapID then TryMap(s) end
		end
	else
		Fresh()
		for _, s in ipairs(ns.db.spots) do
			if s.map == mapID then TryMap(s) end
		end
	end
	return best, bestD
end

---------------------------------------------------------------------------
-- Position: two running averages, each closing in on the vein.
--  - Gathers: where you stood, every visit. You come at a vein from
--    different sides, so the average approaches the vein as visits add up.
--  - Hovers: the cursor resting on the vein's Find Minerals dot.
-- The pin sits between them, weighted by how much each has seen.
---------------------------------------------------------------------------
local function Settle(spot)
	local gw = spot.gN and spot.gN / (STAND_YARDS * STAND_YARDS) or 0
	local hw = spot.hErr and 1 / (spot.hErr * spot.hErr) or 0
	if gw + hw == 0 then return end
	spot.x = ((spot.gx or 0) * gw + (spot.hx or 0) * hw) / (gw + hw)
	spot.y = ((spot.gy or 0) * gw + (spot.hy or 0) * hw) / (gw + hw)
	spot.wx, spot.wy, spot.inst = ns:MapToWorld(spot.map, spot.x, spot.y)
	Moved(spot)
end

local function AddGather(spot, x, y)
	local n = (spot.gN or 0) + 1
	spot.gx = spot.gx and spot.gx + (x - spot.gx) / n or x
	spot.gy = spot.gy and spot.gy + (y - spot.gy) / n or y
	spot.gN = n
	Settle(spot)
end

-- A hover at x, y, at most `err` yards off: averaged in, the more precise
-- one counting for more. `best`: the most precise single hover behind it
-- (when folding in another spot's average); hBest keeps the smallest.
local function AddHover(spot, x, y, err, best)
	err = max(1, err)
	spot.hBest = min(spot.hBest or math.huge, best or err)
	if spot.hErr then
		local a, b = 1 / (spot.hErr * spot.hErr), 1 / (err * err)
		spot.hx = (spot.hx * a + x * b) / (a + b)
		spot.hy = (spot.hy * a + y * b) / (a + b)
		spot.hErr = max(1, 1 / sqrt(a + b))
	else
		spot.hx, spot.hy, spot.hErr = x, y, err
	end
	Settle(spot)
end

-- Yards a spot's position may be off, for telling veins apart. Averaging
-- doesn't shrink this below one good look: where you rest the cursor, and
-- where you stand, are off the same way every time.
local function SpotErr(s)
	local e = SEEN_REACH / GATE_K
	if s.hErr then e = min(e, max(s.hErr, s.hBest or s.hErr)) end
	if s.gN then e = min(e, max(STAND_YARDS / 2, STAND_YARDS / sqrt(s.gN))) end
	return e
end

-- How far apart two positions, off by up to `a` and `b` yards, can be and
-- still be the same vein.
local function Gate(a, b)
	return min(SEEN_REACH, max(GATE_MIN, GATE_K * sqrt(a * a + b * b)))
end

local function NextId()
	local db = ns.db
	local id = db.nextId or 1
	db.nextId = id + 1
	return id
end

local function NewSpot(mapID, x, y, wx, wy, inst, name, mined, now)
	local db = ns.db
	db.spots[#db.spots + 1] = {
		id = NextId(), map = mapID, x = x, y = y, wx = wx, wy = wy, inst = inst,
		ores = name and { [name] = mined and 1 or 0 } or {}, lastOre = name, first = now,
		last = mined and now or nil, seenAt = not mined and now or nil,
		visits = mined and 1 or 0, taps = mined and 1 or 0,
		gx = mined and x or nil, gy = mined and y or nil, gN = mined and 1 or nil,
	}
	if indexed == #db.spots - 1 then Index(db.spots[#db.spots]) end -- else Near rebuilds
	if mined and not db.seenNote then
		db.seenNote = true
		ns:Print(L["saved your first vein (%s). Type /vk for options."], ns:NodeLabel(name))
	end
end

-- The node GUID last mined at each spot this session. A node keeps its GUID
-- until it despawns, so it tells a multi-tap vein (same GUID) from a
-- neighbouring vein a few yards away (another GUID).
local nodeAt = setmetatable({}, { __mode = "k" })

local function FindNode(guid)
	for spot, g in pairs(nodeAt) do
		if g == guid then return spot end
	end
end

local Absorb -- below

-- You just mined `name` where you stand; `guid` is the node's, if known.
function ns:Record(name, guid)
	local mapID, x, y = self:PlayerMapPos()
	if not mapID then return end -- instances have no map position
	local wx, wy, inst = self:MapToWorld(mapID, x, y)
	if self.db.ignore[name] then
		-- an unknown vein saved here was this one: it's an ore you ignore
		if wx then
			self:RemoveSpots(function(s)
				return Unknown(s) and not s.last and s.inst == inst and s.wx
					and (s.wx - wx) ^ 2 + (s.wy - wy) ^ 2 < Gate(STAND_YARDS, SpotErr(s)) ^ 2
			end)
		end
		return
	end
	local now = time()
	local spot = guid and FindNode(guid)
	if not spot then
		-- a spot whose node, mined moments ago, had another GUID is a
		-- different vein: that one can't have respawned yet. Unless you
		-- changed layer since: then it's that vein's copy on this layer.
		-- a spot only seen on the minimap is this vein if within both errors
		local function Skip(s, d)
			if not s.last then return d > Gate(STAND_YARDS, SpotErr(s)) end
			if d >= MERGE_YARDS then return true end
			return guid and nodeAt[s] and nodeAt[s] ~= guid and now - s.last < OTHER_NODE_SEC
				and not SwappedSince(s.last)
		end
		spot = Closest(wx, wy, inst, mapID, x, y, name, SEEN_REACH, nil, Skip)
	end
	if not spot then
		NewSpot(mapID, x, y, wx, wy, inst, name, true, now)
		local new = self.db.spots[#self.db.spots]
		if guid then nodeAt[new] = guid end
		Absorb(new)
		self:Changed()
		return self:Fire("VK_MINED", new)
	end

	local firstMine = not spot.last
	local gap = now - (spot.last or 0)
	local swapped = SwappedSince(spot.last)
	local newVisit
	if guid and nodeAt[spot] then
		newVisit = nodeAt[spot] ~= guid
	else
		newVisit = gap > MULTITAP_SEC
	end
	if guid then nodeAt[spot] = guid end
	if newVisit then
		spot.visits = spot.visits + 1
		spot.ores[name] = (spot.ores[name] or 0) + 1
		-- mined before a layer swap: this is the new layer's copy, which says
		-- nothing about how fast it came back (Sample skips it too)
		if spot.last and not swapped then spot.minGap = spot.minGap and min(spot.minGap, gap) or gap end
		-- back by now, unless it was already seen up since (that counted)
		if not SeenUp(spot) then Sample(spot, name, now) end
		spot.emptyAt = nil -- a new timer starts
	elseif not spot.ores[name] then
		spot.ores[name] = 1
	end
	spot.taps = spot.taps + 1
	spot.last = now
	spot.lastOre = name
	if firstMine and spot.map ~= mapID then
		-- a hovered spot saved on another zone's map: start over on this one
		spot.map, spot.hx, spot.hy, spot.hErr = mapID, nil, nil, nil
	end
	-- every visit (not every tap of a multi-tap vein) adds to the average
	if spot.map == mapID and (newVisit or firstMine) then AddGather(spot, x, y) end
	-- a hover of this vein saved as its own "seen" spot is this one
	Absorb(spot)
	self:Changed()
	self:Fire("VK_MINED", spot)
end

local function SharesOre(a, b)
	for name in pairs(a.ores) do
		if b.ores[name] then return true end
	end
	return false
end

-- Fold never-mined spot `s` into `into`: its ores, latest sighting and
-- hover estimate.
local function Fold(into, s)
	for name in pairs(s.ores) do into.ores[name] = into.ores[name] or 0 end
	if s.seenAt then into.seenAt = max(into.seenAt or 0, s.seenAt) end
	if into.map == s.map and s.hErr then AddHover(into, s.hx, s.hy, s.hErr, s.hBest) end
end

-- Fold every never-mined spot sharing an ore with `spot` (or an unknown
-- vein: it could be any ore) and within both their errors into it. Returns true if any went. With `gone`, folded spots
-- are only marked in it (and ones already in it skipped), for the caller to
-- remove all at once.
function Absorb(spot, gone)
	if not spot.wx then return end
	local err = SpotErr(spot)
	local own, any = not gone, false
	gone = gone or {}
	-- spot moves as others fold in, so its position is read afresh each time
	for _, t in ipairs(Near(spot.wx, spot.wy, spot.inst, true)) do
		if t ~= spot and not gone[t] and not t.last and spot.wx and (SharesOre(t, spot) or Unknown(t)) then
			local dx, dy = t.wx - spot.wx, t.wy - spot.wy
			local reach = Gate(err, SpotErr(t))
			if dx * dx + dy * dy < reach * reach then
				Fold(spot, t)
				gone[t] = true
				any = true
			end
		end
	end
	if any and own then ns:RemoveSpots(function(s) return gone[s] end) end
	return any or nil
end

-- A Find Minerals dot for `name` was hovered around this position, at most
-- `err` yards off; `slop` is how far from the dot its tooltip shows.
-- Marks the spot there as up, or saves a new "seen" spot. Never-mined spots
-- of the same ore within both errors are one vein: they average together.
-- Seeing a vein is not a visit.
function ns:RecordSeen(name, wx, wy, inst, mapID, x, y, slop, err)
	if self.db.ignore[name] then return end
	local now = time()
	err = err or slop or SEEN_REACH
	-- the same vein only if within this hover's error and the spot's, so a
	-- neighbouring vein's dot makes its own spot; another ore only this close
	-- (shared spawn points: Tin / Silver, Mithril / Truesilver)
	local function Skip(s, d)
		if d > Gate(err, SpotErr(s)) then return true end
		return not s.ores[name] and d > GATE_MIN
	end
	local spot, d = Closest(wx, wy, inst, mapID, x, y, name, SEEN_REACH, nil, Skip)
	if self.hoverDebug then
		self:Print("  hover good to ~%.0f yd: %s", err, spot
			and ("joined a spot %.0f yd away (in reach %.0f)"):format(d, Gate(err, SpotErr(spot)))
			or "no spot in reach, new spot")
	end
	if not spot then
		NewSpot(mapID, x, y, wx, wy, inst, name, false, now)
		local new = self.db.spots[#self.db.spots]
		AddHover(new, x, y, err)
		Absorb(new)
		return self:Changed()
	end
	local moved
	if spot.map == mapID then
		AddHover(spot, x, y, err)
		moved = true
		if self.hoverDebug then
			self:Print("  hover %.0f yd from the spot: averaged in (hovers now good to ~%.0f yd, %d gathers)",
				d, spot.hErr, spot.gN or 0)
		end
	end
	-- right after mining, the dot can linger a moment: that isn't "up"
	if spot.last and now - spot.last < MULTITAP_SEC then
		if moved then self:Changed() end
		return
	end
	local wasUp = SeenUp(spot)
	self:Fire("VK_STATE", spot, true, now, spot.last) -- for Links.lua
	-- the first sighting since it was mined: it was back by now
	if not wasUp then Sample(spot, name, now) end
	spot.emptyAt = nil -- up now: an earlier "empty" brackets nothing later
	spot.seenAt = now
	if not spot.ores[name] then
		spot.ores[name] = 0
		if not spot.last then spot.lastOre = name end
		moved = true
	end
	if Absorb(spot) or moved then
		self:Changed()
	elseif not wasUp then
		self:Restyle()
	end
end

-- Are all of a spot's ores one respawn group (so a sighting is a sample of
-- that group, whichever of them is up)?
local function OneGroup(spot)
	local group = {}
	for _, n in ipairs(ns:RespawnGroup(spot.lastOre)) do group[n] = true end
	for n in pairs(spot.ores) do
		if not group[n] then return false end
	end
	return true
end

-- A Find Minerals dot was hovered around this position (mapID, x, y on the
-- zone map), at most `err` yards off, but the game hid its name (WoW
-- Forever, since Nov 2026). If exactly one saved spot is within both
-- errors, its vein is up now. If none is, the dot is saved as an unknown
-- vein: a spot with no ore yet, which mining it (or a hover that can read
-- its name) names. Not while you're in a group (a party member's dot could
-- be the one hovered), not on a spot of an ore you ignore, and not when
-- `notNew` gives a reason the dot may not be a vein. A never-mined spot's
-- position is averaged with the hover. Returns what it did, for /vk debug.
function ns:RecordSeenAt(wx, wy, inst, err, mapID, x, y, notNew)
	local spot, ignored
	for _, s in ipairs(Near(wx, wy, inst)) do
		if sqrt((s.wx - wx) ^ 2 + (s.wy - wy) ^ 2) <= Gate(err, SpotErr(s)) then
			local skip = not Unknown(s)
			for n in pairs(s.ores) do
				if not self.db.ignore[n] then skip = false end
			end
			if skip then
				ignored = true
			else
				if spot then return "two saved spots in reach: can't tell which" end
				spot = s
			end
		end
	end
	local now = time()
	if not spot then
		if ignored then return "only a spot of an ignored ore in reach: nothing saved" end
		if IsInGroup and IsInGroup() then return "no saved spot in reach, but in a group: nothing saved" end
		if notNew then return "no saved spot in reach, but " .. notNew .. ": nothing saved" end
		if not mapID then return "no saved spot in reach, and no map position: nothing saved" end
		NewSpot(mapID, x, y, wx, wy, inst, nil, false, now)
		AddHover(self.db.spots[#self.db.spots], x, y, err)
		self:Changed()
		return "no saved spot in reach: saved an unknown vein"
	end
	-- right after mining, the dot can linger a moment: that isn't "up"
	if spot.last and now - spot.last < MULTITAP_SEC then return "the spot was just mined" end
	-- a never-mined spot's position comes from hovers: this one counts too
	local moved = not spot.last and spot.map == mapID and x
	if moved then AddHover(spot, x, y, err) end
	local wasUp = SeenUp(spot)
	self:Fire("VK_STATE", spot, true, now, spot.last) -- for Links.lua
	-- the first sighting since it was mined: it was back by now. Which ore is
	-- up isn't known, so only a sample when they share one timer. The spot's
	-- own timer is skipped too: ores not in one group at one spot may be two
	-- neighbouring veins saved as one.
	local learned, bracketed
	if not wasUp and spot.last and OneGroup(spot) then
		learned, bracketed = Sample(spot, spot.lastOre, now)
	end
	spot.emptyAt = nil -- up now: an earlier "empty" brackets nothing later
	spot.seenAt = now
	if moved then
		self:Changed()
	elseif not wasUp then
		self:Restyle()
	end
	return ("marked a saved %s spot up%s"):format(spot.lastOre or "unknown vein", not learned and ""
		or bracketed and (", a respawn sample of %ds (bracketed)"):format(learned)
		or (", a respawn sample of %ds"):format(learned))
end

-- A spot from another player's export: `names` (node names, at least one)
-- at x, y on mapID, `err` yards good. A spot you have of the same vein (within
-- both errors) gains its ores, and its position if you've never mined it;
-- otherwise it's saved as a new never-mined spot, flagged imported. Returns
-- true for a new spot. Doesn't fire VK_DATA: the caller does, once.
function ns:ImportSpot(mapID, x, y, err, names, now)
	local wx, wy, inst = self:MapToWorld(mapID, x, y)
	local name = names[1]
	local function Skip(s, d)
		if d > Gate(err, SpotErr(s)) then return true end
		for _, n in ipairs(names) do
			if s.ores[n] then return false end
		end
		return d > GATE_MIN -- another ore: only a shared spawn point this close
	end
	local spot = Closest(wx, wy, inst, mapID, x, y, name, SEEN_REACH, nil, Skip)
	if spot then
		for _, n in ipairs(names) do spot.ores[n] = spot.ores[n] or 0 end
		spot.lastOre = spot.lastOre or name -- an unknown vein: named now
		if not spot.last and spot.map == mapID then AddHover(spot, x, y, err) end
		return false
	end
	NewSpot(mapID, x, y, wx, wy, inst, name, false, now)
	local new = self.db.spots[#self.db.spots]
	new.seenAt, new.imported = nil, now
	for _, n in ipairs(names) do new.ores[n] = 0 end
	AddHover(new, x, y, err)
	return true
end

-- Yards a spot's position may be off (for exports).
function ns:SpotErr(spot) return SpotErr(spot) end

-- At load: fold never-mined spots into a nearby spot with the same ore,
-- mined ones first (cleans up hovers saved before they were merged).
local function MergeSeenDuplicates()
	local gone = {}
	local function pass(mined)
		for _, s in ipairs(ns.db.spots) do
			if not gone[s] and (s.last ~= nil) == mined then Absorb(s, gone) end
		end
	end
	pass(true)
	pass(false)
	if next(gone) then ns:RemoveSpots(function(s) return gone[s] end) end
end

-- At load: mined spots of the same ore this close are one vein saved twice
-- (a respawn taken for a neighbour, or before 1.2.25 the vein's copy on
-- another layer, mined right after a layer swap): merge their history and
-- averages.
local DUPLICATE_YARDS = 6
local function MergeMinedDuplicates()
	local gone = {}
	for _, a in ipairs(ns.db.spots) do
		-- spots saved after a and near it, in saved order (a moves as they merge in)
		local near = a.last and a.wx and not gone[a] and Near(a.wx, a.wy, a.inst, true) or {}
		for _, b in ipairs(near) do
			if seq[b] > seq[a] and not gone[a] and not gone[b] and a.last and b.last and a.wx
				and a.map == b.map and SharesOre(a, b)
				and (a.wx - b.wx) ^ 2 + (a.wy - b.wy) ^ 2 < DUPLICATE_YARDS * DUPLICATE_YARDS then
				for name, n in pairs(b.ores) do a.ores[name] = (a.ores[name] or 0) + n end
				a.visits, a.taps = a.visits + b.visits, a.taps + b.taps
				a.first, a.last = min(a.first, b.first), max(a.last, b.last)
				a.minGap = (a.minGap and b.minGap) and min(a.minGap, b.minGap) or a.minGap or b.minGap
				a.seenAt = max(a.seenAt or 0, b.seenAt or 0)
				-- only kept while it's after a's (merged) last mine: see FoundEmpty
				local e = max(a.emptyAt or 0, b.emptyAt or 0)
				a.emptyAt = e > a.last and e or nil
				for _, v in ipairs(b.rs or {}) do AddSpotSample(a, v) end
				if b.gN then
					local n = (a.gN or 0) + b.gN
					a.gx = ((a.gx or 0) * (a.gN or 0) + b.gx * b.gN) / n
					a.gy = ((a.gy or 0) * (a.gN or 0) + b.gy * b.gN) / n
					a.gN = n
				end
				if b.hErr then AddHover(a, b.hx, b.hy, b.hErr, b.hBest) else Settle(a) end
				gone[b] = true
			end
		end
	end
	if next(gone) then ns:RemoveSpots(function(s) return gone[s] end) end
end

-- Spots saved before the two averages existed: their position counts as
-- the gather average (mined) or one rough hover (never mined).
local function Migrate()
	-- ids: after the highest one in use, for spots saved before ids
	local top = 0
	for _, s in ipairs(ns.db.spots) do top = max(top, s.id or 0) end
	ns.db.nextId = max(ns.db.nextId or 1, top + 1)
	for _, s in ipairs(ns.db.spots) do
		if not s.id then s.id = NextId() end
	end
	for _, s in ipairs(ns.db.spots) do
		if not (s.gN or s.hErr) then
			if s.last then
				s.gx, s.gy, s.gN = s.x, s.y, s.posN or 1
			else
				s.hx, s.hy, s.hErr = s.x, s.y, s.fixErr or 10
			end
		end
		s.posN, s.fixErr, s.seenN = nil, nil, nil
		-- hovers saved before hBest: assume a typical single hover, so their
		-- averaged-down hErr doesn't keep duplicates of one vein apart
		if s.hErr and not s.hBest then s.hBest = max(s.hErr, 5) end
	end
	-- respawn learning starts from the fastest return already seen per spot
	-- spot timers start from the fastest return already seen there
	if not ns.db.spotRespawnSeeded then
		ns.db.spotRespawnSeeded = true
		for _, s in ipairs(ns.db.spots) do
			if s.minGap and s.minGap > MULTITAP_SEC and s.minGap <= RESPAWN_MAX_SEC and not s.rs then
				AddSpotSample(s, s.minGap)
			end
		end
	end
	if not ns.db.respawnSeeded then
		ns.db.respawnSeeded = true
		for _, s in ipairs(ns.db.spots) do
			if s.minGap and s.lastOre then Learn(s.lastOre, s.minGap) end
		end
	end
end

ns:On("VK_LOADED", function()
	Rebuild()
	Migrate()
	MergeMinedDuplicates()
	MergeSeenDuplicates()
end)

function ns:Forget(spot)
	for i, s in ipairs(self.db.spots) do
		if s == spot then
			table.remove(self.db.spots, i)
			Unindex(s)
			self:Changed()
			return true
		end
	end
end

-- Remove every spot for which drop(spot) is true; returns how many went.
function ns:RemoveSpots(drop)
	local spots, n, kept = self.db.spots, 0, 0
	for i = 1, #spots do
		local s = spots[i]
		spots[i] = nil
		if drop(s) then
			n = n + 1
			Unindex(s)
		else
			kept = kept + 1
			spots[kept] = s
		end
	end
	if n > 0 then self:Changed() end
	return n
end

---------------------------------------------------------------------------
-- Mining detection. A successful Mining cast is recorded once its node is
-- known, best source first: the object ID in the loot window's source GUID,
-- the soft interact target's object ID at the cast (when the game's
-- SoftTargetInteract setting is on), then the name the cast was aimed at.
-- Object IDs work in every client language; the cast's name for that node
-- is learned, so minimap hovers can read it too.
---------------------------------------------------------------------------
local MINING
local LOOT_WAIT = 3 -- seconds to wait for the loot window after a cast
local cast  -- the cast in progress: { guid, shown = name aimed at, softID, node = soft target GUID }
local mined -- a successful cast waiting for its loot window

local function Finish(id, node)
	local m = mined
	mined = nil
	if not m then return end
	local name = ns.OBJECTS[id or m.softID]
	if name then
		local shown = m.shown
		if shown and shown ~= name and not ns.NODES[shown] then ns.db.names[shown] = name end
	else
		name = ns:NodeName(m.shown) or m.shown -- a node VeinKeeper doesn't know is kept by name
	end
	if name then ns:Record(name, node or m.node) end
	C_Timer.After(1, FullScan) -- the skill may have gone up
end

ns:On("PLAYER_LOGIN", function() MINING = ns:SpellName(2575) or "Mining" end)

ns:On("UNIT_SPELLCAST_SENT", function(_, target, castGUID, spellID)
	if not spellID or ns:SpellName(spellID) ~= MINING then return end
	-- in instances the target and tooltip text can be secret: unreadable
	local secret = issecretvalue or function() return false end
	local shown = not secret(target) and target ~= "" and target or nil
	if not shown and GameTooltip:IsShown() then
		-- the node under the cursor, but only a name known to be a node
		local t = GameTooltipTextLeft1:GetText()
		shown = t and not secret(t) and ns:NodeName(t) and t or nil
	end
	local soft = UnitGUID and UnitGUID("softinteract")
	local softID = ns:ObjectID(soft)
	if softID and not ns.OBJECTS[softID] then softID = nil end
	if shown or softID then
		cast = { guid = castGUID, shown = shown, softID = softID, node = softID and soft or nil }
	end
end, "player")

ns:On("UNIT_SPELLCAST_SUCCEEDED", function(_, castGUID)
	if not (cast and castGUID == cast.guid) then return end
	if mined then Finish() end -- a previous cast whose loot never came
	local m = cast
	mined, cast = m, nil
	C_Timer.After(LOOT_WAIT, function()
		if mined == m then Finish() end
	end)
end, "player")

ns:On("LOOT_READY", function()
	if not (mined and GetLootSourceInfo) then return end
	for i = 1, GetNumLootItems() do
		local source = GetLootSourceInfo(i)
		local id = ns:ObjectID(source)
		if id and ns.OBJECTS[id] then return Finish(id, source) end
	end
end)

local function CastEnded(_, castGUID)
	if cast and castGUID == cast.guid then cast = nil end
end
ns:On("UNIT_SPELLCAST_FAILED", CastEnded, "player")
ns:On("UNIT_SPELLCAST_INTERRUPTED", CastEnded, "player")

---------------------------------------------------------------------------
-- Next spot: waypoint to the nearest spot likely back. Asking while standing
-- at a "ready" spot means it wasn't there (else you'd be mining it), so that
-- spot is skipped for one respawn timer.
---------------------------------------------------------------------------
-- With a farm route running, /vk next skips to the route's next stop.
function ns:Next()
	if self:RouteActive() then return self:RouteSkip() end
	local wx, wy, inst = self:PlayerWorld()
	if not wx then return self:Print(L["no position here."]) end
	local best, bestD, soonest
	for _, s in ipairs(self.db.spots) do
		if s.wx and s.inst == inst and self:IsShown(s) and self:CanMine(s) then
			local dx, dy = s.wx - wx, s.wy - wy
			local d = sqrt(dx * dx + dy * dy)
			local wait = self:WaitChecked(s)
			if wait <= 0 and d < AT_SPOT_YARDS then
				self:MarkEmpty(s)
				wait = SpotRespawn(s)
			end
			if wait <= 0 then
				if not bestD or d < bestD then best, bestD = s, d end
			elseif not soonest or wait < soonest then
				soonest = wait
			end
		end
	end
	if best then
		self:SetWaypoint(best)
		self:Print(L["next: %s, %d yd."], self:NodeLabel(self:DisplayOre(best)), floor(bestD))
	elseif soonest then
		self:Print(L["nothing likely up yet; the soonest is back in %s."], self:FormatTime(soonest))
	else
		self:Print(L["no saved spots you can mine on this continent."])
	end
end

---------------------------------------------------------------------------
-- Prune: spots visited at most once and not seen for `days` (positions
-- logged by mistake, one-off spawns).
---------------------------------------------------------------------------
local function Stale(days)
	local cutoff = time() - days * 86400
	return function(s) return s.visits <= 1 and max(s.last or 0, s.seenAt or 0, s.imported or 0) < cutoff end
end

function ns:Prune(days)
	local stale, n = Stale(days), 0
	for _, s in ipairs(self.db.spots) do
		if stale(s) then n = n + 1 end
	end
	if n == 0 then
		return self:Print(L["nothing to prune: no single-visit spots older than %d days."], days)
	end
	StaticPopup_Show("VEINKEEPER_PRUNE", n, days, days)
end

StaticPopupDialogs.VEINKEEPER_PRUNE = {
	text = L["Delete %d spots you've visited only once, more than %d days ago?"],
	button1 = YES, button2 = NO,
	OnAccept = function(_, days) ns:Print(L["pruned %d spots."], ns:RemoveSpots(Stale(days))) end,
	timeout = 0, whileDead = true, hideOnEscape = true,
}

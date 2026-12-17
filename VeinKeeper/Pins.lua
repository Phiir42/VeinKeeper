-- Pins: the look, tooltip and clicks shared by world map and minimap pins.
local _, ns = ...
local L = ns.L

local time = time
local GREY = 0.8

function ns:CreatePinTextures(pin)
	pin.icon = pin:CreateTexture(nil, "ARTWORK")
	pin.icon:SetPoint("TOPLEFT", 1, -1)
	pin.icon:SetPoint("BOTTOMRIGHT", -1, 1)
	if pin.CreateMaskTexture then
		local mask = pin:CreateMaskTexture()
		mask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
		mask:SetAllPoints(pin.icon)
		pin.icon:AddMaskTexture(mask)
	end
	pin.ring = pin:CreateTexture(nil, "OVERLAY")
	pin.ring:SetAllPoints()
	pin.ring:SetTexture(self.RING)
end

-- ringOnly: just the freshness ring with an empty centre, so a Find Minerals
-- dot underneath shows through it. alphaMul: extra fade (minimap rim pins).
function ns:StylePin(pin, spot, ringOnly, alphaMul)
	pin.spot = spot
	local icon, isItem = self:NodeIcon(self:DisplayOre(spot))
	pin.icon:SetTexture(icon)
	-- item icons have a baked-in border; crop it so the round mask shows only the ore
	if isItem then
		pin.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
	else
		pin.icon:SetTexCoord(0, 1, 0, 1)
	end
	pin.icon:SetShown(not ringOnly)
	local r, g, b = self:Freshness(spot)
	pin.ring:SetVertexColor(r, g, b)
	local ok = self:CanMine(spot)
	pin.icon:SetDesaturated(not ok)
	local s = self.db.settings
	pin:SetAlpha((pin.isMinimap and s.minimapAlpha or s.worldAlpha) * (ok and 1 or 0.55) * (alphaMul or 1))
end

-- Other pins over or touching `owner` (from the pins `...` iterates),
-- nearest first: on a zoomed-out map they're too close to hover one by one.
function ns:Overlapping(owner, ...)
	local ox, oy = owner:GetCenter()
	if not ox then return end
	local scale = owner:GetEffectiveScale()
	local reach = owner:GetWidth() * scale * 1.25
	ox, oy = ox * scale, oy * scale
	local list
	for p in ... do
		if p ~= owner and p.spot and not p.rimPin and p:IsShown() then
			local x, y = p:GetCenter()
			if x then
				local s = p:GetEffectiveScale()
				local dx, dy = x * s - ox, y * s - oy
				local d = dx * dx + dy * dy
				if d < reach * reach then
					list = list or {}
					list[#list + 1] = { spot = p.spot, d = d }
				end
			end
		end
	end
	if list then table.sort(list, function(a, b) return a.d < b.d end) end
	return list
end

-- One line per spot: its ore and state, coloured by freshness.
local MAX_LISTED = 8
function ns:AddSummaries(tt, list)
	for i, e in ipairs(list) do
		if i > MAX_LISTED then
			tt:AddLine(L["+ %d more"]:format(#list - MAX_LISTED), GREY, GREY, GREY)
			break
		end
		local spot = e.spot
		local ore = self:DisplayOre(spot)
		local c = self:NodeInfo(ore).color
		local r, g, b, ready = self:Freshness(spot)
		local state
		if self:SeenUp(spot) then
			state = L["seen up %s ago"]:format(self:FormatTime(time() - spot.seenAt))
		elseif not spot.last then
			state = spot.seenAt and L["seen, not mined"] or L["imported"]
		elseif ready then
			state = L["likely back"]
		else
			state = L["back in %s"]:format(self:FormatTime(self:Wait(spot)))
		end
		tt:AddDoubleLine(self:NodeLabel(ore), state, c[1], c[2], c[3], r, g, b)
	end
end

-- nearby: Overlapping()'s list, listed under the spot. noClick: the pin lets
-- clicks through (a minimap ring), so no click hint.
function ns:ShowTooltip(owner, spot, nearby, noClick)
	if not spot then return end
	local tt = GameTooltip
	tt:SetOwner(owner, "ANCHOR_RIGHT")
	local ore = self:DisplayOre(spot)
	local c = self:NodeInfo(ore).color
	tt:AddLine(self:NodeLabel(ore), c[1], c[2], c[3])

	local r, g, b, ready = self:Freshness(spot)
	if spot.last then
		tt:AddDoubleLine(L["Last mined"], L["%s ago"]:format(self:FormatTime(time() - spot.last)), 1, 1, 1, r, g, b)
	elseif spot.seenAt then
		tt:AddLine(L["Seen on the minimap, not mined yet"], r, g, b)
		if self:IsUnknown(spot) then
			tt:AddLine(L["The game hides its name: mine it to learn the ore"], GREY, GREY, GREY)
		end
	else
		tt:AddLine(L["Imported, not mined or seen yet"], r, g, b)
	end
	if self:SeenUp(spot) then
		tt:AddDoubleLine(L["Seen up"], L["%s ago"]:format(self:FormatTime(time() - spot.seenAt)), 1, 1, 1, r, g, b)
	elseif not ready then
		tt:AddDoubleLine(L["Likely back in"], self:FormatTime(self:Wait(spot)), 1, 1, 1, r, g, b)
	end
	-- a linked spot's mine or sighting, if that's what the timer runs from
	local lt, _, kind = self:LinkEvent(spot)
	if lt and lt > (spot.last or 0) and lt > (spot.seenAt or 0) then
		tt:AddDoubleLine(kind == "seen" and L["Vein seen at a linked spot"] or L["Linked spot mined"],
			L["%s ago"]:format(self:FormatTime(time() - lt)), 1, 1, 1, r, g, b)
	end
	if spot.last then
		local sec, n = self:Respawn(spot.lastOre)
		local own, ownN = self:SpotRespawn(spot)
		local text
		if ownN > 0 then
			text = L["~%s (this spot, %d)"]:format(self:FormatTime(own), ownN)
		elseif n > 0 then
			text = L["~%s (learned, %d)"]:format(self:FormatTime(sec), n)
		else
			text = L["~%s (setting)"]:format(self:FormatTime(sec))
		end
		tt:AddDoubleLine(L["Respawn"], text, 1, 1, 1, GREY, GREY, GREY)
	end
	local chance, visits = self:UpChance(spot)
	if chance then
		tt:AddDoubleLine(L["Chance it's up"], L["~%d%% (%d visits)"]:format(chance, visits), 1, 1, 1, r, g, b)
	end
	local yield = self:YieldText(ore)
	if yield then tt:AddDoubleLine(L["Yield"], yield, 1, 1, 1, GREY, GREY, GREY) end
	if spot.minGap then
		tt:AddDoubleLine(L["Fastest here"], "<= " .. self:FormatTime(spot.minGap), 1, 1, 1, GREY, GREY, GREY)
	end
	local linked = self:LinkedSpots(spot)
	if linked then
		tt:AddDoubleLine(L["Linked with"], L["%d other spot(s)"]:format(#linked - 1), 1, 1, 1, GREY, GREY, GREY)
	end
	if spot.visits > 0 then
		tt:AddDoubleLine(L["Visits / taps"], spot.visits .. " / " .. spot.taps, 1, 1, 1, GREY, GREY, GREY)
	end
	local d = self:Distance(spot)
	if d then tt:AddDoubleLine(L["Distance"], L["%d yd"]:format(d), 1, 1, 1, GREY, GREY, GREY) end
	local stop, stops, isNext = self:RouteStop(spot)
	if stop then
		tt:AddDoubleLine(L["Farm route"], (isNext and L["stop %d of %d, next"] or L["stop %d of %d"]):format(stop, stops),
			1, 1, 1, 1, 0.82, 0)
	end

	if next(spot.ores, next(spot.ores)) then -- more than one ore
		tt:AddLine(" ")
		tt:AddLine(L["Ores seen here:"], 1, 0.82, 0)
		for name, count in pairs(spot.ores) do
			local oc = self:NodeInfo(name).color
			tt:AddDoubleLine(self:NodeLabel(name), count > 0 and count .. "x" or L["seen"], oc[1], oc[2], oc[3], GREY, GREY, GREY)
		end
	end
	if not self:CanMine(spot) then
		tt:AddLine(L["Needs Mining %d (you have %d)"]:format(self:MinSkill(spot), self:SkillRank()), 1, 0.3, 0.3)
	end
	if nearby then
		tt:AddLine(" ")
		tt:AddLine(L["Also here:"], 1, 0.82, 0)
		self:AddSummaries(tt, nearby)
	end
	if not noClick then
		tt:AddLine(" ")
		tt:AddLine(L["Click: waypoint   Shift + right-click: forget"], 0.6, 0.6, 0.6)
		if spot.rs or spot.minGap then
			tt:AddLine(L["Ctrl + right-click: clear this spot's respawn times"], 0.6, 0.6, 0.6)
		end
	end
	tt:Show()
end

-- One VeinKeeper waypoint at a time: a new one replaces the last.
local tomtomUID
function ns:SetWaypoint(spot)
	local name = self:NodeLabel(self:DisplayOre(spot))
	if TomTom and TomTom.AddWaypoint then
		if tomtomUID and TomTom.RemoveWaypoint then pcall(TomTom.RemoveWaypoint, TomTom, tomtomUID) end
		tomtomUID = TomTom:AddWaypoint(spot.map, spot.x, spot.y, { title = name, persistent = false })
		return
	end
	if C_Map.SetUserWaypoint and UiMapPoint and UiMapPoint.CreateFromCoordinates then
		local ok = pcall(C_Map.SetUserWaypoint, UiMapPoint.CreateFromCoordinates(spot.map, spot.x, spot.y))
		if ok then
			if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then C_SuperTrack.SetSuperTrackedUserWaypoint(true) end
			return
		end
	end
	self:Print(L["%s at %.1f, %.1f (install TomTom for an arrow)."], name, spot.x * 100, spot.y * 100)
end

function ns:PinClick(pin, button)
	local spot = pin.spot
	if not spot then return end
	if button == "RightButton" and IsShiftKeyDown() then
		GameTooltip:Hide()
		self:Forget(spot)
		self:Print(L["forgot that %s spot."], self:NodeLabel(self:DisplayOre(spot)))
	elseif button == "RightButton" and IsControlKeyDown() then
		if self:ResetSpotRespawn(spot) then
			GameTooltip:Hide()
			self:Print(L["cleared the respawn times learned at that %s spot."], self:NodeLabel(self:DisplayOre(spot)))
		end
	elseif button == "LeftButton" then
		self:SetWaypoint(spot)
	end
end

---------------------------------------------------------------------------
-- Lines under the pins (Route.lua, Links.lua): one frame over the map's
-- canvas, just under VeinKeeper's pins (and other area POIs).
---------------------------------------------------------------------------
local lineLayer

function ns:MapLineLayer(map)
	local canvas = map:GetCanvas()
	if not lineLayer then
		lineLayer = CreateFrame("Frame", nil, canvas)
		lineLayer:SetAllPoints(canvas)
	end
	local levels = map.GetPinFrameLevelsManager and map:GetPinFrameLevelsManager()
	if levels and levels.GetValidFrameLevel then
		local ok, level = pcall(levels.GetValidFrameLevel, levels, "PIN_FRAME_LEVEL_AREA_POI")
		if ok and type(level) == "number" and level > 1 then lineLayer:SetFrameLevel(level - 1) end
	end
	return lineLayer
end

-- the canvas zoom, to keep lines the same width on screen at any zoom
function ns:MapCanvasScale(map)
	local scale = map and map.GetCanvasScale and map:GetCanvasScale() or 1
	if not scale or scale <= 0 then scale = 1 end
	return scale
end


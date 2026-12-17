"""Tests hover recording (VeinKeeper/Minimap.lua): a hovered Find Minerals
dot saves its vein. When the game makes the tooltip's text secret, a dot on a
saved spot marks it up and one elsewhere is saved as an unknown vein, which
mining names.

    pip install lupa
    python tools/test_hover.py
"""
import re

import sandbox

FILES = sandbox.addon_files() + ["Minimap.lua"]

STUBS = """
SECRET = setmetatable({}, { __tostring = function() return 'SECRET' end })
issecretvalue = function(v) return v == SECRET end
now = 100
GetTime = function() return now end
GetCVar = function() return '0' end
IsIndoors = function() return false end
GetCursorPosition = function() return cursor.x, cursor.y end
cursor = { x = 0, y = 0 }
tipText, tipShown = nil, false
GameTooltipTextLeft1 = { GetText = function() return tipText end }
GameTooltipTextLeft2 = GameTooltipTextLeft1
GameTooltip = setmetatable({
  IsShown = function() return tipShown end,
  GetOwner = function() return UIParent end,
  NumLines = function() return 1 end,
  GetUnit = function() return nil end,
}, { __index = function() return function() end end })
UIParent = {}
Minimap = setmetatable({
  GetZoom = function() return 0 end,
  GetWidth = function() return 140 end,
  GetCenter = function() return 0, 0 end,
  GetEffectiveScale = function() return 1 end,
  IsMouseOver = function() return true end,
}, { __index = function() return function() end end })
C_Minimap = {
  GetNumTrackingTypes = function() return 1 end,
  GetTrackingInfo = function() return { name = 'Find Minerals', active = true, spellID = 2580 } end,
}
"""


def main():
    check = sandbox.Checks()
    lua = sandbox.load(FILES, before=STUBS + "VeinKeeperDB = { settings = { minimapPins = false } }")
    G = lua.globals()
    lua.execute("ns:Fire('PLAYER_ENTERING_WORLD')")

    def tick():
        for t in list(G.tickers.values()):
            if not t.cancelled:
                t.fn()

    def hover(text, secs=2):
        """Show a dot's tooltip with `text` (None: secret) for `secs` seconds, then hide it."""
        n = len(G.printed)
        lua.execute("tipText = %s  tipShown = true" % ("SECRET" if text is None else repr(text)))
        tick()
        G.now = G.now + secs
        tick()
        lua.execute("tipShown = false")
        tick()
        return [re.sub(r"\|c\w{8}|\|r", "", m) for m in list(G.printed.values())[n:]]

    def spots():
        return lua.eval("#ns.db.spots")

    # a readable tooltip: the vein is saved
    hover("Truesilver Deposit")
    check(spots() == 1 and lua.eval("ns.db.spots[1].lastOre") == "Truesilver Deposit",
          "a readable dot tooltip saves the vein")

    # a secret one: nothing saved, and nothing printed
    out = hover(None)
    check(spots() == 1, "a secret tooltip saves nothing")
    check(not any("hides minimap dot names" in l for l in out), "and prints no notice: %s" % out)

    # /vk debug reads every hover afresh, even identical secret ones
    lua.execute("SlashCmdList.VEINKEEPER('debug')")
    first = hover(None)
    second = hover(None)
    print("     " + "\n     ".join(first))
    check(any("(secret: the game hides this text from addons)" in l for l in first),
          "debug shows the line is secret")
    check(any(l.startswith("hover: tooltip owner") or "hover: tooltip owner" in l for l in second),
          "the next identical tooltip is read again (not skipped as unchanged)")

    nameless(check)
    unknown(check)
    probe(check)
    check.finish()


def nameless(check):
    """A dot whose name the game hid confirms a saved spot in reach."""
    lua = sandbox.load(FILES, before=STUBS + "VeinKeeperDB = { settings = { minimapPins = false } }")
    G = lua.globals()
    lua.execute("ns:Fire('PLAYER_ENTERING_WORLD') SlashCmdList.VEINKEEPER('debug')")

    def hover_at(x, lines=1, secs=2):
        """Hover a secret dot under the cursor, the player (and so the cursor) at map x yards, y 500."""
        G.player.x = x / 1000
        n = len(G.printed)
        lua.execute("tipText = SECRET  tipShown = true  GameTooltip.NumLines = function() return %d end" % lines)
        for t in list(G.tickers.values()):
            t.fn()
        G.now = G.now + secs
        for t in list(G.tickers.values()):
            t.fn()
        lua.execute("tipShown = false")
        for t in list(G.tickers.values()):
            t.fn()
        return [l for l in (re.sub(r"\|c\w{8}|\|r", "", m) for m in list(G.printed.values())[n:]) if "name hidden" in l]

    G.player.x = 0.5
    lua.execute("ns:Record('Copper Vein')")
    G.clock = G.clock + 900
    out = hover_at(500)
    print("     " + "\n     ".join(out))
    check(lua.eval("ns.db.spots[1].seenAt") == G.clock, "a hidden-name dot on a saved spot marks it up")
    check(list(lua.eval("ns.db.respawn['Copper Vein']").values())[-1] == 900, "and the time since mining is a respawn sample")
    check(lua.eval("#ns.db.spots") == 1, "no spot added or moved: %s" % out)

    out = hover_at(900)
    check(lua.eval("#ns.db.spots") == 2 and any("saved an unknown vein" in l for l in out),
          "away from saved spots: saved as an unknown vein (%s)" % out)
    lua.execute("ns:Forget(ns.db.spots[2])")

    out = hover_at(500, lines=2)
    check(not out, "two lines (several dots, one maybe not a vein): ignored")

    # two saved spots in reach of one hover: can't tell which
    G.player.x = 0.52
    lua.execute("ns:Record('Copper Vein')")
    G.clock = G.clock + 900
    before = (lua.eval("ns.db.spots[1].seenAt"), lua.eval("ns.db.spots[2].seenAt"))
    out = hover_at(510)
    check(any("two saved spots in reach" in l for l in out)
          and (lua.eval("ns.db.spots[1].seenAt"), lua.eval("ns.db.spots[2].seenAt")) == before,
          "two saved spots in reach: neither is marked (%s)" % out)

    # a spot with ores that don't share a timer: up, but no respawn sample
    lua.execute("ns.db.spots[2].ores['Iron Deposit'] = 1  ns.db.spots[2].last = clock - 900")
    n = len(list(lua.eval("ns.db.respawn['Copper Vein']").values()))
    G.clock = G.clock + 1
    out = hover_at(530)
    check(any("marked a saved" in l and "sample" not in l for l in out)
          and len(list(lua.eval("ns.db.respawn['Copper Vein']").values())) == n,
          "mixed ores: marked up without a sample (%s)" % out)


def unknown(check):
    """A hidden-name dot away from saved spots is saved as an unknown vein,
    which mining names."""
    lua = sandbox.load(FILES, before=STUBS + "VeinKeeperDB = { settings = { minimapPins = false } }"
                       + "\ngrouped = false  IsInGroup = function() return grouped end")
    G = lua.globals()
    lua.execute("ns:Fire('PLAYER_ENTERING_WORLD') SlashCmdList.VEINKEEPER('debug')")

    def hover_at(x, y=500):
        G.player.x, G.player.y = x / 1000, y / 1000
        n = len(G.printed)
        lua.execute("tipText = SECRET  tipShown = true")
        for t in list(G.tickers.values()):
            t.fn()
        G.now = G.now + 2
        for t in list(G.tickers.values()):
            t.fn()
        lua.execute("tipShown = false")
        for t in list(G.tickers.values()):
            t.fn()
        return [l for l in (re.sub(r"\|c\w{8}|\|r", "", m) for m in list(G.printed.values())[n:]) if "name hidden" in l]

    def mine(name, x, y=500):
        G.player.x, G.player.y = x / 1000, y / 1000
        lua.execute("ns:Record(%r)" % name)

    n = lambda: lua.eval("#ns.db.spots")

    out = hover_at(300)
    check(n() == 1 and lua.eval("ns:IsUnknown(ns.db.spots[1]) and ns.db.spots[1].lastOre == nil"),
          "a hidden-name dot away from saved spots: an unknown vein (%s)" % out)
    check(lua.eval("ns.db.spots[1].seenAt") == G.clock and lua.eval("ns:Wait(ns.db.spots[1])") <= 0,
          "seen now, so likely up")
    check(lua.eval("ns:NodeLabel(ns:DisplayOre(ns.db.spots[1]))") == "Unknown vein", "labelled Unknown vein")
    check(lua.eval("select(2, ns:SpotRespawn(ns.db.spots[1]))") == 0 and lua.eval("ns:UpChance(ns.db.spots[1])") is None,
          "no timer or chance of its own")

    G.clock = G.clock + 60
    out = hover_at(304)
    check(n() == 1 and lua.eval("ns.db.spots[1].seenAt") == G.clock,
          "the same dot hovered again: the same spot, up (%s)" % out)

    lua.execute("ns.db.settings.only = 2770")  # Copper Ore
    check(not lua.eval("ns:IsShown(ns.db.spots[1])"), "hidden while one ore is picked")
    lua.execute("ns.db.settings.only = nil  ns.db.ignore['Tin Vein'] = true")
    check(lua.eval("ns:IsShown(ns.db.spots[1])"), "shown with an ignore list but no ore picked")
    check(lua.eval("select(2, ns:Export(function() return true end))") == 0, "not exported: no ore to share")

    # mining at it names it: no second spot
    mine("Copper Vein", 302)
    check(n() == 1 and lua.eval("ns.db.spots[1].lastOre") == "Copper Vein"
          and lua.eval("ns.db.spots[1].ores['Copper Vein']") == 1 and lua.eval("ns.db.spots[1].visits") == 1,
          "mining it names it, as one spot with one visit")

    # an unknown vein a few yards off a new mine folds into it
    hover_at(600)
    check(n() == 2, "another unknown vein")
    mine("Iron Deposit", 610)
    check(n() == 2 and lua.eval("ns.db.spots[2].lastOre") == "Iron Deposit",
          "mined 10 yd off: folded into the mined spot (%d spots)" % n())

    # in a group: a party member's dot could be the one hovered
    lua.execute("grouped = true")
    out = hover_at(100)
    check(n() == 2 and any("in a group" in l for l in out), "in a group: nothing saved (%s)" % out)
    lua.execute("grouped = false")

    # over a spot of an ignored ore: that's what the dot is
    lua.execute("ns.db.ignore = {}")
    mine("Tin Vein", 800)
    lua.execute("ns.db.ignore['Tin Vein'] = true")
    G.clock = G.clock + 900
    out = hover_at(800)
    check(n() == 3 and any("ignored" in l for l in out), "on an ignored ore's spot: nothing saved (%s)" % out)

    # mining an ignored ore at an unknown vein: it was that ore, so it goes
    hover_at(100)
    check(n() == 4, "an unknown vein")
    mine("Tin Vein", 102)
    check(n() == 3, "mining an ignored ore there removes it")

    # another tracking type on too: the dot may not be a vein
    lua.execute("""C_Minimap.GetNumTrackingTypes = function() return 2 end
      C_Minimap.GetTrackingInfo = function(i) return i == 1 and { name = 'Find Minerals', active = true, spellID = 2580 }
        or { name = 'Find Herbs', active = true, spellID = 2383 } end
      ns:Fire('MINIMAP_UPDATE_TRACKING')""")
    out = hover_at(700, 900)
    check(n() == 3 and any("another tracking type" in l for l in out),
          "with another tracking type on: nothing saved (%s)" % out)
    lua.execute("""C_Minimap.GetNumTrackingTypes = function() return 1 end  ns:Fire('MINIMAP_UPDATE_TRACKING')""")

    # an imported spot on top of an unknown vein names it
    hover_at(500, 900)
    check(n() == 4, "an unknown vein to import onto")
    lua.execute("ns:ImportSpot(1, 0.501, 0.9, 3, { 'Gold Vein' }, clock)")
    check(n() == 4 and lua.eval("ns.db.spots[4].lastOre") == "Gold Vein" and not lua.eval("ns:IsUnknown(ns.db.spots[4])"),
          "an import on top of an unknown vein names it")
    lua.execute("ns:Forget(ns.db.spots[4])")

    # visits to an unknown vein count for no vein type
    lua.execute("ns:Fire('PLAYER_LOGIN')")  # starts the visit ticker (Pool.lua)
    hover_at(100, 900)
    G.player.x = 0.101  # a step: visits only update as you move
    lua.execute("unk = ns.db.spots[#ns.db.spots]  for _, t in ipairs(tickers) do t.fn() end")
    check(lua.eval("ns:IsUnknown(unk) and ns:VisitState(unk)") == "up", "standing at an unknown vein: a visit")
    G.player.y = 0.1
    ok = lua.eval("(pcall(function() for _, t in ipairs(tickers) do t.fn() end end))")
    check(ok and lua.eval("ns:VisitState(unk)") is None, "walking away ends it without error")


PROBE_STUBS = """
GetBuildInfo = function() return '1.60.1', '70888', 'Nov 10 2026', 16001 end
IsInInstance = function() return false end
UnitAffectingCombat = function() return false end
canaccessvalue = function() return false end
C_Secrets = { HasSecretRestrictions = function() return true end,
  ShouldUnitBeSecret = function(unit) assert(unit) end }
GameTooltip.GetTooltipData = function() return { type = 0, lines = { { leftText = SECRET, type = 0 } } } end
GameTooltip.SetText = function() end
hooksecurefunc = function(t, m, post) local orig = t[m]
  t[m] = function(...) local r = orig(...) post(...) return r end end
frames = {}
local orig = CreateFrame
CreateFrame = function(...) local f = orig(...)
  f.scripts = {}
  f.SetScript = function(s, k, fn) s.scripts[k] = fn end
  frames[#frames + 1] = f
  return f end
GetNumLootItems = function() return 1 end
GetLootSourceInfo = function() return 'GameObject-0-1-2-3-2047-0000000001' end
"""


def probe(check):
    """/vk probe: reports what's readable without erroring on secrets."""
    lua = sandbox.load(FILES, before=STUBS + PROBE_STUBS + "VeinKeeperDB = { settings = { minimapPins = false } }")
    G = lua.globals()

    def out(n):
        return [re.sub(r"\|c\w{8}|\|r", "", m) for m in list(G.printed.values())[n:]]

    lua.execute("SlashCmdList.VEINKEEPER('probe')")
    lines = out(0)
    check(any("client 1.60.1 build 70888" in l for l in lines), "probe: the client build")
    check(any("C_Secrets.HasSecretRestrictions() = true" in l for l in lines), "probe: restriction state")
    check(any("C_Secrets.ShouldUnitBeSecret(...) needs arguments" in l for l in lines), "probe: queries needing arguments")
    f = "frames[#frames]"
    # the game's minimap code sets the dot's tooltip, then it's shown under the cursor
    n = len(G.printed)
    lua.execute("""
      %s.scripts.OnUpdate()
      GameTooltip:SetText(SECRET)
      tipText, tipShown = SECRET, true
      %s.scripts.OnUpdate() now = now + 1 %s.scripts.OnUpdate()
    """ % (f, f, f))
    lines = out(n)
    print("     " + "\n     ".join(lines))
    check(any("line 1: SECRET (not accessible)" in l for l in lines), "probe: the tooltip line is secret")
    check(any("data line 1: SECRET" in l for l in lines), "probe: tooltip data read safely")
    check(any("SetText(SECRET)" in l for l in lines), "probe: what the game passed to the tooltip")
    check(any("now mine a vein" in l for l in lines), "then asks for a mined vein")
    n = len(G.printed)
    lua.execute("%s.scripts.OnEvent(nil, 'UNIT_SPELLCAST_SENT', 'player', SECRET)" % f)
    lua.execute("%s.scripts.OnEvent(nil, 'LOOT_READY')" % f)
    lines = out(n)
    print("     " + "\n     ".join(lines))
    check(any("cast aimed at: SECRET" in l for l in lines), "probe: the cast target")
    check(any("source: GameObject-0-1-2-3-2047" in l for l in lines) and any("probe done" in l for l in lines),
          "probe: the loot source, then done")
    check(not lua.eval("ns.probing"), "and it can run again")


if __name__ == "__main__":
    main()

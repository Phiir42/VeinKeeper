"""Tests linked spawn points (VeinKeeper/Links.lua) by walking a farm loop
through two simulated worlds: one where pairs of spawn points share a vein,
one where every point has its own and other players mine at random. Links
must turn up in the first and never in the second.

    pip install lupa
    python tools/test_links.py
"""
import random
import re

import sandbox

FILES = sandbox.addon_files()
C = "Copper Vein"
AWAY_Y = 700  # yards: far enough from every spot to end a visit


class World:
    """Spawn points (x yards, at y 500) in pools: each pool holds one vein,
    which comes back at a random point of its pool 500-700 s after it's mined."""

    def __init__(self, pools, rnd, others, stagger=False):
        self.pools, self.rnd, self.others = pools, rnd, others
        self.up = {x: True for pool in pools for x in pool}  # every point starts up
        self.due = []  # (time, pool)
        self.stagger = stagger  # every other pool starts down, back some time in the first loop
        # a one-vein pool starts with its vein at one point
        for pool in pools:
            for x in pool[1:]:
                self.up[x] = False

    def pool_of(self, x):
        return next(p for p in self.pools if x in p)

    def mine(self, x, now):
        self.up[x] = False
        self.due.append((now + self.rnd.uniform(500, 700), self.pool_of(x)))

    def advance(self, now, here):
        for t, pool in [d for d in self.due if d[0] <= now]:
            self.due.remove((t, pool))
            self.up[self.rnd.choice(pool)] = True
        for x, up in list(self.up.items()):
            if up and x != here and self.rnd.random() < self.others:
                self.mine(x, now)  # another player took it


def walk(world, loops, step=40, every=None, setup=None):
    """A Lua sandbox after `loops` farm loops through every point of `world`;
    setup(lua) runs once the points are saved (spot ids 1, 2... in x order),
    every(lua, loop) after each loop."""
    lua = sandbox.load(FILES, before="combat = false UnitAffectingCombat = function() return combat end")
    G = lua.globals()
    points = sorted(world.up)

    def at(x, y):
        G.player.x, G.player.y = x / 1000, y / 1000
        for t in list(G.tickers.values()):
            if not t.cancelled:
                t.fn()

    # save every point first (mined, or seen where the vein isn't yet)
    for x in points:
        G.player.x, G.player.y = x / 1000, 0.5
        lua.execute("ns:Record(%r)" % C)
    G.clock = G.clock + 3600
    if setup:
        setup(lua)
    if world.stagger:
        for i, pool in enumerate(world.pools):
            if i % 2:
                for x in pool:
                    world.up[x] = False
                world.due.append((G.clock + world.rnd.uniform(0, len(points) * 2 * step), pool))
    for loop in range(loops):
        for x in points:
            G.clock = G.clock + step
            world.advance(G.clock, x)
            at(x, 500)
            if world.up[x]:
                G.player.x, G.player.y = x / 1000, 0.5
                lua.execute("ns:Record(%r)" % C)
                world.mine(x, G.clock)
            G.clock = G.clock + step
            at(x, AWAY_Y)
        if every:
            every(lua, loop)
    return lua


def links(lua):
    """Linked groups as sorted tuples of x yards."""
    out = set()
    for s in lua.eval("ns.db.spots").values():
        group = lua.eval("ns.LinkedSpots")(lua.eval("ns"), s)
        if group:
            out.add(tuple(sorted(int(round(g.wx)) for g in group.values())))
    return out


def main():
    check = sandbox.Checks()

    # two pools of two points, 60 yd apart within a pool and between pools;
    # and two points with a vein each
    pools = [[100, 160], [220, 280], [500], [560]]
    for seed in (1, 2, 3):
        lua = walk(World(pools, random.Random(seed), others=0.02), loops=250)
        found = links(lua)
        check(found == {(100, 160), (220, 280)}, "pooled world %d: both shared pairs linked, nothing else: %s" % (seed, found))

    # every point its own vein, other players mining often: never a link
    solo = [[100], [160], [220], [280], [340], [400]]
    for seed, others in ((1, 0.08), (2, 0.08), (3, 0.08), (4, 0.02), (5, 0)):
        lua = walk(World(solo, random.Random(seed), others=others), loops=250)
        found = links(lua)
        n = sum(sum(c.values()) for c in lua.eval("ns.db.links").values())
        check(found == set(), "independent world %d (others mine %d%%), %d checks: no links (%s)" % (seed, others * 100, n, found))

    # out of step: neighbours up on alternate passes, the pattern a shared vein
    # makes; no other players to break it up. Checked after every loop, since
    # a link shows the moment the rule holds.
    for seed, others in ((11, 0), (12, 0), (13, 0.01), (14, 0.01)):
        ever = set()
        walk(World(solo, random.Random(seed), others=others, stagger=True), loops=250,
             every=lambda lua, loop: ever.update(links(lua)))
        check(ever == set(), "out-of-step independent world %d (others mine %d%%): never a link (%s)"
              % (seed, others * 100, ever))

    linked_timers(check)

    # /vk links and the tooltip
    lua = walk(World(pools, random.Random(1), others=0.02), loops=250)
    G = lua.globals()
    n0 = len(G.printed)
    lua.execute("SlashCmdList.VEINKEEPER('links')")
    out = [re.sub(r"\|c\w{8}|\|r", "", m) for m in list(G.printed.values())[n0:]]
    print("     " + "\n     ".join(out))
    check(out[0].startswith("VeinKeeper: linked spawn points"), "/vk links: heading")
    check(sum(bool(re.match(r"  Copper Vein, Testzone: 2 spots within 60 yd \(\d+ checks\)", l)) for l in out) == 2,
          "/vk links: one line per linked pair")
    lua.execute("""
      tip = {}
      GameTooltip = setmetatable({}, { __index = function(_, k) return function(_, a, b)
        if k == 'AddDoubleLine' then tip[#tip + 1] = a .. ': ' .. b end end end })
      for _, s in ipairs(ns.db.spots) do if math.floor(s.wx + 0.5) == 100 then ns:ShowTooltip({}, s) end end
    """)
    check("Linked with: 1 other spot(s)" in list(lua.eval("tip").values()), "tooltip: linked with the other spot")

    # a visit without mining, but the dot was seen during it: up, not empty
    lua.execute("""
      for _, s in ipairs(ns.db.spots) do if math.floor(s.wx + 0.5) == 500 then spot500 = s end end
      spot500.emptyAt = nil
    """)
    G.clock = G.clock + 3000

    def at(x, y):
        G.player.x, G.player.y = x / 1000, y / 1000
        for t in list(G.tickers.values()):
            if not t.cancelled:
                t.fn()

    at(500, 500)
    G.clock = G.clock + 10
    lua.execute("ns:RecordSeen('Copper Vein', 500, 500, 0, 1, 0.5, 0.5, 12, 5)")
    G.clock = G.clock + 10
    at(500, AWAY_Y)
    check(lua.eval("spot500.emptyAt") is None, "dot seen during a visit you left without mining: not found empty")
    lua.execute("spot500.seenAt = nil spot500.last = clock - 3000")
    G.clock = G.clock + 60
    at(500, 500)
    G.clock = G.clock + 20
    at(500, AWAY_Y)
    check(lua.eval("spot500.emptyAt") == G.clock - 20, "and without the dot: found empty when you arrived")

    # nothing yet: says how much has been watched
    lua = sandbox.load(FILES)
    n0 = len(lua.globals().printed)
    lua.execute("SlashCmdList.VEINKEEPER('links')")
    msg = list(lua.globals().printed.values())[n0]
    check("no linked spawn points found yet (0 pairs" in msg, "/vk links with nothing: %s" % msg)

    # pairing rules, driven directly
    lua = sandbox.load(FILES, before="""clock = 1000000
      VeinKeeperDB = { respawnSeeded = true, seenNote = true, spots = {
        { map = 1, x = 0.1, y = 0.5, wx = 100, wy = 500, inst = 0, ores = { ["Copper Vein"] = 1 }, lastOre = "Copper Vein", first = 1, last = 1, visits = 1, taps = 1 },
        { map = 1, x = 0.15, y = 0.5, wx = 150, wy = 500, inst = 0, ores = { ["Copper Vein"] = 1 }, lastOre = "Copper Vein", first = 1, last = 1, visits = 1, taps = 1 },
        { map = 1, x = 0.12, y = 0.5, wx = 120, wy = 500, inst = 0, ores = { ["Copper Vein"] = 1 }, lastOre = "Copper Vein", first = 1, last = 1, visits = 1, taps = 1 },
        { map = 1, x = 0.2, y = 0.5, wx = 200, wy = 500, inst = 0, ores = { ["Tin Vein"] = 1 }, lastOre = "Tin Vein", first = 1, last = 1, visits = 1, taps = 1 },
      }, links = { ["1:99"] = { 1, 2, 3, 4 } } }""")
    ids = [lua.eval("ns.db.spots[%d].id" % i) for i in range(1, 5)]
    check(ids == [1, 2, 3, 4] and lua.eval("ns.db.nextId") == 5, "spots saved before ids get 1..4: %s" % ids)
    check(lua.eval("ns.db.links['1:99']") is None, "counts for a spot no longer saved are dropped at load")
    lua.execute("""
      local s = ns.db.spots
      ns:Fire('VK_STATE', s[2], false, clock)       -- 150: empty
      ns:Fire('VK_STATE', s[1], true, clock + 60)   -- 100: up, 50 yd away
      ns:Fire('VK_STATE', s[3], true, clock + 70)   -- 120: 20 yd from 100, 30 from 150
      ns:Fire('VK_STATE', s[4], true, clock + 80)   -- 200: Tin, another group
      ns:Fire('VK_STATE', s[1], true, clock + 120)  -- 100 again in the same pass
    """)
    c = lua.eval("ns.db.links['1:2']")
    check(c and list(c.values())[:4] == [0, 1, 0, 0], "100 up / 150 empty counted once, lower id first: %s"
          % (list(c.values()) if c else None))
    check(lua.eval("ns.db.links['1:3']") is None, "spots 20 yd apart aren't paired (maybe one vein)")
    check(lua.eval("ns.db.links['2:3']") is not None, "30 yd apart are")
    check(lua.eval("ns.db.links['2:4']") is None and lua.eval("ns.db.links['3:4']") is None,
          "another respawn group isn't paired")
    lua.execute("ns:Fire('VK_STATE', ns.db.spots[2], true, clock + 1000)")
    check(list(lua.eval("ns.db.links['1:2']").values())[:4] == [0, 1, 0, 0], "states 880 s apart aren't paired")

    # a new spot gets the next id
    lua.globals().player.x = 0.9
    lua.execute("ns:Record('Copper Vein')")
    check(lua.eval("ns.db.spots[#ns.db.spots].id") == 5, "a new spot gets the next id")

    # pool reset clears links too
    lua.execute("StaticPopupDialogs.VEINKEEPER_POOL_RESET.OnAccept()")
    check(lua.eval("next(ns.db.links)") is None, "/vk pool reset clears the links")

    map_lines(check)
    check.finish()


def map_lines(check):
    """Zone maps draw a ring per linked spot and a line per linked pair, under the
    setting and the ore filter."""
    spot = '{ map = 1, x = %s, y = 0.5, wx = %d, wy = 500, inst = 0, ores = { ["%s"] = 1 }, lastOre = "%s", first = 1, last = 1, visits = 1, taps = 1 }'
    lua = sandbox.load(FILES, before="""clock = 1000000
      VeinKeeperDB = { respawnSeeded = true, seenNote = true, spots = { %s, %s, %s, %s },
        links = { ["1:2"] = %s, ["2:3"] = %s, ["3:4"] = { 5, 5, 5, 5, 0, 0 } } }""" % (
        spot % ("0.1", 100, C, C), spot % ("0.15", 150, C, C), spot % ("0.2", 200, C, C),
        spot % ("0.25", 250, C, C), LINKED, LINKED))
    lua.execute("""
      provider = WorldMapFrame.providers[#WorldMapFrame.providers]
      function shown() local n = 0 for _, o in ipairs(made or {}) do if o.shown then n = n + 1 end end return n end
    """)
    lua.execute("provider:RefreshAllData()")
    check(lua.eval("shown()") == 5, "zone map: 2 lines for the linked pairs and 3 rings for their spots, none for "
          "the unlinked spot (%d)" % lua.eval("shown()"))
    lua.execute("ns:Restyle()")  # the icon size changed: rings resize without error
    lua.execute("ns.db.settings.mapLinks = false ns:Changed()")
    check(lua.eval("shown()") == 0, "the setting off hides them")
    lua.execute("ns.db.settings.mapLinks = true ns.db.settings.only = 'Tin Vein' ns:Changed()")
    check(lua.eval("shown()") == 0, "spots hidden by the ore filter get no line")
    lua.execute("ns.db.settings.only = false ns:Changed()")
    check(lua.eval("shown()") == 5, "VK_DATA redraws an open map")
    lua.execute("C_Map.GetMapInfo = function() return { name = 'Kalimdor', mapType = 2 } end provider:RefreshAllData()")
    check(lua.eval("shown()") == 0, "none on continent maps")


LINKED = "{ 0, 40, 40, 20, 20, 20 }"  # counts that pass Links.lua's bar


def farm(pools, seed, others, inject, stagger=False, loops=150):
    """Walk a world with `inject` (pair keys) linked from the start, as if
    learned, and no respawn learned yet. Returns the likely-back hit rate,
    the lowest ore estimate after the first 10 loops, and the links at the end."""
    lows = []

    def setup(lua):
        for k in inject:
            lua.execute("ns.db.links[%r] = %s" % (k, LINKED))
        lua.execute("wipe(ns.db.respawn) for _, s in ipairs(ns.db.spots) do s.rs = nil end ns:Fire('VK_DATA')")

    def every(lua, loop):
        if loop >= 10:
            lows.append(lua.eval("ns:Respawn('Copper Vein')")[0])

    lua = walk(World(pools, random.Random(seed), others=others, stagger=stagger), loops=loops, setup=setup, every=every)
    c = list(lua.eval("ns.db.visits['Copper Vein']").values())
    return c[0] / c[1], min(lows), links(lua)


def linked_timers(check):
    """Links change timers: a linked spot waits one respawn after the last
    mine or sighting anywhere in its group, and samples run from the group's
    last mine. Checked in the simulated worlds (true respawn 500-700 s)."""
    pools = [[100, 160], [220, 280], [500], [560]]
    for seed in (1, 2, 3):
        alone, low0, _ = farm(pools, seed, 0.02, [])
        used, low, _ = farm(pools, seed, 0.02, ["1:2", "3:4"])
        check(used >= alone + 0.1, "pooled world %d: likely-back spots had a vein %d%% of the time, %d%% without links"
              % (seed, used * 100, alone * 100))
        check(low >= 500 and low0 >= 500, "pooled world %d: the estimate never dropped below 500 s (%d, %d)" % (seed, low, low0))
    solo = [[100], [160], [220], [280], [340], [400]]
    for seed in (1, 2, 3):
        alone, _, _ = farm(solo, seed, 0.02, [], stagger=True)
        used, low, left = farm(solo, seed, 0.02, ["1:2", "3:4"], stagger=True)
        check(left == set() and used >= alone - 0.05 and low >= 500,
              "independent world %d with a false link: it dissolves (%s), hit rate %d%% vs %d%%, estimate >= 500 (%d)"
              % (seed, left, used * 100, alone * 100, low))

    # the rules, one at a time: spots 1 and 2 linked, 3 on its own
    lua = sandbox.load(FILES, before="""clock = 1000000
      VeinKeeperDB = { respawnSeeded = true, seenNote = true, spots = {
        { map = 1, x = 0.1, y = 0.5, wx = 100, wy = 500, inst = 0, ores = { ["Copper Vein"] = 1 }, lastOre = "Copper Vein", first = 1, last = clock - 2000, visits = 1, taps = 1 },
        { map = 1, x = 0.16, y = 0.5, wx = 160, wy = 500, inst = 0, ores = { ["Copper Vein"] = 1 }, lastOre = "Copper Vein", first = 1, last = clock - 100, visits = 1, taps = 1 },
        { map = 1, x = 0.5, y = 0.5, wx = 500, wy = 500, inst = 0, ores = { ["Copper Vein"] = 1 }, lastOre = "Copper Vein", first = 1, last = clock - 2000, visits = 1, taps = 1 },
      }, links = { ["1:2"] = %s } }""" % LINKED)
    G = lua.globals()

    def wait(i):
        return lua.eval("ns:Wait(ns.db.spots[%d])" % i)

    check(wait(3) == 600 - 2000, "unlinked spot: its own timer (mined 2000 s ago, 600 s respawn)")
    check(wait(1) == 500, "linked spot mined 2000 s ago, its partner 100 s ago: back in 500 s, not ready (%s)" % wait(1))
    lua.execute("ns.db.spots[2].seenAt = clock - 50")
    check(wait(1) == 550, "the partner seen up 50 s ago: the vein is there, back here 550 s from now at the earliest")
    lua.execute("""
      tip = {}
      GameTooltip = setmetatable({}, { __index = function(_, k) return function(_, a, b)
        if k == 'AddDoubleLine' then tip[#tip + 1] = a .. ': ' .. b end end end })
      ns:ShowTooltip({}, ns.db.spots[1])
    """)
    check("Vein seen at a linked spot: 50s ago" in list(lua.eval("tip").values()),
          "tooltip names the linked sighting (%s)" % list(lua.eval("tip").values()))
    # an older sighting of spot 1 is stale once its partner was seen after it
    lua.execute("ns.db.spots[1].seenAt = clock - 80")
    check(lua.eval("ns:SeenUp(ns.db.spots[1])") is False, "a sighting older than the partner's isn't up any more")
    lua.execute("ns.db.spots[1].seenAt = nil ns.db.spots[2].seenAt = nil")

    # spot 1 back without being found empty after the partner's mine: no sample
    # (its vein may have been up before), and none from its own old mine either
    lua.execute("ns:RecordSeen('Copper Vein', 100, 500, 0, 1, 0.1, 0.5, 12, 5)")
    check(lua.eval("ns.db.respawn['Copper Vein']") is None, "back after a partner's mine, not found empty since: no sample")
    # found empty 200 s after the partner's mine, up 900 s after it: bracketed from that mine
    lua.execute("ns.db.spots[1].seenAt = nil ns.db.spots[1].last = clock - 3000 ns.db.spots[2].last = clock - 900")
    lua.execute("ns:FoundEmpty(ns.db.spots[1], clock - 700)")
    lua.execute("ns:RecordSeen('Copper Vein', 100, 500, 0, 1, 0.1, 0.5, 12, 5)")
    r = lua.eval("ns.db.respawn['Copper Vein']")
    check(r and list(r.values()) == [550], "found empty after the partner's mine: sample (200 + 900) / 2 = %s, not 3000"
          % (list(r.values()) if r else None))

    # a never-mined linked spot can be found empty (it brackets the group's timer)
    lua.execute("ns.db.spots[1].last = nil ns.db.spots[1].seenAt = nil ns:FoundEmpty(ns.db.spots[1], clock)")
    check(lua.eval("ns.db.spots[1].emptyAt") == G.clock, "never mined but linked: found empty is kept")


if __name__ == "__main__":
    main()

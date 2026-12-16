"""Tests layer swaps (Spots.lua, Pool.lua, Links.lua): a vein mined, then
found up again after changing layer, is the same spot and no respawn sample.

    pip install lupa
    python tools/test_layer.py
"""
import sandbox

FILES = sandbox.addon_files()
C = "Copper Vein"


def guid(spawn):
    return "GameObject-0-4372-0-17-1731-%08X" % spawn


def main():
    check = sandbox.Checks()

    def fresh():
        lua = sandbox.load(FILES, before="combat = false UnitAffectingCombat = function() return combat end")
        return lua, lua.globals()

    def mine(lua, x, g=None, y=500):
        G = lua.globals()
        G.player.x, G.player.y = x / 1000, y / 1000
        lua.execute("ns:Record(%r%s)" % (C, ", %r" % g if g else ""))

    def samples(lua):
        r = lua.eval("ns.db.respawn[%r]" % C)
        return list(r.values()) if r else []

    def spots(lua):
        return lua.eval("#ns.db.spots")

    # without a swap: another node 3 yd away, mined 30 s later, is a neighbouring vein
    lua, G = fresh()
    mine(lua, 500, guid(1))
    G.clock = G.clock + 30
    mine(lua, 503, guid(2))
    check(spots(lua) == 2, "no swap: another node mined 30 s later is a neighbour (%d spots)" % spots(lua))

    # the same after a layer swap: the vein's copy on the new layer, one spot
    lua, G = fresh()
    mine(lua, 500, guid(1))
    G.clock = G.clock + 10
    lua.execute("ns:Fire('SHARD_TRANSFER')")
    G.clock = G.clock + 20
    mine(lua, 503, guid(2))
    s = lua.eval("ns.db.spots[1]")
    check(spots(lua) == 1, "after a swap: the same spot (%d spots)" % spots(lua))
    check(s.visits == 2 and s.ores[C] == 2, "it counts as a visit (%d visits)" % s.visits)
    check(samples(lua) == [] and s.rs is None and s.minGap is None,
          "no respawn sample and no minGap from it (%s, %s)" % (samples(lua), s.minGap))
    check(s.last == G.clock, "its timer runs from the new mine")

    # a real respawn after that is learned, from the post-swap mine
    G.clock = G.clock + 900
    mine(lua, 501, guid(3))
    check(samples(lua) == [900] and list(s.rs.values()) == [900], "a later respawn is learned: %s" % samples(lua))

    # without node GUIDs: a re-mine 5 minutes after mining, across a swap
    lua, G = fresh()
    mine(lua, 500)
    G.clock = G.clock + 60
    lua.execute("ns:Fire('SHARD_TRANSFER')")
    G.clock = G.clock + 240
    mine(lua, 502)
    s = lua.eval("ns.db.spots[1]")
    check(spots(lua) == 1 and s.visits == 2, "no GUIDs: one spot, two visits")
    check(samples(lua) == [] and s.minGap is None, "and no 300 s sample (%s)" % samples(lua))
    # without the swap the same thing is a sample
    lua, G = fresh()
    mine(lua, 500)
    G.clock = G.clock + 300
    mine(lua, 502)
    check(samples(lua) == [300], "no swap: the same re-mine is a sample (%s)" % samples(lua))

    # its dot seen after a swap: up, but no sample
    lua, G = fresh()
    mine(lua, 500, guid(1))
    G.clock = G.clock + 30
    lua.execute("ns:Fire('SHARD_TRANSFER')")
    G.clock = G.clock + 200
    lua.execute("ns:RecordSeen(%r, 500, 500, 0, 1, 0.5, 0.5, 12, 5)" % C)
    s = lua.eval("ns.db.spots[1]")
    check(samples(lua) == [] and s.rs is None, "dot seen after a swap: no sample (%s)" % samples(lua))
    check(lua.eval("ns:SeenUp(ns.db.spots[1])"), "but it's up (on this layer)")
    # a dot with its name hidden, too
    lua, G = fresh()
    mine(lua, 500, guid(1))
    lua.execute("ns:Fire('SHARD_TRANSFER')")
    G.clock = G.clock + 200
    out = lua.eval("ns:RecordSeenAt(500, 500, 0, 5)")
    check(samples(lua) == [] and "sample" not in out, "a nameless dot after a swap: no sample (%s)" % out)

    # an "empty" from before the swap doesn't bracket a sample after it
    lua, G = fresh()
    mine(lua, 500)
    G.clock = G.clock + 300
    lua.execute("ns:FoundEmpty(ns.db.spots[1])")
    G.clock = G.clock + 10
    lua.execute("ns:Fire('SHARD_TRANSFER')")
    G.clock = G.clock + 100
    mine(lua, 501)
    check(samples(lua) == [], "found empty, swap, mined: no sample (%s)" % samples(lua))

    # joining a group: the layer move comes a little later, so the window counts
    lua, G = fresh()
    mine(lua, 500, guid(1))
    G.clock = G.clock + 5
    lua.execute("ns:Fire('GROUP_JOINED')")
    G.clock = G.clock + 25
    mine(lua, 600, guid(5))  # another vein, mined while the move is pending
    G.clock = G.clock + 30
    mine(lua, 603, guid(6))  # ... and its copy on the new layer
    check(spots(lua) == 2, "joined a group: a vein mined before the move and after is one spot (%d)" % spots(lua))
    G.clock = G.clock + 400
    mine(lua, 501, guid(7))
    check(samples(lua) == [], "a mine from before the move is no sample (%s)" % samples(lua))
    G.clock = G.clock + 600
    mine(lua, 502, guid(8))
    check(samples(lua) == [600], "after the move: samples again (%s)" % samples(lua))

    # logging in may land on another layer; a reload doesn't
    lua, G = fresh()
    lua.execute("ns:Fire('PLAYER_ENTERING_WORLD', false, true)")
    check(not lua.eval("ns.db.swapAt"), "a reload isn't a swap")
    lua.execute("ns:Fire('PLAYER_ENTERING_WORLD', true, false)")
    check(lua.eval("ns.db.swapAt") == G.clock, "logging in is")

    # visits (Pool.lua): an early visit across a swap isn't counted
    lua, G = fresh()

    def at(x, y=500):
        G.player.x, G.player.y = x / 1000, y / 1000
        for t in list(G.tickers.values()):
            if not t.cancelled:
                t.fn()

    def counts():
        c = lua.eval("ns.db.visits[%r]" % C)
        return tuple(c[i] for i in range(1, 5)) if c else (0, 0, 0, 0)

    mine(lua, 500, guid(1))
    at(560)
    lua.execute("ns:Fire('SHARD_TRANSFER')")
    G.clock = G.clock + 60
    at(505)
    check(lua.eval("ns:VisitState(ns.db.spots[1])") == "early", "back at the spot after a swap: an early visit")
    mine(lua, 503, guid(2))
    check(counts() == (0, 0, 0, 0), "mined there: not counted as an early hit (%s)" % (counts(),))
    # a likely-back visit across a swap still counts
    G.clock = G.clock + 7200
    at(560)
    lua.execute("ns:Fire('SHARD_TRANSFER')")
    G.clock = G.clock + 10
    at(505)
    mine(lua, 503, guid(3))
    check(counts() == (1, 1, 0, 0), "a likely-back visit after a swap counts (%s)" % (counts(),))

    # links (Links.lua): states on either side of a swap aren't paired
    lua, G = fresh()
    mine(lua, 100, guid(1))
    mine(lua, 150, guid(2))
    lua.execute("""
      local s = ns.db.spots
      ns:Fire('VK_STATE', s[1], true, clock)
      ns:Fire('SHARD_TRANSFER')
      clock = clock + 30
      ns:Fire('VK_STATE', s[2], false, clock)
    """)
    check(len(dict(lua.eval("ns.db.links"))) == 0, "up, swap, empty: no pair counted")
    G.clock = G.clock + 600
    lua.execute("""
      local s = ns.db.spots
      ns:Fire('VK_STATE', s[1], true, clock)
      ns:Fire('VK_STATE', s[2], false, clock + 30)
    """)
    check(len(dict(lua.eval("ns.db.links"))) == 1, "without a swap between them: counted")

    # at load: a duplicate saved by the old behaviour (3.5 yd off) is merged
    def spot(x, gN, last):
        return ('{ map = 1, x = %s, y = 0.5, wx = %s, wy = 500, inst = 0, ores = { ["%s"] = %d }, lastOre = "%s",'
                ' first = 900000, last = %d, visits = %d, taps = %d, gx = %s, gy = 0.5, gN = %d }'
                % (x / 1000, x, C, gN, C, last, gN, gN, x / 1000, gN))

    lua = sandbox.load(FILES, before="VeinKeeperDB = { respawnSeeded = true, spotRespawnSeeded = true,"
                       " seenNote = true, spots = { %s, %s } }" % (spot(500, 6, 999000), spot(503.5, 1, 999030)))
    s = lua.eval("ns.db.spots[1]")
    check(spots(lua) == 1 and s.visits == 7, "a duplicate 3.5 yd off is merged at load (%d spots)" % spots(lua))

    # Ctrl + right-click a pin: clear the spot's learned respawn times
    lua = sandbox.load(FILES, before="""
      VeinKeeperDB = { respawnSeeded = true, spotRespawnSeeded = true, seenNote = true,
        respawn = { [%(c)r] = { 272, 600, 272, 435, 900, 700 } },
        spots = { { id = 1, map = 1, x = 0.5, y = 0.5, wx = 500, wy = 500, inst = 0, ores = { [%(c)r] = 4 },
          lastOre = %(c)r, first = 900000, last = 999000, visits = 4, taps = 4, gx = 0.5, gy = 0.5, gN = 4,
          rs = { 272, 435 }, minGap = 272, emptyAt = 999500 } } }
      shift, ctrl = false, false
      IsShiftKeyDown = function() return shift end
      IsControlKeyDown = function() return ctrl end
    """ % {"c": C})
    s = lua.eval("ns.db.spots[1]")
    check(lua.eval("ns:SpotRespawn(ns.db.spots[1])")[0] == 272, "before: 272 s")
    lua.execute("ns:PinClick({ spot = ns.db.spots[1] }, 'RightButton')")
    check(s.rs is not None, "a plain right-click does nothing")
    lua.execute("ctrl = true ns:PinClick({ spot = ns.db.spots[1] }, 'RightButton')")
    check(s.rs is None and s.minGap is None and s.emptyAt is None, "Ctrl + right-click clears its samples")
    check(sorted(samples(lua)) == [272, 600, 700, 900], "and one of each out of the ore's (%s)" % sorted(samples(lua)))
    own, n = lua.eval("ns:SpotRespawn(ns.db.spots[1])")
    check(n == 0 and own == lua.eval("ns:Respawn(%r)" % C)[0], "its timer is the ore's again (%ss)" % own)
    check(spots(lua) == 1, "the spot stays")
    printed = list(lua.globals().printed.values())
    check(any("cleared the respawn times" in p for p in printed), "and says so")

    check.finish()


if __name__ == "__main__":
    main()

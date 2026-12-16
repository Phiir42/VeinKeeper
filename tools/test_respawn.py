"""Tests respawn learning (Spots.lua): samples of vein types that share spawn
points are pooled.

    pip install lupa
    python tools/test_respawn.py
"""
import re

import sandbox

FILES = sandbox.addon_files()


def spot(x, ores, last=None):
    """A saved spot as Lua, at map x (yards / 1000), y 0.5."""
    o = ", ".join('["%s"] = %d' % (k, v) for k, v in ores.items())
    lo = next(iter(ores))
    extra = ("last = %d, visits = 1, taps = 1, gx = %s, gy = 0.5, gN = 1" % (last, x / 1000)) if last else \
        ("seenAt = 1000000, visits = 0, taps = 0, hx = %s, hy = 0.5, hErr = 5, hBest = 5" % (x / 1000))
    return ('{ map = 1, x = %s, y = 0.5, wx = %s, wy = 500, inst = 0, ores = { %s }, lastOre = "%s", first = 900000, %s }'
            % (x / 1000, x, o, lo, extra))


def db(spots, respawn):
    r = ", ".join('["%s"] = { %s }' % (k, ", ".join(str(v) for v in vs)) for k, vs in respawn.items())
    return ("clock = 1000000\nVeinKeeperDB = { respawnSeeded = true, seenNote = true, spots = { %s }, respawn = { %s } }"
            % (", ".join(spots), r))


def main():
    check = sandbox.Checks()
    T, S, C = "Tin Vein", "Silver Vein", "Copper Vein"

    # Tin and Silver seen together at two spots (300 yd apart, so no merging);
    # two samples each: alone neither has 3, pooled they have 4
    lua = sandbox.load(FILES, before=db(
        [spot(100, {T: 2, S: 0}, last=999000), spot(400, {T: 1, S: 1}, last=999000), spot(700, {C: 3}, last=999000)],
        {T: [600, 700], S: [650, 2000], C: [300, 320]}))
    group = list(lua.eval("ns:RespawnGroup('Tin Vein')").values())
    check(group == [S, T], "Tin and Silver, seen together at 2 spots, are one group: %s" % group)
    check(list(lua.eval("ns:RespawnGroup('Copper Vein')").values()) == [C], "Copper stays on its own")
    sec, n = lua.eval("ns:Respawn('Tin Vein')")
    check(n == 4 and sec == 600, "Tin's estimate pools Silver's samples: %ss from %d samples" % (sec, n))
    check(tuple(lua.eval("ns:Respawn('Silver Vein')")) == (600, 4), "Silver gets the same estimate")
    sec, n = lua.eval("ns:Respawn('Copper Vein')")
    check(n == 0 and sec == 600, "Copper, 2 samples alone, still uses the setting (10 min)")

    # /vk respawn lists the group once
    n0 = len(lua.globals().printed)
    lua.execute("SlashCmdList.VEINKEEPER('respawn')")
    out = [re.sub(r"\|c\w{8}|\|r", "", m) for m in list(lua.globals().printed.values())[n0:]]
    print("     " + "\n     ".join(out))
    check(any(l.startswith("  Silver Vein / Tin Vein: ~10m (4 samples)") for l in out), "/vk respawn: one line for the group")
    check(sum("Tin Vein" in l for l in out) == 1, "the group isn't listed twice")
    check(any(l.startswith("  Copper Vein: ~10m (2 sample(s) so far") for l in out), "Copper: its 2 samples so far")

    # the pin tooltip counts the pooled samples
    lua.execute("""
      tip = {}
      GameTooltip = setmetatable({}, { __index = function(_, k) return function(_, a, b)
        if k == 'AddDoubleLine' then tip[#tip + 1] = a .. ': ' .. b end end end })
      ns:ShowTooltip({}, ns.db.spots[1])
    """)
    lines = list(lua.eval("tip").values())
    check("Respawn: ~10m (learned, 4)" in lines, "tooltip: learned from the pooled 4")

    # seen together at only one spot: kept apart (it may be two veins saved as one)
    one = sandbox.load(FILES, before=db(
        [spot(100, {T: 2, S: 1}, last=999000), spot(400, {T: 1}, last=999000)], {T: [600, 700], S: [650, 2000]}))
    check(list(one.eval("ns:RespawnGroup('Tin Vein')").values()) == [T], "together at one spot only: not grouped")
    check(one.eval("ns:Respawn('Tin Vein')")[1] == 0, "so Tin's 2 samples aren't enough yet")

    # a spot gaining an ore later joins the groups (no reload needed)
    lua2 = sandbox.load(FILES, before=db(
        [spot(100, {T: 1, S: 1}, last=999000), spot(400, {T: 1}, last=999000)], {T: [600, 700], S: [650]}))
    check(lua2.eval("ns:Respawn('Tin Vein')")[1] == 0, "before: one spot with both, not grouped")
    lua2.execute("ns:RecordSeen('Silver Vein', 400, 500, 0, 1, 0.4, 0.5, 12, 5)")
    check(list(lua2.eval("ns:RespawnGroup('Tin Vein')").values()) == [S, T], "Silver's dot seen at the second Tin spot: grouped")
    # (seeing the dot 1000 s after the spot was mined is itself a Silver sample)
    check(tuple(lua2.eval("ns:Respawn('Tin Vein')")) == (600, 4), "and the estimate pools all 4 samples, the new one too")

    # three types chained by pairs form one group (Mithril-Truesilver, Truesilver-Thorium)
    M, TS, TH = "Mithril Deposit", "Truesilver Deposit", "Small Thorium Vein"
    lua3 = sandbox.load(FILES, before=db(
        [spot(100, {M: 1, TS: 1}, 999000), spot(300, {M: 1, TS: 0}, 999000),
         spot(500, {TS: 1, TH: 1}, 999000), spot(700, {TS: 0, TH: 1}, 999000)],
        {M: [900], TS: [1000], TH: [1100]}))
    check(list(lua3.eval("ns:RespawnGroup('Mithril Deposit')").values()) == [M, TH, TS], "pairs chain into one group")
    check(lua3.eval("ns:Respawn('Small Thorium Vein')")[1] == 3, "all three pool their samples")

    bracketed(check)
    spot_timers(check)
    check.finish()


def with_fields(s, extra):
    """A spot() string with more fields."""
    return s[:-2] + ", " + extra + " }"


def spot_timers(check):
    """Each spot keeps its last few samples; its timer is their lower quartile,
    only ever sooner than its ore's."""
    C = "Copper Vein"
    ore = {C: [1200] * 24}  # the ore's estimate: 1200 s

    lua = sandbox.load(FILES, before=db(
        [spot(100, {C: 1}, last=999000), spot(400, {C: 1}, last=996000),
         with_fields(spot(700, {C: 1}, last=999100), "rs = { 300, 300, 900, 900, 900, 900 }")],
        ore))
    G = lua.globals()

    def timer(i):
        return tuple(lua.eval("ns:SpotRespawn(ns.db.spots[%d])" % i))

    check(timer(1) == (1200, 0), "no samples of its own: the ore's 1200 s")

    # a sighting 1000 s after mining is a sample for the spot itself
    lua.execute("ns:RecordSeen('Copper Vein', 100, 500, 0, 1, 0.1, 0.5, 12, 5)")
    check(list(lua.eval("ns.db.spots[1].rs").values()) == [1000], "a sighting is a sample for the spot")
    check(timer(1) == (1000, 1), "and its timer comes down to it: %s" % (timer(1),))

    # one late return (4000 s) doesn't make a spot slower than its ore
    lua.execute("ns:RecordSeen('Copper Vein', 400, 500, 0, 1, 0.4, 0.5, 12, 5)")
    check(list(lua.eval("ns.db.spots[2].rs").values()) == [4000], "late sample kept")
    check(timer(2) == (1200, 0), "but the timer stays the ore's: %s" % (timer(2),))

    # spot 3: lower quartile of 6 is the 2nd fastest -> 300 for now
    check(timer(3) == (300, 6), "two fast samples of six: %s" % (timer(3),))
    lua.execute("ns:RecordSeen('Copper Vein', 700, 500, 0, 1, 0.7, 0.5, 12, 5)")  # 900 s after mining
    check(list(lua.eval("ns.db.spots[3].rs").values()) == [300, 900, 900, 900, 900, 900], "the oldest sample ages out")
    check(timer(3) == (900, 6), "one fast sample left of six: the timer is 900 s (%s)" % (timer(3),))
    check(tuple(lua.eval("ns:Respawn('Copper Vein')")) == (1200, 24), "the ore's estimate is unchanged")

    # the tooltip says the spot's own timer is in use
    lua.execute("""
      tip = {}
      GameTooltip = setmetatable({}, { __index = function(_, k) return function(_, a, b)
        if k == 'AddDoubleLine' then tip[#tip + 1] = a .. ': ' .. b end end end })
      ns:ShowTooltip({}, ns.db.spots[3])
    """)
    lines = list(lua.eval("tip").values())
    check("Respawn: ~15m (this spot, 6)" in lines, "tooltip: the spot's own timer (%s)" % [l for l in lines if "Respawn" in l])

    # a wait uses the spot's timer: spot 3 was seen up, mine it and check
    G.player.x, G.player.y = 0.7, 0.5
    G.clock = G.clock + 600
    lua.execute("ns:Record('Copper Vein')")
    check(lua.eval("ns:Wait(ns.db.spots[3])") == 900, "just mined: back in the spot's 900 s, not the ore's 1200")

    # seeding from the fastest return seen before spot timers existed
    seed = sandbox.load(FILES, before=db(
        [with_fields(spot(100, {C: 2}, last=999000), "minGap = 800"),
         with_fields(spot(400, {C: 2}, last=999000), "minGap = 60")], {}))
    check(list(seed.eval("ns.db.spots[1].rs").values()) == [800], "an old minGap seeds the spot's samples")
    check(seed.eval("ns.db.spots[2].rs") is None, "one inside the multi-tap window doesn't")
    check(seed.eval("ns.db.spotRespawnSeeded") is True, "seeded once")

    # two mined spots of one vein merge at load: their samples go together
    merged = sandbox.load(FILES, before=db(
        [with_fields(spot(100, {C: 1}, last=999000), "rs = { 500 }"),
         with_fields(spot(103, {C: 1}, last=998000), "rs = { 700 }")], {}))
    check(merged.eval("#ns.db.spots") == 1, "duplicates merged")
    check(sorted(merged.eval("ns.db.spots[1].rs").values()) == [500, 700], "and their samples kept together")


def bracketed(check):
    """Found empty since it was mined, then back: the sample is the middle of
    the bracket, never more than the upper bound alone."""
    C = "Copper Vein"

    def fresh():
        # copper spots at x 100 / 400 / 700, all mined 1000 s ago (clock 1000000)
        return sandbox.load(FILES, before=db(
            [spot(100, {C: 1}, last=999000), spot(400, {C: 1}, last=999000), spot(700, {C: 1}, last=999000)],
            {}))

    def samples(lua):
        r = lua.eval("ns.db.respawn['Copper Vein']")
        return list(r.values()) if r else []

    # named sighting: empty at +1000 s, seen up at +2000 s -> 1500
    lua = fresh()
    G = lua.globals()
    lua.execute("ns:FoundEmpty(ns.db.spots[1])")
    check(lua.eval("ns.db.spots[1].emptyAt") == 1000000, "found empty: saved on the spot")
    G.clock = 1001000
    lua.execute("ns:RecordSeen('Copper Vein', 100, 500, 0, 1, 0.1, 0.5, 12, 5)")
    check(samples(lua) == [1500], "named sighting after an empty: bracketed sample %s (unbracketed would be 2000)"
          % samples(lua))
    check(lua.eval("ns.db.spots[1].emptyAt") is None, "the bracket is used up")

    # a later empty while it's seen up (someone else mined it) is ignored
    G.clock = 1001500
    lua.execute("ns:FoundEmpty(ns.db.spots[1])")
    check(lua.eval("ns.db.spots[1].emptyAt") is None, "empty after being seen up: not a lower bound")

    # nameless sighting (WoW Forever): the same bracket, reported for /vk debug
    G.clock = 1000000
    lua.execute("ns:FoundEmpty(ns.db.spots[2])")
    G.clock = 1000600
    msg = lua.eval("ns:RecordSeenAt(400, 500, 0, 5)")
    check("1300s (bracketed)" in msg, "nameless sighting: bracketed 1300 s (%s)" % msg)

    # no empty: the plain upper bound, as before
    msg = lua.eval("ns:RecordSeenAt(700, 500, 0, 5)")
    check(samples(lua)[-1] == 1600 and "bracketed" not in msg, "no empty: unbracketed 1600 s (%s)" % msg)

    # an "empty" right after mining (multi-tap window) brackets nothing
    lua = fresh()
    G = lua.globals()
    lua.execute("ns.db.spots[1].last = clock - 60; ns:FoundEmpty(ns.db.spots[1])")
    check(lua.eval("ns.db.spots[1].emptyAt") is None, "empty within the multi-tap window: ignored")

    # re-mining after a visit that found it empty (Pool.lua) brackets too
    lua = fresh()
    G = lua.globals()

    def at(x):
        G.player.x, G.player.y = x / 1000, 0.5
        for t in list(G.tickers.values()):
            if not t.cancelled:
                t.fn()

    at(200)
    at(100)                     # arrive at spot 1 at +1000 s
    G.clock = 1000030
    at(200)                     # walk away without mining it: a miss
    check(lua.eval("ns.db.spots[1].emptyAt") == 1000000, "walked away from a spot without mining: empty at arrival")
    G.clock = 1001400
    G.player.x = 0.1
    lua.execute("ns:Record('Copper Vein')")
    check(samples(lua) == [1700], "re-mined after a miss: bracketed (1000 + 2400) / 2 = %s" % samples(lua))
    check(lua.eval("ns.db.spots[1].emptyAt") is None, "mining starts a new timer: no empty kept")

    # /vk next at a "ready" spot marks it empty too
    lua = fresh()
    G = lua.globals()
    G.clock = 1000000 + 600 * 4        # well past the 10 min default: all ready
    G.player.x, G.player.y = 0.7, 0.5
    lua.execute("ns:Next()")
    check(lua.eval("ns.db.spots[3].emptyAt") == G.clock, "/vk next at a ready spot: found empty")


if __name__ == "__main__":
    main()

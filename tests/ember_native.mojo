"""Ember (ember/ember.mojo), the action roguelite of #131, played by its bot. Native only.

    pixi run --manifest-path build/deps/ludens-engine/pixi.toml -e wasm bash scripts/test_native.sh tests/ember_native.mojo
"""
from geometry.vec import Real, Vec2
from gameplay.loc_keys import loc_id
from game.controls import Controls
from game.dialogue_check import check_dialogue
from game.intent import Intent
from ember.level import make_room, unreachable, RUN_ROOMS, RISE
from ember.ember import Ember, Pad, TICK, JUMP_H, JUMP_T, PlayerState, Phase, What, Foe, Shot, Bit
from ember.bot import Bot
from ember.keeper import Keeper
from ember.mode import EmberMode, wrap, clip_utf8
from ember.sound import CUES, audio_events, layer_mask, layer_level, TRACK_COUNT
from ember.stage import Track
from app.audio_event import parse_events


struct Check:
    var passed: Int
    var failed: Int

    def __init__(out self):
        self.passed = 0
        self.failed = 0

    def ok(mut self, cond: Bool, label: String):
        if cond:
            self.passed += 1
        else:
            self.failed += 1
            print("FAIL", label)


def _bits(x: Int) -> Int:
    var n = 0
    for i in range(8):
        n += (x >> i) & 1
    return n


def main() raises:
    var c = Check()
    var g = Ember(7)
    for _ in range(30):
        g.tick(Pad.idle())
    var y0 = g.pc.pos[1]
    var top = y0
    var apex_t = 0
    var pad = Pad.idle()
    pad.jump = True
    pad.jump_held = True
    g.tick(pad)
    pad.jump = False
    for t in range(120):
        g.tick(pad)
        if g.pc.pos[1] > top:
            top = g.pc.pos[1]
            apex_t = t + 2
    print("native ember jump", Int((top - y0) * 100), "cm apex tick", apex_t)
    c.ok(abs(top - y0 - JUMP_H) < 0.25, "the jump reaches JUMP_H")
    var bad = 0
    for seed in range(1, 41):
        for i in range(RUN_ROOMS):
            bad += unreachable(make_room(UInt64(seed), i))
    print("native ember unreachable", bad)
    c.ok(bad == 0, "every platform and enemy of 40 seeds can be reached")
    # a dash cannot be hurt, and a hit outside it costs one heart and gives invulnerable ticks
    var d = Ember(7)
    for _ in range(30):
        d.tick(Pad.idle())
    var dp = Pad.idle()
    dp.dash = True
    d.tick(dp)
    c.ok(d.state == PlayerState.dash, "a dash starts on the press")
    var hp0 = d.hp
    d._hurt(1, d.pc.pos[0] + 1)
    c.ok(d.hp == hp0, "no damage during a dash")
    for _ in range(40):
        d.tick(Pad.idle())
    d._hurt(1, d.pc.pos[0] + 1)
    c.ok(d.hp == hp0 - 1 and d.invuln > 0, "a hit costs one heart and starts the invulnerable ticks")
    d._hurt(1, d.pc.pos[0] + 1)
    c.ok(d.hp == hp0 - 1, "no second hit while invulnerable")
    print("native ember hurt hp", d.hp, "invuln", d.invuln)

    # the bot's run: both ECS worlds, the events, the save
    var bot = Bot()
    var run = Ember(42)
    var hits = 0
    var kills = 0
    var rooms = 0
    var peak_foes = 0
    var peak_shots = 0
    var peak_bits = 0
    var saved = List[UInt8]()
    var saved_room = -1
    var level_ticks = List[Int](length=4, fill=0)  # ticks spent at each fight level of the layered music (#131)
    var level_changes = 0
    var last_level = -1
    var bad_level = 0
    for _ in range(3600):
        run.tick(bot.step(run))
        var lv = run.intensity()
        if lv < 0 or lv > 3:
            bad_level += 1
        else:
            level_ticks[lv] += 1
        if run.phase == Phase.play and run.alive_foes() == 0 and lv != 0:
            bad_level += 1
        if run.engaged_foes() > run.alive_foes():
            bad_level += 1
        if lv != last_level:
            level_changes += 1
            last_level = lv
        for ev in run.take_events():
            if case .hit(_, _) = ev.what:
                hits += 1
            if case .kill(_) = ev.what:
                kills += 1
            if ev.what == What.room():
                rooms += 1
                if run.room.index == 2:
                    saved = run.save()
                    saved_room = run.room.index
        peak_foes = max(peak_foes, len(run.ents.query1[Foe]()))
        peak_shots = max(peak_shots, len(run.ents.query1[Shot]()))
        peak_bits = max(peak_bits, len(run.ents.query1[Bit]()))
    print("native ember bot room", run.room.index, "hp", run.hp, "kills", run.kills, "embers", run.embers, "hash", run.hash())
    print("native ember ecs peak foes", peak_foes, "shots", peak_shots, "embers", peak_bits, "events hits", hits, "kills", kills, "rooms", rooms)
    c.ok(run.room.index >= 2 and run.kills >= 6, "the bot clears rooms")
    c.ok(kills == run.kills and hits >= 2 * kills, "every kill is an event and takes more than one hit")
    c.ok(peak_foes >= 4 and peak_shots >= 1 and peak_bits >= 3, "enemies, fireballs and embers are ECS entities")
    print("native ember music levels ticks", level_ticks[0], level_ticks[1], level_ticks[2], level_ticks[3], "changes", level_changes)
    c.ok(bad_level == 0, "the fight level is 0..3, 0 with no enemy alive, and no more enemies fight than live")
    c.ok(level_ticks[0] > 0 and level_ticks[1] > 0 and level_ticks[2] > 0 and level_ticks[3] > 0,
         "the bot's run reaches every fight level of the layered music")
    c.ok(level_changes >= 6, "the fight level rises and falls more than once (" + String(level_changes) + " changes)")
    # the layers each level turns on: every level keeps the chords, and each adds one layer to the one below
    var masks_ok = layer_mask(0) == 1
    for lv in range(1, 4):
        var lo = layer_mask(lv - 1)
        var hi = layer_mask(lv)
        masks_ok = masks_ok and (hi & lo) == lo and _bits(hi) == _bits(lo) + 1
    c.ok(masks_ok and layer_mask(-1) == 1 and layer_mask(9) == 15, "each fight level adds one layer over the chords; out-of-range levels clamp")
    c.ok(layer_level(0, Track.deep) == 1 and layer_level(0, Track.fight) == 0 and layer_level(3, Track.deep) == 3, "the deeper rooms never drop under level 1")
    c.ok(Track.calm.streamed() and not Track.fight.streamed() and not Track.deep.streamed() and Track.boss.streamed() and Track.end.streamed(),
         "the fight rooms play the layered loop; altar, boss and ending are streams")
    # the same seed and inputs give the same run
    var bot2 = Bot()
    var run2 = Ember(42)
    for _ in range(3600):
        run2.tick(bot2.step(run2))
    c.ok(run2.hash() == run.hash(), "the run is deterministic")
    # a save made at a room's door loads to that room with the same health, boons and embers
    c.ok(saved_room == 2 and len(saved) > 0, "the run was saved at room 2")
    if len(saved) > 0:
        var back = Ember.load(saved, 99)
        var again = Ember.load(back.save(), 99)
        print("native ember save bytes", len(saved), "room", back.room.index, "hp", back.hp, "embers", back.embers, "hash", back.hash())
        c.ok(back.room.index == 2 and back.hp > 0, "the save loads to its room")
        c.ok(again.hash() == back.hash(), "saving and loading again gives the same state")

    # the keeper: the dialogue has no dead end, unreachable line or unknown flag; a walk through it ends
    var k = Ember(5)
    var keeper = Keeper(k.flags)
    var starts = List[Int]()
    for name in ["first", "again", "victor"]:
        starts.append(keeper.script.start_of(name).value())
    var keys = List[Int]()
    for t in keeper.script.texts:
        keys.append(loc_id(t.key))
    var issues = check_dialogue(keeper.script.graph, k.flags, starts, keys, ["hurt", "hearts", "wins", "met_keeper", "gift"], keeper.script.var_names())
    for it in issues:
        print("  keeper issue", it.kind, it.detail)
    c.ok(len(issues) == 0, "the keeper's dialogue passes check_dialogue")
    keeper.begin(k.flags)
    var lines = 0
    var ended = False
    for i in range(4000):
        # every other tick: move up from the first choice to the last ("I go on") and confirm
        var r = keeper.step(k.flags, -1 if i % 2 == 1 else 0, keeper.revealed() and i % 2 == 1)
        if r == 1:
            lines += 1
        if r == 2:
            ended = True
            break
    print("native ember keeper nodes", len(keeper.script.graph.nodes), "lines walked", lines, "ended", ended)
    c.ok(ended and lines >= 4 and lines < 12, "the first conversation runs to its end")
    # the typewriter cuts Chinese text between characters, and lines wrap by columns
    c.ok(clip_utf8("守燈人", 4) == "守" and clip_utf8("守燈人", 6) == "守燈", "clip_utf8 keeps whole characters")
    var wl = wrap("正殿裡的熾天使，原本是我們的院長。他為信眾燃燒自己，後來就停不下來了。", 30)
    c.ok(len(wl) == 3 and wl[0].byte_length() <= 48, "wrap breaks Chinese at 30 columns")

    # the action map parses, every cue has an audio event, and the mode runs under hitstop
    var controls = Controls.for_game(EmberMode().actions_text())
    c.ok(controls.actions.index("dash") is not None and controls.actions.index("attack") is not None, "the action map has dash and attack")
    var events = parse_events(audio_events())
    var names = materialize[CUES]()
    var missing = 0
    for n in names:
        var found = False
        for ev in events:
            if ev.name == n:
                found = True
        if not found:
            missing += 1
    c.ok(missing == 0, "every cue has an audio event")
    var m = EmberMode(42)
    m.attract = True
    var sounds = 0
    var peak_vis = 0
    var peak_parts = 0
    var rumbles = 0
    for _ in range(1800):
        m.real_tick()
        sounds += len(m.take_sounds())
        rumbles += len(m.haptics())
        peak_vis = max(peak_vis, m.stage.vis.entity_count())
        peak_parts = max(peak_parts, m.stage.parts.live_total)
    print("native ember mode rules", m.rules_ticks, "of", m.real_ticks, "real; sounds", sounds, "rumbles", rumbles, "stage entities", peak_vis, "particles", peak_parts)
    c.ok(m.state().find(',"phase":' + String(m.game.phase.code()) + ',"hp":') is not None, "state() prints the phase as its number")
    print("native ember hash", m.hash())
    c.ok(m.rules_ticks < m.real_ticks and m.rules_ticks > 1500, "hitstop and slow motion hold back some rules ticks")
    c.ok(sounds > 60 and rumbles > 5, "the stage asks for sounds and rumble")
    c.ok(peak_vis >= 20 and peak_parts >= 500, "the stage's ECS world and particle system fill up")
    c.ok(len(m.hud(1280, 720, 16.0).cmds) > 5, "the HUD draws")
    var m2 = EmberMode(42)
    m2.attract = True
    for _ in range(1800):
        m2.real_tick()
    c.ok(m2.hash() == m.hash(), "the mode (rules and stage) is deterministic")
    print("ember:", c.passed, "passed,", c.failed, "failed")
    if c.failed > 0:
        raise Error("ember failed")

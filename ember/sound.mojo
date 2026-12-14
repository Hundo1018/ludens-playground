"""Ember's sound: one mixer event per cue (ember/stage.mojo `SND_*`), written in ludens-engine's event text
(app/audio_event.mojo, docs/audio.md), over the clips scripts/ember_audio.py converts.

The audio-design choices (the game-feel and audio skills): every repeated sound has two or three clips or a pitch
range, so no two blows in a row are the same sample at the same pitch; blows and deaths have a higher priority than
footsteps and embers, so a crowded moment drops the right voices (24 in all); each event has a voice limit; all are
positioned, so a fireball on the left is heard on the left; the ember pickup is six events a tone apart, played in
order while pickups keep coming.

Music (ludens-playground#131): the altar rooms, the boss and the ending are streams (`track_name`); the fight rooms play
one layered loop through the engine's `Music` (app/music.mojo), four layers of the same eight bars at 100 BPM
(`layer_name`; "Glitch Stairs" by inthepixel, CC0). `layer_mask` turns the layers on as the fight grows
(`Ember.intensity`); each change waits for the next bar line, so a layer always enters on the beat."""

comptime TRACK_COUNT = 5
comptime LAYER_COUNT = 4
comptime LAYER_BEATS_PER_BAR = 4
comptime LAYER_BARS = 8  # each layer is eight bars long


def track_streamed(i: Int) -> Bool:
    """Track `i` (ember/stage.mojo TRACK_*) is a stream; the fight rooms (1 fight, 2 deep) are the layered loop."""
    return i != 1 and i != 2


def layer_name(i: Int) -> String:
    """The file name (without .flac) of layer `i` of the layered loop, from the bottom: chords, drums and bass, melody,
    flute."""
    if i == 0:
        return "layer_chords"
    if i == 1:
        return "layer_drums"
    if i == 2:
        return "layer_melody"
    return "layer_flute"


def layer_mask(level: Int) -> Int:
    """The layers on at fight level `level` (0..3), one bit each: 0 the chords alone, 1 with drums and bass, 2 with the
    melody, 3 all four."""
    if level <= 0:
        return 0b0001
    if level == 1:
        return 0b0011
    if level == 2:
        return 0b0111
    return 0b1111


def layer_level(level: Int, track: Int) -> Int:
    """The fight level the music follows: the deeper rooms (track 2) never drop below 1."""
    return max(level, 1) if track == 2 else level


def track_name(i: Int) -> String:
    """The file name (without .mp3) of music track `i` (ember/stage.mojo TRACK_*)."""
    if i == 0:
        return "calm"
    if i == 1:
        return "fight"
    if i == 2:
        return "deep"
    if i == 3:
        return "boss"
    return "end"


def _event(name: String, clips: String, bus: String, p0: String, p1: String, v0: String, v1: String, limit: Int, priority: Int) -> String:
    return (
        "event " + name + "\n  clips " + clips + "\n  bus " + bus + "\n  pitch " + p0 + " " + p1 + "\n  volume " + v0 + " " + v1
        + "\n  priority " + String(priority) + "\n  limit " + String(limit) + "\n  spatial 1\n  min_distance 14\n  max_distance 70\n"
    )


def cue_names() -> List[String]:
    """The event of each cue, by cue number."""
    var n = List[String]()
    for s in ["jump", "air_jump", "land", "land_hard", "step", "dash", "swing", "hit", "hit_heavy", "kill", "hurt", "die",
              "growl", "lunge", "cast", "shoot", "fizz", "reflect", "blink", "ember0", "ember1", "ember2", "ember3", "ember4",
              "ember5", "clear", "door", "boon", "heal", "wail", "swoop", "burst", "roar", "stagger", "win", "talk", "ui_move",
              "ui_pick", "crack"]:
        n.append(String(s))
    return n^


def audio_events() -> String:
    var t = String()
    t += _event("jump", "jump", "sfx", "0.95", "1.06", "-9", "-7", 2, 2)
    t += _event("air_jump", "air_jump", "sfx", "1.1", "1.2", "-8", "-6", 2, 2)
    t += _event("land", "land", "sfx", "0.9", "1.1", "0", "3", 2, 1)
    t += _event("land_hard", "land_hard", "sfx", "0.8", "0.95", "2", "4", 2, 2)
    t += _event("step", "step_a step_b", "sfx", "0.85", "1.15", "-8", "-5", 2, 0)
    t += _event("dash", "dash", "sfx", "1.1", "1.3", "-10", "-8", 2, 2)
    t += _event("swing", "swing_a swing_b", "sfx", "0.95", "1.25", "-12", "-9", 3, 1)
    t += _event("hit", "hit_a hit_b hit_c", "sfx", "0.9", "1.15", "-3", "-1", 4, 3)
    t += _event("hit_heavy", "hit_heavy crack", "sfx", "0.8", "0.95", "-1", "1", 3, 4)
    t += _event("kill", "kill_a kill_b", "sfx", "0.85", "1.1", "-3", "-1", 3, 4)
    t += _event("hurt", "hurt", "sfx", "0.9", "1.0", "-3", "-2", 1, 5)
    t += _event("die", "die", "sfx", "0.8", "0.85", "-2", "-2", 1, 5)
    t += _event("growl", "growl_a growl_b", "sfx", "0.9", "1.2", "-12", "-9", 2, 1)
    t += _event("lunge", "lunge", "sfx", "1.0", "1.25", "-11", "-9", 2, 2)
    t += _event("cast", "cast", "sfx", "0.95", "1.1", "-9", "-7", 2, 2)
    t += _event("shoot", "shoot", "sfx", "1.0", "1.2", "-8", "-6", 3, 2)
    t += _event("fizz", "fizz", "sfx", "0.9", "1.3", "-8", "-6", 3, 0)
    t += _event("reflect", "reflect", "sfx", "1.0", "1.15", "-9", "-7", 2, 4)
    t += _event("blink", "blink", "sfx", "1.3", "1.5", "-9", "-8", 2, 1)
    var steps = ["1.0", "1.122", "1.26", "1.498", "1.682", "2.0"]
    for i in range(6):
        t += _event("ember" + String(i), "ember", "sfx", String(steps[i]), String(steps[i]), "-9", "-9", 2, 1)
    t += _event("clear", "clear", "ui", "1.0", "1.0", "-5", "-5", 1, 5)
    t += _event("door", "door", "sfx", "0.9", "1.0", "-10", "-9", 1, 2)
    t += _event("boon", "boon", "ui", "1.0", "1.0", "-5", "-5", 1, 5)
    t += _event("heal", "heal", "ui", "1.0", "1.0", "-7", "-7", 1, 3)
    t += _event("wail", "wail", "sfx", "0.8", "0.95", "-8", "-6", 1, 4)
    t += _event("swoop", "swoop", "sfx", "0.9", "1.05", "-8", "-6", 1, 4)
    t += _event("burst", "burst", "sfx", "0.9", "1.0", "-4", "-3", 2, 4)
    t += _event("roar", "roar", "sfx", "0.7", "0.75", "-6", "-6", 1, 5)
    t += _event("stagger", "stagger", "sfx", "0.9", "1.0", "-4", "-3", 1, 4)
    t += _event("win", "win", "ui", "1.0", "1.0", "-4", "-4", 1, 5)
    t += _event("talk", "talk", "ui", "0.9", "1.3", "-12", "-10", 2, 0)
    t += _event("ui_move", "ui_move", "ui", "1.0", "1.0", "-10", "-10", 1, 1)
    t += _event("ui_pick", "ui_pick", "ui", "1.0", "1.0", "-8", "-8", 1, 2)
    t += _event("crack", "crack hit_heavy", "sfx", "0.7", "0.85", "-2", "0", 2, 4)
    return t

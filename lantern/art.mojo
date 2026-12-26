"""Lantern's look: a painted visual-novel scene. The background is "Lighthouse background" by andersen and Mira is
body 1 of "Visual novel style characters" by MadameBerry (both CC0; assets/manifest.toml `sprite_lighthouse_background`,
`sprite_vn_characters_set1`), packed by scripts/game_art.py into lantern.latlas at 100 px per world unit, linear
sampling.

Mira is four sprites at one pivot (skin, outline, face, hair; the packer gives every layer the figure's centre as its
pivot), so a line changes her expression by swapping only the face: each section of the script has one of the set's
nine faces (`FACES`). She is absent in the fog ending and before she first speaks.

Time of night is light, not another picture (ludens-engine game/lights2d.mojo, the background and Mira lit):
moonlight for most of the story, the lamp's warm light while it is being tended, a darker ambient for the long night,
a warm low sun for dawn and the keeper and boat endings, and for the fog ending a grey ambient under a half-opaque
grey overlay (the atlas's white frame, tinted)."""
from lantern.lantern import Lantern
from game.scene2d import Scene2D
from games2d.draw2d import begin, put
from game.lights2d import Light2D
from game.sprite_atlas import SpriteAtlas

comptime L_BG = 0
comptime L_CHAR = 1
comptime L_FX = 2
comptime BG_W: Float64 = 11.52  # 1152 px at 100 px per unit
comptime BG_H: Float64 = 6.48
comptime MIRA_X: Float64 = 2.7
comptime MIRA_Y: Float64 = -0.55
comptime LAMP_X: Float64 = -4.06  # the lighthouse lamp in the picture, world units from its centre
comptime LAMP_Y: Float64 = 0.44


enum Mood(Equatable, ImplicitlyCopyable, Writable):
    """The light of a section."""

    case moon
    case lamp
    case night
    case dawn
    case fog

# every frame of lantern.latlas this file draws from (scripts/game_art.py packs them)
comptime ART: Array[StaticString, 14] = [
    "night", "mira_skin", "mira_outline", "mira_hair", "white", "mira_face1", "mira_face2", "mira_face3",
    "mira_face4", "mira_face5", "mira_face6", "mira_face7", "mira_face8", "mira_face9",
]


def face_of(section: String) -> Int:
    """The face (1-9 of the set: 1 laughing, 2 content, 3 smiling, 4 soft, 5 eyes closed, 6 doubtful, 7 neutral,
    8 annoyed, 9 worried) Mira wears in a section; 0 = she is not shown."""
    if section == "start":
        return 7
    if section == "look":
        return 6
    if section == "missed" or section == "keeper":
        return 1
    if section == "lamp":
        return 4
    if section == "help":
        return 2
    if section == "night":
        return 5
    if section == "dawn":
        return 3
    return 0


def mood_of(section: String) -> Mood:
    if section == "lamp" or section == "help":
        return Mood.lamp
    if section == "night":
        return Mood.night
    if section == "dawn" or section == "keeper":
        return Mood.dawn
    if section == "fog":
        return Mood.fog
    return Mood.moon


def section_at(g: Lantern) -> String:
    """The section the current line belongs to: the last section that starts at or before it. After the end, the
    section of the ending (lantern.mojo `ending`)."""
    if g.st.done:
        var e = g.ending()
        return String("dawn") if e == "boat" else e
    var best = String("start")
    var best_n = -1
    for i in range(len(g.script.sections)):
        var n = g.script.section_node[i]
        if n <= g.st.node and n > best_n:
            best_n = n
            best = g.script.sections[i]
    return best


struct LanternArt(Copyable, Movable):
    var bg: Int
    var skin: Int
    var outline: Int
    var hair: Int
    var white: Int
    var faces: List[Int]

    def __init__(out self, atlas: SpriteAtlas) raises:
        self.bg = atlas.frame_index("night")
        self.skin = atlas.frame_index("mira_skin")
        self.outline = atlas.frame_index("mira_outline")
        self.hair = atlas.frame_index("mira_hair")
        self.white = atlas.frame_index("white")
        self.faces = List[Int]()
        for i in range(1, 10):
            self.faces.append(atlas.frame_index("mira_face" + String(i)))


def setup(mut f: Scene2D):
    f.ppu = 100.0
    f.snap = False
    f.half_height = BG_H * 0.5
    f.cam_x = 0.0
    f.cam_y = 0.0
    f.layers.set_lit(L_BG, True)
    f.layers.set_lit(L_CHAR, True)
    f.lights.enabled = True


def draw(g: Lantern, art: LanternArt, mut f: Scene2D):
    begin(f)
    var sec = section_at(g)
    var mood = mood_of(sec)
    _ = put(f, 0.0, 0.0, L_BG, art.bg)
    var face = face_of(sec)
    var mira_on = face > 0 and not (sec == "start" and g.speaker() != "mira")
    if mira_on:
        for fr in [art.skin, art.outline, art.faces[face - 1], art.hair]:
            _ = put(f, MIRA_X, MIRA_Y, L_CHAR, fr, len(f.sprites))
    if mood == Mood.moon:
        f.lights.set_ambient(0.92, 0.94, 1.05)
    elif mood == Mood.lamp:
        f.lights.set_ambient(0.8, 0.82, 0.95)
        f.lights.lights.append(Light2D(LAMP_X, LAMP_Y, 9.0, 1.0, 0.75, 0.35, 0.9))
    elif mood == Mood.night:
        f.lights.set_ambient(0.5, 0.52, 0.68)
        f.lights.lights.append(Light2D(LAMP_X, LAMP_Y, 5.0, 1.0, 0.8, 0.4, 0.6))
    elif mood == Mood.dawn:
        f.lights.set_ambient(1.45, 1.05, 0.9)
        f.lights.lights.append(Light2D(5.5, -0.4, 9.0, 1.0, 0.55, 0.25, 0.9))
    else:
        f.lights.set_ambient(0.78, 0.8, 0.84)
        var s = put(f, 0.0, 0.0, L_FX, art.white)
        f.sprites[s].scale_x = BG_W * 100.0 / 4.0
        f.sprites[s].scale_y = BG_H * 100.0 / 4.0
        f.sprites[s].r = 0.72
        f.sprites[s].g = 0.75
        f.sprites[s].b = 0.8
        f.sprites[s].a = 0.55

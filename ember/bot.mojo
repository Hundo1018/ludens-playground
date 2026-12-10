"""A player for tests and for the page's attract mode: it reads the game and returns one tick of input.

It walks to the nearest enemy (or the door once the room is clear), strikes when one is in reach, jumps when it stops
moving or its target is above, dashes when a fireball is about to land, and takes the first boon on offer. It is not
good; it is the same on every run, which is what the hash lines and the browser check need."""
from geometry.vec import Real, Vec2
from physics2d.shape2d import len2
from ember.ember import Ember, Pad, Place, Foe, Shot, foe_centre, PH_PLAY, PH_BOON


struct Bot(Copyable, Movable):
    var t: Int
    var last_x: Real
    var still: Int

    def __init__(out self):
        self.t = 0
        self.last_x = 0
        self.still = 0

    def step(mut self, g: Ember) -> Pad:
        var pad = Pad.idle()
        self.t += 1
        if g.phase == PH_BOON:
            pad.attack = g.phase_t > 20 and self.t % 2 == 0
            return pad
        if g.phase != PH_PLAY:
            return pad
        var p = g.pc.pos
        var best = Real(1e9)
        var d = Vec2(0, 0)
        for e in g.foes():
            var c = foe_centre(g.ents.get[Foe](e).kind, g.ents.get[Place](e).pos) - p
            if len2(c) < best:
                best = len2(c)
                d = c
        var found = best < 1e8
        var goal_x = g.room.exit_x - p[0]
        if found:
            goal_x = d[0]
        var dir = Real(1) if goal_x > 0 else Real(-1)
        if found and abs(d[0]) < 2.7 and abs(d[1]) < 1.9:
            pad.move_x = dir
            pad.attack = self.t % 3 == 0
        else:
            if abs(goal_x) > 0.5:
                pad.move_x = dir
            if abs(p[0] - self.last_x) < 0.01 and pad.move_x != 0:
                self.still += 1
            else:
                self.still = 0
            var above = found and d[1] > 2.2 and abs(d[0]) < 5
            if self.still > 3 or above:
                pad.jump = self.t % 5 == 0
                pad.jump_held = True
            if found and abs(d[0]) > 6 and g.pc.on_ground and g.dash_cd == 0:
                pad.dash = self.t % 2 == 0
            if found and not g.pc.on_ground and d[1] < -1.0 and abs(d[0]) < 2.5:
                pad.attack = self.t % 3 == 0  # dive kick
        for e in g.shots():
            if g.ents.get[Shot](e).team == 1:
                var pl = g.ents.get[Place](e)
                var to = p - pl.pos
                if len2(to) < 2.6 and to[0] * pl.vel[0] + to[1] * pl.vel[1] > 0:
                    pad.dash = self.t % 2 == 0
        if not found and g.at_door():
            pad.move_x = 0
            pad.up = True
        self.last_x = p[0]
        return pad

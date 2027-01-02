"""Which way a walker faces, and how it turns there: shared by the crowd (app/crowd.mojo) and the drawing (app/host.mojo).

A heading is a unit vector (x, z) on the ground; (0, 1) faces +z, as a yaw of 0 does. A turn is limited per tick by its
cosine and sine, so a step needs square roots only, which native and wasm64 round alike."""
from std.math import atan2, cos, sin, sqrt
from geometry.vec import Real, Vec2


def length(v: Vec2) -> Real:
    return sqrt(v[0] * v[0] + v[1] * v[1])


def turned(heading: Vec2, to: Vec2, cos_max: Real, sin_max: Real) -> Vec2:
    """`heading` turned towards the direction of `to`, by at most the angle whose cosine and sine are given (below half a
    turn). A `to` of no length turns nothing; one straight behind turns to the left."""
    var l = length(to)
    if l < Real(1e-6):
        return heading
    var d = to / l
    if heading[0] * d[0] + heading[1] * d[1] >= cos_max:
        return d
    var left = heading[1] * d[0] - heading[0] * d[1] >= Real(0)  # towards +x from +z: a positive yaw
    var s = sin_max if left else -sin_max
    var h = Vec2(heading[0] * cos_max + heading[1] * s, heading[1] * cos_max - heading[0] * s)
    return h / length(h)  # the rounding of many turns would add up


def between(a: Vec2, b: Vec2, u: Real) -> Vec2:
    """The heading `u` of the way from a to b; b when they are opposite."""
    var h = a + (b - a) * u
    var l = length(h)
    return h / l if l > Real(1e-3) else b


def yaw_of(heading: Vec2) -> Real:
    """The turn about +Y from +z to a heading."""
    return atan2(heading[0], heading[1])


def turned_by(v: Vec2, yaw: Real) -> Vec2:
    """A ground vector (x, z) turned by `yaw` about +Y."""
    return Vec2(v[0] * cos(yaw) + v[1] * sin(yaw), v[1] * cos(yaw) - v[0] * sin(yaw))

"""Crowd tiers (reference baseline A, after AC Unity's crowd: 40 full AIs, 120 high-res models, the rest low-res): which members
are near, mid or far, with hysteresis (#155, baseline A2).

The tiers are budgets, not distances: at most NEAR_TIER members are near and at most MID_TIER mid, the nearest first. Two
things kept members trading slots at 2,000 members with the camera moving (36 % of the tier changes were undone within half a
second), and each has its own rule:
  - two members at about the same distance: a member keeps its tier until another one is HOLD closer than it, so the
    ranking takes a member that already has a slot as HOLD nearer than it is (distances are compared in steps of
    1/BINS_PER_M m). 10 % is the default of the Blender game engine's LOD hysteresis. It is 20 % here since all of 2,000
    members are on the floor (#181): the 40 nearest are then within about 3 m, so an eye that runs 3 m and turns back undoes
    more of its changes (11 % within half a second at 10 %, 7 % at 20 %);
  - members at the edge of the view: the ranking takes the whole crowd, in view or not, so what the view holds changes no
    tier, only the eye's position does. With the members in view alone, each one that left or came back moved another
    across a boundary. The cost: members behind the eye hold slots too, so fewer than the budget are on screen."""

comptime NEAR_TIER = 40
comptime MID_TIER = 120
comptime HOLD = 0.2
comptime BINS_PER_M = 16
comptime HIST_BINS = 64 * BINS_PER_M  # farther than 64 m falls in the last bin


enum Tier(Equatable, ImplicitlyCopyable, Writable):
    case near
    case mid
    case far


struct CrowdTiers(Movable):
    var tier: List[Tier]  # per member, as of the last rank
    var near: Int  # members in each tier that the last frame drew (draw_order)
    var mid: Int
    var far: Int

    def __init__(out self):
        self.tier = List[Tier]()
        self.near = 0
        self.mid = 0
        self.far = 0

    def rank(mut self, dist: List[Float64]):
        """Give every member of the crowd its tier from its distance to the eye. A crowd of another size starts afresh."""
        if len(self.tier) != len(dist):
            self.tier = List[Tier](length=len(dist), fill=Tier.far)
        var next = List[Tier](length=len(dist), fill=Tier.far)
        self._take(next, dist, .near, NEAR_TIER)
        self._take(next, dist, .mid, MID_TIER)
        self.tier = next^

    def draw_order(mut self, seen: List[Int]) -> List[Int]:
        """The members in view, the near tier first, then mid, then far, each in the order given; counts them per tier."""
        var order = List[Int](capacity=len(seen))
        for k in seen:
            if self.tier[k] == .near:
                order.append(k)
        self.near = len(order)
        for k in seen:
            if self.tier[k] == .mid:
                order.append(k)
        self.mid = len(order) - self.near
        for k in seen:
            if self.tier[k] == .far:
                order.append(k)
        self.far = len(order) - self.near - self.mid
        return order^

    def _holds(self, k: Int, slot: Tier) -> Bool:
        """Whether member k had this slot or a nearer one."""
        return self.tier[k] == .near or (slot == .mid and self.tier[k] == .mid)

    def _bin(self, k: Int, d: Float64, slot: Tier) -> Int:
        var ranked = d * (1.0 - HOLD) if self._holds(k, slot) else d
        return min(Int(ranked * Float64(BINS_PER_M)), HIST_BINS - 1)

    def _take(self, mut next: List[Tier], dist: List[Float64], slot: Tier, budget: Int):
        """Give `slot` to the `budget` nearest members that are still far in `next`: a histogram finds the bin where the
        budget runs out, and in that bin a member that holds the slot goes first. O(n)."""
        var count = List[Int](length=HIST_BINS, fill=0)
        for k in range(len(dist)):
            if next[k] == .far:
                count[self._bin(k, dist[k], slot)] += 1
        var last = 0
        var below = 0
        while last < HIST_BINS and below + count[last] <= budget:
            below += count[last]
            last += 1
        var room = budget - below  # slots left for the bin `last`
        for holders in [True, False]:
            for k in range(len(dist)):
                if next[k] != .far:
                    continue
                var b = self._bin(k, dist[k], slot)
                if b < last:
                    next[k] = slot
                elif b == last and room > 0 and self._holds(k, slot) == holders:
                    room -= 1
                    next[k] = slot

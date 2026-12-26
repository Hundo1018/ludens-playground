"""Lantern: a short branching visual novel, the visual-novel acceptance game of ludens-playground #125.

Started from the prompt "做一款視覺小說：分支對話、旗標、存檔與讀檔", which the prompt hook routed to the external skills
gamedev/visual-novel, gamedev/dialogue-systems and gamedev/save-systems (ludens-engine `docs/external-skills.toml`).
Where each thing the skills ask for went:

  * the script as a text file writers edit, with stable line ids: `SCRIPT` below in the format of ludens-engine
    `game.dialogue_text` (`parse` gives a ludens-core `DialogueGraph` and one localization key per line).
  * route flags and an affection counter: ludens-core `gameplay.flow.Flags` (`trust`, `lamp`), written by choices.
  * dead ends and unreachable lines found before running: ludens-engine `game.dialogue_check.check_dialogue`.
  * a save that resumes the exact line: the `DialogueState` node and the flags in two `gameplay.save` sections.
  * which lines were read, for skip-read: a list kept here (`seen`), a stand-in for ludens-engine #216.

Gaps the skills hit: typewriter reveal, backlog, auto and skip-read (ludens-engine #216), character and background
images were #191; they are now sprites (lantern/art.mojo). Ink or Yarn scripts would go through ludens-engine `scripts/dialogue_import.py` first.
"""

from gameplay.dialogue import DialogueGraph, DialogueState
from gameplay.flow import Flags
from gameplay.save import SaveWriter, SaveReader
from game.dialogue_text import DialogueScript, parse
from game.dialogue_check import check_dialogue, DialogueIssue

comptime SCRIPT = """# Lantern: three endings, picked by trust and by whether the lamp was lit
var trust = 0
=== start
narrator: The ferry stops at an island with one lit window.
mira: You came on the last boat. Nobody does that.
* Say you were looking for her -> look
* Say you missed the earlier boat ~ trust += 1 -> missed
=== look
mira: Then you found me. What now?
* Ask about the lamp ~ trust += 1 -> lamp
* Ask to stay the night -> night
=== missed
mira: Honest. I like that.
-> lamp
=== lamp
mira: The lamp keeps the ships off the rocks. It needs oil every hour.
* Offer to carry the oil ~ lamp = 1 -> help
* Leave the lamp to her -> night
=== help
mira: Careful on the stairs. Thank you.
~ trust += 1
-> night
=== night
narrator: The night is long.
* Wait for morning ? trust >= 2 -> dawn
* Wait for morning ? trust < 2 -> fog
=== dawn
mira: Stay. The island needs two keepers.
* Stay ? lamp == 1 -> keeper
* Take the morning boat -> END
=== keeper
narrator: Two lamps burn on the island now.
-> END
=== fog
narrator: Fog. The boat leaves without a word from her.
-> END
"""


struct Lantern(Movable):
    var script: DialogueScript
    var flags: Flags
    var st: DialogueState
    var seen: List[Bool]  # per node: read before (skip-read, a stand-in for ludens-engine #216)
    var steps: Int

    def __init__(out self) raises:
        self.flags = Flags()
        self.script = parse(SCRIPT, "lantern", self.flags)
        self.script.graph.validate(self.flags)
        self.st = self.script.graph.start(self.script.start_of("start").value())
        self.seen = List[Bool](length=len(self.script.graph.nodes), fill=False)
        self.seen[self.st.node] = True
        self.steps = 0

    def __init__(out self, *, deinit move: Self):
        self.script = move.script^
        self.flags = move.flags^
        self.st = move.st
        self.seen = move.seen^
        self.steps = move.steps

    def issues(self) -> List[DialogueIssue]:
        var starts = List[Int]()
        starts.append(self.script.start_of("start").value())
        var keys = List[Int]()
        from gameplay.loc_keys import loc_id
        for t in self.script.texts:
            keys.append(loc_id(t.key))
        return check_dialogue(self.script.graph, self.flags, starts, keys, List[String](), self.script.var_names())

    def line(self) -> String:
        return self.script.text_of(self.script.graph.nodes[self.st.node].line)

    def speaker(self) -> String:
        return self.script.text_of(self.script.graph.nodes[self.st.node].speaker)

    def options(self) -> List[Int]:
        return self.script.graph.available(self.st, self.flags)

    def choose(mut self, k: Int) raises:
        """Pick the k-th open choice."""
        var o = self.options()
        if k < 0 or k >= len(o):
            raise Error("lantern: choice " + String(k) + " of " + String(len(o)) + " open at node " + String(self.st.node))
        self.script.graph.choose(self.st, self.flags, o[k])
        self.steps += 1
        if not self.st.done:
            self.seen[self.st.node] = True

    def flag(self, name: String) -> Int:
        for i in range(len(self.flags.names)):
            if self.flags.names[i] == name:
                return self.flags.get(i)
        return 0

    def ending(self) -> String:
        """Which ending was reached ("" while playing): keeper, boat or fog, by the last section read."""
        if not self.st.done:
            return String()
        return String("keeper") if self.seen[self.script.start_of("keeper").value()] else (
            String("fog") if self.seen[self.script.start_of("fog").value()] else String("boat"))

    def save(self) -> List[UInt8]:
        var w = SaveWriter()
        var b = List[UInt8]()
        b.append(UInt8(self.st.node & 0xFF))
        b.append(UInt8((self.st.node >> 8) & 0xFF))
        b.append(UInt8(1 if self.st.done else 0))
        b.append(UInt8(self.steps & 0xFF))
        for s in self.seen:
            b.append(UInt8(1 if s else 0))
        w.add_raw("dialogue", b)
        w.add_raw("flags", self.flags.to_bytes())
        return w.bytes()

    def load(mut self, data: List[UInt8]) raises:
        var r = SaveReader(data.copy())
        if not r.has("dialogue") or not r.has("flags"):
            raise Error("lantern: save is missing a section")
        var b = r.raw("dialogue")
        if len(b) != 4 + len(self.seen):
            raise Error("lantern: save is for another script")
        self.st = DialogueState(Int(b[0]) | (Int(b[1]) << 8), b[2] != 0)
        self.steps = Int(b[3])
        for i in range(len(self.seen)):
            self.seen[i] = b[4 + i] != 0
        self.flags.load(r.raw("flags"))

    def hash(self) -> UInt64:
        var h = UInt64(14695981039346656037)
        for v in [self.st.node, 1 if self.st.done else 0, self.steps]:
            h = (h ^ UInt64(v)) * 0x100000001B3
        for i in range(len(self.flags.names)):
            h = (h ^ UInt64(self.flags.get(i))) * 0x100000001B3
        for s in self.seen:
            h = (h ^ UInt64(1 if s else 0)) * 0x100000001B3
        return h

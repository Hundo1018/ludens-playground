"""The keeper of the shrine rooms: a dialogue written in ludens-engine's `.ldlg` text (game/dialogue_text.mojo), run on
ludens-core's `DialogueGraph`, reading and writing the run's `Flags` (ember/ember.mojo).

The text decides what the keeper offers: rest when the player is hurt (`hurt >= 1`), a wager of one heart for a boon
while more than two are left (`hearts >= 3`). The choice sets `gift`, which `Ember.talk_done` acts on. Which section
opens follows from the flags too: the first meeting, a later one, or after a win. tests/ember_native.mojo walks every
section with `game.dialogue_check.check_dialogue`."""
from gameplay.dialogue import DialogueState
from gameplay.flow import Flags
from game.dialogue_text import parse, DialogueScript, CONTINUE_KEY
from gameplay.loc_keys import loc_id

comptime KEEPER_TEXT = """
=== first
keeper: 你帶著一塊還燒著的炭，走進一座已經熄滅的教堂。這樣的人不多。
keeper: 正殿裡的熾天使，原本是我們的院長。他為信眾燃燒自己，後來就停不下來了。
keeper: 去把他熄掉。死者留下的東西你都可以拿走，他們的餘燼歸你。
-> offer
=== again
keeper: 這些石頭還記得你的腳步。
-> offer
=== victor
keeper: 正殿終於暗下來了，而你還在這裡走著。
-> offer
=== offer
keeper: 我可以替你包紮，你也可以拿一顆心來賭一份禮物。
* 請替我包紮。 ? hurt >= 1 ~ gift = 1 -> rest
* 我賭一顆心。 ? hearts >= 3 ~ gift = 2 -> wager
* 院長是什麼樣的人？ -> lore
* 不用了，我繼續走。 -> bye
=== lore
keeper: 一個溫和的人。他教我們用張開的手掌出擊，讓每一擊都帶著憐憫。
keeper: 熱病來的時候，他祈求用火把我們燒乾淨。有東西回應了他。
-> offer
=== rest
keeper: 坐下，喘口氣。火會等你。
-> END
=== wager
keeper: 那就交出來，好好選。
-> END
=== bye
keeper: 出手要準。
-> END
"""


struct Keeper(Movable):
    var script: DialogueScript
    var st: DialogueState
    var shown: Int  # characters of the line revealed so far
    var pick: Int
    var axis: Int

    def __init__(out self, mut flags: Flags) raises:
        self.script = parse(String(KEEPER_TEXT), "keeper", flags)
        self.st = DialogueState(0, True)
        self.shown = 0
        self.pick = 0
        self.axis = 0

    def begin(mut self, flags: Flags):
        var section = String("first")
        if flags.get(flags.find("wins").value()) > 0:
            section = String("victor")
        elif flags.get(flags.find("met_keeper").value()) > 0:
            section = String("again")
        self.st = self.script.graph.start(self.script.start_of(section).value())
        self.shown = 0
        self.pick = 0

    def line(self) -> String:
        if self.st.done:
            return String()
        return self.script.text_of(self.script.graph.nodes[self.st.node].line)

    def options(self, flags: Flags) -> List[String]:
        """The open choices; empty when the line only goes on."""
        var out = List[String]()
        var cont = loc_id(String(CONTINUE_KEY))
        for c in self.script.graph.available(self.st, flags):
            if self.script.graph.choices[c].text != cont:
                out.append(self.script.text_of(self.script.graph.choices[c].text))
        return out^

    def revealed(self) -> Bool:
        return self.shown >= self.line().byte_length()

    def step(mut self, mut flags: Flags, axis: Int, confirm: Bool) raises -> Int:
        """One tick of the conversation: the line types itself out (3 bytes a tick: one Chinese character), up and down move the choice,
        confirm finishes the line or takes the choice. Returns 0, 1 a new line began, 2 it ended, 3 the choice moved."""
        var full = self.line().byte_length()
        if self.shown < full:
            self.shown = full if confirm else min(self.shown + 3, full)
            self.axis = axis  # a stick let go while the line types is a new push afterwards
            return 0
        var open = self.script.graph.available(self.st, flags)
        var named = len(self.options(flags))
        var moved = 0
        if named > 0 and axis != 0 and self.axis == 0:
            self.pick = (self.pick + axis + named) % named
            moved = 3
        self.axis = axis
        if not confirm or len(open) == 0:
            return moved
        var c = open[self.pick] if named > 0 else open[0]
        self.script.graph.choose(self.st, flags, c)
        self.shown = 0
        self.pick = 0
        return 2 if self.st.done else 1

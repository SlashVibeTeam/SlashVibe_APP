"""A counter on the SlashVibe device screen.

KEY1 adds the selected step, KEY2 subtracts it, joystick up and down pick the step.
The count lives only as long as the process.
"""

import pluginlink

STEPS = (1, 5, 10)


class Counter:
    """The state of the plugin and the screen drawn from it."""

    def __init__(self):
        self.count = 0
        self.step_index = 0

    def press(self, key):
        if key == "KEY1":
            self.count += STEPS[self.step_index]
        elif key == "KEY2":
            self.count -= STEPS[self.step_index]
        elif key == "UP":
            self.step_index = max(self.step_index - 1, 0)
        elif key == "DOWN":
            self.step_index = min(self.step_index + 1, len(STEPS) - 1)

    def view(self):
        """Returns the component tree (sdk/docs/display.md, section "Component tree")."""
        # Title and number share a row: stacked, they would not fit above the list and hints.
        header = {"type": "stack", "axis": "horizontal", "spacing": 32, "children": [
            {"type": "text", "text": "Python Counter", "style": "title"},
            {"type": "stat", "value": self.count, "label": "count"},
        ]}
        return {"type": "stack", "axis": "vertical", "spacing": 12, "children": [
            header,
            {"type": "list", "selected": self.step_index,
             "items": [{"title": "Step %d" % step} for step in STEPS]},
            {"type": "hints", "items": [
                {"key": "KEY1", "label": "Add"},
                {"key": "KEY2", "label": "Subtract"},
            ]},
        ]}


if __name__ == "__main__":
    counter = Counter()
    pluginlink.run(counter.view, counter.press)

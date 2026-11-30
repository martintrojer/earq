# Roadmap

Ideas, not commitments. Nothing here is built, scheduled or promised.

## Blind A/B

A hotkey toggles between two unnamed slots, so preference tests are not biased by knowing which is which. After the listener has chosen, the menubar reveals which slot was playing. The existing `switch.toggle_hotkey` and level matching are the building blocks; the missing parts are hiding the slot names and the reveal.

## Other ideas

From dogfooding, not picked yet:

- **Direct-key switching:** one key per state (A, B, Off) instead of toggle and cycle.
- **Manual level offset per slot**, on top of the estimated loudness match, for when the estimate is off by ear.
- **Upward and downward sweep passes** to cancel reaction-time bias in stop positions (stops carry roughly ±0.2 octave of uncertainty at a typical reaction-time spread).
- **A changelog file.** Today the release notes are the git log between tags.

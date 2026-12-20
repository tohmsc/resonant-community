# Indicators

An indicator is how Resonant shows that it is listening. There are nine
dictation indicators and two meeting indicators. Choose one for each in
**Settings › Indicator**, where every indicator is shown live on a drawn Mac
desktop.

> **Default builds:** On macOS, Resonant shares the **Glass Pill** (or optional
> **Glass Circle**) across both dictation and meetings; on Windows, meetings use
> the **Glass Tab** at the screen edge. Turn on **Additional indicators** via
> **Settings › Indicator › Open Labs › Additional indicators** to unlock all 11
> indicators documented below.

| # | Indicator | Family | Size | Placement |
|---|---|---|---|---|
| 01 | Top Notch | Dictation · Classic | Notch width | Top center, around the notch |
| 02 | Bottom Pill | Dictation · Classic | 300 pt wide (Classic layout) | Bottom center, above the Dock |
| 03 | Glass Orb | Dictation · Classic | 24–44 pt | Floating, wherever you leave it |
| 04 | Caret Dot | Dictation · Micro | 16×16 pt | Beside the text cursor |
| 05 | Bezel Slit | Dictation · Micro | 68×2.5 pt | Bottom edge, center |
| 06 | Menu Bar Glyph | Dictation · Micro | 38×22 pt | Menu bar, right side |
| 07 | Left Margin Sliver | Dictation · Micro | 4→22×36 pt | Left edge, halfway down |
| 08 | Corner Chamfer | Dictation · Micro | 22×22 pt | Bottom-left corner |
| 09 | Window Corner Pip | Dictation · Micro | 16×16 pt | Top-right corner of the active window |
| 10 | Screen Edge | Meeting | Edge tab | Right edge of the screen |
| 11 | Top Notch | Meeting | Menu bar height | Either side of the notch |

**About the screenshots.** Each indicator is the app's own view, rendered
offscreen at Retina resolution with synthetic sample data and the voice level
held mid-speech. The Glass Orb is the Metal renderer and Screen Edge is the
Companion page. The left pane shows the indicator at its real size and
position on a 1470×956 pt desktop; a thin circle marks the small ones. The
right pane is a close-up of the same spot, rendered at a higher scale rather
than enlarged. Left Margin Sliver shows the resting and hovered states, and
Screen Edge shows the tab closed and open.

## Dictation indicators

### Classic

These indicators show your words, or a clear sign of your voice, while you
talk.

#### 01 · Top Notch

Grows out of the camera notch while you talk, with your words underneath. On a
Mac without a notch, it becomes **Top Bar** and drops down from the menu bar.

![Top Notch dictation indicator](screenshots/indicators/01-top-notch.png)

#### 02 · Bottom Pill

A dark pill above the Dock with your words, how to stop, and the microphone in
use. The Classic layout is shown. Compact and Minimal layouts are also
available.

![Bottom Pill dictation indicator](screenshots/indicators/02-bottom-pill.png)

#### 03 · Glass Orb

A small glass orb that moves with your voice. Drag it anywhere. Click it to go
hands-free or to stop.

![Glass Orb dictation indicator](screenshots/indicators/03-glass-orb.png)

### Micro

Small indicators that stay out of your way. To see which microphone is in use,
hover over the indicator. The microphone name shows without hover only when
there is a problem.

#### 04 · Caret Dot

A small dot next to your text cursor. In apps that do not share the cursor
position, it sits at the corner of the focused field, then next to the pointer.

![Caret Dot dictation indicator](screenshots/indicators/04-caret-dot.png)

#### 05 · Bezel Slit

A thin line of light along the bottom edge of the screen.

![Bezel Slit dictation indicator](screenshots/indicators/05-bezel-slit.png)

#### 06 · Menu Bar Glyph

Resonant's menu bar icon animates while you talk. Good for full-screen apps.

![Menu Bar Glyph dictation indicator](screenshots/indicators/06-menu-bar-glyph.png)

#### 07 · Left Margin Sliver

A narrow sliver on the left edge. Point at it to widen it and stop.

![Left Margin Sliver dictation indicator](screenshots/indicators/07-left-margin-sliver.png)

#### 08 · Corner Chamfer

A quarter circle that glows in the bottom-left corner of the screen.

![Corner Chamfer dictation indicator](screenshots/indicators/08-corner-chamfer.png)

#### 09 · Window Corner Pip

A dot on the top-right corner of the window you are dictating into.

![Window Corner Pip dictation indicator](screenshots/indicators/09-window-corner-pip.png)

## Meeting indicators

Both meeting indicators are hidden from screen sharing.

#### 10 · Screen Edge

A small tab on the right edge of the screen. Point at it to see the elapsed
time, the microphone, and Stop.

![Screen Edge meeting indicator](screenshots/indicators/10-meeting-screen-edge.png)

#### 11 · Top Notch

The elapsed time on one side of the notch and the microphone on the other. On a
Mac without a notch, both show at the top center of the menu bar.

![Top Notch meeting indicator](screenshots/indicators/11-meeting-top-notch.png)

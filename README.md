# LiveLight

A KOReader plugin that makes the brightness and warmth edge swipes behave the way they do in Kobo's own software: the light changes **while your finger is moving**, not after you lift it.

- Slide up or down the **left edge** of the screen for brightness.
- Slide up or down the **right edge** for warmth.
- The **top and bottom edges** work the same way with a sideways slide: right for more, left for less. They're off until you set them.
- Prefer them the other way round, or want one edge left for something else? Each of the four edges can be set to brightness, warmth, font size, line spacing, font weight, word spacing or off.
- Set an edge to **font size** and slide to make a book's text bigger or smaller. A preview box shows the size and a sample of the book's font at that size, changing with every step; the book takes the new size when you lift your finger.
- A small box shows the level as you go.

| Brightness | Warmth |
|:---:|:---:|
| ![Sliding up the left edge of a home screen raises the brightness](images/brightness-home.gif) | ![Sliding along the right edge of a home screen changes the warmth](images/warmth-home.gif) |
| ![Sliding along the left edge of a book page changes the brightness](images/brightness-book.gif) | ![Sliding along the right edge of a book page changes the warmth](images/warmth-book.gif) |

Top row: a [Bookshelf](https://github.com/AndyHazz/bookshelf.koplugin) home screen. Bottom row: while reading.


## Tested on

Developed and tested on a **Kobo Clara BW** running **KOReader 2026.07.02**. Users have reported good experiences running this plug-in on:

- **Kobo**: Clara BW; Clara Colour; Libra; Libra Colour
- **Kindle**: Paperwhite 11th, 7th, 5th gen; Colorsoft SE 2024; Scribe
- **PocketBook**: Verse; Era Color

People have reported some delay with the PocketBook Era Lite and Nook GlowLight 4 Plus.

Reports from other devices are welcome.

Devices without a warmth light get brightness on the left edge only, and the right edge is left alone. You can move brightness to the right edge in the settings.

## Install or update

1. Download `livelight.koplugin.zip` from the [Releases](../../releases) page and unzip it. You should have a folder named `livelight.koplugin`.
2. Connect your e-reader to a computer with USB.
3. Copy into or replace the `livelight.koplugin` folder in KOReader's `plugins` folder. On a Kobo that is `.adds/koreader/plugins/`. The `.adds` folder is hidden: on a Mac, press **Cmd+Shift+.** in Finder to show it.
4. Eject the device and restart KOReader.

If you already have edge-swipe settings set up, you do not need to change or disable them. LiveLight takes priority over KOReader's built-in edge swipes while it is switched on, and hands the edges back when it is switched off.

To uninstall, delete the folder.

## Using it

Put a finger on the left or right edge of the screen (the outer eighth) and slide up or down. Start moving right away. If you rest your finger for about half a second, KOReader treats it as a long-press.

- About 70% of the screen height covers the full range.
- Sliding brightness all the way down turns the light off; sliding back up turns it on.
- Once a slide has started, your finger can wander off the edge strip and it keeps working until you lift.

> [!NOTE]
> In [Bookshelf](https://github.com/AndyHazz/bookshelf.koplugin) versions older than 5.5.4, these swipes may not work on the shelf screens for up to 30 to 40 seconds after you leave a book. Bookshelf 5.5.4 fixed this.


### Settings

Top menu → gear icon → Taps and gestures → LiveLight:

- **Enable LiveLight**: the main on/off switch.
- **Show level while sliding**: show or hide the box with the number (for brightness, warmth, line spacing, font weight and word spacing).
- **Left edge**, **Right edge**, **Top edge** and **Bottom edge**: what each edge does. Choose **Brightness**, **Warmth**, **Font size**, **Line spacing**, **Font weight**, **Word spacing** or **Off**. An edge set to Off goes back to whatever you've set for it in KOReader's own gesture settings.
- **Show font size preview**: show or hide the box with the font size and a sample of the book's font while sliding on a Font size edge.

### Top and bottom edges

Put a finger in the top or bottom eighth of the screen and slide sideways. In a corner, the direction decides: up or down belongs to the side edge, sideways to the top or bottom one. Sliding down from the top or up from the bottom still opens KOReader's menus, and a sideways swipe in the middle of the page still turns it. A sideways swipe that starts in a top or bottom strip set to something other than Off no longer turns the page.

### Line spacing, font weight and word spacing

These step through the same values as KOReader's own buttons for them:

- **Line spacing**: 70% to 130% in steps of 5 (KOReader's `DCREREADER_CONFIG_LINE_SPACE_PERCENT_*` settings).
- **Font weight**: −1, −½, 0, +½, +1, +1½, +3.
- **Word spacing**: small, medium, large (KOReader's `DCREREADER_CONFIG_WORD_SPACING_*` settings).

If a book is set to a value between those (with the fine-tune controls), that value is kept as one more step, so the slide starts from it without a jump. As with font size, the box shows the value while you slide and the book takes it when you lift. They work in the same books as font size. Elsewhere the swipe is left to KOReader, as below.

### Font size

- Works in books KOReader lays out itself (EPUB, FB2, HTML, TXT and the like). PDFs, comics and other fixed-page documents have no font size. There, in the file browser and in full-screen lists, LiveLight leaves a Font size edge alone: whatever you set for that edge in KOReader's gesture manager works as if LiveLight were not there. The same goes for line spacing, font weight and word spacing. In a book where the setting does apply, LiveLight takes priority over the gesture manager on that edge, as it does for brightness.
- The range is KOReader's own list of font sizes, the one its font size buttons offer: 12 to 44 unless you've changed `DCREREADER_CONFIG_FONT_SIZES` in its advanced settings. About 70% of the screen height covers the whole range, one point per step. A size you've set beyond the list with the fine-tune buttons is kept as the end of the range.
- Laying a book out again takes a moment, so the size is applied once, when you lift your finger, not at every step. The preview box shows what you will get while you slide.

![Settings](images/settings.jpg)

## Where it works

Tested on the device:

- **While reading a book.**
- **[Bookshelf](https://github.com/AndyHazz/bookshelf.koplugin) home screens.**

It deliberately stays out of full-screen viewers such as the image viewer.

## Credits

Written by David Friedman, working with [Claude](https://claude.com/claude-code), Anthropic's AI model.

## License

[AGPL-3.0](LICENSE), the same license as KOReader.

# YS Refit

Fit a music bed to any length in REAPER by rearranging the bed's own beats and bars. The real
intro and real ending are kept, and each edit lands on a beat with an equal-power crossfade.
The result is a chain of ordinary, non-destructive items cut from the same source file.

Needs macOS and REAPER 7 with [ReaPack](https://reapack.com). Nothing else: the beat analysis
sets itself up the first time you open the panel.

Formerly called Reaper Refit. Installs from before 0.5.0 update in place: the actions are
now named YS Refit, so a shortcut or toolbar button for an old action needs setting again.

## Install

1. In REAPER: **Extensions › ReaPack › Import repositories…**, paste this URL, and click OK:

   ```text
   https://raw.githubusercontent.com/joelyeaton/reaper-refit-reapack/main/index.xml
   ```

2. **Extensions › ReaPack › Browse packages**: right-click › Install on **YS Refit** and on
   **ReaImGui** (the panel's toolkit), click Apply, then restart REAPER.
3. Open **YS Refit - Panel** from the Actions list. The first time, it gets the beat
   analysis ready by itself (Python and a few libraries, usually under a minute). If your Mac
   has no Python, it asks once before downloading [uv](https://docs.astral.sh/uv/), a small
   Python installer, which fetches the rest. Everything goes in REAPER's resource folder
   (`reaper-refit`); nothing else on your Mac changes.

ReaPack keeps the scripts up to date. Updates don't touch the analysis setup. (The
**YS Refit - Setup** action does the same setup without the panel, if you prefer.)

## Using it

Open **YS Refit - Panel** from the Actions list and select a music item. The panel's window is
titled *Reaper Refit by Yeaton Studios*.

For a toolbar button: right-click a toolbar › Customize toolbar…, add **YS Refit - Panel**, and
pick the **ys_refit** icon (installed with the scripts). The button lights while the panel is
open; click it again to close the panel.

- Type a **Length** (`1:45` or `105`) and click **Go**. **–** and **+** nudge by a bar, and so
  does scrolling over the length. The round-arrow button restores the original item.
- With a time selection, **Use time selection** fits the bed to it.
- Select the bed, then Cmd-click the voice items: **Fit under selected items** moves the bed
  under them and fits it to their length.
- **Try another version** gives the same length with different cuts.
- **Sections**: *Long* uses as few cuts as possible; towards *Short* it rebuilds the bed from
  shorter stretches for more variety.
- Make a time selection over part of the bed and click **Keep the selected part** to make
  that part always play whole.
- Under **Result**, a dot marks each cut: green is smooth, amber is OK, red is rough. Fits
  avoid rough cuts by themselves; when a length can't be done without one, the panel offers
  the nearest length that can. Click a dot to swap in the next-best cut there.
- Drag the right edge of a refitted bed to a new length, and it re-fits when you let go.
- For lengths shorter than the bed's intro and ending together, the panel asks whether to
  fade out the end or start later on a bar line.

Each fit is one undo step. Settings are stored on the bed, so selecting it later picks up
where you left off.

**YS Refit - Fit selected music item** does the same without the panel (no ReaImGui
needed): select the bed (and the speech items, to fit under them) and run it. A small dialog
shows which item is the music and the length it will get (the speech, the time selection or
the bed's own length), so you can check or change it first. The fit runs in the background.

Good to know:

- A fit uses the whole audio file. If you trimmed the item, the fit brings the trimmed part
  back as the intro; restore puts your trim back.
- An item with several takes is fitted from its active take.
- A copy of a refitted bed is a separate bed.
- WAV, AIFF, FLAC and MP3 load directly; M4A/AAC and ALAC are decoded with macOS's
  `afconvert`.
- A running fit can be cancelled in the panel.
- Very long lengths (more than 4 times the original, a bed under a whole episode, say)
  repeat one long, clean loop of the music.
- Music with no clear beat (a pad, ambient) is shortened with a fade-out instead of cuts;
  the panel says so and lets you cut anyway.
- Options › beats per bar: 3 for 3/4, 2 for 6/8 felt in two.

## Credits

Built from published research and open-source libraries:

- Paul Lamere, "The Infinite Jukebox" (2012): a song as a graph of similar beats.
- Simon Wenner et al., "Scalable Music: Automatic Music Retargeting and Synthesis",
  Eurographics 2013: retargeting a piece to a duration by searching the beat graph.
- Jonathan Foote, "Automatic Audio Segmentation Using a Measure of Audio Novelty", ICME 2000.
- Daniel P. W. Ellis, "Beat Tracking by Dynamic Programming", 2007 (the beat tracker in
  librosa).
- [librosa](https://librosa.org) and [NumPy](https://numpy.org).

## License

Free software under the [GNU General Public License, version 3](LICENSE) or later. You can
use, share and change it. If you distribute it, changed or not, you have to pass on the same
freedoms and the source code.

#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
"""YS Refit analyzer: fit a music bed to a target length by rearranging its own beats.

Clean-room implementation built from published, public prior art only:
  * Paul Lamere, "The Infinite Jukebox" (2012): beat-level similarity graph, jump between
    beats whose neighbourhoods sound alike.
  * Wenner, Bazin, Sorkine-Hornung, Kim, Gross, "Scalable Music: Automatic Music Retargeting
    and Synthesis" (Eurographics 2013): retarget a piece to a requested length by searching
    a path through the beat graph that keeps the start and end, scoring transitions by
    perceptual similarity.

Pipeline
  1. Beats via librosa's dynamic-programming beat tracker; downbeat phase estimated from
     low-frequency onsets and harmonic change (bars of --beats-per-bar beats).
  2. Per-beat features: chroma (harmony), MFCC (timbre), RMS loudness (dB).
  3. Beat-to-beat distance, averaged over a few beats of context either side of the edit.
     Only jumps between strongly similar beats that keep the bar position are kept, with a
     small penalty for edits that do not land on a bar line.
  4. A layered dynamic program over "beats played so far" finds the path from the first
     beat to the last that hits the target length to the nearest beat, never edits inside
     the protected intro or ending, keeps a minimum run between edits, and minimises
     (jump penalty * number of jumps + sum of jump distances).
  5. The path becomes a list of segments (source offset, timeline position, length) with
     a crossfade at each edit.
"""
from __future__ import annotations

import argparse
import contextlib
import json
import math
import os
import sys
import time
from dataclasses import dataclass, field

import numpy as np

SR = 22050
HOP = 512
AVOID_PENALTY = 2.0     # extra cost for reusing a jump from an earlier version
# A cut is rated rough if its two sides are far apart (distance, +0.1 if it changes the bar
# position) or line up poorly across the crossfade (waveform match after alignment); ok
# between; smooth below both "ok" limits. The search uses the same limits.
ROUGH_DIST, OK_DIST = 0.55, 0.35
ROUGH_MATCH, OK_MATCH = 0.3, 0.6
MATCH_WEIGHT = 1.5      # search cost per unit of waveform match below OK_MATCH
AUTO_SWAP_TRIES = 3     # re-fits that swap out cuts still rated rough
LOOP_BARS = 8           # a jump back by at most this many bars repeats what just played ...
LOOP_PENALTY = 2.0      # ... and doing it again (a loop) costs this much extra
SECTION_MAX_CUTS = 40   # cut counts the Sections slider can ask for (memory allowing)
DP_STATES = 6e8         # search states per fit (layers x cut counts x units x run lengths
                        # x loop flag): bounds the time; memory is a small part of it
LOOP_MODE_FROM = 4.0    # targets above this many times the source repeat one long loop ...
LOOP_BASE = 2.0         # ... around a normal fit of about this many times the source
LOOP_MIN_BARS = 8       # the repeated loop is at least this long (if the music allows) ...
LOOP_LENGTH_BONUS = 0.2  # ... and longer loops (up to 32 bars) win over slightly better ones


# --------------------------------------------------------------------------- analysis

@dataclass
class Analysis:
    path: str
    duration: float            # seconds, full file
    tempo: float               # BPM
    beat_times: np.ndarray     # N beat times (s)
    beats_per_bar: int
    downbeat_phase: int        # beat index mod bpb that starts a bar
    dist: np.ndarray           # (M, M) per-unit distance, M = N - 1 units
    match: np.ndarray | None = None   # (M, M) waveform match of each cut p -> b (NaN: not measured)
    pulse: float = 1.0         # beat clarity, 0..1 (see beat_clarity); below WEAK_BEAT: weak


WEAK_BEAT = 0.15   # beat clarity below this: no steady beat to cut on (pads, ambient, rubato)


def beat_clarity(onset: np.ndarray, tempo: float) -> float:
    """How clearly the music pulses at its tempo: the onset envelope's autocorrelation at one
    beat's lag, relative to lag 0. Drums, bass and plucked parts give about 0.4-0.9; sustained
    pads, noise and slow-changing ambient chords stay under 0.05."""
    o = onset - onset.mean()
    if not np.any(o) or tempo <= 0:
        return 0.0
    lag = int(round(60.0 / tempo * SR / HOP))
    n = o.size
    if lag + 3 >= n:
        return 0.0
    f = np.fft.rfft(o, 2 * n)
    ac = np.fft.irfft(f * np.conj(f))[:n]
    return float(np.clip(ac[max(1, lag - 2):lag + 3].max() / ac[0], 0.0, 1.0))


def _decode_with_afconvert(path: str) -> str | None:
    """Decode a file libsndfile can't read (AAC in .m4a/.mp4, ALAC) to a temporary WAV with
    macOS's own afconvert, which honours the encoder delay the way REAPER does, so the
    timeline and the analysis line up. Returns the WAV's path, or None without afconvert."""
    import shutil
    import subprocess
    import tempfile
    tool = shutil.which("afconvert") or ("/usr/bin/afconvert"
                                         if os.path.exists("/usr/bin/afconvert") else None)
    if not tool:
        return None
    fd, wav = tempfile.mkstemp(prefix="ys-refit-", suffix=".wav")
    os.close(fd)
    r = subprocess.run([tool, "-f", "WAVE", "-d", "LEF32", path, wav],
                       capture_output=True, text=True)
    if r.returncode != 0:
        os.remove(wav)
        return None
    return wav


_DECODED: dict[str, str] = {}     # source path -> temporary WAV, for this run


def _readable_path(path: str) -> str:
    """A path libsndfile can open with the same audio: `path` itself, or (for M4A/AAC/ALAC)
    a WAV decoded once per run with afconvert and removed when the run ends. Both the
    analysis and the edit alignment read through this."""
    import soundfile as sf
    if path in _DECODED:
        return _DECODED[path]
    try:
        sf.info(path)
        return path
    except Exception as e:
        wav = _decode_with_afconvert(path)
        if not wav:
            ext = os.path.splitext(path)[1].lower() or "this"
            raise SystemExit(f"error: can't read {ext} audio here ({e.__class__.__name__}). "
                             "Use a WAV, AIFF, FLAC or MP3 copy of the music.") from None
        import atexit
        atexit.register(lambda: os.path.exists(wav) and os.remove(wav))
        _DECODED[path] = wav
        return wav


def _load(path: str):
    import librosa
    y, sr = librosa.load(_readable_path(path), sr=SR, mono=True)
    if y.size < SR * 4:
        raise SystemExit("error: audio is shorter than 4 seconds; nothing to refit")
    return y, sr


def _harmonic(y: np.ndarray, sr: int, block: float = 30.0, pad: float = 3.0) -> np.ndarray:
    """librosa's harmonic/percussive separation, in overlapping blocks so memory stays small
    on long files (all at once needs about 3 GB for an 11-minute bed). The median filters
    reach well under a second, so a 3 s overlap gives the same result as one pass."""
    import librosa
    n = y.size
    b, pd = int(block * sr) // HOP * HOP, int(pad * sr) // HOP * HOP   # on the STFT frame grid
    if n <= b + 2 * pd:
        return librosa.effects.harmonic(y, margin=2.0)
    out = np.empty_like(y)
    for s in range(0, n, b):
        e = min(n, s + b)
        lo, hi = max(0, s - pd), min(n, e + pd)
        out[s:e] = librosa.effects.harmonic(y[lo:hi], margin=2.0)[s - lo:s - lo + (e - s)]
    return out


def analyze(path: str, beats_per_bar: int = 4, verbose: bool = False) -> Analysis:
    import librosa

    t0 = time.time()
    y, sr = _load(path)
    duration = y.size / sr

    onset = librosa.onset.onset_strength(y=y, sr=sr, hop_length=HOP)
    tempo, beats = librosa.beat.beat_track(onset_envelope=onset, sr=sr, hop_length=HOP,
                                           trim=False, units="frames")
    tempo = float(np.atleast_1d(tempo)[0])
    pulse = beat_clarity(onset, tempo)
    beats = np.unique(np.asarray(beats, dtype=int))
    if beats.size < 3 * beats_per_bar:
        raise SystemExit("error: too few beats detected; is this a rhythmic music bed?")
    beat_times = librosa.frames_to_time(beats, sr=sr, hop_length=HOP)

    # ---- per-unit features. Unit i spans [beat i, beat i+1).
    harm = _harmonic(y, sr)
    chroma = librosa.feature.chroma_cqt(y=harm, sr=sr, hop_length=HOP)
    mfcc = librosa.feature.mfcc(y=y, sr=sr, hop_length=HOP, n_mfcc=14)[1:]  # drop energy term
    rms = librosa.feature.rms(y=y, hop_length=HOP)[0]

    n_frames = min(chroma.shape[1], mfcc.shape[1], rms.shape[0])
    idx = beats[beats < n_frames]
    def sync(X, agg):
        return librosa.util.sync(X[..., :n_frames], idx, aggregate=agg, pad=False)

    C = sync(chroma, np.median).T                    # (M, 12)
    F = sync(mfcc, np.mean).T                        # (M, 13)
    L = 20 * np.log10(sync(rms[None, :], np.mean)[0] + 1e-6)   # (M,)
    M = C.shape[0]
    beat_times = beat_times[: M + 1]

    # ---- downbeat phase: bars start where bass onsets and harmonic changes concentrate.
    low = librosa.onset.onset_strength(y=y, sr=sr, hop_length=HOP, fmax=200.0, n_mels=32)
    low_at = low[np.minimum(idx[:M], low.size - 1)]
    Cn = C / (np.linalg.norm(C, axis=1, keepdims=True) + 1e-9)
    chroma_change = np.r_[0.0, 1.0 - np.sum(Cn[1:] * Cn[:-1], axis=1)]
    def z(v):
        return (v - v.mean()) / (v.std() + 1e-9)

    local_cues = z(low_at) + z(chroma_change)

    # ---- beat-to-beat distance (all pairs), each term scaled to ~unit spread.
    d_chroma = 1.0 - Cn @ Cn.T
    Fz = (F - F.mean(0)) / (F.std(0) + 1e-9)
    sq = np.sum(Fz ** 2, axis=1)
    d_mfcc = np.sqrt(np.maximum(sq[:, None] + sq[None, :] - 2 * Fz @ Fz.T, 0.0)) / math.sqrt(Fz.shape[1])
    d_loud = np.abs(L[:, None] - L[None, :]) / 6.0       # 6 dB apart ~ one unit
    off = ~np.eye(M, dtype=bool)
    def norm(D):
        return D / (np.median(D[off]) + 1e-9)

    dist = norm(norm(d_chroma) + norm(d_mfcc) + 0.5 * norm(d_loud))

    # ---- downbeat phase. Local cues (kick-range onsets, harmonic change) plus structure:
    # checkerboard novelty on the distance matrix (Foote 2000) peaks where sections change,
    # and sections change on bar lines.
    nov = np.zeros(M)
    for w in (2 * beats_per_bar, 4 * beats_per_bar):
        for i in range(w, M - w):
            cross = dist[i - w:i, i:i + w].mean()
            within = 0.5 * (dist[i - w:i, i - w:i].mean() + dist[i:i + w, i:i + w].mean())
            nov[i] += max(0.0, cross - within)
    score = local_cues + 2.0 * z(nov)
    phase_scores = [float(score[p::beats_per_bar].mean()) for p in range(beats_per_bar)]
    phase = int(np.argmax(phase_scores))

    t1 = time.time()
    match = match_table(y, sr, beat_times, dist, beats_per_bar, phase)

    if verbose:
        print(f"analysis: downbeat phase scores {np.round(phase_scores, 2).tolist()}",
              file=sys.stderr)
        print(f"analysis: {M} beats, {tempo:.1f} BPM, beat clarity {pulse:.2f}, downbeat phase {phase}, "
              f"{time.time() - t0:.1f}s (waveform match {time.time() - t1:.1f}s)", file=sys.stderr)
    return Analysis(path, duration, tempo, beat_times, beats_per_bar, phase, dist, match, pulse)


MATCH_MAX_DIST = 1.0      # cuts measured for waveform match: context distance up to this
MAX_SHIFT = 0.03          # alignment search, seconds either way


def default_xfade(beat_times: np.ndarray) -> float:
    """The crossfade length: about one beat, kept inside 0.3-0.6 s."""
    return float(np.clip(np.median(np.diff(beat_times)), 0.3, 0.6))


def match_table(y: np.ndarray, sr: int, beat_times: np.ndarray, dist: np.ndarray,
                beats_per_bar: int, phase: int, xfade: float | None = None) -> np.ndarray:
    """How well each plausible cut p -> b will line up across its crossfade: the best
    normalised cross-correlation within +-MAX_SHIFT between the audio before beat p (what the
    crossfade fades out) and the audio before beat b (what it fades in), as align_edits
    measures it after a fit. Measured for cuts the search can use (same bar position, or
    landing on a bar line) whose context distance is at most MATCH_MAX_DIST; NaN elsewhere."""
    from scipy import fft
    M = len(beat_times) - 1
    if xfade is None:
        xfade = default_xfade(beat_times)
    n = int(round(xfade * sr))
    ms = int(round(MAX_SHIFT * sr))
    L = 1 << int(math.ceil(math.log2(n + 2 * ms)))        # long enough not to wrap
    P, B = np.meshgrid(np.arange(M), np.arange(M), indexing="ij")
    usable = ((P - B) % beats_per_bar == 0) | ((B - phase) % beats_per_bar == 0)
    pairs = np.argwhere(usable & (P != B) & (context_distance(dist, 2, 2) <= MATCH_MAX_DIST))
    out = np.full((M, M), np.nan, dtype=np.float16)
    if pairs.size == 0:
        return out

    def windows(starts, length):
        w = np.zeros((len(starts), length), dtype=np.float32)
        for i, s0 in enumerate(starts):
            lo, hi = max(0, s0), min(y.size, s0 + length)
            if hi > lo:
                w[i, lo - s0:hi - s0] = y[lo:hi]
        return w

    start = np.round((beat_times[:M] - xfade) * sr).astype(np.int64)
    ps, pi = np.unique(pairs[:, 0], return_inverse=True)
    bs, bi = np.unique(pairs[:, 1], return_inverse=True)
    o = windows(start[ps], n)
    o_spec = np.conj(fft.rfft(o, L, axis=1, workers=-1))
    o_norm = np.linalg.norm(o, axis=1) + 1e-9
    del o
    inc = windows(start[bs] - ms, n + 2 * ms)
    i_spec = fft.rfft(inc, L, axis=1, workers=-1)
    e = np.concatenate([np.zeros((len(bs), 1)), np.cumsum(inc.astype(np.float64) ** 2, axis=1)], axis=1)
    i_norm = (np.sqrt(np.maximum(e[:, n:n + 2 * ms + 1] - e[:, :2 * ms + 1], 0.0)) + 1e-9).astype(np.float32)
    del inc, e
    best = np.empty(len(pairs), dtype=np.float32)
    chunk = max(1, (64 << 20) // (8 * L))                   # about 64 MB of spectra at a time
    for c0 in range(0, len(pairs), chunk):
        a, b = pi[c0:c0 + chunk], bi[c0:c0 + chunk]
        corr = fft.irfft(i_spec[b] * o_spec[a], L, axis=1, workers=-1)[:, :2 * ms + 1]
        best[c0:c0 + chunk] = (corr / (i_norm[b] * o_norm[a, None])).max(axis=1)
    out[pairs[:, 0], pairs[:, 1]] = best
    return out


ANALYSIS_VERSION = 4
LINEAR_XFADE_CORR = 0.4   # aligned edits at least this correlated get a linear crossfade


def _cache_dir() -> str:
    """Where analyses (and the compiled search) are kept; REFIT_CACHE_DIR overrides it."""
    return os.environ.get("REFIT_CACHE_DIR") or os.path.join(os.path.expanduser("~/Library/Caches"),
                                                              "reaper-refit")


def analyze_cached(path: str, beats_per_bar: int = 4, verbose: bool = False) -> Analysis:
    """analyze(), memoised in ~/Library/Caches/reaper-refit by path, size and mtime, so a
    second length for the same bed takes a fraction of a second."""
    import hashlib
    st = os.stat(path)
    key = hashlib.sha1(f"{ANALYSIS_VERSION}|{os.path.abspath(path)}|{st.st_size}|"
                       f"{st.st_mtime_ns}|{beats_per_bar}".encode()).hexdigest()[:20]
    cdir = _cache_dir()
    cfile = os.path.join(cdir, key + ".npz")
    if os.path.exists(cfile):
        try:
            z = np.load(cfile)
            os.utime(cfile)                      # recently used: kept by _prune_cache
            if verbose:
                print("analysis: cached", file=sys.stderr)
            return Analysis(path, float(z["duration"]), float(z["tempo"]), z["beat_times"],
                            beats_per_bar, int(z["phase"]), z["dist"], z["match"],
                            float(z["pulse"]))
        except Exception:
            pass
    a = analyze(path, beats_per_bar, verbose)
    tmp = f"{cfile}.{os.getpid()}.tmp.npz"          # two analyses of one file don't collide
    try:
        os.makedirs(cdir, exist_ok=True)
        np.savez_compressed(tmp, duration=a.duration, tempo=a.tempo, beat_times=a.beat_times,
                            phase=a.downbeat_phase, dist=a.dist.astype(np.float32),
                            match=a.match, pulse=a.pulse)
        os.replace(tmp, cfile)
        _prune_cache(cdir)
    except OSError:
        with contextlib.suppress(OSError):
            os.remove(tmp)
    return a


def _prune_cache(cdir: str, keep: int = 200, max_age_days: float = 90.0) -> None:
    """Drop analyses not used for max_age_days, and all but the `keep` most recently used."""
    import glob
    files = []
    for f in glob.glob(os.path.join(cdir, "*.npz")):
        with contextlib.suppress(OSError):
            files.append((os.path.getmtime(f), f))
    files.sort(reverse=True)
    cutoff = time.time() - max_age_days * 86400
    for i, (mtime, f) in enumerate(files):
        if i >= keep or mtime < cutoff:
            with contextlib.suppress(OSError):
                os.remove(f)


def context_distance(dist: np.ndarray, before: int, after: int) -> np.ndarray:
    """D[p, b] = mean over k in [-before, after) of dist[p+k, b+k].

    Jumping from p to b means "play unit b where unit p would have been played". The units
    leading into the edit (inside the crossfade) and the units after it should both match.
    Pairs whose window runs off either end are averaged over the part that exists.
    """
    M = dist.shape[0]
    acc = np.zeros_like(dist)
    cnt = np.zeros_like(dist)
    for k in range(-before, after):
        lo, hi = max(0, -k), min(M, M - k)
        if lo >= hi:
            continue
        acc[lo:hi, lo:hi] += dist[lo + k:hi + k, lo + k:hi + k]
        cnt[lo:hi, lo:hi] += 1
    return acc / np.maximum(cnt, 1)


# --------------------------------------------------------------------------- path search

@dataclass
class Plan:
    runs: list[tuple[int, int]]           # contiguous unit runs [start, end)
    jumps: list[dict] = field(default_factory=list)
    cost: float = 0.0
    clean_length: float | None = None     # nearest length the search found with no rough cut


def protected_span(a: Analysis, intro: float, outro: float):
    """Units that may be edited: [lo_p, hi_p]. Also returns the shortest possible fit (the
    kept intro and ending played back to back)."""
    bt = a.beat_times
    M = len(bt) - 1
    unit = np.diff(bt)
    intro_units = int(np.searchsorted(bt, intro))          # no edits before this unit
    outro_units = int(M - np.searchsorted(bt, a.duration - outro))  # ... or in the last ones
    lo_p, hi_p = max(intro_units, 1), M - max(outro_units, 1)
    head, tail = float(bt[0]), float(a.duration - bt[-1])
    min_len = head + tail + float(unit[:lo_p].sum() + unit[max(hi_p, lo_p):].sum())
    return lo_p, hi_p, min_len


def keep_units(a: Analysis, keep: tuple[float, float]) -> tuple[int, int]:
    """Units [u0, u1) that overlap the kept source range (seconds)."""
    bt = a.beat_times
    M = len(bt) - 1
    u0 = int(np.clip(np.searchsorted(bt, keep[0], side="right") - 1, 0, M - 1))
    u1 = int(np.clip(np.searchsorted(bt, keep[1], side="left"), u0 + 1, M))
    return u0, u1


def search_path(a: Analysis, target: float, *, intro: float, outro: float, min_run_bars: int,
                max_cost: float, jump_penalty: float, offbar_penalty: float,
                meter_penalty: float, snap: str, context: int, cuts: int | None = None,
                max_cuts: int = 6, section_bars: float | None = None,
                avoid: list[tuple[int, int]] | None = None,
                keep: tuple[float, float] | None = None,
                exclude: list[tuple[int, int]] | None = None,
                verbose: bool = False, allow_loop: bool = True) -> Plan:
    """exclude: cuts (from_beat, to_beat) that came out rough after alignment in an earlier
    try; they no longer count as clean and cost extra.

    Targets above LOOP_MODE_FROM times the source (a bed under a whole episode) don't go
    through the search directly: its memory and time grow with the target. Instead one long,
    clean backward jump is picked as a loop, a normal fit of about LOOP_BASE times the source
    is searched that plays the loop's span whole, and the loop is repeated there as many times
    as the length needs."""
    bt = a.beat_times
    M = len(bt) - 1
    bpb = a.beats_per_bar
    head, tail = bt[0], a.duration - bt[-1]        # always played (before 1st / after last beat)
    unit = np.diff(bt)                             # unit durations
    median_unit = float(np.median(unit))

    lo_p, hi_p, _ = protected_span(a, intro, outro)
    if hi_p <= lo_p:
        raise SystemExit("error: the kept intro and ending cover the whole bed, so there's "
                         "nowhere to cut (try --intro/--outro with smaller values)")

    t_exact = (target - head - tail) / median_unit
    min_units = lo_p + (M - hi_p)
    if t_exact < min_units - 0.5:
        min_len = head + tail + float(unit[:lo_p].sum() + unit[hi_p:].sum())
        raise SystemExit(f"error: {target:.1f} s is shorter than this bed's intro and ending "
                         f"together ({min_len:.1f} s), which are always kept")

    full = head + tail + float(unit.sum())
    if abs(full - target) <= median_unit / 2 and not cuts:   # already right, to the beat
        return Plan(runs=[(0, M)])

    D = context_distance(a.dist, context, context)
    R = max(1, min_run_bars * bpb)                # units that must play between edits

    # Candidate jumps p -> b: play unit b where unit p would have played.
    P, B = np.meshgrid(np.arange(M), np.arange(M), indexing="ij")
    inside = (P >= lo_p) & (P <= hi_p) & (B >= lo_p) & (B <= hi_p) & (P != B)
    same_pos = (P - B) % bpb == 0                 # keeps the bar position (meter intact)
    p_on_bar = (P - a.downbeat_phase) % bpb == 0
    b_on_bar = (B - a.downbeat_phase) % bpb == 0
    # Waveform match across the crossfade (measured in analysis): cuts that will line up badly
    # cost more, and "clean" cuts are those the rating won't call rough.
    match = (a.match.astype(np.float64) if a.match is not None and a.match.shape == D.shape
             else np.full(D.shape, np.nan))
    match_cost = MATCH_WEIGHT * np.clip(OK_MATCH - np.nan_to_num(match, nan=ROUGH_MATCH), 0.0, None)
    clean = (D + 0.1 * ~same_pos <= ROUGH_DIST) & (match >= ROUGH_MATCH)
    cost = D + offbar_penalty * ~p_on_bar + match_cost
    ok = inside & same_pos
    if snap == "beat":
        # "drop/add a beat": leave mid-bar, land on a bar line. Lets the length change by
        # single beats; penalised so it is only used when the target needs it.
        shift = inside & ~same_pos & b_on_bar
        cost = np.where(shift, D + meter_penalty + match_cost, cost)
        ok |= shift
    if keep is not None:
        # The kept part plays whole: no edit may leave or land inside it, and no forward jump
        # may skip over it (so the only way past it is to play it).
        u0, u1 = keep_units(a, keep)
        def inside_keep(X):
            return (X > u0) & (X < u1)

        ok &= ~(inside_keep(P) | inside_keep(B) | ((P <= u0) & (B >= u1)))
    # "Try another version": jumps used by earlier versions (and the same jump shifted by up to
    # a bar, which sounds the same) cost extra, so other good jumps win when there are any.
    # The penalty doesn't count against the similarity threshold, so quality stays the same.
    pen = np.zeros_like(D)
    for p0, b0 in (avoid or []):
        for p in range(max(0, p0 - bpb), min(M, p0 + bpb + 1)):
            b = p + (b0 - p0)
            if 0 <= b < M:
                pen[p, b] = AVOID_PENALTY
    for p0, b0 in (exclude or []):
        if 0 <= p0 < M and 0 <= b0 < M:
            clean[p0, b0] = False
            pen[p0, b0] += AVOID_PENALTY
    # Layers to search around the estimate. Beat lengths drift, so over a long target the
    # median-based estimate can be off by more than a bar: widen in proportion.
    window = 2 * bpb + int(math.ceil(0.03 * t_exact))
    T_hi = int(math.ceil(t_exact)) + window
    # Preferred section length: aim for about target / section cuts, but only among the
    # good jumps (threshold first), and never at the cost of hitting the length.
    prefer = None
    if cuts is None and section_bars:
        prefer = max(0, int(round(target / (section_bars * bpb * median_unit))) - 1)
    K = (max_cuts if cuts is None else cuts) + 1       # cut counts tracked: 0 .. K-1
    if prefer is not None:
        K = min(SECTION_MAX_CUTS + 1, max(K, prefer + 1))
    # Lengthening: each backward jump can add at most the editable span (less one minimum
    # run), so a long target needs at least this many cuts. Track enough of them.
    if cuts is None:
        gain = max(1, (hi_p - lo_p) - R)
        need = int(math.ceil(max(0.0, t_exact - M) / gain))
        # headroom: the fewest cuts that reach the length are rarely all clean ones
        K = min(64, max(K, 2 * need + 4))
    # Size: the search visits a state per layer, cut count, unit, run length and loop flag.
    # Keep that under DP_STATES by tracking fewer cut counts; a target that can't be reached
    # with those goes to loop mode. (Its back-pointers keep only 2 of the R+1 run lengths.)
    per_k = (T_hi + 1) * (M + 1) * (R + 1) * 2
    k_budget = max(2, int(DP_STATES // per_k))
    too_big = cuts is None and need + 2 > k_budget
    if cuts is None:
        K = min(K, k_budget)
    tolerance = median_unit if snap == "beat" else median_unit * bpb
    # Loops. A short jump back after another one (land, play a bar or two, jump back to the
    # same spot), with only short jumps forward between them, costs extra in the search; and
    # a path that plays some passage more often than the length needs, plus one repeat, ranks
    # after those that don't. Without these, a high cut count (short sections) is cheapest
    # as one short loop played over and over.
    max_plays = 2 + int(math.ceil(max(0.0, t_exact - M) / max(1, hi_p - lo_p)))

    def duration_of(runs):
        return head + tail + sum(float(unit[s:e].sum()) for s, e in runs)

    def describe(plan):
        plan.jumps = []
        for p, b in zip([r[1] for r in plan.runs[:-1]], [r[0] for r in plan.runs[1:]], strict=True):
            plan.jumps.append({"from_beat": int(p), "to_beat": int(b),
                               "from_time": round(float(bt[p]), 4),
                               "to_time": round(float(bt[b]), 4),
                               "distance": round(float(D[p, b]), 4),
                               "on_bar": bool(p_on_bar[p, b]),
                               "keeps_meter": bool(same_pos[p, b]),
                               "match_estimate": (None if np.isnan(match[p, b])
                                                  else round(float(match[p, b]), 3))})
        return plan

    if allow_loop and cuts is None and (t_exact > LOOP_MODE_FROM * M or too_big):
        plan = _loop_plan(a, target, full, unit, bt, P, B, ok & clean & (cost <= max_cost),
                          cost + pen, R, bpb, keep, verbose,
                          lambda base_target, loop_keep: search_path(
                              a, base_target, intro=intro, outro=outro,
                              min_run_bars=min_run_bars, max_cost=max_cost,
                              jump_penalty=jump_penalty, offbar_penalty=offbar_penalty,
                              meter_penalty=meter_penalty, snap=snap, context=context,
                              max_cuts=max_cuts, section_bars=section_bars, avoid=avoid,
                              keep=loop_keep, exclude=exclude, verbose=verbose,
                              allow_loop=False))
        if plan is not None:
            return describe(plan)

    # First only clean cuts. If no clean path reaches the length, remember the nearest length
    # one does reach, then allow the rest, more and more loosely.
    loose = sorted({max_cost, max_cost * 1.3, max_cost * 1.7, max_cost * 2.5, 1e9})
    tiers = [(True, max_cost)] + [(False, t) for t in loose]
    clean_length = None
    for only_clean, thr in tiers:
        ep, eb = np.nonzero(ok & (cost <= thr) & (clean if only_clean else True))
        ec = cost[ep, eb] + pen[ep, eb]
        near_jump = np.abs(ep - eb) <= LOOP_BARS * bpb
        kind = np.where(near_jump & (eb < ep), 1, np.where(near_jump, 2, 0))
        plan, closest = _layered_dp(M, R, K, T_hi, ep, eb, ec, kind, jump_penalty,
                                    duration_of, target, tolerance,
                                    lo=max(1, int(t_exact) - window), cuts=cuts, prefer=prefer,
                                    max_plays=max_plays, loop_bpb=bpb)
        if only_clean:
            clean_length = closest
        if plan is not None and (cuts is None or len(plan.runs) - 1 == cuts or thr >= 1e9):
            plan.clean_length = None if only_clean else clean_length
            if verbose:
                print(f"search: {ep.size} candidate {'clean ' if only_clean else ''}jumps at "
                      f"cost <= {thr:.2f}, {len(plan.runs) - 1} cut(s)", file=sys.stderr)
            return describe(plan)
    if keep is not None:
        raise SystemExit("error: can't keep that part at this length; try a longer length or "
                         "keep a shorter part")
    raise SystemExit("error: no path reaches the target length; try a different length, "
                     "fewer cuts or a shorter minimum section")


def _loop_plan(a, target, full, unit, bt, P, B, good, score, R, bpb, keep, verbose, base_fit):
    """Loop mode for very long targets (see search_path). good: clean candidate jumps;
    score: their cost. base_fit(base_target, keep) runs the normal search. Returns a Plan, or
    None when no loop works (the caller then searches as usual)."""
    span = P - B
    cand = good & (B < P) & (span >= R)
    if keep is not None:                     # the kept part plays whole in every repeat
        u0, u1 = keep_units(a, keep)
        cand &= (B <= u0) & (P >= u1)
    long_enough = cand & (span >= LOOP_MIN_BARS * bpb)
    if long_enough.any():
        cand = long_enough
    if not cand.any():
        return None
    rank = np.where(cand, score - LOOP_LENGTH_BONUS * np.minimum(span / (32 * bpb), 1.0), np.inf)
    for flat in np.argsort(rank, axis=None)[:5]:
        if not np.isfinite(rank.flat[flat]):
            break
        p, b = (int(x) for x in np.unravel_index(flat, rank.shape))
        loop_s = float(unit[b:p].sum())
        n = max(1, int(math.ceil((target - LOOP_BASE * full) / loop_s)))
        try:
            base = base_fit(target - n * loop_s, (float(bt[b]), float(bt[p])))
        except SystemExit:
            continue
        runs = base.runs
        at = next((i for i, (s, e) in enumerate(runs) if s <= b and e >= p), None)
        if at is None:
            continue
        s, e = runs[at]
        runs = runs[:at] + [(s, p)] + [(b, p)] * (n - 1) + [(b, e)] + runs[at + 1:]
        if verbose:
            print(f"loop mode: beats {b}-{p} ({loop_s:.1f} s) played {n + 1} times around a "
                  f"{target - n * loop_s:.1f} s fit", file=sys.stderr)
        return Plan(runs=runs, cost=base.cost,
                    clean_length=None if base.clean_length is None
                    else base.clean_length + n * loop_s)
    return None


_DP_KERNEL = None


def _dp_kernel():
    """The layered DP's inner loops, compiled with numba (installed with librosa) and cached
    in the analysis cache folder, so later runs start without compiling."""
    global _DP_KERNEL
    if _DP_KERNEL is not None:
        return _DP_KERNEL
    os.environ.setdefault("NUMBA_CACHE_DIR", os.path.join(_cache_dir(), "numba"))
    from numba import njit

    @njit(cache=True, nogil=True)
    def kernel(M, R, K, T_hi, lo, adj_ptr, adj_b, adj_c, adj_kind, loop_pen):
        # State (k, p, r, f); f = 1 after a short jump back (adj_kind 1), kept through short
        # jumps forward (2), cleared by a long jump (0).
        # back[t, k, p, s, f]: how state (k, p, r, f) was reached at layer t, for the two run
        # lengths where there's a choice: s = 0 for r == 1 (reached by a jump), s = 1 for
        # r == R. Any other r was reached by playing unit p-1 from r-1, so isn't stored; that
        # keeps the table at 2 of R+1 run lengths (_backtrack reads it the same way).
        #   -1: played unit p-1 from (k, p-1, r-1, f)   -2: played it from (k, p-1, R, f)
        #   >= 0: jumped from (k-1, code % (M+1), R, code // (M+1))   -3: unreachable
        INF = np.inf
        cur = np.full((K, M + 1, R + 1, 2), INF)
        nxt = np.empty_like(cur)
        cur[0, 0, R, 0] = 0.0
        back = np.full((T_hi + 1, K, M + 1, 2, 2), -3, dtype=np.int16)
        jslot = 0 if R > 1 else 1               # with R == 1 a jump lands on r == R
        fin_c = np.full((T_hi + 1, K), INF)
        fin_r = np.zeros((T_hi + 1, K), dtype=np.int64)
        fin_f = np.zeros((T_hi + 1, K), dtype=np.int64)
        for t in range(T_hi):
            nxt[:] = INF
            bt = back[t + 1]
            for k in range(K):
                for p in range(M):
                    for f in range(2):
                        # play unit p
                        for r in range(2, R):           # r == 1 only follows a jump
                            v = cur[k, p, r - 1, f]
                            if v < INF:
                                nxt[k, p + 1, r, f] = v
                        a = cur[k, p, R - 1, f]
                        b = cur[k, p, R, f]
                        if a < INF or b < INF:
                            if a <= b:
                                nxt[k, p + 1, R, f] = a
                                bt[k, p + 1, 1, f] = -1
                            else:
                                nxt[k, p + 1, R, f] = b
                                bt[k, p + 1, 1, f] = -2
            # jump: play unit b where p would have played (needs a full run first)
            for k in range(K - 1):
                for p in range(M):
                    for f in range(2):
                        v0 = cur[k, p, R, f]
                        if v0 == INF:
                            continue
                        for e in range(adj_ptr[p], adj_ptr[p + 1]):
                            tgt = adj_b[e] + 1
                            kd = adj_kind[e]
                            g = 1 if kd == 1 else (f if kd == 2 else 0)
                            v = v0 + adj_c[e]
                            if f == 1 and kd == 1:
                                v += loop_pen
                            if v < nxt[k + 1, tgt, 1, g]:
                                nxt[k + 1, tgt, 1, g] = v
                                bt[k + 1, tgt, jslot, g] = p + f * (M + 1)
            if t + 1 >= lo:
                for k in range(K):
                    best = INF
                    br = 0
                    bf = 0
                    for r in range(R + 1):
                        for f in range(2):
                            if nxt[k, M, r, f] < best:
                                best = nxt[k, M, r, f]
                                br = r
                                bf = f
                    fin_c[t + 1, k] = best
                    fin_r[t + 1, k] = br
                    fin_f[t + 1, k] = bf
            nxt[:, M, :, :] = INF                # a finished path does not continue
            cur, nxt = nxt, cur
        return back, fin_c, fin_r, fin_f

    _DP_KERNEL = kernel
    return kernel


def _layered_dp(M, R, K, T_hi, ep, eb, ec, kind, lam, duration_of, target, tolerance, lo,
                cuts=None, prefer=None, max_plays=None, loop_bpb=4):
    """DAG layered by units played. State (k, p, r, f): k cuts so far, next unit to play is p
    (p == M: done), r = units since the last cut (capped at R), f = since the last long cut
    there has been a short jump back. Step: play p -> (k, p+1, r+1); or, if r == R and
    k < K-1, play b instead of p -> (k+1, b+1, 1) at cost c(p, b), plus LOOP_PENALTY for a
    short jump back while f is set. kind per edge: 0 long, 1 short back, 2 short forward
    (keeps f).

    Tracking k gives the cheapest path for every cut count at once. Every layer t in
    [lo, T_hi] that can finish yields candidates; within `tolerance` of the target, anything
    inside half of it counts as "nearest". cuts=None picks the lowest lam*k + distance;
    cuts=N picks exactly N cuts if possible, else the nearest count that works. With
    max_plays, paths that play some unit more often than that rank after the others, even
    nearer ones (the cut count still comes first when it's given). Returns (plan or None,
    closest): closest is the length of the candidate nearest the target, inside the
    tolerance or not (None if none)."""
    loop_units = LOOP_BARS * loop_bpb
    order = np.lexsort((eb, ep))                 # adjacency by departure unit, then landing
    ep, eb, ec, kd = ep[order], eb[order], ec[order], kind[order]
    adj_ptr = np.searchsorted(ep, np.arange(M + 1)).astype(np.int64)
    args = (M, R, K, T_hi, lo, adj_ptr, eb.astype(np.int64), ec.astype(np.float64),
            kd.astype(np.int64), float(LOOP_PENALTY))
    kernel = _dp_kernel()
    try:
        back, fin_c, fin_r, fin_f = kernel(*args)
    except MemoryError:
        raise
    except Exception:
        # A cached compile this run can't load (made by another import of this file, say):
        # compile afresh, without the cache.
        from numba import njit
        back, fin_c, fin_r, fin_f = njit(nogil=True)(kernel.py_func)(*args)
    best = closest = None
    for t, k in zip(*np.nonzero(np.isfinite(fin_c)), strict=True):
        c = float(fin_c[t, k])
        runs = _backtrack(back, int(t), int(k), M, R, int(fin_r[t, k]), int(fin_f[t, k]))
        dur = duration_of(runs)
        err = abs(dur - target)
        if closest is None or err < abs(closest - target):
            closest = dur
        if err > tolerance:
            continue
        over = 0
        if max_plays is not None:
            plays = np.zeros(M, dtype=np.int64)
            for s, e in runs:
                plays[s:e] += 1
            over = max(0, int(plays.max()) - max_plays)
        # a passage looped back to back also ranks after: a short one (LOOP_BARS or less)
        # played twice in a row, or any played three times in a row
        jumps = [(runs[i][1], runs[i + 1][0]) for i in range(len(runs) - 1)]
        for i in range(len(jumps) - 1):
            if jumps[i] == jumps[i + 1] and (jumps[i][0] - jumps[i][1] <= loop_units
                                             or (i > 0 and jumps[i - 1] == jumps[i])):
                over += 1
        near = 0 if err <= tolerance / 2 else 1   # within half a beat = nearest; else next
        # A loop (a passage played more than max_plays times) is worse than landing within
        # a beat rather than half a beat of the target.
        if cuts is not None:
            key = (abs(k - cuts), over, near, c)
        elif prefer is not None:
            key = (over, near, abs(k - prefer), c)
        else:
            key = (over, near, lam * k + c)
        if best is None or key < best[0]:
            best = (key, runs, c)
    if best is None:
        return None, closest
    return Plan(runs=best[1], cost=best[2]), closest


def _backtrack(back, t_end, k_end, M, R, r_end, f_end=0):
    k, p, r, f = k_end, M, r_end, f_end
    seq, jump_at = [], []
    for t in range(t_end, 0, -1):
        seq.append(p - 1)                        # unit played at step t
        code = -1 if 1 < r < R else int(back[t, k, p, 0 if r == 1 and R > 1 else 1, f])
        jump_at.append(code >= 0)
        if code >= 0:
            k, p, r, f = k - 1, code % (M + 1), R, code // (M + 1)
        elif code == -1:
            p, r = p - 1, r - 1
        else:
            p, r = p - 1, R
    seq.reverse()
    jump_at.reverse()
    runs, start = [], seq[0]
    for i in range(1, len(seq)):
        if jump_at[i]:
            runs.append((start, seq[i - 1] + 1))
            start = seq[i]
    runs.append((start, seq[-1] + 1))
    return runs


# --------------------------------------------------------------------------- segments

def build_segments(a: Analysis, plan: Plan, xfade: float, align: str) -> list[dict]:
    """Turn unit runs into timeline segments. Run k plays source [s_k, e_k); the first run
    starts at 0 s (keeps any pickup before beat 1) and the last ends at the end of the file.

    Each edit gets an equal-power crossfade of `xfade` seconds:
      align="end":    the fade finishes exactly on the beat, so the incoming beat's attack
                      is heard in full and the outgoing beat's attack is never heard.
      align="center": the fade is centred on the beat.
    The timeline length is the same either way: sum of run lengths.
    """
    bt = a.beat_times
    M = len(bt) - 1
    edges = []
    for s, e in plan.runs:
        src_s = 0.0 if s == 0 else float(bt[s])
        src_e = a.duration if e == M else float(bt[e])
        edges.append((src_s, src_e))

    pre = xfade if align == "end" else xfade / 2
    post = xfade - pre
    segs, pos = [], 0.0
    for k, (s, e) in enumerate(edges):
        first, last = k == 0, k == len(edges) - 1
        lead = 0.0 if first else pre             # extra source before the edit point
        trail = 0.0 if last else post            # extra source after the edit point
        segs.append({
            "index": k,
            "position": round(pos - lead, 6),             # timeline, relative to bed start
            "source_offset": round(s - lead, 6),          # seconds into the source file
            "length": round((e - s) + lead + trail, 6),
            "fade_in": 0.0 if first else xfade,
            "fade_out": 0.0 if last else xfade,
            "crossfade": 0.0 if last else xfade,           # crossfade into the next segment
        })
        pos += e - s
    return segs


def align_edits(path: str, segs: list[dict], duration: float, max_shift: float = 0.03) -> None:
    """Nudge each incoming segment's source offset by up to +-max_shift so its audio lines up
    with the outgoing audio across the crossfade (best normalised cross-correlation).

    Beat times are only accurate to an analysis hop (~23 ms); without this, the two sides of
    a crossfade can flam or partially cancel. Timeline positions are unchanged. A shift
    carries through the rest of that segment; the last segment is trimmed if a shift would
    run it past the end of the file."""
    import soundfile as sf
    with sf.SoundFile(_readable_path(path)) as f:
        sr, nframes = f.samplerate, f.frames

        def read(start, n):
            start = max(0, start)
            f.seek(start)
            x = f.read(max(0, min(n, nframes - start)), dtype="float32", always_2d=True)
            return x.mean(axis=1)

        ms = int(round(max_shift * sr))
        for k in range(1, len(segs)):
            prev, cur = segs[k - 1], segs[k]
            xf = prev["crossfade"]
            n = int(round(xf * sr))
            if n < 64:
                continue
            out = read(int(round((prev["source_offset"] + prev["length"] - xf) * sr)), n)
            i0 = int(round(cur["source_offset"] * sr))
            lo = max(0, i0 - ms)
            inc = read(lo, i0 + n + ms - lo)
            if out.size < n or inc.size < n + 1:
                continue
            L = 1 << int(math.ceil(math.log2(inc.size + n)))
            full = np.fft.irfft(np.fft.rfft(inc, L) * np.conj(np.fft.rfft(out, L)), L)
            num = full[: inc.size - n + 1]                       # correlation per shift
            e = np.concatenate([[0.0], np.cumsum(inc.astype(np.float64) ** 2)])
            den = np.sqrt(e[n:] - e[:-n]) * (np.linalg.norm(out) + 1e-12) + 1e-12
            corr = num / den[: num.size]
            best = int(np.argmax(corr))
            shift = (lo + best - i0) / sr
            cur["align_shift"] = round(shift, 6)
            cur["align_correlation"] = round(float(corr[best]), 3)
            # Equal power keeps the level of unrelated audio, but two very similar sides
            # (correlated) add up louder, up to +2 dB mid-fade. From correlation 0.4 up a
            # linear (equal-gain) crossfade is the closer match.
            cur["edit_shape"] = "linear" if corr[best] >= LINEAR_XFADE_CORR else "equal_power"
            cur["source_offset"] = round(cur["source_offset"] + shift, 6)
    last = segs[-1]
    over = last["source_offset"] + last["length"] - duration
    if over > 0:
        last["length"] = round(last["length"] - over, 6)


def rate_cuts(jumps: list[dict], segs: list[dict]) -> None:
    """Label each cut smooth / ok / rough from how similar the two sides are (distance) and
    how well the audio lines up across the crossfade (correlation after alignment)."""
    for k, j in enumerate(jumps):
        corr = segs[k + 1].get("align_correlation") if k + 1 < len(segs) else None
        j["correlation"] = corr
        if corr is None:                      # not aligned (--no-align): use the estimate
            corr = j.get("match_estimate")
        d = j["distance"] + (0.0 if j["keeps_meter"] else 0.1)
        if d > ROUGH_DIST or (corr is not None and corr < ROUGH_MATCH):
            j["quality"] = "rough"
        elif d > OK_DIST or (corr is not None and corr < OK_MATCH):
            j["quality"] = "ok"
        else:
            j["quality"] = "smooth"


def short_segments(a: Analysis, target: float, mode: str) -> list[dict]:
    """For lengths shorter than the kept intro and ending together.
      fade: play from the start and fade out, ending exactly at the target.
      late: start later, on the bar line that leaves closest to the target, and keep the
            real ending (the length is then accurate to about half a bar)."""
    bt = a.beat_times
    bar = float(np.median(np.diff(bt))) * a.beats_per_bar
    if mode == "fade":
        if target > a.duration:
            raise SystemExit("error: a fade-out ending only works for lengths shorter than "
                             "the original")
        fade = min(float(np.clip(bar, 1.0, 4.0)), target / 2)
        return [{"index": 0, "position": 0.0, "source_offset": 0.0, "length": round(target, 6),
                 "fade_in": 0.0, "fade_out": round(fade, 6), "crossfade": 0.0}]
    pre, fade_in = 0.03, 0.02          # start just before the beat (beat times are +-23 ms)
    M = len(bt) - 1
    starts = [i for i in range(1, M) if (i - a.downbeat_phase) % a.beats_per_bar == 0]
    if not starts:
        raise SystemExit("error: no bar line found to start from")
    best = min(starts, key=lambda i: abs((a.duration - (bt[i] - pre)) - target))
    off = max(0.0, float(bt[best]) - pre)
    return [{"index": 0, "position": 0.0, "source_offset": round(off, 6),
             "length": round(a.duration - off, 6), "fade_in": fade_in, "fade_out": 0.0,
             "crossfade": 0.0}]


# --------------------------------------------------------------------------- CLI

def parse_time(s: str) -> float:
    s = s.strip()
    if ":" in s:
        parts = [float(x) for x in s.split(":")]
        v = 0.0
        for x in parts:
            v = v * 60 + x
        return v
    return float(s)


def refit(path: str, target: float, *, beats_per_bar=4, intro=None, outro=None, xfade=None,
          align="end", min_run_bars=2, max_cost=0.6, jump_penalty=1.0, offbar_penalty=0.15,
          meter_penalty=0.5, snap="beat", context=2, verbose=False, cache=True,
          phase_align=True, cuts=None, max_cuts=6, section_bars=None, avoid=None, keep=None,
          short=None, ending="auto") -> dict:
    """ending: how a shorter length is reached. "cut" (always cut), "fade" (play from the
    start and fade out), or "auto": fade out when the music has no clear beat to cut on."""
    a = analyze_cached(path, beats_per_bar, verbose) if cache else analyze(path, beats_per_bar, verbose)
    beat = float(np.median(np.diff(a.beat_times)))
    bar = beat * beats_per_bar
    intro = 2 * bar if intro is None else intro
    outro = 2 * bar if outro is None else outro
    if xfade is None:
        xfade = default_xfade(a.beat_times)
    _, _, min_len = protected_span(a, intro, outro)
    mode = "fit"
    weak = a.pulse < WEAK_BEAT
    if short in ("fade", "late") and target < min_len - beat / 2:
        mode = short
        plan = Plan(runs=[])
        segs = short_segments(a, target, short)
    elif target < a.duration - beat / 2 and (ending == "fade" or (ending == "auto" and weak)):
        mode = "fade"
        plan = Plan(runs=[])
        segs = short_segments(a, target, "fade")
    else:
        def fit(exclude):
            p = search_path(a, target, intro=intro, outro=outro, min_run_bars=min_run_bars,
                            max_cost=max_cost, jump_penalty=jump_penalty,
                            offbar_penalty=offbar_penalty, meter_penalty=meter_penalty,
                            snap=snap, context=context, cuts=cuts, max_cuts=max_cuts,
                            section_bars=section_bars, avoid=avoid, keep=keep,
                            exclude=exclude, verbose=verbose)
            sg = build_segments(a, p, xfade, align)
            if phase_align and len(sg) > 1:
                align_edits(path, sg, a.duration)
            rate_cuts(p.jumps, sg)
            return p, sg

        def grade(p):                            # fewer rough cuts, then fewer "ok" ones
            q = [j["quality"] for j in p.jumps]
            return (q.count("rough"), q.count("ok"))

        plan, segs = fit([])
        # Cuts still rated rough (no clean path reached this length, or alignment shifted an
        # edit so it lines up worse than measured): rule them out and fit again, keeping the
        # best version.
        cur, excluded = plan, []
        for _ in range(AUTO_SWAP_TRIES):
            rough = [(j["from_beat"], j["to_beat"]) for j in cur.jumps if j["quality"] == "rough"]
            if not rough:
                break
            excluded += rough
            try:
                cur, s2 = fit(excluded)
            except SystemExit:
                break
            if grade(cur) < grade(plan):
                plan, segs = cur, s2
        if verbose and excluded:
            print(f"auto-swap: {grade(plan)[0]} rough cut(s) left", file=sys.stderr)
    actual = sum(s["length"] for s in segs) - sum(s["crossfade"] for s in segs)
    rough_left = sum(j["quality"] == "rough" for j in plan.jumps)
    clean_length = None
    if rough_left and cuts is None and plan.clean_length is not None \
            and abs(plan.clean_length - target) > beat / 2:
        clean_length = round(float(plan.clean_length), 3)
    return {
        "tool": "reaper-refit",
        "version": 1,
        "source": a.path,
        "source_duration": round(a.duration, 6),
        "target_duration": round(target, 6),
        "result_duration": round(actual, 6),
        "tempo_bpm": round(a.tempo, 2),
        "beats_per_bar": beats_per_bar,
        "downbeat_phase": a.downbeat_phase,
        "beats": len(a.beat_times),
        "protected_intro": round(intro, 3),
        "protected_outro": round(outro, 3),
        "crossfade": round(xfade, 4),
        "crossfade_align": align,
        "snap": snap,
        "cuts": len(plan.jumps),
        "cuts_requested": "auto" if cuts is None else cuts,
        "section_bars": section_bars,
        "mode": mode,                      # fit, or for very short lengths: fade / late
        "beat_confidence": round(a.pulse, 3),
        "weak_beat": bool(weak),
        "min_duration": round(min_len, 3),
        "keep": list(keep) if keep and mode == "fit" else None,
        "avoided": len(avoid or []),
        "jumps": plan.jumps,
        "rough_cuts": rough_left,
        "clean_length": clean_length,      # nearest length with no rough cut, when this has some
        "segments": segs,
    }


def fmt(t: float) -> str:
    sign = "-" if t < 0 else ""
    t = abs(t)
    return f"{sign}{int(t // 60)}:{t % 60:06.3f}"


def main(argv=None):
    ap = argparse.ArgumentParser(description="Fit a music bed to a target length by "
                                 "rearranging its own beats and bars.")
    ap.add_argument("audio", help="WAV/AIFF/FLAC/MP3 file (M4A/AAC too, on macOS)")
    ap.add_argument("--target", "-t", help="target length, seconds or m:ss")
    ap.add_argument("--info", action="store_true", help="only analyse; print tempo, length and "
                    "the shortest possible fit as JSON (for the REAPER panel)")
    ap.add_argument("--json", metavar="PATH", help="write the result as JSON ('-' = stdout)")
    ap.add_argument("--beats-per-bar", type=int, default=4)
    ap.add_argument("--intro", type=float, help="seconds at the start never edited "
                    "(default 2 bars)")
    ap.add_argument("--outro", type=float, help="seconds at the end never edited "
                    "(default 2 bars)")
    ap.add_argument("--xfade", type=float, help="crossfade seconds (default ~1 beat, 0.3-0.6)")
    ap.add_argument("--align", choices=["end", "center"], default="end",
                    help="crossfade ends on the beat (default) or is centred on it")
    ap.add_argument("--min-run-bars", type=int, default=2, help="bars played between edits")
    ap.add_argument("--max-cost", type=float, default=0.6, help="similarity threshold for "
                    "jumps (lower = stricter, relaxed automatically if nothing fits)")
    ap.add_argument("--snap", choices=["beat", "bar"], default="beat",
                    help="beat: hit the target to the nearest beat, dropping/adding a beat at "
                    "a bar line if needed; bar: never break the meter (within half a bar)")
    ap.add_argument("--cuts", default="auto", help="number of cuts: 'auto' (fewest that sound "
                    "good) or an exact number")
    ap.add_argument("--max-cuts", type=int, default=6, help="upper limit for --cuts auto")
    ap.add_argument("--section-bars", type=float, help="preferred section length in bars "
                    "(e.g. 4, 8, 16, 32); omit for as few cuts as possible")
    ap.add_argument("--avoid", help="jumps to avoid, from earlier versions: 'from:to,...' in "
                    "beats (gives a different version at the same length)")
    ap.add_argument("--keep", help="a part of the source that must play whole: 'A-B' in seconds")
    ap.add_argument("--short", choices=["fade", "late"], help="for lengths shorter than the "
                    "intro and ending together: fade out the end, or start later")
    ap.add_argument("--ending", choices=["auto", "cut", "fade"], default="auto",
                    help="shorter lengths: cut, fade out the end, or auto (fade out when the "
                    "music has no clear beat)")
    ap.add_argument("--no-cache", action="store_true", help="re-analyse even if cached")
    ap.add_argument("--no-align", action="store_true", help="don't nudge edits (+-30 ms) to "
                    "line up the audio across each crossfade")
    ap.add_argument("--quiet", "-q", action="store_true")
    args = ap.parse_args(argv)
    if args.info:
        a = analyze_cached(args.audio, args.beats_per_bar, verbose=not args.quiet) \
            if not args.no_cache else analyze(args.audio, args.beats_per_bar, not args.quiet)
        beat = float(np.median(np.diff(a.beat_times)))
        bar = beat * args.beats_per_bar
        intro = 2 * bar if args.intro is None else args.intro
        outro = 2 * bar if args.outro is None else args.outro
        _, _, min_len = protected_span(a, intro, outro)
        info = {"tool": "reaper-refit", "version": 1, "info": True, "source": a.path,
                "source_duration": round(a.duration, 6), "tempo_bpm": round(a.tempo, 2),
                "beats_per_bar": args.beats_per_bar, "beat_seconds": round(beat, 6),
                "bar_seconds": round(bar, 6), "beats": len(a.beat_times),
                "min_duration": round(min_len, 3), "beat_confidence": round(a.pulse, 3),
                "weak_beat": bool(a.pulse < WEAK_BEAT)}
        text = json.dumps(info, indent=2)
        if args.json and args.json != "-":
            with open(args.json, "w") as f:
                f.write(text + "\n")
        else:
            print(text)
        return
    if not args.target:
        ap.error("--target is required (or use --info)")

    res = refit(args.audio, parse_time(args.target), beats_per_bar=args.beats_per_bar,
                intro=args.intro, outro=args.outro, xfade=args.xfade, align=args.align,
                min_run_bars=args.min_run_bars, max_cost=args.max_cost, snap=args.snap,
                cache=not args.no_cache, phase_align=not args.no_align, verbose=not args.quiet,
                cuts=None if args.cuts == "auto" else int(args.cuts), max_cuts=args.max_cuts,
                section_bars=args.section_bars, short=args.short, ending=args.ending,
                avoid=[tuple(int(x) for x in j.split(":")) for j in args.avoid.split(",") if j]
                if args.avoid else None,
                keep=tuple(float(x) for x in args.keep.split("-", 1)) if args.keep else None)

    if args.json:
        text = json.dumps(res, indent=2)
        if args.json == "-":
            print(text)
            return
        with open(args.json, "w") as f:
            f.write(text + "\n")
    if not args.quiet:
        print(f"{res['source']}\n  {fmt(res['source_duration'])} -> target "
              f"{fmt(res['target_duration'])}, result {fmt(res['result_duration'])}  "
              f"({res['tempo_bpm']} BPM, {len(res['jumps'])} jump(s), "
              f"xfade {res['crossfade']:.3f}s)")
        print(f"  {'#':>2}  {'position':>10}  {'source':>10}  {'length':>9}  xfade")
        for s in res["segments"]:
            print(f"  {s['index']:>2}  {fmt(s['position']):>10}  {fmt(s['source_offset']):>10}"
                  f"  {s['length']:9.3f}  {s['crossfade']:.3f}")
        for j in res["jumps"]:
            note = ("  (drops/adds a beat)" if not j["keeps_meter"]
                    else "" if j["on_bar"] else "  (mid-bar)")
            print(f"  jump {fmt(j['from_time'])} -> {fmt(j['to_time'])}  distance "
                  f"{j['distance']:.3f}{note}")


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, SystemExit):
        raise
    except Exception as e:      # one readable line for the panel; the traceback stays in the log
        import traceback
        traceback.print_exc()
        print(f"error: {e.__class__.__name__}: {e}", file=sys.stderr)
        sys.exit(1)

# 0007: Optional external backends for video and audio

Status: accepted

## Decision

Video and audio decoding, conversion, probing and playback run external
programs as child processes, chosen per task with a `--backend` override
(table in ai/SPEC.md §5.6.1). FFmpeg (`ffmpeg`, `ffprobe`) is the primary for
probing, frames and conversion; `mpv` is an optional alternative for playback
only, and `mediainfo` and GStreamer are further alternatives. All are
optional: nothing outside the video and audio commands requires them, and
`vplay` must work without `mpv`.

## Why

- Writing video and audio decoders in Zig is out of scope; FFmpeg already
  handles essentially every format.
- A child process keeps the build dependency-free, isolates a decoder that
  parses untrusted files (as planned for PDF parsing), and keeps FFmpeg's
  GPL/LGPL licence separate from this project's.
- `ffprobe -of json` maps directly onto the `--json` output (decision 0006),
  and `ffmpeg ... -f image2pipe` produces PNG frames the existing Kitty path can
  already display.

## Consequences

- Commands that need the backend report what is missing and exit non-zero
  (ai/AGENTS.md, optional dependencies and backends).
- Metadata for common formats is still read in pure Zig so `ainfo`, `agrep` and
  `vinfo` work without the backend where practical.
- Video playback speed over a pipe or tmux is limited; measure before
  promising smooth playback.
- Audio is the one media category not drawn on the terminal, so playback
  needs a system audio sink (PipeWire, PulseAudio or ALSA) rather than a
  terminal capability.
- `mpv` draws on the terminal itself and so bypasses our protocol layer and
  tmux passthrough; it is never the only way to play.
- Exception to "never linked": `miniaudio` is vendored (third_party/miniaudio)
  and built in, for audio output only. It is given PCM produced by `ffmpeg`
  running as a child process, so it never parses a user's file. Its decoders
  are compiled out.

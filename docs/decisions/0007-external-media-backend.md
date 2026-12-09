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

## Update 2026-12-06: embedded audio decoders

Simple, permissively licensed C decoders are embedded where they cover common formats: dr_wav, dr_flac and minimp3 (`third_party/audio`) for WAV, FLAC and MP3, run only in a forked child process that sends PCM through a pipe. ffmpeg stays the optional fallback for every other format and for files the native decoders refuse. Video is not embedded. See `third_party/audio/PROVENANCE.util-terminal.md`.

## Update 2026-12-08: images our decoder cannot read

WebP, interlaced PNG and CMYK JPEG are decoded by `ffmpeg` when the built-in decoder refuses them and `ffmpeg` is installed (`media/image/external.zig`), after a user hit a WebP file. The reader is named by the file's signature, only the pipe protocol is allowed, the pixel limit is passed on, and any error means no picture. Animated WebP is not read.
